#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$bootstrapSource = Join-Path $repoRoot "Bootstrap-Update.ps1"
$updaterSource = Join-Path $repoRoot "Update-Application.ps1"
$moduleSource = Join-Path $repoRoot "プログラム\モジュール\PortableLayout.psm1"
$recoverySource = Join-Path $repoRoot "Recover-UpdateTransaction.ps1"
$legacyUpdaterFixture = Join-Path $PSScriptRoot "fixtures\v0.0.9\Update-Application.ps1"
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Bootstrap-E2E-" + [guid]::NewGuid().ToString("N"))
$version = "9.8.7"
$channel = "beta"
$passed = 0
$failed = 0
$serverJob = $null
$bootstrapProcess = $null
$updaterProcessId = 0
$appProcessId = 0
$appMarker = $null
$targetRoot = $null
$targetBootstrapPath = $null
$testRsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider(2048)

function Write-TestResult {
    param([string]$Name,[bool]$Success,[string]$Detail)
    if ($Success) { $script:passed++; Write-Output ("[PASS] {0}: {1}" -f $Name,$Detail) }
    else { $script:failed++; Write-Output ("[FAIL] {0}: {1}" -f $Name,$Detail) }
}

function ConvertTo-QuotedArgument {
    param([Parameter(Mandatory=$true)][string]$Value)
    return '"' + $Value.Replace('"','\"') + '"'
}

function Get-FreeTcpPort {
    $probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback,0)
    try { $probe.Start(); return ([Net.IPEndPoint]$probe.LocalEndpoint).Port }
    finally { $probe.Stop() }
}

function Stop-TestProcess {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='隔離テストが起動したプロセスだけを終了します。')]
    param([int]$ProcessId,[string]$ExpectedCommandLine)
    if ($ProcessId -gt 0 -and $ProcessId -ne $PID) {
        try {
            $processInfo = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $ProcessId) -ErrorAction Stop
            if ($processInfo -and $processInfo.CommandLine -and $processInfo.CommandLine.Contains($ExpectedCommandLine)) {
                Stop-Process -Id $ProcessId -Force -ErrorAction Stop
            }
        } catch { $null = $_ }
    }
}

try {
    foreach ($required in @($bootstrapSource,$updaterSource,$moduleSource,$legacyUpdaterFixture)) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw ("必要なソースファイルがありません: " + $required) }
    }
    $powerShellExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    if (-not (Test-Path -LiteralPath $powerShellExe -PathType Leaf)) { throw "Windows PowerShell 5.1が見つかりません。" }
    [void](New-Item -ItemType Directory -Path $testRoot -ErrorAction Stop)

    $packageRoot = Join-Path $testRoot "package"
    $programDirectory = Join-Path $packageRoot "プログラム"
    $moduleDirectory = Join-Path $programDirectory "モジュール"
    [void](New-Item -ItemType Directory -Path $moduleDirectory -Force)

    $port = Get-FreeTcpPort
    $assetName = "PCRoomManager-v$version-portable.zip"
    $expectedAssetPath = "/RsClad-STUDIO/PCRoomManager/releases/download/v$version/$assetName"
    $zipPath = Join-Path $testRoot $assetName

    # 製品GUIの代わりに起動引数を記録して待機するテストアプリを使う。
    $appMarker = Join-Path $testRoot "new-app-started.json"
    $markerLiteral = "'" + $appMarker.Replace("'","''") + "'"
    $dummyApp = @'
param([string]$UpdateCompletedVersion,[string]$UpdateCompletedChannel)
$record = [ordered]@{ version=$UpdateCompletedVersion; channel=$UpdateCompletedChannel; processId=$PID }
[IO.File]::WriteAllText(__MARKER_PATH__,(ConvertTo-Json -InputObject $record -Depth 3),(New-Object Text.UTF8Encoding($false)))
Start-Sleep -Seconds 120
'@
    $dummyApp = $dummyApp.Replace("__MARKER_PATH__",$markerLiteral)
    $dummyAppPath = Join-Path $programDirectory "PCRoomManager.ps1"
    [IO.File]::WriteAllText($dummyAppPath,$dummyApp,(New-Object Text.UTF8Encoding($true)))

    $launcherPath = Join-Path $packageRoot "PCRoomManager.vbs"
    [IO.File]::WriteAllText($launcherPath,'Option Explicit' + [Environment]::NewLine + 'WScript.Quit 0',(New-Object Text.UnicodeEncoding($false,$true)))

    $testPublicKeyXml = $testRsa.ToXmlString($false)
    $updaterText = [IO.File]::ReadAllText($updaterSource,[Text.Encoding]::UTF8)
    $productionKeyMatch = [regex]::Match($updaterText,'(?m)^\$publicKeyXml\s*=\s*"(?<Key><RSAKeyValue>.*?</RSAKeyValue>)"')
    if (-not $productionKeyMatch.Success) { throw "Updaterの公開鍵定義を取得できません。" }
    $updaterText = $updaterText.Replace($productionKeyMatch.Groups["Key"].Value,$testPublicKeyXml)
    $packageUpdaterPath = Join-Path $programDirectory "Update-Application.ps1"
    [IO.File]::WriteAllText($packageUpdaterPath,$updaterText,(New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $moduleSource -Destination (Join-Path $moduleDirectory "PortableLayout.psm1")
    Copy-Item -LiteralPath $recoverySource -Destination (Join-Path $packageRoot "Recover-UpdateTransaction.ps1")

    $releaseFiles = @(
        @{ path="Recover-UpdateTransaction.ps1"; fullPath=(Join-Path $packageRoot "Recover-UpdateTransaction.ps1") },
        @{ path="PCRoomManager.vbs"; fullPath=$launcherPath },
        @{ path="プログラム/PCRoomManager.ps1"; fullPath=$dummyAppPath },
        @{ path="プログラム/Update-Application.ps1"; fullPath=$packageUpdaterPath },
        @{ path="プログラム/モジュール/PortableLayout.psm1"; fullPath=(Join-Path $moduleDirectory "PortableLayout.psm1") }
    )
    $manifestFiles = @(
        foreach ($file in $releaseFiles) {
            [ordered]@{
                path = $file.path
                size = [long](Get-Item -LiteralPath $file.fullPath).Length
                sha256 = (Get-FileHash -LiteralPath $file.fullPath -Algorithm SHA256).Hash.ToLowerInvariant()
            }
        }
    )
    $manifest = [ordered]@{ schemaVersion=2; artifactId="portable-app"; version=$version; channel=$channel; files=$manifestFiles; createdUtc=[DateTime]::UtcNow.ToString("o") }
    $manifestPath = Join-Path $packageRoot "release-manifest.json"
    $manifestBytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $manifest -Depth 8))
    [IO.File]::WriteAllBytes($manifestPath,$manifestBytes)
    $sha256 = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    try { $signature = $testRsa.SignData($manifestBytes,$sha256) } finally { $sha256.Dispose() }
    [IO.File]::WriteAllText((Join-Path $packageRoot "release-manifest.sig"),[Convert]::ToBase64String($signature),(New-Object Text.UTF8Encoding($false)))
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    [IO.Compression.ZipFile]::CreateFromDirectory($packageRoot,$zipPath,[IO.Compression.CompressionLevel]::Optimal,$false)

    # Bootstrapのテスト用コピーだけLoopback HTTPへ接続させる。署名と全ハッシュ検証は実コードのまま。
    $bootstrapText = [IO.File]::ReadAllText($bootstrapSource,[Text.Encoding]::UTF8)
    $bootstrapKeyMatch = [regex]::Match($bootstrapText,'(?m)^\$publicKeyXml\s*=\s*"(?<Key><RSAKeyValue>.*?</RSAKeyValue>)"')
    if (-not $bootstrapKeyMatch.Success) { throw "Bootstrapの公開鍵定義を取得できません。" }
    $bootstrapText = $bootstrapText.Replace($bootstrapKeyMatch.Groups["Key"].Value,$testPublicKeyXml)
    $bootstrapText = $bootstrapText.Replace('__PCR_VERSION__',$version).Replace('__PCR_CHANNEL__',$channel).Replace('__PCR_PORTABLE_ASSET__',$assetName)
    $secureUriGuard = 'if ($uri.UserInfo -or $uri.Fragment -or $uri.Scheme -cne "https" -or $uri.Port -ne 443) {'
    $loopbackGuard = 'if ($uri.Host -ceq "127.0.0.1" -and $uri.Scheme -ceq "http" -and $uri.Port -eq ' + [string]$port + ' -and -not $uri.UserInfo -and -not $uri.Fragment -and -not $uri.Query -and $uri.AbsolutePath -ceq $ExpectedPath) { return $uri }' + [Environment]::NewLine + '    ' + $secureUriGuard
    if (-not $bootstrapText.Contains($secureUriGuard)) { throw "BootstrapのURL検証箇所を特定できません。" }
    $bootstrapText = $bootstrapText.Replace($secureUriGuard,$loopbackGuard)
    $productionUrl = 'https://github.com/RsClad-STUDIO/PCRoomManager/releases/download/v$bootstrapVersion/$portableAsset'
    $testUrl = 'http://127.0.0.1:' + [string]$port + '$expectedPath'
    if (-not $bootstrapText.Contains($productionUrl)) { throw "Bootstrapの固定Release URLを特定できません。" }
    $bootstrapText = $bootstrapText.Replace($productionUrl,$testUrl)

    # Bootstrapは旧v0.0.9 Updaterが実際に置換・起動するペイロードとして準備する。
    $handoffMarker = Join-Path $testRoot "bootstrap-handoff.json"
    $handoffOutputLine = 'Write-Output ("BOOTSTRAP_HANDOFF: Version={0}; UpdaterPID={1}" -f $bootstrapVersion,$process.Id)'
    $handoffInstrumentation = $handoffOutputLine + [Environment]::NewLine +
        ('[IO.File]::WriteAllText(' + [char]39 + $handoffMarker.Replace("'","''") + [char]39 + ',(ConvertTo-Json -InputObject ([ordered]@{ version=$bootstrapVersion; updaterPid=$process.Id; bootstrapPid=$PID }) -Compress),(New-Object Text.UTF8Encoding($false)))')
    if (-not $bootstrapText.Contains($handoffOutputLine)) { throw "Bootstrap handoff出力箇所を特定できません。" }
    $bootstrapText = $bootstrapText.Replace($handoffOutputLine,$handoffInstrumentation)

    $legacyPayloadRoot = Join-Path $testRoot "legacy-v1-payload"
    [void](New-Item -ItemType Directory -Path $legacyPayloadRoot -Force)
    $legacyBootstrapPayloadPath = Join-Path $legacyPayloadRoot "PCRoomManager.ps1"
    [IO.File]::WriteAllText($legacyBootstrapPayloadPath,$bootstrapText,(New-Object Text.UTF8Encoding($true)))

    # 公開fixtureの原本は変更せず、テスト専用コピーの公開鍵だけをテスト鍵へ差し替える。
    $legacyUpdaterText = [IO.File]::ReadAllText($legacyUpdaterFixture,[Text.Encoding]::UTF8)
    $legacyKeyMatch = [regex]::Match($legacyUpdaterText,'(?m)^\$publicKeyXml\s*=\s*"(?<Key><RSAKeyValue>.*?</RSAKeyValue>)"')
    if (-not $legacyKeyMatch.Success) { throw "v0.0.9 fixtureの公開鍵定義を取得できません。" }
    $legacyUpdaterText = $legacyUpdaterText.Replace($legacyKeyMatch.Groups["Key"].Value,$testPublicKeyXml)
    $legacyUpdaterPath = Join-Path $testRoot "Update-Application-v0.0.9-test.ps1"
    [IO.File]::WriteAllText($legacyUpdaterPath,$legacyUpdaterText,(New-Object Text.UTF8Encoding($true)))
    # 旧v0.0.9 UpdaterはZIP内のUpdater本体と実行中自身のSHA-256一致を要求する。
    # テスト用公開鍵へ差し替えたfixtureコピーを、旧Manifest v1の4ファイル目として同梱する。
    $legacyPayloadUpdaterPath = Join-Path $legacyPayloadRoot "Update-Application.ps1"
    Copy-Item -LiteralPath $legacyUpdaterPath -Destination $legacyPayloadUpdaterPath -ErrorAction Stop

    $legacyManifest = [ordered]@{
        version = $version
        appFile = "PCRoomManager.ps1"
        updaterFile = "Update-Application.ps1"
        appSha256 = (Get-FileHash -LiteralPath $legacyBootstrapPayloadPath -Algorithm SHA256).Hash.ToLowerInvariant()
        updaterSha256 = (Get-FileHash -LiteralPath $legacyPayloadUpdaterPath -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    $legacyManifestBytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $legacyManifest -Depth 4))
    [IO.File]::WriteAllBytes((Join-Path $legacyPayloadRoot "release-manifest.json"),$legacyManifestBytes)
    $legacySha = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    try { $legacySignature = $testRsa.SignData($legacyManifestBytes,$legacySha) } finally { $legacySha.Dispose() }
    [IO.File]::WriteAllText((Join-Path $legacyPayloadRoot "release-manifest.sig"),[Convert]::ToBase64String($legacySignature),(New-Object Text.UTF8Encoding($false)))
    [IO.Compression.ZipFile]::CreateFromDirectory($legacyPayloadRoot,(Join-Path $testRoot "v0.0.9-bootstrap-migration.zip"),[IO.Compression.CompressionLevel]::Optimal,$false)
    $legacyArchivePath = Join-Path $testRoot "v0.0.9-bootstrap-migration.zip"

    $targetRoot = Join-Path $testRoot "legacy-runtime"
    [void](New-Item -ItemType Directory -Path $targetRoot -Force)
    $targetBootstrapPath = Join-Path $targetRoot "PCRoomManager.ps1"
    $legacyInitialContent = '# synthetic pre-migration v0.0.9 application'
    [IO.File]::WriteAllText($targetBootstrapPath,$legacyInitialContent,(New-Object Text.UTF8Encoding($true)))
    $legacyBackupPath = $targetBootstrapPath + ".previous"
    $legacyParentPath = Join-Path $testRoot "legacy-parent-app.ps1"
    [IO.File]::WriteAllText($legacyParentPath,'Start-Sleep -Seconds 120',(New-Object Text.UTF8Encoding($true)))
    $legacyParentProcessId = 0
    $bootstrapRuntimeProcessId = 0
    $preservedDataPath = Join-Path $targetRoot "利用者データ\keep.txt"
    $preservedLogPath = Join-Path $targetRoot "ログ\keep.log"
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $preservedDataPath) -Force)
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $preservedLogPath) -Force)
    [IO.File]::WriteAllText($preservedDataPath,"preserve-user-data")
    [IO.File]::WriteAllText($preservedLogPath,"preserve-application-log")
    $preservedDataHash = (Get-FileHash -LiteralPath $preservedDataPath -Algorithm SHA256).Hash
    $preservedLogHash = (Get-FileHash -LiteralPath $preservedLogPath -Algorithm SHA256).Hash

    # Loopback限定の簡易HTTPサーバー。外部ネットワークへの通信は行わない。
    $serverJob = Start-Job -ScriptBlock {
        $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback,[int]$using:port)
        $listener.Start()
        try {
            $served = $false
            while (-not $served) {
                $client = $listener.AcceptTcpClient()
                try {
                    $stream = $client.GetStream()
                    $reader = New-Object IO.StreamReader($stream,[Text.Encoding]::ASCII,$false,1024,$true)
                    $requestLine = $reader.ReadLine()
                    while ($null -ne ($headerLine = $reader.ReadLine()) -and $headerLine.Length -gt 0) { }
                    $requestPath = ""
                    if ($requestLine) {
                        $parts = $requestLine.Split(' ')
                        if ($parts.Length -ge 2) { $requestPath = $parts[1] }
                    }
                    if ($requestPath -eq "/health") {
                        [byte[]]$body = [Text.Encoding]::ASCII.GetBytes("ready")
                        $status = "200 OK"
                    } elseif ($requestPath -ceq $using:expectedAssetPath) {
                        [byte[]]$body = [IO.File]::ReadAllBytes($using:zipPath)
                        $status = "200 OK"
                        $served = $true
                    } else {
                        [byte[]]$body = [Text.Encoding]::ASCII.GetBytes("not found")
                        $status = "404 Not Found"
                    }
                    $headerText = "HTTP/1.1 " + $status + [Environment]::NewLine +
                        "Content-Type: application/octet-stream" + [Environment]::NewLine +
                        "Content-Length: " + [string]$body.Length + [Environment]::NewLine +
                        "Connection: close" + [Environment]::NewLine + [Environment]::NewLine
                    $header = [Text.Encoding]::ASCII.GetBytes($headerText)
                    $stream.Write($header,0,$header.Length)
                    if ($body.Length -gt 0) { $stream.Write($body,0,$body.Length) }
                    $stream.Flush()
                    $reader.Dispose()
                } finally { $client.Close() }
            }
        } finally { $listener.Stop() }
    }

    $serverReady = $false
    for ($attempt=0; $attempt -lt 30 -and -not $serverReady; $attempt++) {
        Start-Sleep -Milliseconds 200
        try {
            $health = Invoke-WebRequest -Uri ("http://127.0.0.1:{0}/health" -f $port) -UseBasicParsing -TimeoutSec 2
            $healthContent = if ($health.Content -is [byte[]]) {
                [Text.Encoding]::UTF8.GetString($health.Content)
            } else {
                [string]$health.Content
            }
            $serverReady = ($health.StatusCode -eq 200 -and $healthContent -eq "ready")
        } catch { $serverReady = $false }
        if ($serverJob.State -eq "Failed") { throw "Loopback配信サーバーを起動できません。" }
    }
    if (-not $serverReady) { throw "Loopback配信サーバーの起動がタイムアウトしました。" }

    $localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    $bootstrapStagingRoot = Join-Path (Join-Path $localAppData "PCRoomManager") "BootstrapStaging"
    $stagingBefore = @()
    if (Test-Path -LiteralPath $bootstrapStagingRoot -PathType Container) {
        $stagingBefore = @(Get-ChildItem -LiteralPath $bootstrapStagingRoot -Directory -ErrorAction Stop | ForEach-Object { $_.FullName })
    }
    $legacyStagingRoot = Join-Path (Join-Path $localAppData "PCRoomManager") "UpdateStaging"
    $legacyStagingBefore = @()
    if (Test-Path -LiteralPath $legacyStagingRoot -PathType Container) {
        $legacyStagingBefore = @(Get-ChildItem -LiteralPath $legacyStagingRoot -Directory -ErrorAction Stop | ForEach-Object { $_.FullName })
    }

    $bootstrapStdout = Join-Path $testRoot "legacy-updater.stdout.txt"
    $bootstrapStderr = Join-Path $testRoot "legacy-updater.stderr.txt"
    $legacyParentProcess = Start-Process -FilePath $powerShellExe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File ' + (ConvertTo-QuotedArgument $legacyParentPath)) -PassThru -WindowStyle Hidden
    $legacyParentProcessId = $legacyParentProcess.Id
    Start-Sleep -Milliseconds 300
    $legacyArguments = '-NoProfile -ExecutionPolicy Bypass -File {0} -TargetScriptPath {1} -ArchivePath {2} -ExpectedVersion {3} -ParentProcessId {4} -NonInteractive' -f
        (ConvertTo-QuotedArgument $legacyUpdaterPath),(ConvertTo-QuotedArgument $targetBootstrapPath),(ConvertTo-QuotedArgument $legacyArchivePath),$version,$legacyParentProcessId
    $bootstrapProcess = Start-Process -FilePath $powerShellExe -ArgumentList $legacyArguments -PassThru -WindowStyle Hidden -RedirectStandardOutput $bootstrapStdout -RedirectStandardError $bootstrapStderr
    Start-Sleep -Milliseconds 500
    Stop-TestProcess -ProcessId $legacyParentProcessId -ExpectedCommandLine $legacyParentPath
    if (-not $bootstrapProcess.WaitForExit(120000)) {
        Stop-TestProcess -ProcessId $bootstrapProcess.Id -ExpectedCommandLine $legacyUpdaterPath
        throw "実v0.0.9 Updaterが120秒以内に終了しませんでした。"
    }
    $bootstrapOutput = if (Test-Path -LiteralPath $bootstrapStdout) { [IO.File]::ReadAllText($bootstrapStdout) } else { "" }
    $bootstrapErrors = if (Test-Path -LiteralPath $bootstrapStderr) { [IO.File]::ReadAllText($bootstrapStderr) } else { "" }
    $legacyUpdateSucceeded = $bootstrapOutput.Contains("UPDATER_SUCCESS: " + $version)
    Write-TestResult -Name "legacy-v0.0.9-updater-execution" -Success $legacyUpdateSucceeded -Detail "公開v0.0.9 Updater fixtureが旧Manifest v1を検証し、Bootstrapへ置換"
    if (-not $legacyUpdateSucceeded) {
        throw ("v0.0.9 Updaterによる置換に失敗しました。STDOUT={0} STDERR={1}" -f $bootstrapOutput,$bootstrapErrors)
    }

    $legacyReplacementValid = (Test-Path -LiteralPath $targetBootstrapPath -PathType Leaf) -and
        ((Get-FileHash -LiteralPath $targetBootstrapPath -Algorithm SHA256).Hash -ieq (Get-FileHash -LiteralPath $legacyBootstrapPayloadPath -Algorithm SHA256).Hash) -and
        (Test-Path -LiteralPath $legacyBackupPath -PathType Leaf) -and
        ([IO.File]::ReadAllText($legacyBackupPath,[Text.Encoding]::UTF8).Contains("pre-migration v0.0.9"))
    Write-TestResult -Name "legacy-updater-bootstrap-replacement" -Success $legacyReplacementValid -Detail "Bootstrapへの実ファイル置換と.previousバックアップ"
    if (-not $legacyReplacementValid) { throw "旧UpdaterによるBootstrap置換または.previous保持を確認できません。" }

    $handoffDeadline = (Get-Date).AddSeconds(15)
    while (-not (Test-Path -LiteralPath $handoffMarker -PathType Leaf) -and (Get-Date) -lt $handoffDeadline) { Start-Sleep -Milliseconds 100 }
    if (-not (Test-Path -LiteralPath $handoffMarker -PathType Leaf)) { throw "Bootstrapから新Updaterへのハンドオフ記録がありません。STDERR=" + $bootstrapErrors }
    $handoff = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($handoffMarker,[Text.Encoding]::UTF8))
    $bootstrapRuntimeProcessId = [int]$handoff.bootstrapPid
    $updaterProcessId = [int]$handoff.updaterPid
    $legacyLivenessObserved = ($null -ne (Get-Process -Id $bootstrapRuntimeProcessId -ErrorAction SilentlyContinue))
    Write-TestResult -Name "legacy-updater-three-second-liveness" -Success $legacyLivenessObserved -Detail "旧Updaterの3秒後生存確認を通過し、Bootstrapが4秒待機中"
    if (-not $legacyLivenessObserved) { throw "旧Updaterの3秒後生存確認時にBootstrapが終了していました。" }
    if ([string]$handoff.version -cne $version) { throw "Bootstrap handoffのバージョンが一致しません。" }
    Write-TestResult -Name "bootstrap-process-handoff" -Success ($updaterProcessId -gt 0) -Detail ("実Bootstrapが新Updaterを起動。PID=" + $updaterProcessId)
    $bootstrapRuntimeProcess = Get-Process -Id $bootstrapRuntimeProcessId -ErrorAction SilentlyContinue
    if ($bootstrapRuntimeProcess -and -not $bootstrapRuntimeProcess.WaitForExit(15000)) {
        Stop-TestProcess -ProcessId $bootstrapRuntimeProcessId -ExpectedCommandLine $targetBootstrapPath
        throw "Bootstrapプロセスが旧Updater確認後に終了しませんでした。"
    }

    $transactionPath = Join-Path $targetRoot "状態\更新状態.json"
    $appStarted = $false
    $transactionCommitted = $false
    $updaterExited = $false
    $completionDeadline = (Get-Date).AddSeconds(75)
    while ((Get-Date) -lt $completionDeadline) {
        if (-not $appStarted) { $appStarted = Test-Path -LiteralPath $appMarker -PathType Leaf }
        if (-not $transactionCommitted -and (Test-Path -LiteralPath $transactionPath -PathType Leaf)) {
            try {
                $transaction = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($transactionPath,[Text.Encoding]::UTF8))
                $transactionCommitted = ([string]$transaction.status -ceq "Committed" -and [string]$transaction.version -ceq $version)
            } catch { $transactionCommitted = $false }
        }
        $updaterExited = ($null -eq (Get-Process -Id $updaterProcessId -ErrorAction SilentlyContinue))
        if ($appStarted -and $transactionCommitted -and $updaterExited) { break }
        Start-Sleep -Milliseconds 250
    }
    Write-TestResult -Name "real-updater-apply-and-restart" -Success ($appStarted -and $transactionCommitted -and $updaterExited) -Detail ("実Updaterの切替・Committed状態・更新後アプリ起動=" + $appStarted)
    if (-not ($appStarted -and $transactionCommitted -and $updaterExited)) {
        $logPath = Join-Path $targetRoot "ログ\Updater.log"
        $details = if (Test-Path -LiteralPath $logPath) { [IO.File]::ReadAllText($logPath) } else { "Updater log unavailable" }
        throw ("Updaterによる更新完了を確認できません。{0}" -f $details)
    }

    $appRecord = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($appMarker,[Text.Encoding]::UTF8))
    $appLaunchArgsValid = ([string]$appRecord.version -ceq $version -and [string]$appRecord.channel -ceq $channel)
    Write-TestResult -Name "updated-app-start-arguments" -Success $appLaunchArgsValid -Detail "更新後アプリにVersion/Channelが渡されたことを確認"
    if (-not $appLaunchArgsValid) { throw "更新後アプリの起動引数が一致しません。" }
    $appProcessId = [int]$appRecord.processId
    $managedFilesValid = $true
    foreach ($file in $releaseFiles) {
        $installedPath = Join-Path $targetRoot ($file.path.Replace("/",[IO.Path]::DirectorySeparatorChar))
        if (-not (Test-Path -LiteralPath $installedPath -PathType Leaf) -or
            (Get-FileHash -LiteralPath $installedPath -Algorithm SHA256).Hash -ine (Get-FileHash -LiteralPath $file.fullPath -Algorithm SHA256).Hash) {
            $managedFilesValid = $false
        }
    }
    Write-TestResult -Name "managed-files-installed" -Success $managedFilesValid -Detail "署名済み4管理ファイルの配置"

    $dataPreserved = (Get-FileHash -LiteralPath $preservedDataPath -Algorithm SHA256).Hash -ieq $preservedDataHash
    $logPreserved = (Get-FileHash -LiteralPath $preservedLogPath -Algorithm SHA256).Hash -ieq $preservedLogHash
    $legacyBackupPreserved = Test-Path -LiteralPath $legacyBackupPath -PathType Leaf
    Write-TestResult -Name "user-data-and-legacy-backup-preserved" -Success ($dataPreserved -and $logPreserved -and $legacyBackupPreserved) -Detail "利用者データ・ログ・旧アプリ.previousを保持"

    $stagingAfter = @()
    if (Test-Path -LiteralPath $bootstrapStagingRoot -PathType Container) {
        $stagingAfter = @(Get-ChildItem -LiteralPath $bootstrapStagingRoot -Directory -ErrorAction Stop | ForEach-Object { $_.FullName })
    }
    $newStaging = @($stagingAfter | Where-Object { $_ -notin $stagingBefore })
    $stagingCleaned = ($newStaging.Count -eq 0)
    Write-TestResult -Name "bootstrap-staging-cleanup" -Success $stagingCleaned -Detail ("今回生成したBootstrap staging残存数=" + $newStaging.Count)

    $legacyStagingAfter = @()
    if (Test-Path -LiteralPath $legacyStagingRoot -PathType Container) {
        $legacyStagingAfter = @(Get-ChildItem -LiteralPath $legacyStagingRoot -Directory -ErrorAction Stop | ForEach-Object { $_.FullName })
    }
    $newLegacyStaging = @($legacyStagingAfter | Where-Object { $_ -notin $legacyStagingBefore })
    $legacyStagingCleaned = ($newLegacyStaging.Count -eq 0)
    Write-TestResult -Name "legacy-updater-staging-cleanup" -Success $legacyStagingCleaned -Detail ("今回生成した旧Updater staging残存数=" + $newLegacyStaging.Count)

    Write-TestResult -Name "updater-process-exited" -Success $updaterExited -Detail "更新完了後の新Updaterプロセス終了"

} catch {
    Write-Output ("[FAIL] bootstrap-integration-harness: " + $_.Exception.Message)
    $script:failed++
} finally {
    if ($appProcessId -eq 0 -and $appMarker -and (Test-Path -LiteralPath $appMarker -PathType Leaf)) {
        try {
            $failedAppRecord = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($appMarker,[Text.Encoding]::UTF8))
            $appProcessId = [int]$failedAppRecord.processId
        } catch { $appProcessId = 0 }
    }
    if ($appProcessId -gt 0 -and $targetRoot) { Stop-TestProcess -ProcessId $appProcessId -ExpectedCommandLine (Join-Path $targetRoot "プログラム\PCRoomManager.ps1") }
    if ($updaterProcessId -gt 0) { Stop-TestProcess -ProcessId $updaterProcessId -ExpectedCommandLine "BootstrapStaging" }
    if ($bootstrapProcess -and -not $bootstrapProcess.HasExited) { Stop-TestProcess -ProcessId $bootstrapProcess.Id -ExpectedCommandLine $legacyUpdaterPath }
    if ($legacyParentProcessId -gt 0) { Stop-TestProcess -ProcessId $legacyParentProcessId -ExpectedCommandLine $legacyParentPath }
    if ($bootstrapRuntimeProcessId -gt 0) { Stop-TestProcess -ProcessId $bootstrapRuntimeProcessId -ExpectedCommandLine $targetBootstrapPath }
    if ($targetBootstrapPath) {
        try {
            $orphanedBootstrapProcesses = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
                $_.ProcessId -ne $PID -and $_.CommandLine -and $_.CommandLine.Contains($targetBootstrapPath)
            })
            foreach ($orphanedProcess in $orphanedBootstrapProcesses) {
                Stop-TestProcess -ProcessId ([int]$orphanedProcess.ProcessId) -ExpectedCommandLine $targetBootstrapPath
            }
        } catch { $null = $_ }
    }
    if ($serverJob) {
        Stop-Job -Job $serverJob -ErrorAction SilentlyContinue
        Remove-Job -Job $serverJob -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($testRsa) { $testRsa.Dispose() }
}

Write-Output ("===== Legacy updater → Bootstrap integration: {0} PASS / {1} FAIL =====" -f $passed,$failed)
if ($failed -gt 0) { exit 1 }
exit 0
