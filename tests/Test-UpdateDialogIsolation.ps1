#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$ReleaseApiUrl = "http://127.0.0.1:8080/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest",
    [int]$StartupTimeoutSeconds = 30
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$appSource = Join-Path $repoRoot "PCRoomManager.ps1"
$updaterSource = Join-Path $repoRoot "Update-Application.ps1"
$composePath = Join-Path $PSScriptRoot "mock-release\compose.yaml"
$apiUri = [Uri]$ReleaseApiUrl

if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -lt 1) {
    throw "Windows PowerShell 5.1で実行してください。"
}
if ($apiUri.Scheme -ne "http" -or $apiUri.Host -ne "127.0.0.1" -or $apiUri.Port -ne 8080 -or $apiUri.AbsolutePath -ne "/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest") {
    throw "安全確認: Release API URLは127.0.0.1:8080の疑似サーバーに限定しています。"
}
foreach ($path in @($appSource,$updaterSource,$composePath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "必要なファイルが見つかりません: $path" }
}
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw "docker コマンドが見つかりません。" }

# 既存アプリがある場合はテストを開始しない。
. (Join-Path $PSScriptRoot 'InstanceMutex.TestHelpers.ps1')
$existingMutexName = Get-PCRoomManagerInstanceMutexNameFromSource -AppScriptPath $appSource
$existingInstanceMutex = $null
try { $existingInstanceMutex = [System.Threading.Mutex]::OpenExisting($existingMutexName) } catch { }
if ($existingInstanceMutex) {
    $existingInstanceMutex.Dispose()
    throw "PCRoomManagerが起動しています。既存アプリを通常終了してから実行してください。"
}

function Invoke-MockCompose {
    param([string[]]$Arguments)
    & docker compose -f $composePath @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Docker Composeに失敗しました: $($Arguments -join ' ') (ExitCode=$LASTEXITCODE)" }
}

function Wait-MockApi {
    param([string]$ExpectedScenario,[string]$ExpectedVersion)
    $deadline = [DateTime]::UtcNow.AddSeconds($StartupTimeoutSeconds)
    $lastError = $null
    do {
        Start-Sleep -Milliseconds 500
        try {
            $health = Invoke-RestMethod -Uri "http://127.0.0.1:8080/healthz" -TimeoutSec 2
            if ($health.status -eq "ok" -and $health.scenario -eq $ExpectedScenario -and $health.version -eq $ExpectedVersion) {
                return $health
            }
        } catch { $lastError = $_.Exception.Message }
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "疑似Release APIの起動確認に失敗しました。scenario=$ExpectedScenario version=$ExpectedVersion error=$lastError"
}

$mockWasRunning = $false
$mockContainerExisted = $false
$originalScenario = $null
$originalVersion = $null
$hadScenarioEnv = Test-Path Env:MOCK_SCENARIO
$originalScenarioEnv = $env:MOCK_SCENARIO
$hadVersionEnv = Test-Path Env:MOCK_VERSION
$originalVersionEnv = $env:MOCK_VERSION
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-Dialog-" + [guid]::NewGuid().ToString("N"))
$appRoot = Join-Path $tempRoot "PCRoomManager"
$targetScript = Join-Path $appRoot "PCRoomManager.ps1"
$appProcess = $null
$preserveTempRoot = $false
$testPassed = $false

try {
    $allContainers = @(& docker compose -f $composePath ps -a -q)
    if ($LASTEXITCODE -ne 0) { throw "Docker Composeのコンテナ状態を確認できません。" }
    $mockContainerExisted = ($allContainers.Count -gt 0)
    $running = @(& docker compose -f $composePath ps --status running -q)
    if ($LASTEXITCODE -ne 0) { throw "Docker Composeの稼働状態を確認できません。" }
    $containerIsRunning = ($running.Count -gt 0)
    if ($mockContainerExisted -and -not $containerIsRunning) {
        throw "既存の疑似APIコンテナが停止状態です。既存コンテナを変更しないため、起動せずに中止しました。"
    }
    if ($containerIsRunning) {
        $originalHealth = Invoke-RestMethod -Uri "http://127.0.0.1:8080/healthz" -TimeoutSec 5
        if ($originalHealth.status -ne "ok") { throw "既存の疑似API状態を確認できません。" }
        $originalScenario = [string]$originalHealth.scenario
        $originalVersion = [string]$originalHealth.version
        $mockWasRunning = $true
    }

    # compose.yamlの読み取り専用distマウント先を用意する。配布物は作成・変更しない。
    [void](New-Item -ItemType Directory -Path (Join-Path $repoRoot "dist") -Force)
    $env:MOCK_SCENARIO = "normal"
    $env:MOCK_VERSION = "0.0.1"
    Invoke-MockCompose -Arguments @("up","-d","--build","--force-recreate")
    [void](Wait-MockApi -ExpectedScenario "normal" -ExpectedVersion "0.0.1")

    [void](New-Item -ItemType Directory -Path $appRoot -Force)
    $testPcList = @(
        [ordered]@{ Name="UPDATE-DIALOG-TEST-01"; IP="192.0.2.10"; MAC="00-00-00-00-00-00"; X=20; Y=110 },
        [ordered]@{ Name="UPDATE-DIALOG-TEST-02"; IP="192.0.2.11"; MAC="00-00-00-00-00-00"; X=138; Y=110 }
    )
    [IO.File]::WriteAllText((Join-Path $appRoot "pc_list.json"),(ConvertTo-Json -InputObject $testPcList -Depth 4),(New-Object Text.UTF8Encoding($false)))
    $testConfig = [ordered]@{ ProtectEnabled=$false; TeacherPCs=@(); WindowWidth=1100; WindowHeight=780 }
    [IO.File]::WriteAllText((Join-Path $appRoot "config.json"),(ConvertTo-Json -InputObject $testConfig -Depth 4),(New-Object Text.UTF8Encoding($false)))

    $appText = [IO.File]::ReadAllText($appSource,[Text.Encoding]::UTF8)
    $urlPattern = '(?m)^(\s*RELEASE_API_URL\s*=\s*)"https://api\.github\.com/repos/RsClad-STUDIO/PCRoomManager/releases/latest"'
    $urlMatches = [regex]::Matches($appText,$urlPattern)
    if ($urlMatches.Count -ne 1) { throw "RELEASE_API_URLの定義を一意に特定できません。隔離アプリを作成せず中止します。" }
    $appText = [regex]::Replace($appText,$urlPattern,('$1"' + $ReleaseApiUrl + '"'))
    [IO.File]::WriteAllText($targetScript,$appText,(New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $updaterSource -Destination (Join-Path $appRoot "Update-Application.ps1")

    $logPath = Join-Path (Join-Path $appRoot "Logs") "PCRoomManager.log"
    $powershellExe = Join-Path $PSHOME "powershell.exe"
    $quotedScript = '"' + $targetScript.Replace('"','\"') + '"'
    $appProcess = Start-Process -FilePath $powershellExe -ArgumentList @("-NoProfile","-ExecutionPolicy","Bypass","-File",$quotedScript) -PassThru

    Write-Host "=== 更新確認ダイアログ 隔離テスト ===" -ForegroundColor Cyan
    Write-Host "テスト用アプリ: $appRoot"
    Write-Host "Release API: $ReleaseApiUrl"
    Write-Host "比較バージョン: 現在 0.0.0-dev / 疑似Release 0.0.1"
    Write-Host "テスト用座席: UPDATE-DIALOG-TEST-01 / UPDATE-DIALOG-TEST-02"
    Write-Host ""
    Write-Host "新しいバージョンの更新確認ダイアログが表示されたら、内容を確認して必ず「いいえ」を選択してください。" -ForegroundColor Yellow
    Write-Host "「はい」を選ぶとテスト用アセットのダウンロードへ進みます。Updaterは起動しませんが、今回は実行しないでください。"
    Write-Host ""
    $dialogAnswer = Read-Host "更新確認ダイアログは表示されましたか？ (Y=表示 / N=未表示)"
    [void](Read-Host "テスト用アプリを通常の方法で閉じてからEnterを押してください")

    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        Start-Sleep -Milliseconds 500
        $appProcess.Refresh()
    } while (-not $appProcess.HasExited -and [DateTime]::UtcNow -lt $deadline)
    if (-not $appProcess.HasExited) {
        $preserveTempRoot = $true
        throw "テスト用アプリが終了していません。隔離フォルダーを保持します。PID=$($appProcess.Id)"
    }

    $logText = if (Test-Path -LiteralPath $logPath -PathType Leaf) { [IO.File]::ReadAllText($logPath) } else { "" }
    $expectedLog = "オンライン更新確認完了: 更新あり (現在: 0.0.0-dev, 最新: 0.0.1, HTTP: 200)"
    $apiDetected = $logText.Contains($expectedLog)
    if ($dialogAnswer -notmatch '^(?i:Y|YES)$') {
        $preserveTempRoot = $true
        throw "更新確認ダイアログの表示を確認できませんでした。隔離フォルダーとログを保持します。"
    }
    if (-not $apiDetected) {
        $preserveTempRoot = $true
        throw "画面回答は表示ありですが、更新ありを示すログがありません。隔離フォルダーとログを保持します。"
    }

    Write-Host "[PASS] 疑似Release APIから新バージョンを検出しました。" -ForegroundColor Green
    Write-Host "[PASS] 更新確認ダイアログの表示をユーザーが確認しました。" -ForegroundColor Green
    Write-Host "[PASS] テスト用アプリを通常終了しました。" -ForegroundColor Green
    Write-Host "[INFO] 「いいえ」を選択したため、ダウンロード・Updater・アプリ置換は実行していません。"
    $testPassed = $true
}
catch {
    Write-Host ("[FAIL] " + $_.Exception.Message) -ForegroundColor Red
    if (-not $preserveTempRoot) { $preserveTempRoot = $true }
}
finally {
    if ($mockWasRunning) {
        try {
            $env:MOCK_SCENARIO = $originalScenario
            $env:MOCK_VERSION = $originalVersion
            Invoke-MockCompose -Arguments @("up","-d","--build","--force-recreate")
            [void](Wait-MockApi -ExpectedScenario $originalScenario -ExpectedVersion $originalVersion)
        } catch { Write-Warning "疑似APIの元状態への復元に失敗しました: $($_.Exception.Message)" }
    } elseif (-not $mockContainerExisted) {
        try { Invoke-MockCompose -Arguments @("down") } catch { Write-Warning "テスト用Dockerコンテナの停止に失敗しました: $($_.Exception.Message)" }
    }
    if ($hadScenarioEnv) { $env:MOCK_SCENARIO = $originalScenarioEnv } else { Remove-Item Env:MOCK_SCENARIO -ErrorAction SilentlyContinue }
    if ($hadVersionEnv) { $env:MOCK_VERSION = $originalVersionEnv } else { Remove-Item Env:MOCK_VERSION -ErrorAction SilentlyContinue }

    if ($preserveTempRoot) {
        Write-Host "診断用の隔離フォルダーを保持しています: $tempRoot" -ForegroundColor Yellow
    } elseif (Test-Path -LiteralPath $tempRoot -PathType Container) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if (-not $testPassed) { exit 1 }
Write-Host "更新確認ダイアログの隔離テスト完了。" -ForegroundColor Green
exit 0
