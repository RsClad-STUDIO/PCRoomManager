#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$appSource = Join-Path $repoRoot "PCRoomManager.ps1"
$updaterSource = Join-Path $repoRoot "Update-Application.ps1"
$moduleSource = Join-Path $repoRoot "プログラム\モジュール\PortableLayout.psm1"
$recoverySource = Join-Path $repoRoot "Recover-UpdateTransaction.ps1"
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Portable-Runtime-E2E-" + [guid]::NewGuid().ToString("N"))
$archiveRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-" + [guid]::NewGuid().ToString("N"))
$newVersion = "9.9.9"
$channel = "beta"
$passed = 0
$failed = 0
$oldAppProcessId = 0
$newAppProcessId = 0
$runnerProcess = $null
$launcherProcess = $null
$testRsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider(2048)
$testPublicKeyXml = $testRsa.ToXmlString($false)
$productionPublicKeyXml = '<RSAKeyValue><Modulus>wONZzwC/kEPqEm4ddyWsH81vIfyRx8hDdd7x17mUZownXVySCZ5uha07lIwuU7zWnVKqjRfxjtD6s+TlaHzEbBeUyri5iGVB9l/zbDQNxX4t35Nh+bx/U2kghUy0zKXZwd4mdK/zyFNudVimSP327Iu8bJZ1t9ZvdvfEng3qcmS/SvnkfedQHjl/yRjk2lawbYhAvqgUHJhPjSj6toprE7lwK1XJxeB00TJs6huVgSxiDHQ0YvkmOcXdyOat61eotNabBMg+I8KfA9S4e8fo+/vCHnAbQPQPsnKTXc2WT1zxT6T7TTaKr/IZbl1aAwm25Busw2CsT4zf4m/ioHC8BQ==</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>'

function Write-TestResult {
    param([string]$Name,[bool]$Success,[string]$Detail)
    if ($Success) {
        $script:passed++
        Write-Output ("[PASS] {0}: {1}" -f $Name,$Detail)
    } else {
        $script:failed++
        Write-Output ("[FAIL] {0}: {1}" -f $Name,$Detail)
    }
}

function ConvertTo-QuotedArgument {
    param([Parameter(Mandatory=$true)][string]$Value)
    return '"' + $Value.Replace('"','\"') + '"'
}

function Wait-ForFile {
    param([Parameter(Mandatory=$true)][string]$Path,[int]$TimeoutSeconds = 15)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { return $true }
        Start-Sleep -Milliseconds 100
    }
    return (Test-Path -LiteralPath $Path -PathType Leaf)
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

function Get-DummyAppText {
    param([Parameter(Mandatory=$true)][string]$MarkerPath)
    $markerLiteral = "'" + $MarkerPath.Replace("'","''") + "'"
    $scriptText = @'
param([string]$UpdateCompletedVersion,[string]$UpdateCompletedChannel)
$record = [ordered]@{
    version = $UpdateCompletedVersion
    channel = $UpdateCompletedChannel
    processId = $PID
    scriptPath = $PSCommandPath
}
[IO.File]::WriteAllText(__MARKER_PATH__,(ConvertTo-Json -InputObject $record -Compress),(New-Object Text.UTF8Encoding($false)))
Start-Sleep -Seconds 120
'@
    return $scriptText.Replace("__MARKER_PATH__",$markerLiteral)
}

try {
    foreach ($required in @($appSource,$updaterSource,$moduleSource,$recoverySource)) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
            throw ("必要なソースファイルがありません: " + $required)
        }
    }

    $tokens = $null
    $parseErrors = $null
    $appAst = [System.Management.Automation.Language.Parser]::ParseFile($appSource,[ref]$tokens,[ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw ("アプリ本体のParser検証に失敗しました: " + $parseErrors[0].Message) }
    $handoffNodes = @($appAst.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Invoke-UpdateHandoff"
    },$true))
    if ($handoffNodes.Count -ne 1) { throw ("Invoke-UpdateHandoffを一意に取得できません: " + $handoffNodes.Count) }
    . ([scriptblock]::Create($handoffNodes[0].Extent.Text))

    [void](New-Item -ItemType Directory -Path $testRoot -Force)
    [void](New-Item -ItemType Directory -Path $archiveRoot -Force)

    $appRoot = Join-Path $testRoot "deployed-app"
    $programDirectory = Join-Path $appRoot "プログラム"
    $moduleDirectory = Join-Path $programDirectory "モジュール"
    $packageRoot = Join-Path $testRoot "release-package"
    $packageProgram = Join-Path $packageRoot "プログラム"
    $packageModules = Join-Path $packageProgram "モジュール"
    foreach ($directory in @($moduleDirectory,$packageModules)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }

    $installedAppPath = Join-Path $programDirectory "PCRoomManager.ps1"
    $installedUpdaterPath = Join-Path $programDirectory "Update-Application.ps1"
    $installedModulePath = Join-Path $moduleDirectory "PortableLayout.psm1"
    $installedLauncherPath = Join-Path $appRoot "PCRoomManager.vbs"
    $packageAppPath = Join-Path $packageProgram "PCRoomManager.ps1"
    $packageUpdaterPath = Join-Path $packageProgram "Update-Application.ps1"
    $packageModulePath = Join-Path $packageModules "PortableLayout.psm1"
    $packageLauncherPath = Join-Path $packageRoot "PCRoomManager.vbs"

    $oldMarkerPath = Join-Path $testRoot "old-app-started.json"
    $newMarkerPath = Join-Path $testRoot "new-app-started.json"
    $oldAppText = Get-DummyAppText -MarkerPath $oldMarkerPath
    $newAppText = Get-DummyAppText -MarkerPath $newMarkerPath
    [IO.File]::WriteAllText($installedAppPath,$oldAppText,(New-Object Text.UTF8Encoding($true)))
    [IO.File]::WriteAllText($packageAppPath,$newAppText,(New-Object Text.UTF8Encoding($true)))

    $updaterText = [IO.File]::ReadAllText($updaterSource,[Text.Encoding]::UTF8)
    if (-not $updaterText.Contains($productionPublicKeyXml)) { throw "Updaterの公開鍵が想定した値と一致しません。" }
    $updaterText = $updaterText.Replace($productionPublicKeyXml,$testPublicKeyXml)
    [IO.File]::WriteAllText($installedUpdaterPath,$updaterText,(New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $installedUpdaterPath -Destination $packageUpdaterPath -ErrorAction Stop
    Copy-Item -LiteralPath $moduleSource -Destination $installedModulePath -ErrorAction Stop
    Copy-Item -LiteralPath $moduleSource -Destination $packageModulePath -ErrorAction Stop
    $installedRecoveryPath = Join-Path $appRoot "Recover-UpdateTransaction.ps1"
    $packageRecoveryPath = Join-Path $packageRoot "Recover-UpdateTransaction.ps1"
    Copy-Item -LiteralPath $recoverySource -Destination $installedRecoveryPath -ErrorAction Stop
    Copy-Item -LiteralPath $recoverySource -Destination $packageRecoveryPath -ErrorAction Stop

    $launcherText = @'
Option Explicit
Dim shell, fso, rootPath, appPath, recoveryPath, powershellPath, commandLine, recoveryExitCode
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
rootPath = fso.GetParentFolderName(WScript.ScriptFullName)
appPath = fso.BuildPath(rootPath, "プログラム\PCRoomManager.ps1")
recoveryPath = fso.BuildPath(rootPath, "Recover-UpdateTransaction.ps1")
powershellPath = shell.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
commandLine = """" & powershellPath & """ -NoProfile -NonInteractive -ExecutionPolicy Bypass -File """ & recoveryPath & """ -AppRoot """ & rootPath & """ -NonInteractive"
recoveryExitCode = shell.Run(commandLine, 0, True)
If recoveryExitCode <> 0 Then WScript.Quit recoveryExitCode
commandLine = """" & powershellPath & """ -NoProfile -STA -File """ & appPath & """"
shell.Run commandLine, 0, False
'@
    [IO.File]::WriteAllText($installedLauncherPath,$launcherText,(New-Object Text.UnicodeEncoding($false,$true)))
    [IO.File]::WriteAllText($packageLauncherPath,$launcherText,(New-Object Text.UnicodeEncoding($false,$true)))

    $preservedFiles = @(
        @{ RelativePath = "利用者データ\PC一覧.json"; Content = '{"pcs":[{"name":"portable-runtime-preserve"}]}' },
        @{ RelativePath = "利用者データ\設定.json"; Content = '{"theme":"portable-runtime-preserve"}' },
        @{ RelativePath = "利用者データ\背景画像\keep.txt"; Content = "background-preserve" },
        @{ RelativePath = "ログ\PCRoomManager.log"; Content = "application-log-sentinel" },
        @{ RelativePath = "状態\別状態.json"; Content = '{"preserve":true}' },
        @{ RelativePath = "バックアップ\更新前\existing-generation\keep.txt"; Content = "existing-backup-preserve" }
    )
    $preservedHashes = @{}
    foreach ($file in $preservedFiles) {
        $path = Join-Path $appRoot $file.RelativePath
        [void](New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force)
        [IO.File]::WriteAllText($path,$file.Content,(New-Object Text.UTF8Encoding($false)))
        $preservedHashes[$file.RelativePath] = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    }

    $releaseFiles = @(
        @{ Path = "Recover-UpdateTransaction.ps1"; FullPath = $packageRecoveryPath },
        @{ Path = "PCRoomManager.vbs"; FullPath = $packageLauncherPath },
        @{ Path = "プログラム/PCRoomManager.ps1"; FullPath = $packageAppPath },
        @{ Path = "プログラム/Update-Application.ps1"; FullPath = $packageUpdaterPath },
        @{ Path = "プログラム/モジュール/PortableLayout.psm1"; FullPath = $packageModulePath }
    )
    $manifestFiles = @(
        foreach ($file in $releaseFiles) {
            [ordered]@{
                path = $file.Path
                size = [long](Get-Item -LiteralPath $file.FullPath).Length
                sha256 = (Get-FileHash -LiteralPath $file.FullPath -Algorithm SHA256).Hash.ToLowerInvariant()
            }
        }
    )
    $manifest = [ordered]@{
        schemaVersion = 2
        artifactId = "portable-app"
        version = $newVersion
        channel = $channel
        files = $manifestFiles
        createdUtc = [DateTime]::UtcNow.ToString("o")
    }
    $manifestPath = Join-Path $packageRoot "release-manifest.json"
    $manifestBytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $manifest -Depth 8))
    [IO.File]::WriteAllBytes($manifestPath,$manifestBytes)
    $sha256 = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    try { $signatureBytes = $testRsa.SignData($manifestBytes,$sha256) } finally { $sha256.Dispose() }
    [IO.File]::WriteAllText((Join-Path $packageRoot "release-manifest.sig"),[Convert]::ToBase64String($signatureBytes),(New-Object Text.UTF8Encoding($false)))

    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $archivePath = Join-Path $archiveRoot "portable-update.zip"
    [IO.Compression.ZipFile]::CreateFromDirectory($packageRoot,$archivePath,[IO.Compression.CompressionLevel]::Optimal,$false)

    $windowsPowerShellExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    $wscriptExe = Join-Path $env:SystemRoot "System32\wscript.exe"
    foreach ($executable in @($windowsPowerShellExe,$wscriptExe)) {
        if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) { throw ("必要なWindows実行ファイルがありません: " + $executable) }
    }

    # 既に展開済みのVBSランチャーから、プログラム配下のアプリを実際に起動する。
    $deployedLayoutValid = (Test-Path -LiteralPath $installedLauncherPath -PathType Leaf) -and
        (Test-Path -LiteralPath $installedAppPath -PathType Leaf) -and
        (Test-Path -LiteralPath $installedUpdaterPath -PathType Leaf) -and
        (Test-Path -LiteralPath $installedModulePath -PathType Leaf)
    Write-TestResult -Name "deployed-portable-layout-present" -Success $deployedLayoutValid -Detail "ランチャー・アプリ・Updater・モジュールが所定の展開先に存在"
    if (-not $deployedLayoutValid) { throw "展開済みポータブル配置の初期構成が不完全です。" }

    $launcherProcess = Start-Process -FilePath $wscriptExe -ArgumentList (ConvertTo-QuotedArgument $installedLauncherPath) -PassThru -WindowStyle Hidden
    if (-not (Wait-ForFile -Path $oldMarkerPath -TimeoutSeconds 15)) { throw "展開済みランチャーから旧アプリが起動しませんでした。" }
    $oldRecord = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($oldMarkerPath,[Text.Encoding]::UTF8))
    $oldAppProcessId = [int]$oldRecord.processId
    if ([string]$oldRecord.scriptPath -ine $installedAppPath -or $oldAppProcessId -le 0) {
        throw "旧アプリの起動パスまたはPIDが一致しません。"
    }
    $oldAppHash = (Get-FileHash -LiteralPath $installedAppPath -Algorithm SHA256).Hash

    $localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    $updateStagingRoot = Join-Path (Join-Path $localAppData "PCRoomManager") "UpdateStaging"
    $stagingBefore = @()
    if (Test-Path -LiteralPath $updateStagingRoot -PathType Container) {
        $stagingBefore = @(Get-ChildItem -LiteralPath $updateStagingRoot -Directory -ErrorAction Stop | ForEach-Object { $_.FullName })
    }

    # 実アプリのInvoke-UpdateHandoffを使用し、Updater起動後に実行中アプリを終了させる。
    $runnerPath = Join-Path $testRoot "Invoke-PortableUpdaterRunner.ps1"
    $exitCodePath = Join-Path $testRoot "updater.exitcode"
    $stdoutPath = Join-Path $testRoot "updater.stdout.txt"
    $stderrPath = Join-Path $testRoot "updater.stderr.txt"
    $runnerScript = @'
param(
    [string]$PowerShellExe,
    [string]$UpdaterPath,
    [string]$TargetScriptPath,
    [string]$ArchivePath,
    [string]$ExpectedVersion,
    [int]$ParentProcessId,
    [string]$ExitCodePath
)
& $PowerShellExe -NoProfile -ExecutionPolicy Bypass -File $UpdaterPath -TargetScriptPath $TargetScriptPath -ArchivePath $ArchivePath -ExpectedVersion $ExpectedVersion -ParentProcessId $ParentProcessId -NonInteractive
$childExitCode = $LASTEXITCODE
if ($null -eq $childExitCode) { $childExitCode = 1 }
[IO.File]::WriteAllText($ExitCodePath,[string]$childExitCode,[Text.Encoding]::ASCII)
exit [int]$childExitCode
'@
    [IO.File]::WriteAllText($runnerPath,$runnerScript,(New-Object Text.UTF8Encoding($true)))
    $runnerArguments = @(
        "-NoProfile","-ExecutionPolicy","Bypass","-File",(ConvertTo-QuotedArgument $runnerPath),
        "-PowerShellExe",(ConvertTo-QuotedArgument $windowsPowerShellExe),
        "-UpdaterPath",(ConvertTo-QuotedArgument $installedUpdaterPath),
        "-TargetScriptPath",(ConvertTo-QuotedArgument $installedAppPath),
        "-ArchivePath",(ConvertTo-QuotedArgument $archivePath),
        "-ExpectedVersion",$newVersion,
        "-ParentProcessId",[string]$oldAppProcessId,
        "-ExitCodePath",(ConvertTo-QuotedArgument $exitCodePath)
    ) -join " "

    $handoffState = @{ RunnerProcess = $null }
    $startProcess = {
        param($filePath,$argumentLine)
        $null = $argumentLine
        $handoffState.RunnerProcess = Start-Process -FilePath $filePath -ArgumentList $runnerArguments -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
        return $handoffState.RunnerProcess
    }.GetNewClosure()
    $oldAppId = $oldAppProcessId
    $oldAppPathForClose = $installedAppPath
    $stopTestProcess = ${function:Stop-TestProcess}
    $closeApplication = {
        & $stopTestProcess -ProcessId $oldAppId -ExpectedCommandLine $oldAppPathForClose
        $deadline = (Get-Date).AddSeconds(8)
        while ((Get-Process -Id $oldAppId -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 100
        }
        return ($null -eq (Get-Process -Id $oldAppId -ErrorAction SilentlyContinue))
    }.GetNewClosure()
    $stopUpdater = {
        param($process)
        if ($process) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
    }.GetNewClosure()

    $handoff = Invoke-UpdateHandoff -PowerShellPath $windowsPowerShellExe -UpdaterPath $installedUpdaterPath -TargetScriptPath $installedAppPath -ArchivePath $archivePath -ExpectedVersion $newVersion -ParentProcessId $oldAppProcessId -TempRoot $archiveRoot -StartProcess $startProcess -CloseApplication $closeApplication -StopProcess $stopUpdater
    $runnerProcess = $handoffState.RunnerProcess
    if (-not $handoff.Started -or $handoff.Blocked -or -not $runnerProcess) {
        throw "実アプリのUpdater引き継ぎ処理が開始されませんでした。"
    }
    if (-not $runnerProcess.WaitForExit(120000)) { throw "Updaterプロセスが120秒以内に終了しませんでした。" }
    $runnerProcess.WaitForExit()
    $exitCode = $null
    if (Wait-ForFile -Path $exitCodePath -TimeoutSeconds 5) {
        $parsedExitCode = 1
        if ([int]::TryParse([IO.File]::ReadAllText($exitCodePath).Trim(),[ref]$parsedExitCode)) { $exitCode = $parsedExitCode }
    }

    $oldAppExited = ($null -eq (Get-Process -Id $oldAppProcessId -ErrorAction SilentlyContinue))
    Write-TestResult -Name "deployed-portable-app-running-and-handoff" -Success ($oldAppExited -and $handoff.Started -and -not $handoff.Blocked) -Detail "展開済みVBSランチャーから起動したアプリを終了し、実Updaterへ引き継ぎ"

    $transactionPath = Join-Path (Join-Path $appRoot "状態") "更新状態.json"
    $transactionCommitted = $false
    if (Test-Path -LiteralPath $transactionPath -PathType Leaf) {
        $transaction = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($transactionPath,[Text.Encoding]::UTF8))
        $transactionCommitted = ([string]$transaction.status -ceq "Committed" -and [string]$transaction.version -ceq $newVersion)
    }
    Write-TestResult -Name "portable-runtime-update-committed" -Success ($exitCode -eq 0 -and $transactionCommitted) -Detail ("Updater ExitCode={0}; Transaction={1}" -f $exitCode,[string]$transaction.status)

    $newAppStarted = Wait-ForFile -Path $newMarkerPath -TimeoutSeconds 15
    $newAppLaunchValid = $false
    if ($newAppStarted) {
        $newRecord = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($newMarkerPath,[Text.Encoding]::UTF8))
        $newAppProcessId = [int]$newRecord.processId
        $newAppLaunchValid = ([string]$newRecord.version -ceq $newVersion -and
            [string]$newRecord.channel -ceq $channel -and
            [string]$newRecord.scriptPath -ieq $installedAppPath -and
            $newAppProcessId -gt 0)
    }
    Write-TestResult -Name "portable-runtime-app-restarted" -Success $newAppLaunchValid -Detail "更新後アプリがプログラム配下からVersion/Channel引数付きで再起動"

    $managedFilesValid = $true
    foreach ($file in $releaseFiles) {
        $installedPath = Join-Path $appRoot ($file.Path.Replace("/",[IO.Path]::DirectorySeparatorChar))
        if (-not (Test-Path -LiteralPath $installedPath -PathType Leaf) -or
            (Get-FileHash -LiteralPath $installedPath -Algorithm SHA256).Hash -ine (Get-FileHash -LiteralPath $file.FullPath -Algorithm SHA256).Hash) {
            $managedFilesValid = $false
        }
    }
    Write-TestResult -Name "portable-runtime-managed-files" -Success $managedFilesValid -Detail "展開済み配置の署名済み4管理ファイルを更新"

    $backupRoot = Join-Path $appRoot "バックアップ\更新前"
    $backupDirectories = if (Test-Path -LiteralPath $backupRoot -PathType Container) { @(Get-ChildItem -LiteralPath $backupRoot -Directory) } else { @() }
    $newBackupDirectory = @($backupDirectories | Where-Object { $_.Name.StartsWith(($newVersion + "_"),[StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
    $backupManifestPath = if ($newBackupDirectory.Count -gt 0) { Join-Path $newBackupDirectory[0].FullName "backup-manifest.json" } else { $null }
    $backupManifestValid = $false
    if ($backupManifestPath -and (Test-Path -LiteralPath $backupManifestPath -PathType Leaf)) {
        $backupManifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($backupManifestPath,[Text.Encoding]::UTF8))
        $oldAppBackup = Join-Path $newBackupDirectory[0].FullName "プログラム\PCRoomManager.ps1"
        $oldLauncherBackup = Join-Path $newBackupDirectory[0].FullName "PCRoomManager.vbs"
        $backupRecords = @($backupManifest.files)
        $appBackupRecord = @($backupRecords | Where-Object { $_.RelativePath -ceq "プログラム/PCRoomManager.ps1" })
        $launcherBackupRecord = @($backupRecords | Where-Object { $_.RelativePath -ceq "PCRoomManager.vbs" })
        $backupManifestValid = ([string]$backupManifest.version -ceq $newVersion) -and
            $appBackupRecord.Count -eq 1 -and $appBackupRecord[0].Existed -and
            $launcherBackupRecord.Count -eq 1 -and $launcherBackupRecord[0].Existed -and
            (Test-Path -LiteralPath $oldAppBackup -PathType Leaf) -and
            ((Get-FileHash -LiteralPath $oldAppBackup -Algorithm SHA256).Hash -ceq $oldAppHash) -and
            (Test-Path -LiteralPath $oldLauncherBackup -PathType Leaf) -and
            ((Get-FileHash -LiteralPath $oldLauncherBackup -Algorithm SHA256).Hash -ceq [string]$launcherBackupRecord[0].Sha256)
    }

    $preservedDataValid = $true
    foreach ($file in $preservedFiles) {
        $path = Join-Path $appRoot $file.RelativePath
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $preservedDataValid = $false; continue }
        $currentHash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        if ($file.RelativePath -eq "ログ\PCRoomManager.log") {
            if (-not ([IO.File]::ReadAllText($path,[Text.Encoding]::UTF8).Contains($file.Content))) { $preservedDataValid = $false }
        } elseif ($currentHash -ine $preservedHashes[$file.RelativePath]) {
            $preservedDataValid = $false
        }
    }
    $existingBackupPreserved = ([IO.File]::ReadAllText((Join-Path $appRoot "バックアップ\更新前\existing-generation\keep.txt")) -ceq "existing-backup-preserve")
    Write-TestResult -Name "portable-runtime-backup-and-user-data" -Success ($backupManifestValid -and $preservedDataValid -and $existingBackupPreserved) -Detail "更新前スナップショット、既存バックアップ、利用者データ、ログ内容を保持"

    $stagingAfter = @()
    if (Test-Path -LiteralPath $updateStagingRoot -PathType Container) {
        $stagingAfter = @(Get-ChildItem -LiteralPath $updateStagingRoot -Directory -ErrorAction Stop | ForEach-Object { $_.FullName })
    }
    $newStaging = @($stagingAfter | Where-Object { $_ -notin $stagingBefore })
    $stagingCleaned = ($newStaging.Count -eq 0)
    $launcherMatches = (Get-FileHash -LiteralPath $installedLauncherPath -Algorithm SHA256).Hash -ieq (Get-FileHash -LiteralPath $packageLauncherPath -Algorithm SHA256).Hash
    $updaterOutput = if (Test-Path -LiteralPath $stdoutPath -PathType Leaf) { [IO.File]::ReadAllText($stdoutPath) } else { "" }
    $updaterLogPath = Join-Path $appRoot "ログ\PCRoomManager.log"
    $updaterLogValid = (Test-Path -LiteralPath $updaterLogPath -PathType Leaf) -and [IO.File]::ReadAllText($updaterLogPath,[Text.Encoding]::UTF8).Contains("Portable update completed.")
    Write-TestResult -Name "portable-runtime-finalization" -Success ($stagingCleaned -and $launcherMatches -and $updaterLogValid -and $updaterOutput.Contains("UPDATER_SUCCESS: " + $newVersion) -and $runnerProcess.HasExited) -Detail ("Staging残存数={0}; Launcher={1}; Log={2}; RunnerExited={3}" -f $newStaging.Count,$launcherMatches,$updaterLogValid,$runnerProcess.HasExited)

} catch {
    Write-TestResult -Name "portable-runtime-harness" -Success $false -Detail $_.Exception.Message
    if ($_.ScriptStackTrace) { Write-Information -MessageData ("[HARNESS-STACK] " + $_.ScriptStackTrace) }
} finally {
    if ($newAppProcessId -eq 0 -and (Test-Path -LiteralPath $newMarkerPath -PathType Leaf)) {
        try { $newAppProcessId = [int](ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($newMarkerPath,[Text.Encoding]::UTF8))).processId } catch { $newAppProcessId = 0 }
    }
    if ($oldAppProcessId -gt 0) { Stop-TestProcess -ProcessId $oldAppProcessId -ExpectedCommandLine (Join-Path $testRoot "deployed-app\プログラム\PCRoomManager.ps1") }
    if ($newAppProcessId -gt 0) { Stop-TestProcess -ProcessId $newAppProcessId -ExpectedCommandLine (Join-Path $testRoot "deployed-app\プログラム\PCRoomManager.ps1") }
    if ($runnerProcess -and -not $runnerProcess.HasExited) { Stop-Process -Id $runnerProcess.Id -Force -ErrorAction SilentlyContinue }
    if ($launcherProcess -and -not $launcherProcess.HasExited) { Stop-TestProcess -ProcessId $launcherProcess.Id -ExpectedCommandLine (Join-Path $testRoot "deployed-app\PCRoomManager.vbs") }
    try {
        $ownedProcesses = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            $_.ProcessId -ne $PID -and $_.CommandLine -and
            ($_.CommandLine.Contains((Join-Path $testRoot "deployed-app\プログラム\PCRoomManager.ps1")) -or
             $_.CommandLine.Contains((Join-Path $testRoot "deployed-app\プログラム\Update-Application.ps1")))
        })
        foreach ($ownedProcess in $ownedProcesses) {
            Stop-TestProcess -ProcessId ([int]$ownedProcess.ProcessId) -ExpectedCommandLine (Join-Path $testRoot "deployed-app\プログラム")
        }
    } catch { $null = $_ }
    if ($testRsa) { $testRsa.Dispose() }
    if (Test-Path -LiteralPath $archiveRoot -PathType Container) { Remove-Item -LiteralPath $archiveRoot -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $testRoot -PathType Container) { Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Output ("===== Deployed portable runtime E2E: {0} PASS / {1} FAIL =====" -f $passed,$failed)
if ($failed -gt 0 -or $passed -ne 7) { exit 1 }
exit 0
