#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$bootstrapSource = Join-Path $repoRoot "Bootstrap-Update.ps1"
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Bootstrap-Rollback-E2E-" + [guid]::NewGuid().ToString("N"))
$version = "9.8.7"
$channel = "beta"
$passed = 0
$failed = 0
$serverJob = $null
$bootstrapProcess = $null
$targetScriptPath = $null
$legacyBackupPath = $null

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
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='このテストが起動した隔離Bootstrapプロセスだけを終了します。')]
    param([int]$ProcessId,[string]$ExpectedCommandLine)
    if ($ProcessId -gt 0 -and $ProcessId -ne $PID) {
        try {
            $processInfo = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $ProcessId) -ErrorAction Stop
            if ($processInfo -and $processInfo.CommandLine -and $processInfo.CommandLine.Contains($ExpectedCommandLine)) {
                Stop-Process -Id $ProcessId -Force -ErrorAction Stop
            }
        } catch { Write-Verbose ("隔離プロセスの終了確認をスキップしました: " + $_.Exception.Message) }
    }
}

try {
    if (-not (Test-Path -LiteralPath $bootstrapSource -PathType Leaf)) {
        throw ("Bootstrapソースが見つかりません: " + $bootstrapSource)
    }
    $powerShellExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    if (-not (Test-Path -LiteralPath $powerShellExe -PathType Leaf)) {
        throw ("Windows PowerShell 5.1が見つかりません: " + $powerShellExe)
    }

    [void](New-Item -ItemType Directory -Path $testRoot -Force)
    $runtimeRoot = Join-Path $testRoot "runtime"
    [void](New-Item -ItemType Directory -Path $runtimeRoot -Force)
    $targetScriptPath = Join-Path $runtimeRoot "PCRoomManager.ps1"
    $legacyBackupPath = $targetScriptPath + ".previous"
    $legacyAppText = @'
# PCRoomManager v0.0.9 rollback sentinel
$global:LegacyApplicationRestored = $true
'@
    [IO.File]::WriteAllText($legacyBackupPath,$legacyAppText,(New-Object Text.UTF8Encoding($true)))
    $legacyBackupHash = (Get-FileHash -LiteralPath $legacyBackupPath -Algorithm SHA256).Hash

    $port = Get-FreeTcpPort
    $assetName = "PCRoomManager-v$version-portable.zip"
    $expectedAssetPath = "/RsClad-STUDIO/PCRoomManager/releases/download/v$version/$assetName"
    $requestMarker = Join-Path $testRoot "loopback-request.txt"
    $serverReadyMarker = Join-Path $testRoot "server-ready.txt"

    $bootstrapText = [IO.File]::ReadAllText($bootstrapSource,[Text.Encoding]::UTF8)
    $bootstrapText = $bootstrapText.Replace("__PCR_VERSION__",$version).Replace("__PCR_CHANNEL__",$channel).Replace("__PCR_PORTABLE_ASSET__",$assetName)
    $secureUriGuard = 'if ($uri.UserInfo -or $uri.Fragment -or $uri.Scheme -cne "https" -or $uri.Port -ne 443) {'
    $loopbackGuard = 'if ($uri.Host -ceq "127.0.0.1" -and $uri.Scheme -ceq "http" -and $uri.Port -eq ' + [string]$port + ' -and -not $uri.UserInfo -and -not $uri.Fragment -and -not $uri.Query -and $uri.AbsolutePath -ceq $ExpectedPath) { return $uri }' + [Environment]::NewLine + '    ' + $secureUriGuard
    if (-not $bootstrapText.Contains($secureUriGuard)) { throw "BootstrapのURL検証箇所を特定できません。" }
    $bootstrapText = $bootstrapText.Replace($secureUriGuard,$loopbackGuard)
    $productionUrl = 'https://github.com/RsClad-STUDIO/PCRoomManager/releases/download/v$bootstrapVersion/$portableAsset'
    $testUrl = 'http://127.0.0.1:' + [string]$port + '$expectedPath'
    if (-not $bootstrapText.Contains($productionUrl)) { throw "Bootstrapの固定Release URLを特定できません。" }
    $bootstrapText = $bootstrapText.Replace($productionUrl,$testUrl)
    [IO.File]::WriteAllText($targetScriptPath,$bootstrapText,(New-Object Text.UTF8Encoding($true)))
    $bootstrapHash = (Get-FileHash -LiteralPath $targetScriptPath -Algorithm SHA256).Hash

    # ループバックだけで404を返し、portable ZIP取得失敗後の旧アプリ復元経路へ進める。
    $serverJob = Start-Job -ArgumentList $port,$expectedAssetPath,$requestMarker,$serverReadyMarker -ScriptBlock {
        param($listenPort,$expectedPath,$markerPath,$readyPath)
        $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback,[int]$listenPort)
        $listener.Start()
        [IO.File]::WriteAllText($readyPath,"ready")
        try {
            $client = $listener.AcceptTcpClient()
            try {
                $stream = $client.GetStream()
                $reader = New-Object IO.StreamReader($stream,[Text.Encoding]::ASCII,$false,1024,$true)
                $requestLine = $reader.ReadLine()
                while ($null -ne ($headerLine = $reader.ReadLine()) -and $headerLine.Length -gt 0) { }
                [IO.File]::WriteAllText($markerPath,[string]$requestLine)
                [byte[]]$body = [Text.Encoding]::ASCII.GetBytes("not found")
                $headerText = "HTTP/1.1 404 Not Found" + [Environment]::NewLine +
                    "Content-Type: text/plain" + [Environment]::NewLine +
                    "Content-Length: " + [string]$body.Length + [Environment]::NewLine +
                    "Connection: close" + [Environment]::NewLine + [Environment]::NewLine
                [byte[]]$header = [Text.Encoding]::ASCII.GetBytes($headerText)
                $stream.Write($header,0,$header.Length)
                $stream.Write($body,0,$body.Length)
                $stream.Flush()
                $reader.Dispose()
            } finally { $client.Close() }
        } finally { $listener.Stop() }
    }

    $readyDeadline = (Get-Date).AddSeconds(10)
    while (-not (Test-Path -LiteralPath $serverReadyMarker -PathType Leaf) -and (Get-Date) -lt $readyDeadline) {
        Start-Sleep -Milliseconds 100
        if ($serverJob.State -eq "Failed") { throw "Loopback HTTPサーバーを起動できません。" }
    }
    if (-not (Test-Path -LiteralPath $serverReadyMarker -PathType Leaf)) {
        throw "Loopback HTTPサーバーの起動がタイムアウトしました。"
    }

    $localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    $bootstrapStagingRoot = Join-Path (Join-Path $localAppData "PCRoomManager") "BootstrapStaging"
    $stagingBefore = @()
    if (Test-Path -LiteralPath $bootstrapStagingRoot -PathType Container) {
        $stagingBefore = @(Get-ChildItem -LiteralPath $bootstrapStagingRoot -Directory -ErrorAction Stop | ForEach-Object { $_.FullName })
    }

    $stdoutPath = Join-Path $testRoot "bootstrap.stdout.txt"
    $stderrPath = Join-Path $testRoot "bootstrap.stderr.txt"
    $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File {0} -NonInteractive' -f (ConvertTo-QuotedArgument $targetScriptPath)
    $bootstrapProcess = Start-Process -FilePath $powerShellExe -ArgumentList $arguments -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
    if (-not $bootstrapProcess.WaitForExit(45000)) {
        Stop-TestProcess -ProcessId $bootstrapProcess.Id -ExpectedCommandLine $targetScriptPath
        throw "Bootstrapプロセスが45秒以内に終了しませんでした。"
    }

    $stdout = if (Test-Path -LiteralPath $stdoutPath) { [IO.File]::ReadAllText($stdoutPath) } else { "" }
    $stderr = if (Test-Path -LiteralPath $stderrPath) { [IO.File]::ReadAllText($stderrPath) } else { "" }
    $requestValid = (Test-Path -LiteralPath $requestMarker -PathType Leaf) -and
        ([IO.File]::ReadAllText($requestMarker).StartsWith("GET $expectedAssetPath "))
    Write-TestResult -Name "bootstrap-loopback-download-attempt" -Success $requestValid -Detail "許可したループバックURLへportable ZIPを要求"
    if (-not $requestValid) { throw ("Bootstrapの想定URL要求を確認できません。STDOUT=" + $stdout + " STDERR=" + $stderr) }

    $restored = (Test-Path -LiteralPath $targetScriptPath -PathType Leaf) -and
        ((Get-FileHash -LiteralPath $targetScriptPath -Algorithm SHA256).Hash -ceq $legacyBackupHash) -and
        ([IO.File]::ReadAllText($targetScriptPath,[Text.Encoding]::UTF8).Contains("PCRoomManager v0.0.9 rollback sentinel"))
    Write-TestResult -Name "legacy-app-restored-after-bootstrap-failure" -Success $restored -Detail "Bootstrap失敗後に.previousから旧アプリ本体を復元"
    if (-not $restored) { throw "旧アプリ本体の復元を確認できません。STDOUT=$stdout STDERR=$stderr" }

    $backupPreserved = (Test-Path -LiteralPath $legacyBackupPath -PathType Leaf) -and
        ((Get-FileHash -LiteralPath $legacyBackupPath -Algorithm SHA256).Hash -ceq $legacyBackupHash)
    Write-TestResult -Name "legacy-backup-preserved" -Success $backupPreserved -Detail ".previousバックアップの内容を保持"
    if (-not $backupPreserved) { throw ".previousバックアップが変更されています。" }

    $failureReported = $stdout.Contains("BOOTSTRAP_FAILURE:") -and $stdout.Contains("旧アプリケーションを復元しました。")
    Write-TestResult -Name "bootstrap-failure-reported" -Success $failureReported -Detail "NonInteractive出力に失敗と復元成功を記録"
    if (-not $failureReported) { throw "Bootstrap失敗または復元結果の通知を確認できません。STDOUT=$stdout STDERR=$stderr" }

    $noHandoff = -not $stdout.Contains("BOOTSTRAP_HANDOFF:")
    Write-TestResult -Name "updater-handoff-not-started" -Success $noHandoff -Detail "ダウンロード失敗時に新Updaterを起動しない"
    if (-not $noHandoff) { throw "失敗経路でUpdaterへの引き継ぎが開始されています。" }

    $stagingAfter = @()
    if (Test-Path -LiteralPath $bootstrapStagingRoot -PathType Container) {
        $stagingAfter = @(Get-ChildItem -LiteralPath $bootstrapStagingRoot -Directory -ErrorAction Stop | ForEach-Object { $_.FullName })
    }
    $newStaging = @($stagingAfter | Where-Object { $_ -notin $stagingBefore })
    $stagingCleaned = ($newStaging.Count -eq 0)
    Write-TestResult -Name "bootstrap-staging-cleanup" -Success $stagingCleaned -Detail ("今回生成したBootstrap staging残存数=" + $newStaging.Count)
    if (-not $stagingCleaned) { throw "Bootstrap失敗後に一時ステージングが残っています。" }

    if ($bootstrapProcess.ExitCode -ne 0) {
        Write-Output ("[INFO] BootstrapプロセスExitCode={0}; STDERR={1}" -f $bootstrapProcess.ExitCode,$stderr)
    }
} catch {
    Write-Output ("[FAIL] bootstrap-rollback-harness: " + $_.Exception.Message)
    $script:failed++
} finally {
    if ($bootstrapProcess -and -not $bootstrapProcess.HasExited -and $targetScriptPath) {
        Stop-TestProcess -ProcessId $bootstrapProcess.Id -ExpectedCommandLine $targetScriptPath
    }
    if ($serverJob) {
        Stop-Job -Job $serverJob -ErrorAction SilentlyContinue
        Remove-Job -Job $serverJob -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Output ("===== Bootstrap failure rollback E2E: {0} PASS / {1} FAIL =====" -f $passed,$failed)
if ($failed -gt 0) { exit 1 }
exit 0
