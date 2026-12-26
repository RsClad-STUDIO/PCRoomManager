#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$AnalyzerWorker,
    [string]$AnalyzerPath,
    [switch]$ExcludeTestEventRule
)

$ErrorActionPreference = "Stop"

# PSScriptAnalyzerの複数Runspace利用時に出力スレッド制約へ抵触する報告があるため、
# AnalyzerWorkerモードでは1ファイルを独立したPowerShellプロセスで検査し、
# 呼び出し元Runspaceや他のAnalyzer実行との状態共有を避ける。
if ($AnalyzerWorker) {
    try {
        if ([string]::IsNullOrWhiteSpace($AnalyzerPath)) {
            throw "AnalyzerPathが指定されていません。"
        }
        Import-Module PSScriptAnalyzer -ErrorAction Stop
        if (-not (Get-Command Invoke-ScriptAnalyzer -ErrorAction SilentlyContinue)) {
            throw "PSScriptAnalyzerを読み込めませんでした。"
        }
        if ($ExcludeTestEventRule) {
            $workerFindings = @(Invoke-ScriptAnalyzer -Path $AnalyzerPath -ExcludeRule "PSUseShouldProcessForStateChangingFunctions")
        } else {
            $workerFindings = @(Invoke-ScriptAnalyzer -Path $AnalyzerPath)
        }
        if ($workerFindings.Count -eq 0) {
            [Console]::Out.WriteLine("[]")
        } else {
            [Console]::Out.WriteLine((ConvertTo-Json -InputObject $workerFindings -Depth 8 -Compress))
        }
        exit 0
    }
    catch {
        [Console]::Error.WriteLine($_.ToString())
        exit 1
    }
}
$repoRoot = Split-Path -Parent $PSScriptRoot
$testPaths = @(
    (Join-Path $PSScriptRoot "Test-UpdateEventIntegration.ps1"),
    (Join-Path $PSScriptRoot "Test-InstanceMutexIsolation.ps1"),
    (Join-Path $PSScriptRoot "Test-UpdateHandoff.ps1"),
    (Join-Path $PSScriptRoot "Test-UpdaterIntegration.ps1"),
    (Join-Path $PSScriptRoot "Test-ReleasePackage.ps1"),
    (Join-Path $PSScriptRoot "Test-LegacyUpdaterCompatibility.ps1"),
    (Join-Path $PSScriptRoot "Test-ReleaseChannelSelection.ps1"),
    (Join-Path $PSScriptRoot "Test-Phase3Regression.ps1"),
    (Join-Path $PSScriptRoot "Test-SafeUpdateStaging.ps1"),
    (Join-Path $PSScriptRoot "Test-PortableLayoutMigration.ps1"),
    (Join-Path $PSScriptRoot "Test-BootstrapSecurity.ps1"),
    (Join-Path $PSScriptRoot "InstanceMutex.TestHelpers.ps1"),
    (Join-Path $PSScriptRoot "Test-InstanceMutexIsolation.ps1"),
    (Join-Path $PSScriptRoot "Test-LegacyUpdaterBootstrapE2E.ps1"),
    (Join-Path $PSScriptRoot "Test-DeployedPortableRuntimeE2E.ps1"),
    (Join-Path $PSScriptRoot "Test-BootstrapIntegration.ps1"),
    (Join-Path $PSScriptRoot "Test-BootstrapRollbackE2E.ps1"),
    (Join-Path $PSScriptRoot "Test-UpdateTransactionRecovery.ps1")
)
$scriptPaths = @(
    (Join-Path $repoRoot "PCRoomManager.ps1"),
    (Join-Path $repoRoot "Update-Application.ps1"),
    (Join-Path $repoRoot "Bootstrap-Update.ps1"),
    (Join-Path $PSScriptRoot "Test-BootstrapSecurity.ps1"),
    (Join-Path $PSScriptRoot "Test-LegacyUpdaterBootstrapE2E.ps1"),
    (Join-Path $PSScriptRoot "Test-DeployedPortableRuntimeE2E.ps1"),
    (Join-Path $PSScriptRoot "Test-BootstrapIntegration.ps1"),
    (Join-Path $PSScriptRoot "Test-BootstrapRollbackE2E.ps1"),
    (Join-Path $PSScriptRoot "Test-UpdateTransactionRecovery.ps1"),
    (Join-Path $repoRoot "Build-Release.ps1"),
    (Join-Path $repoRoot "Recover-UpdateTransaction.ps1"),
    (Join-Path $repoRoot "プログラム\モジュール\PortableLayout.psm1"),
    (Join-Path $PSScriptRoot "Test-UpdateEventIntegration.ps1"),
    (Join-Path $PSScriptRoot "Test-UpdateHandoff.ps1"),
    (Join-Path $PSScriptRoot "Test-UpdaterIntegration.ps1"),
    (Join-Path $PSScriptRoot "Test-ReleasePackage.ps1"),
    (Join-Path $PSScriptRoot "Test-LegacyUpdaterCompatibility.ps1"),
    (Join-Path $PSScriptRoot "Test-Phase3Regression.ps1"),
    (Join-Path $PSScriptRoot "Test-SafeUpdateStaging.ps1"),
    (Join-Path $PSScriptRoot "Test-PortableLayoutMigration.ps1"),
    (Join-Path $PSScriptRoot "Test-ReleaseChannelSelection.ps1"),
    (Join-Path $PSScriptRoot "Invoke-ChannelAcceptance.ps1"),
    (Join-Path $PSScriptRoot "Initialize-ChannelAcceptanceWorkspace.ps1"),
    $PSCommandPath
)

foreach ($path in @($scriptPaths + $testPaths)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "検証対象ファイルが見つかりません: $path"
    }
}

Write-Output "===== PowerShell 5.1 Parser検証 ====="
$parseFailed = $false
foreach ($path in ($scriptPaths | Select-Object -Unique)) {
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        $parseFailed = $true
        foreach ($parseError in $parseErrors) {
            Write-Output ("[FAIL] {0}:{1}: {2}" -f $path,$parseError.Extent.StartLineNumber,$parseError.Message)
        }
    } else {
        Write-Output ("[PASS] {0}" -f (Split-Path -Leaf $path))
    }
}
if ($parseFailed) { throw "PowerShell Parser検証に失敗しました。" }

Write-Output ""
Write-Output "===== PSScriptAnalyzer検証 ====="
$windowsPowerShellExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
if (-not (Test-Path -LiteralPath $windowsPowerShellExe -PathType Leaf)) {
    throw "Windows PowerShell 5.1実行ファイルが見つかりません: $windowsPowerShellExe"
}
$analyzerResults = New-Object System.Collections.Generic.List[object]
    foreach ($path in ($scriptPaths | Select-Object -Unique)) {
        # ファイルごとに独立プロセスで実行し、Analyzerの静的状態や
        # 呼び出し元Runspaceのスレッド状態が相互干渉しないようにする。
        $workerArguments = @(
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy", "Bypass",
            "-File", $PSCommandPath,
            "-AnalyzerWorker",
            "-AnalyzerPath", $path
        )
        if ((Split-Path -Leaf $path) -eq "Test-UpdateEventIntegration.ps1") {
            # テスト用fixture関数ではShouldProcessの規約は適用しない。
            $workerArguments += "-ExcludeTestEventRule"
        }

        $workerOutput = @(& $windowsPowerShellExe @workerArguments 2>&1)
        $workerExitCode = $LASTEXITCODE
        if ($workerExitCode -ne 0) {
            $details = ($workerOutput | Out-String).Trim()
            throw ("PSScriptAnalyzer実行に失敗しました: {0}{1}{2}" -f $path,[Environment]::NewLine,$details)
        }

        $jsonText = ($workerOutput | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
        if ([string]::IsNullOrWhiteSpace($jsonText)) {
            throw ("PSScriptAnalyzerの結果が空です: {0}" -f $path)
        }
        if ($jsonText.Trim() -ne "[]") {
            $findings = @(ConvertFrom-Json -InputObject $jsonText)
            foreach ($finding in $findings) {
                $null = $analyzerResults.Add($finding)
            }
        }
    }
    if ($analyzerResults.Count -gt 0) {
        $analyzerResults | Format-Table -AutoSize
        throw ("PSScriptAnalyzerで {0} 件の指摘が見つかりました。" -f $analyzerResults.Count)
    }
Write-Output "[PASS] PSScriptAnalyzer: 指摘なし（Windows PowerShell 5.1のファイル別プロセス実行）"

Write-Output ""
Write-Output "===== 更新機能の隔離テスト ====="
if (-not (Test-Path -LiteralPath $windowsPowerShellExe -PathType Leaf)) {
    throw "Windows PowerShell 5.1実行ファイルが見つかりません: $windowsPowerShellExe"
}

$results = New-Object System.Collections.Generic.List[object]
foreach ($testPath in $testPaths) {
    $testName = Split-Path -Leaf $testPath
    Write-Output ""
    Write-Output ("--- {0} ---" -f $testName)
    & $windowsPowerShellExe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $testPath
    $exitCode = $LASTEXITCODE
    $passed = ($exitCode -eq 0)
    $resultLabel = if ($passed) { "PASS" } else { "FAIL" }
    $null = $results.Add([pscustomobject]@{
        Test = $testName
        Result = $resultLabel
        ExitCode = $exitCode
    })
    if (-not $passed) {
        Write-Output ("[FAIL] {0}: ExitCode={1}" -f $testName,$exitCode)
    } else {
        Write-Output ("[PASS] {0}" -f $testName)
    }
}

Write-Output ""
Write-Output "===== 一括検証結果 ====="
$results | Format-Table -AutoSize
$failed = @($results | Where-Object { $_.Result -ne "PASS" })
if ($failed.Count -gt 0) {
    throw ("更新機能の隔離テストに失敗しました: {0}/{1}" -f $failed.Count,$results.Count)
}
Write-Output ("[PASS] Parser / Analyzer / 更新機能テスト {0} 項目が完了しました。" -f $results.Count)
Write-Output "[INFO] 実Updaterの置換・終了・再起動は隔離Runtime内のテストアプリで検証しました。製品GUI・実端末・リモートPC操作は行っていません。"
