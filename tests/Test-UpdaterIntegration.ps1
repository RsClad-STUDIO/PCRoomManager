[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$InformationPreference = "Continue"
$repoRoot = Split-Path -Parent $PSScriptRoot
$updaterSource = Join-Path $repoRoot "Update-Application.ps1"
$moduleSource = Join-Path $repoRoot "プログラム\モジュール\PortableLayout.psm1"
$recoverySource = Join-Path $repoRoot "Recover-UpdateTransaction.ps1"
if (-not (Test-Path -LiteralPath $updaterSource -PathType Leaf) -or -not (Test-Path -LiteralPath $moduleSource -PathType Leaf) -or -not (Test-Path -LiteralPath $recoverySource -PathType Leaf)) {
    throw "Updaterまたはポータブルモジュールが見つかりません。"
}
$appSource = Join-Path $repoRoot "PCRoomManager.ps1"
$tokens = $null
$parseErrors = $null
$appAst = [System.Management.Automation.Language.Parser]::ParseFile($appSource,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "アプリ本体のParser検証に失敗しました: $($parseErrors[0].Message)" }
$handoffNodes = @($appAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Invoke-UpdateHandoff"
},$true))
if ($handoffNodes.Count -ne 1) { throw "Invoke-UpdateHandoffを一意に取得できません: $($handoffNodes.Count)" }
. ([scriptblock]::Create($handoffNodes[0].Extent.Text))

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Updater-Test-" + [guid]::NewGuid().ToString("N"))
$script:StartedAppIds = New-Object System.Collections.ArrayList
$script:UpdaterIds = New-Object System.Collections.ArrayList
$script:ParentIds = New-Object System.Collections.ArrayList
$script:ArchiveRoots = New-Object System.Collections.ArrayList
$passed = 0
$failed = 0
$script:TestRsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider(2048)
$script:TestPublicKeyXml = $script:TestRsa.ToXmlString($false)
$script:ProductionPublicKeyXml = '<RSAKeyValue><Modulus>wONZzwC/kEPqEm4ddyWsH81vIfyRx8hDdd7x17mUZownXVySCZ5uha07lIwuU7zWnVKqjRfxjtD6s+TlaHzEbBeUyri5iGVB9l/zbDQNxX4t35Nh+bx/U2kghUy0zKXZwd4mdK/zyFNudVimSP327Iu8bJZ1t9ZvdvfEng3qcmS/SvnkfedQHjl/yRjk2lawbYhAvqgUHJhPjSj6toprE7lwK1XJxeB00TJs6huVgSxiDHQ0YvkmOcXdyOat61eotNabBMg+I8KfA9S4e8fo+/vCHnAbQPQPsnKTXc2WT1zxT6T7TTaKr/IZbl1aAwm25Busw2CsT4zf4m/ioHC8BQ==</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>'

function Write-TestResult {
    param([string]$Name,[bool]$Success,[string]$Detail)
    if ($Success) {
        $script:passed++
        Write-Information -MessageData ("[PASS] {0}: {1}" -f $Name,$Detail)
    } else {
        $script:failed++
        Write-Information -MessageData ("[FAIL] {0}: {1}" -f $Name,$Detail)
    }
}

function ConvertTo-QuotedArgument {
    param([Parameter(Mandatory=$true)][string]$Value)
    return '"' + $Value.Replace('"','\"') + '"'
}

function Wait-ForFile {
    param([string]$Path,[int]$TimeoutSeconds = 10)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { return $true }
        Start-Sleep -Milliseconds 100
    }
    return (Test-Path -LiteralPath $Path -PathType Leaf)
}

function Stop-TestedApp {
    [CmdletBinding(SupportsShouldProcess=$true)]
    param([string]$MarkerPath)
    if (Test-Path -LiteralPath $MarkerPath -PathType Leaf) {
        $rawPid = [IO.File]::ReadAllText($MarkerPath).Trim()
        $processId = 0
        if ([int]::TryParse($rawPid,[ref]$processId)) {
            try {
                $process = Get-Process -Id $processId -ErrorAction Stop
                if ($process.Id -ne $PID -and $PSCmdlet.ShouldProcess("PID $processId","Stop test application")) {
                    Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
                }
            } catch {
                Write-Debug ("テストアプリの停止処理をスキップしました: " + $_.Exception.Message)
            }
        }
    }
}

function Get-DummyAppScriptText {
    param([string]$MarkerPath,[bool]$StayAlive,[string]$CompletionMarkerPath)
    $quotedMarker = "'" + $MarkerPath.Replace("'","''") + "'"
    $scriptText = 'param([string]$UpdateCompletedVersion)' + [Environment]::NewLine +
        '$markerPath = ' + $quotedMarker + [Environment]::NewLine +
        '[IO.File]::WriteAllText($markerPath,[string]$PID)' + [Environment]::NewLine
    if (-not [string]::IsNullOrWhiteSpace($CompletionMarkerPath)) {
        $quotedCompletionMarker = "'" + $CompletionMarkerPath.Replace("'","''") + "'"
        $scriptText += 'if (-not [string]::IsNullOrWhiteSpace($UpdateCompletedVersion)) { [IO.File]::WriteAllText(' + $quotedCompletionMarker + ',($UpdateCompletedVersion + "|" + [Threading.Thread]::CurrentThread.ApartmentState.ToString())) }' + [Environment]::NewLine
    }
    if ($StayAlive) { $scriptText += 'Start-Sleep -Seconds 90' + [Environment]::NewLine }
    return $scriptText
}

function Invoke-UpdaterScenario {
    param(
        [Parameter(Mandatory=$true)][string]$Name,
        [Parameter(Mandatory=$true)][string]$NewAppText,
        [Parameter(Mandatory=$true)][bool]$ManifestValid,
        [bool]$SignatureValid = $true,
        [ValidateSet("None","App","Updater")][string]$TamperFile = "None",
        [Parameter(Mandatory=$true)][bool]$ExpectNewApp,
        [bool]$ExpectRollback = $false,
        [Parameter(Mandatory=$true)][string]$NewMarkerPath,
        [string]$CompletionMarkerPath
    )

    $scenarioRoot = Join-Path $testRoot $Name
    $targetRoot = Join-Path $scenarioRoot "target"
    $programDirectory = Join-Path $targetRoot "プログラム"
    $packageRoot = Join-Path $scenarioRoot "package"
    $packageProgram = Join-Path $packageRoot "プログラム"
    $packageModules = Join-Path $packageProgram "モジュール"
    $archiveRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $targetRoot -Force)
    [void](New-Item -ItemType Directory -Path $packageModules -Force)
    [void](New-Item -ItemType Directory -Path $archiveRoot -Force)
    [void]$script:ArchiveRoots.Add($archiveRoot)
    $preservedFiles = @(
        @{ RelativePath = "利用者データ\PC一覧.json"; Content = '{"pcs":[{"name":"acceptance-preserve"}]}' },
        @{ RelativePath = "利用者データ\設定.json"; Content = '{"theme":"acceptance-preserve"}' },
        @{ RelativePath = "利用者データ\背景画像\acceptance.txt"; Content = "background-preserve" },
        @{ RelativePath = "ログ\PCRoomManager.log"; Content = "application-log-preserve" }
    )
    $preservedHashes = @{}
    foreach ($preserved in $preservedFiles) {
        $preservedPath = Join-Path $targetRoot $preserved.RelativePath
        [void](New-Item -ItemType Directory -Path (Split-Path -Parent $preservedPath) -Force)
        [IO.File]::WriteAllText($preservedPath,$preserved.Content,(New-Object Text.UTF8Encoding($false)))
        $preservedHashes[$preserved.RelativePath] = (Get-FileHash -LiteralPath $preservedPath -Algorithm SHA256).Hash
    }

    $targetScript = Join-Path $targetRoot "PCRoomManager.ps1"
    $newScript = Join-Path $packageProgram "PCRoomManager.ps1"
    $packageUpdater = Join-Path $packageProgram "Update-Application.ps1"
    $packageModule = Join-Path $packageModules "PortableLayout.psm1"
    $packageRecovery = Join-Path $packageRoot "Recover-UpdateTransaction.ps1"
    $packageLauncher = Join-Path $packageRoot "PCRoomManager.vbs"
    $manifestPath = Join-Path $packageRoot "release-manifest.json"
    $archivePath = Join-Path $archiveRoot "package.zip"
    $oldMarker = Join-Path $scenarioRoot "old-app.pid"
    $stdoutPath = Join-Path $scenarioRoot "updater.stdout.txt"
    $stderrPath = Join-Path $scenarioRoot "updater.stderr.txt"
    $oldAppText = Get-DummyAppScriptText -MarkerPath $oldMarker -StayAlive $true
    [IO.File]::WriteAllText($targetScript,$oldAppText,(New-Object Text.UTF8Encoding($true)))
    [IO.File]::WriteAllText($newScript,$NewAppText,(New-Object Text.UTF8Encoding($true)))
    $updaterText = [IO.File]::ReadAllText($updaterSource,[Text.Encoding]::UTF8).Replace($script:ProductionPublicKeyXml,$script:TestPublicKeyXml)
    [IO.File]::WriteAllText($packageUpdater,$updaterText,(New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $moduleSource -Destination $packageModule
    Copy-Item -LiteralPath $recoverySource -Destination $packageRecovery
    $launcherText = 'Set shell = CreateObject("WScript.Shell")' + [Environment]::NewLine + 'shell.Run "powershell.exe -NoProfile -File ""プログラム\PCRoomManager.ps1""", 0, False'
    [IO.File]::WriteAllText($packageLauncher,$launcherText,(New-Object Text.UTF8Encoding($false)))

    $releaseFiles = @(
        @{ Path = "Recover-UpdateTransaction.ps1"; FullPath = $packageRecovery },
        @{ Path = "PCRoomManager.vbs"; FullPath = $packageLauncher },
        @{ Path = "プログラム/PCRoomManager.ps1"; FullPath = $newScript },
        @{ Path = "プログラム/Update-Application.ps1"; FullPath = $packageUpdater },
        @{ Path = "プログラム/モジュール/PortableLayout.psm1"; FullPath = $packageModule }
    )
    $manifestFiles = @(
        foreach ($file in $releaseFiles) {
            [ordered]@{
                path = $file.Path
                size = (Get-Item -LiteralPath $file.FullPath).Length
                sha256 = (Get-FileHash -LiteralPath $file.FullPath -Algorithm SHA256).Hash.ToLowerInvariant()
            }
        }
    )
    $manifestVersion = if ($ManifestValid) { "9.9.9" } else { "9.9.8" }
    $manifest = [ordered]@{
        schemaVersion = 2
        artifactId = "portable-app"
        version = $manifestVersion
        channel = "beta"
        files = $manifestFiles
        createdUtc = [DateTime]::UtcNow.ToString("o")
    }
    [IO.File]::WriteAllText($manifestPath,(ConvertTo-Json -InputObject $manifest -Depth 6),(New-Object Text.UTF8Encoding($false)))
    $manifestBytes = [IO.File]::ReadAllBytes($manifestPath)
    $sha256 = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    try { $signatureBytes = $script:TestRsa.SignData($manifestBytes,$sha256) } finally { $sha256.Dispose() }
    if (-not $SignatureValid) { $signatureBytes[0] = [byte]($signatureBytes[0] -bxor 1) }
    [IO.File]::WriteAllText((Join-Path $packageRoot "release-manifest.sig"),[Convert]::ToBase64String($signatureBytes),(New-Object Text.UTF8Encoding($false)))
    if ($TamperFile -eq "App") {
        [IO.File]::AppendAllText($newScript,"# tampered after signing")
    } elseif ($TamperFile -eq "Updater") {
        [IO.File]::AppendAllText($packageUpdater,"# tampered after signing")
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    [System.IO.Compression.ZipFile]::CreateFromDirectory(
        $packageRoot,
        $archivePath,
        [System.IO.Compression.CompressionLevel]::Optimal,
        $false
    )

    $powershellCommand = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh.exe" } else { "powershell.exe" }
    $powershellExe = Join-Path $PSHOME $powershellCommand
    if (-not (Test-Path -LiteralPath $powershellExe -PathType Leaf)) {
        throw "現在のPowerShell実行ファイルが見つかりません: $powershellExe"
    }
    $parent = Start-Process -FilePath $powershellExe -ArgumentList '-NoProfile -Command "Start-Sleep -Seconds 90"' -PassThru -WindowStyle Hidden
    [void]$script:ParentIds.Add($parent.Id)
    Start-Sleep -Milliseconds 300

    # Start-Processが返すProcess.ExitCodeに依存せず、子Updater自身の終了コードを
    # PowerShellランナー経由でファイルへ記録する（Windows PowerShell 5.1対応）。
    $exitCodePath = Join-Path $scenarioRoot "updater.exitcode"
    $runnerPath = Join-Path $scenarioRoot "Invoke-UpdaterRunner.ps1"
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
        "-NoProfile",
        "-File $(ConvertTo-QuotedArgument $runnerPath)",
        "-PowerShellExe $(ConvertTo-QuotedArgument $powershellExe)",
        "-UpdaterPath $(ConvertTo-QuotedArgument $packageUpdater)",
        "-TargetScriptPath $(ConvertTo-QuotedArgument $targetScript)",
        "-ArchivePath $(ConvertTo-QuotedArgument $archivePath)",
        "-ExpectedVersion 9.9.9",
        "-ParentProcessId $($parent.Id)",
        "-ExitCodePath $(ConvertTo-QuotedArgument $exitCodePath)"
    ) -join " "
    $handoffState = @{ RunnerProcess = $null }
    $startProcess = {
        param($filePath,$argumentLine)
        $null = $argumentLine
        $handoffState.RunnerProcess = Start-Process -FilePath $filePath -ArgumentList $runnerArguments -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
        return $handoffState.RunnerProcess
    }.GetNewClosure()
    # Processオブジェクト自身で終了を待機し、PID再検索やWait-Processの挙動差に依存しない。
    $parentProcess = $parent
    $closeApplication = {
        try {
            $parentProcess.Refresh()
            if (-not $parentProcess.HasExited) {
                $parentProcess.Kill()
            }
            return [bool]$parentProcess.WaitForExit(5000)
        } catch {
            try {
                $parentProcess.Refresh()
                return [bool]$parentProcess.HasExited
            } catch {
                return $false
            }
        }
    }.GetNewClosure()
    $stopUpdater = {
        param($process)
        if ($process) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
    }.GetNewClosure()
    $handoff = Invoke-UpdateHandoff -PowerShellPath $powershellExe -UpdaterPath $packageUpdater -TargetScriptPath $targetScript -ArchivePath $archivePath -ExpectedVersion "9.9.9" -ParentProcessId $parent.Id -TempRoot $archiveRoot -StartProcess $startProcess -CloseApplication $closeApplication -StopProcess $stopUpdater
    if (-not $handoff.Started -or $handoff.Blocked -or -not $handoffState.RunnerProcess) {
        throw "アプリ本体のUpdater引き継ぎに失敗しました。"
    }
    $runnerProcess = $handoffState.RunnerProcess
    [void]$script:UpdaterIds.Add($runnerProcess.Id)

    $deadline = (Get-Date).AddSeconds(60)
    do {
        Start-Sleep -Milliseconds 200
        $runnerProcess.Refresh()
    } while (-not $runnerProcess.HasExited -and (Get-Date) -lt $deadline)
    if (-not $runnerProcess.HasExited) {
        Stop-Process -Id $runnerProcess.Id -Force -ErrorAction SilentlyContinue
        throw "Updaterが60秒以内に終了しませんでした。"
    }
    # ランナーの終了後に出力ハンドルを解放し、Updater子プロセスの終了コード記録を読む。
    $runnerProcess.WaitForExit()
    $runnerProcess.Refresh()
    $updaterExitCode = $null
    if (Wait-ForFile -Path $exitCodePath -TimeoutSeconds 2) {
        $parsedExitCode = 0
        if ([int]::TryParse([IO.File]::ReadAllText($exitCodePath).Trim(),[ref]$parsedExitCode)) {
            $updaterExitCode = $parsedExitCode
        }
    }

    $installedApp = Join-Path $programDirectory "PCRoomManager.ps1"
    $logPath = Join-Path (Join-Path $targetRoot "ログ") "Updater.log"
    $logExists = Test-Path -LiteralPath $logPath -PathType Leaf
    $logText = if ($logExists) { [IO.File]::ReadAllText($logPath) } else { "" }
    $preservedDataValid = $true
    foreach ($preserved in $preservedFiles) {
        $preservedPath = Join-Path $targetRoot $preserved.RelativePath
        if (-not (Test-Path -LiteralPath $preservedPath -PathType Leaf) -or
            (Get-FileHash -LiteralPath $preservedPath -Algorithm SHA256).Hash -ine $preservedHashes[$preserved.RelativePath]) {
            $preservedDataValid = $false
        }
    }
    if ($ExpectNewApp) {
        $newStarted = Wait-ForFile -Path $NewMarkerPath -TimeoutSeconds 8
        if ($newStarted) {
            $rawPid = [IO.File]::ReadAllText($NewMarkerPath).Trim()
            $newPid = 0
            if ([int]::TryParse($rawPid,[ref]$newPid)) { [void]$script:StartedAppIds.Add($newPid) }
            Stop-TestedApp -MarkerPath $NewMarkerPath
        }
        $stdout = if (Test-Path -LiteralPath $stdoutPath -PathType Leaf) { [IO.File]::ReadAllText($stdoutPath) } else { "" }
        $installedHash = if (Test-Path -LiteralPath $installedApp -PathType Leaf) { (Get-FileHash -LiteralPath $installedApp -Algorithm SHA256).Hash } else { "" }
        $expectedHash = (Get-FileHash -LiteralPath $newScript -Algorithm SHA256).Hash
        $launcherInstalled = Test-Path -LiteralPath (Join-Path $targetRoot "PCRoomManager.vbs") -PathType Leaf
        $updaterInstalled = Test-Path -LiteralPath (Join-Path $programDirectory "Update-Application.ps1") -PathType Leaf
        $moduleInstalled = Test-Path -LiteralPath (Join-Path (Join-Path $programDirectory "モジュール") "PortableLayout.psm1") -PathType Leaf
        $recoveryInstalled = Test-Path -LiteralPath (Join-Path $targetRoot "Recover-UpdateTransaction.ps1") -PathType Leaf
        $backupRoot = Join-Path $targetRoot "バックアップ\更新前"
        $backupExists = (Test-Path -LiteralPath $backupRoot -PathType Container) -and
            (@(Get-ChildItem -LiteralPath $backupRoot -Directory).Count -eq 1)
        $completionValid = (Wait-ForFile -Path $CompletionMarkerPath -TimeoutSeconds 8) -and
            ([IO.File]::ReadAllText($CompletionMarkerPath) -ceq "9.9.9|STA")
        $legacyRootPreserved = ([IO.File]::ReadAllText($targetScript) -ceq $oldAppText)
        $success = ($updaterExitCode -eq 0) -and $newStarted -and ($installedHash -ceq $expectedHash) -and
            $launcherInstalled -and $updaterInstalled -and $moduleInstalled -and $recoveryInstalled -and $backupExists -and
            $logExists -and $logText.Contains("Portable update completed.") -and $stdout.Contains("UPDATER_SUCCESS: 9.9.9") -and
            $completionValid -and $legacyRootPreserved -and $preservedDataValid
        $diagnostic = "Exit=$updaterExitCode; ExitCodeNull=$($null -eq $updaterExitCode); RunnerExited=$($runnerProcess.HasExited); RunnerProcessId=$($runnerProcess.Id); RunnerProcessType=$($runnerProcess.GetType().FullName); ExitCodeMarker=$(Test-Path -LiteralPath $exitCodePath -PathType Leaf); NewStarted=$newStarted; AppHash=$($installedHash -ceq $expectedHash); Launcher=$launcherInstalled; Updater=$updaterInstalled; Module=$moduleInstalled; Backup=$backupExists; Log=$logExists; UserDataAndLogPreserved=$preservedDataValid"
        if (-not $success) {
            if (Test-Path -LiteralPath $stdoutPath) { $diagnostic += "; stdout=" + ([IO.File]::ReadAllText($stdoutPath).Trim()) }
            if (Test-Path -LiteralPath $stderrPath) { $diagnostic += "; stderr=" + ([IO.File]::ReadAllText($stderrPath).Trim()) }
        }
        Write-TestResult -Name $Name -Success $success -Detail $diagnostic
    } elseif ($ExpectRollback) {
        $oldUnchanged = ([IO.File]::ReadAllText($targetScript) -ceq $oldAppText)
        $oldStarted = Wait-ForFile -Path $oldMarker -TimeoutSeconds 8
        if ($oldStarted) {
            $rawPid = [IO.File]::ReadAllText($oldMarker).Trim()
            $oldPid = 0
            if ([int]::TryParse($rawPid,[ref]$oldPid)) { [void]$script:StartedAppIds.Add($oldPid) }
            Stop-TestedApp -MarkerPath $oldMarker
        }
        $newAppRemoved = -not (Test-Path -LiteralPath $installedApp -PathType Leaf)
        $launcherRemoved = -not (Test-Path -LiteralPath (Join-Path $targetRoot "PCRoomManager.vbs") -PathType Leaf)
        $stdout = if (Test-Path -LiteralPath $stdoutPath -PathType Leaf) { [IO.File]::ReadAllText($stdoutPath) } else { "" }
        $rollback = $oldUnchanged -and $oldStarted -and $newAppRemoved -and $launcherRemoved -and
            $logText.Contains("Update failed:") -and $logText.Contains("Update snapshot restored.") -and
            -not $stdout.Contains("UPDATER_SUCCESS:") -and $preservedDataValid
        Write-TestResult -Name $Name -Success $rollback -Detail "OldRootApp=$oldUnchanged; OldRestarted=$oldStarted; NewFilesRemoved=$newAppRemoved; LauncherRemoved=$launcherRemoved; UserDataAndLogPreserved=$preservedDataValid"
    } else {
        $oldUnchanged = ([IO.File]::ReadAllText($targetScript) -ceq $oldAppText)
        $noUpdateBackup = -not (Test-Path -LiteralPath (Join-Path $targetRoot "バックアップ\更新前") -PathType Container)
        $stdout = if (Test-Path -LiteralPath $stdoutPath -PathType Leaf) { [IO.File]::ReadAllText($stdoutPath) } else { "" }
        $prevalidation = $oldUnchanged -and $noUpdateBackup -and $logText.Contains("Update stopped before any managed file was replaced.") -and
            -not $stdout.Contains("UPDATER_SUCCESS:") -and $preservedDataValid
        Write-TestResult -Name $Name -Success $prevalidation -Detail "OldRootAppUnchanged=$oldUnchanged; NoUpdateBackup=$noUpdateBackup; NoSuccessNotification=$(-not $stdout.Contains('UPDATER_SUCCESS:')); UserDataAndLogPreserved=$preservedDataValid"
    }

    Stop-TestedApp -MarkerPath $oldMarker
    Stop-TestedApp -MarkerPath $NewMarkerPath
    if (Test-Path -LiteralPath $archiveRoot) {
        Remove-Item -LiteralPath $archiveRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

try {
    [void](New-Item -ItemType Directory -Path $testRoot -Force)
    $successMarker = Join-Path $testRoot "success-new.pid"
    $successCompletionMarker = Join-Path $testRoot "success-completion.txt"
    $rollbackMarker = Join-Path $testRoot "rollback-new.pid"

    Invoke-UpdaterScenario -Name "success" -NewAppText (Get-DummyAppScriptText -MarkerPath $successMarker -StayAlive $true -CompletionMarkerPath $successCompletionMarker) -ManifestValid $true -ExpectNewApp $true -NewMarkerPath $successMarker -CompletionMarkerPath $successCompletionMarker
    Invoke-UpdaterScenario -Name "rollback" -NewAppText (Get-DummyAppScriptText -MarkerPath $rollbackMarker -StayAlive $false) -ManifestValid $true -ExpectNewApp $false -ExpectRollback $true -NewMarkerPath $rollbackMarker
    Invoke-UpdaterScenario -Name "manifest-mismatch" -NewAppText (Get-DummyAppScriptText -MarkerPath (Join-Path $testRoot "should-not-run.pid") -StayAlive $true) -ManifestValid $false -ExpectNewApp $false -NewMarkerPath (Join-Path $testRoot "should-not-run.pid")
    Invoke-UpdaterScenario -Name "signature-invalid" -NewAppText (Get-DummyAppScriptText -MarkerPath (Join-Path $testRoot "invalid-signature-should-not-run.pid") -StayAlive $true) -ManifestValid $true -SignatureValid $false -ExpectNewApp $false -NewMarkerPath (Join-Path $testRoot "invalid-signature-should-not-run.pid")
    Invoke-UpdaterScenario -Name "app-hash-mismatch" -NewAppText (Get-DummyAppScriptText -MarkerPath (Join-Path $testRoot "app-hash-should-not-run.pid") -StayAlive $true) -ManifestValid $true -TamperFile App -ExpectNewApp $false -NewMarkerPath (Join-Path $testRoot "app-hash-should-not-run.pid")
    Invoke-UpdaterScenario -Name "updater-hash-mismatch" -NewAppText (Get-DummyAppScriptText -MarkerPath (Join-Path $testRoot "updater-hash-should-not-run.pid") -StayAlive $true) -ManifestValid $true -TamperFile Updater -ExpectNewApp $false -NewMarkerPath (Join-Path $testRoot "updater-hash-should-not-run.pid")
} catch {
    $harnessError = $_
    Write-TestResult -Name "harness" -Success $false -Detail $harnessError.Exception.Message
    Write-Information -MessageData ("[HARNESS-DIAGNOSTIC] " + ($harnessError | Format-List * -Force | Out-String -Width 300).Trim())
    if ($harnessError.ScriptStackTrace) {
        Write-Information -MessageData ("[HARNESS-STACK] " + $harnessError.ScriptStackTrace)
    }
} finally {
    foreach ($processId in (@($script:StartedAppIds.ToArray()) + @($script:ParentIds.ToArray()) + @($script:UpdaterIds.ToArray()))) {
        try {
            Stop-Process -Id ([int]$processId) -Force -ErrorAction SilentlyContinue
        } catch {
            Write-Debug ("テストプロセスの後始末に失敗しました (PID=$processId): " + $_.Exception.Message)
        }
    }
    foreach ($archiveRoot in $script:ArchiveRoots) {
        if (Test-Path -LiteralPath $archiveRoot -PathType Container) { Remove-Item -LiteralPath $archiveRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }
    if ($TestRsa) { $TestRsa.Dispose() }
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Information -MessageData ""
Write-Information -MessageData ("===== Updater隔離テスト結果: {0} PASS / {1} FAIL =====" -f $passed,$failed)
if ($failed -gt 0 -or $passed -ne 6) { exit 1 }
exit 0
