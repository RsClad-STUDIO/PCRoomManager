#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$ReleaseApiUrl = "http://127.0.0.1:8080/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest",
    [string]$ComposeFile = "tests\\mock-release\\compose.yaml",
    [int]$StartupTimeoutSeconds = 30
)

$ErrorActionPreference = "Stop"
$InformationPreference = "Continue"
$repoRoot = Split-Path -Parent $PSScriptRoot
$appPath = Join-Path $repoRoot "PCRoomManager.ps1"
$composePath = [IO.Path]::GetFullPath((Join-Path $repoRoot $ComposeFile))
$apiUri = [Uri]$ReleaseApiUrl

if ($apiUri.Scheme -ne "http" -or $apiUri.Host -notin @("127.0.0.1", "localhost") -or $apiUri.Port -ne 8080 -or $apiUri.AbsolutePath -ne "/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest") {
    throw "安全確認: Release API URLはローカル疑似サーバーの8080番ポートに限定しています。"
}
if (-not (Test-Path -LiteralPath $appPath -PathType Leaf)) { throw "PCRoomManager.ps1 が見つかりません: $appPath" }
if (-not (Test-Path -LiteralPath $composePath -PathType Leaf)) { throw "Docker Composeファイルが見つかりません: $composePath" }
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw "docker コマンドが見つかりません。" }

function Invoke-EmbeddedUpdateCheck {
    param([Parameter(Mandatory=$true)][string]$ScriptText,[Parameter(Mandatory=$true)][hashtable]$Argument)
    $runspace = $null
    $powerShell = $null
    try {
        $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $runspace.ApartmentState = [System.Threading.ApartmentState]::MTA
        $runspace.Open()
        $powerShell = [PowerShell]::Create()
        $powerShell.Runspace = $runspace
        [void]$powerShell.AddScript($ScriptText).AddArgument($Argument)
        $output = $powerShell.Invoke()
        if ($powerShell.Streams.Error.Count -gt 0) {
            $errors = ($powerShell.Streams.Error | ForEach-Object { $_.ToString() }) -join "; "
            throw "更新確認Runspaceでエラーが発生しました: $errors"
        }
        if ($output.Count -eq 0) { throw "更新確認Runspaceから結果を取得できませんでした。" }
        return $output[$output.Count - 1]
    } finally {
        if ($powerShell) { try { $powerShell.Dispose() } catch { $null = $_ } }
        if ($runspace) { try { $runspace.Close(); $runspace.Dispose() } catch { $null = $_ } }
    }
}

function Invoke-MockScenario {
    param(
        [Parameter(Mandatory=$true)][string]$Scenario,
        [int]$TimeoutSeconds = 30
    )
    $env:MOCK_SCENARIO = $Scenario
    Write-Information -MessageData "[INFO] 疑似APIを $Scenario に切り替えます。"
    & docker compose -f $composePath up -d --build --force-recreate
    if ($LASTEXITCODE -ne 0) { throw "Docker Compose起動に失敗しました (scenario=$Scenario / exit=$LASTEXITCODE)" }

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $lastHealthError = $null
    do {
        Start-Sleep -Milliseconds 500
        try {
            $health = Invoke-RestMethod -Uri "http://127.0.0.1:8080/healthz" -TimeoutSec 2
            if ($health.status -eq "ok" -and $health.scenario -eq $Scenario) { return }
        } catch {
            $lastHealthError = $_.Exception.Message
        }
    } while ([DateTime]::UtcNow -lt $deadline)
    $detail = if ($lastHealthError) { "; 最終エラー=$lastHealthError" } else { "" }
    throw "疑似APIの起動確認がタイムアウトしました (expected=$Scenario)$detail"
}

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($appPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "PCRoomManager.ps1 のParserエラー: $($parseErrors[0].Message)" }
$assignments = $ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
    $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
    $node.Left.VariablePath.UserPath -eq "checkScript"
}, $true)
if ($assignments.Count -ne 1) { throw "アプリ内のcheckScript代入文を一意に取得できません: $($assignments.Count) 件" }
$stringNodes = @($assignments[0].Right.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
}, $true))
if ($stringNodes.Count -ne 1) { throw "アプリ内のcheckScript here-stringを一意に取得できません: $($stringNodes.Count) 件" }
$checkScript = $stringNodes[0].Value

# 現在の疑似API状態を記録し、テスト後に元へ戻す。
$originalHealth = Invoke-RestMethod -Uri "http://127.0.0.1:8080/healthz" -TimeoutSec 5
if ($originalHealth.status -ne "ok" -or -not $originalHealth.scenario) { throw "既存の疑似API状態を確認できません。" }
$hadScenarioEnv = Test-Path Env:MOCK_SCENARIO
$originalScenarioEnv = $env:MOCK_SCENARIO
$hadVersionEnv = Test-Path Env:MOCK_VERSION
$originalVersionEnv = $env:MOCK_VERSION
$env:MOCK_VERSION = "0.0.1"
$results = New-Object System.Collections.Generic.List[object]
$cases = @(
    @{ Name="normal"; Expected="Available"; Stage="更新アセット確認" },
    @{ Name="invalid-json"; Expected="Error"; Stage="JSON解析" },
    @{ Name="invalid-tag"; Expected="Error"; Stage="JSON解析" },
    @{ Name="missing-assets"; Expected="Error"; Stage="更新アセット確認" },
    @{ Name="no-update"; Expected="NoUpdate"; Stage="バージョン判定" },
    @{ Name="api-delay"; Expected="Timeout"; Stage="APIへの接続" }
)

try {
    foreach ($case in $cases) {
        try {
            Invoke-MockScenario -Scenario $case.Name -TimeoutSeconds $StartupTimeoutSeconds
            Write-Information -MessageData "[INFO] アプリ本体と同じ更新確認スクリプトを専用Runspaceで実行します。"
            $result = Invoke-EmbeddedUpdateCheck -ScriptText $checkScript -Argument @{
                ReleaseApiUrl = $ReleaseApiUrl
                CurrentVersion = "0.0.0-dev"
            }

            $passed = $false
            $detail = ""
            switch ($case.Expected) {
                "Available" {
                    $passed = ($result.Available -eq $true -and -not $result.Error -and $result.Version -eq "0.0.1" -and
                        $result.ZipUrl -like "http://127.0.0.1:8080/assets/*" -and $result.HashUrl -like "http://127.0.0.1:8080/assets/*")
                    $detail = "Available=$($result.Available); Version=$($result.Version); HTTP=$($result.HttpStatusCode); Assets=$([bool]$result.ZipUrl -and [bool]$result.HashUrl)"
                }
                "Error" {
                    $passed = ($result.Available -eq $false -and [bool]$result.Error -and $result.Stage -eq $case.Stage)
                    $detail = "Error=$($result.Error); Stage=$($result.Stage)"
                }
                "NoUpdate" {
                    $passed = ($result.Available -eq $false -and -not $result.Error -and $result.Version -eq "0.0.0")
                    $detail = "Available=$($result.Available); Version=$($result.Version); Stage=$($case.Stage)"
                }
                "Timeout" {
                    $passed = ($result.Available -eq $false -and [bool]$result.Error -and $result.Stage -eq $case.Stage)
                    $detail = "Error=$($result.Error); Stage=$($result.Stage)"
                }
            }

            if ($passed) {
                Write-Information -MessageData "[PASS] $($case.Name): $detail"
                $results.Add([pscustomobject]@{ Scenario=$case.Name; Result="PASS"; Detail=$detail })
            } else {
                Write-Information -MessageData "[FAIL] $($case.Name): 期待値と一致しません。$detail"
                $results.Add([pscustomobject]@{ Scenario=$case.Name; Result="FAIL"; Detail=$detail })
            }
        } catch {
            $detail = $_.Exception.Message
            Write-Information -MessageData "[FAIL] $($case.Name): $detail"
            $results.Add([pscustomobject]@{ Scenario=$case.Name; Result="FAIL"; Detail=$detail })
        }
    }
} finally {
    try {
        Write-Information -MessageData "[INFO] 疑似APIを元のシナリオ $($originalHealth.scenario) に戻します。"
        $env:MOCK_VERSION = [string]$originalHealth.version
        Invoke-MockScenario -Scenario ([string]$originalHealth.scenario) -TimeoutSeconds $StartupTimeoutSeconds
    } catch {
        Write-Warning "疑似APIの元状態への復元に失敗しました: $($_.Exception.Message)"
    }
    if ($hadScenarioEnv) { $env:MOCK_SCENARIO = $originalScenarioEnv }
    else { Remove-Item Env:MOCK_SCENARIO -ErrorAction SilentlyContinue }
    if ($hadVersionEnv) { $env:MOCK_VERSION = $originalVersionEnv }
    else { Remove-Item Env:MOCK_VERSION -ErrorAction SilentlyContinue }
}

Write-Information -MessageData ""
Write-Information -MessageData "===== 更新確認APIシナリオテスト結果 ====="
$results | Format-Table -AutoSize
$failed = @($results | Where-Object { $_.Result -ne "PASS" })
Write-Information -MessageData ("結果: {0} PASS / {1} FAIL" -f ($results.Count - $failed.Count), $failed.Count)
if ($failed.Count -gt 0) { throw "一括テストに失敗したシナリオがあります。" }
Write-Information -MessageData "[PASS] 5シナリオすべて成功。ダウンロードRunspace・Updaterは起動していません。"
