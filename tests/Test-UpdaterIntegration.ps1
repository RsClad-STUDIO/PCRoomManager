[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$InformationPreference = "Continue"
$repoRoot = Split-Path -Parent $PSScriptRoot
$updaterSource = Join-Path $repoRoot "Update-Application.ps1"
if (-not (Test-Path -LiteralPath $updaterSource -PathType Leaf)) {
    throw "Update-Application.ps1 が見つかりません: $updaterSource"
}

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
    $packageRoot = Join-Path $scenarioRoot "package"
    $archiveRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $targetRoot -Force)
    [void](New-Item -ItemType Directory -Path $packageRoot -Force)
    [void](New-Item -ItemType Directory -Path $archiveRoot -Force)
    [void]$script:ArchiveRoots.Add($archiveRoot)

    $targetScript = Join-Path $targetRoot "PCRoomManager.ps1"
    $newScript = Join-Path $packageRoot "PCRoomManager.ps1"
    $packageUpdater = Join-Path $packageRoot "Update-Application.ps1"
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

    $newHash = (Get-FileHash -LiteralPath $newScript -Algorithm SHA256).Hash
    $updaterHash = (Get-FileHash -LiteralPath $packageUpdater -Algorithm SHA256).Hash
    $manifestVersion = if ($ManifestValid) { "9.9.9" } else { "9.9.8" }
    $manifest = [ordered]@{
        version = $manifestVersion
        appFile = "PCRoomManager.ps1"
        appSha256 = $newHash
        updaterFile = "Update-Application.ps1"
        updaterSha256 = $updaterHash
        createdUtc = [DateTime]::UtcNow.ToString("o")
    }
    [IO.File]::WriteAllText($manifestPath,(ConvertTo-Json -InputObject $manifest -Depth 3),(New-Object Text.UTF8Encoding($false)))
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
    Compress-Archive -Path (Join-Path $packageRoot "*") -DestinationPath $archivePath -CompressionLevel Optimal

    # Updaterの親プロセス待機を、テストランナーとは独立した短命プロセスで再現する。
    $powershellExe = Join-Path $PSHOME "powershell.exe"
    $parent = Start-Process -FilePath $powershellExe -ArgumentList '-NoProfile -Command "Start-Sleep -Seconds 90"' -PassThru -WindowStyle Hidden
    [void]$script:ParentIds.Add($parent.Id)
    Start-Sleep -Milliseconds 300

    $arguments = @(
        "-NoProfile",
        "-ExecutionPolicy Bypass",
        "-File $(ConvertTo-QuotedArgument $packageUpdater)",
        "-TargetScriptPath $(ConvertTo-QuotedArgument $targetScript)",
        "-ArchivePath $(ConvertTo-QuotedArgument $archivePath)",
        "-ExpectedVersion 9.9.9",
        "-ParentProcessId $($parent.Id)",
        "-NonInteractive"
    ) -join " "
    $updaterProcess = Start-Process -FilePath $powershellExe -ArgumentList $arguments -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
    [void]$script:UpdaterIds.Add($updaterProcess.Id)
    Start-Sleep -Milliseconds 500
    Stop-Process -Id $parent.Id -Force -ErrorAction SilentlyContinue

    $deadline = (Get-Date).AddSeconds(30)
    do {
        Start-Sleep -Milliseconds 200
        $updaterProcess.Refresh()
    } while (-not $updaterProcess.HasExited -and (Get-Date) -lt $deadline)

    if (-not $updaterProcess.HasExited) {
        Stop-Process -Id $updaterProcess.Id -Force -ErrorAction SilentlyContinue
        throw "Updaterが30秒以内に終了しませんでした。"
    }

    $actualText = [IO.File]::ReadAllText($targetScript)
    $updaterLogPath = Join-Path (Join-Path $scenarioRoot "Logs") "PCRoomManager.log"
    $updaterLogExists = Test-Path -LiteralPath $updaterLogPath -PathType Leaf
    $updaterLogText = if ($updaterLogExists) { [IO.File]::ReadAllText($updaterLogPath) } else { "" }
    $updaterStdout = if (Test-Path -LiteralPath $stdoutPath -PathType Leaf) { [IO.File]::ReadAllText($stdoutPath) } else { "" }
    $successNotificationAbsent = -not $updaterStdout.Contains("UPDATER_SUCCESS:")
    if ($ExpectNewApp) {
        $newStarted = Wait-ForFile -Path $NewMarkerPath -TimeoutSeconds 8
        if ($newStarted) {
            $rawPid = [IO.File]::ReadAllText($NewMarkerPath).Trim()
            $newPid = 0
            if ([int]::TryParse($rawPid,[ref]$newPid)) { [void]$script:StartedAppIds.Add($newPid) }
        }
        $newHashOnDisk = (Get-FileHash -LiteralPath $targetScript -Algorithm SHA256).Hash
        $expectedHash = (Get-FileHash -LiteralPath $newScript -Algorithm SHA256).Hash
        $successLogVerified = $updaterLogExists -and $updaterLogText.Contains("Update completed successfully.")
        $expectedStageRoot = [IO.Path]::GetFullPath((Join-Path (Join-Path $env:LOCALAPPDATA "PCRoomManager") "UpdateStaging")).TrimEnd([IO.Path]::DirectorySeparatorChar)
        $stageLogMatch = [regex]::Match($updaterLogText,'(?m)Secure staging directory selected: (?<Path>.+)
        $successNotificationVerified = $updaterStdout.Contains("UPDATER_SUCCESS: 9.9.9")
        $completionVersionVerified = $false
        if (-not [string]::IsNullOrWhiteSpace($CompletionMarkerPath)) {
            $completionVersionVerified = (Wait-ForFile -Path $CompletionMarkerPath -TimeoutSeconds 8) -and
                ([IO.File]::ReadAllText($CompletionMarkerPath) -ceq "9.9.9|STA")
        }
        $success = ($newHashOnDisk -eq $expectedHash) -and $newStarted -and $successLogVerified -and $successNotificationVerified -and $completionVersionVerified -and $stagePathVerified
        $diagnostic = "UpdaterExit=$($updaterProcess.ExitCode); NewStarted=$newStarted; TargetHashMatch=$($newHashOnDisk -eq $expectedHash); PersistentLog=$successLogVerified; SuccessNotification=$successNotificationVerified; CompletionVersionAndSta=$completionVersionVerified; LocalAppDataStaging=$stagePathVerified"
        if (-not $success) {
            if (Test-Path -LiteralPath $stdoutPath) { $diagnostic += "; stdout=" + ([IO.File]::ReadAllText($stdoutPath).Trim()) }
            if (Test-Path -LiteralPath $stderrPath) { $diagnostic += "; stderr=" + ([IO.File]::ReadAllText($stderrPath).Trim()) }
        }
        Write-TestResult -Name $Name -Success $success -Detail $diagnostic
    } elseif ($ExpectRollback) {
        $oldRestored = ($actualText -ceq $oldAppText)
        $oldStarted = Wait-ForFile -Path $oldMarker -TimeoutSeconds 8
        if ($oldStarted) {
            $rawPid = [IO.File]::ReadAllText($oldMarker).Trim()
            $oldPid = 0
            if ([int]::TryParse($rawPid,[ref]$oldPid)) { [void]$script:StartedAppIds.Add($oldPid) }
        }
        $rollbackLogVerified = $updaterLogExists -and $updaterLogText.Contains("Update failed:") -and $updaterLogText.Contains("Previous version restored and restart requested.")
        $rollbackSuccess = ($oldRestored -and $oldStarted -and $rollbackLogVerified -and $successNotificationAbsent)
        $diagnostic = "UpdaterExit=$($updaterProcess.ExitCode); OldRestored=$oldRestored; OldStarted=$oldStarted; PersistentLog=$rollbackLogVerified; SuccessNotificationAbsent=$successNotificationAbsent"
        if (-not $rollbackSuccess) {
            if (Test-Path -LiteralPath $stdoutPath) { $diagnostic += "; stdout=" + ([IO.File]::ReadAllText($stdoutPath).Trim()) }
            if (Test-Path -LiteralPath $stderrPath) { $diagnostic += "; stderr=" + ([IO.File]::ReadAllText($stderrPath).Trim()) }
        }
        Write-TestResult -Name $Name -Success $rollbackSuccess -Detail $diagnostic
    } else {
        $oldUnchanged = ($actualText -ceq $oldAppText)
        $backupAbsent = -not (Test-Path -LiteralPath "$targetScript.previous")
        $prevalidationLogVerified = $updaterLogExists -and $updaterLogText.Contains("Update failed:") -and $updaterLogText.Contains("Update stopped before application replacement")
        $prevalidationSuccess = ($oldUnchanged -and $backupAbsent -and $prevalidationLogVerified -and $successNotificationAbsent)
        $diagnostic = "UpdaterExit=$($updaterProcess.ExitCode); OldUnchanged=$oldUnchanged; BackupAbsent=$backupAbsent; PersistentLog=$prevalidationLogVerified; SuccessNotificationAbsent=$successNotificationAbsent"
        if (-not $prevalidationSuccess) {
            if (Test-Path -LiteralPath $stdoutPath) { $diagnostic += "; stdout=" + ([IO.File]::ReadAllText($stdoutPath).Trim()) }
            if (Test-Path -LiteralPath $stderrPath) { $diagnostic += "; stderr=" + ([IO.File]::ReadAllText($stderrPath).Trim()) }
        }
        Write-TestResult -Name $Name -Success $prevalidationSuccess -Detail $diagnostic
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
}
catch {
    Write-TestResult -Name "harness" -Success $false -Detail $_.Exception.Message
}
finally {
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
)
        $stagePathVerified = $stageLogMatch.Success -and
            [IO.Path]::GetFullPath($stageLogMatch.Groups["Path"].Value).StartsWith(($expectedStageRoot + [IO.Path]::DirectorySeparatorChar),[StringComparison]::OrdinalIgnoreCase)
        $successNotificationVerified = $updaterStdout.Contains("UPDATER_SUCCESS: 9.9.9")
        $completionVersionVerified = $false
        if (-not [string]::IsNullOrWhiteSpace($CompletionMarkerPath)) {
            $completionVersionVerified = (Wait-ForFile -Path $CompletionMarkerPath -TimeoutSeconds 8) -and
                ([IO.File]::ReadAllText($CompletionMarkerPath) -ceq "9.9.9|STA")
        }
        $success = ($newHashOnDisk -eq $expectedHash) -and $newStarted -and $successLogVerified -and $successNotificationVerified -and $completionVersionVerified
        $diagnostic = "UpdaterExit=$($updaterProcess.ExitCode); NewStarted=$newStarted; TargetHashMatch=$($newHashOnDisk -eq $expectedHash); PersistentLog=$successLogVerified; SuccessNotification=$successNotificationVerified; CompletionVersionAndSta=$completionVersionVerified"
        if (-not $success) {
            if (Test-Path -LiteralPath $stdoutPath) { $diagnostic += "; stdout=" + ([IO.File]::ReadAllText($stdoutPath).Trim()) }
            if (Test-Path -LiteralPath $stderrPath) { $diagnostic += "; stderr=" + ([IO.File]::ReadAllText($stderrPath).Trim()) }
        }
        Write-TestResult -Name $Name -Success $success -Detail $diagnostic
    } elseif ($ExpectRollback) {
        $oldRestored = ($actualText -ceq $oldAppText)
        $oldStarted = Wait-ForFile -Path $oldMarker -TimeoutSeconds 8
        if ($oldStarted) {
            $rawPid = [IO.File]::ReadAllText($oldMarker).Trim()
            $oldPid = 0
            if ([int]::TryParse($rawPid,[ref]$oldPid)) { [void]$script:StartedAppIds.Add($oldPid) }
        }
        $rollbackLogVerified = $updaterLogExists -and $updaterLogText.Contains("Update failed:") -and $updaterLogText.Contains("Previous version restored and restart requested.")
        $rollbackSuccess = ($oldRestored -and $oldStarted -and $rollbackLogVerified -and $successNotificationAbsent)
        $diagnostic = "UpdaterExit=$($updaterProcess.ExitCode); OldRestored=$oldRestored; OldStarted=$oldStarted; PersistentLog=$rollbackLogVerified; SuccessNotificationAbsent=$successNotificationAbsent"
        if (-not $rollbackSuccess) {
            if (Test-Path -LiteralPath $stdoutPath) { $diagnostic += "; stdout=" + ([IO.File]::ReadAllText($stdoutPath).Trim()) }
            if (Test-Path -LiteralPath $stderrPath) { $diagnostic += "; stderr=" + ([IO.File]::ReadAllText($stderrPath).Trim()) }
        }
        Write-TestResult -Name $Name -Success $rollbackSuccess -Detail $diagnostic
    } else {
        $oldUnchanged = ($actualText -ceq $oldAppText)
        $backupAbsent = -not (Test-Path -LiteralPath "$targetScript.previous")
        $prevalidationLogVerified = $updaterLogExists -and $updaterLogText.Contains("Update failed:") -and $updaterLogText.Contains("Update stopped before application replacement")
        $prevalidationSuccess = ($oldUnchanged -and $backupAbsent -and $prevalidationLogVerified -and $successNotificationAbsent)
        $diagnostic = "UpdaterExit=$($updaterProcess.ExitCode); OldUnchanged=$oldUnchanged; BackupAbsent=$backupAbsent; PersistentLog=$prevalidationLogVerified; SuccessNotificationAbsent=$successNotificationAbsent"
        if (-not $prevalidationSuccess) {
            if (Test-Path -LiteralPath $stdoutPath) { $diagnostic += "; stdout=" + ([IO.File]::ReadAllText($stdoutPath).Trim()) }
            if (Test-Path -LiteralPath $stderrPath) { $diagnostic += "; stderr=" + ([IO.File]::ReadAllText($stderrPath).Trim()) }
        }
        Write-TestResult -Name $Name -Success $prevalidationSuccess -Detail $diagnostic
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
}
catch {
    Write-TestResult -Name "harness" -Success $false -Detail $_.Exception.Message
}
finally {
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
