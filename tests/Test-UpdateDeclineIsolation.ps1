#requires -Version 5.1
$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$appSource = Join-Path $repoRoot "PCRoomManager.ps1"
$updaterSource = Join-Path $repoRoot "Update-Application.ps1"
$mockRoot = Join-Path $PSScriptRoot "mock-release"

if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -lt 1) {
    throw "Windows PowerShell 5.1で実行してください。"
}
foreach ($path in @($appSource,$updaterSource,(Join-Path $mockRoot "compose.yaml"),(Join-Path $mockRoot "Dockerfile"),(Join-Path $mockRoot "server.py"))) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "必要なファイルが見つかりません: $path" }
}
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw "docker コマンドが見つかりません。" }

. (Join-Path $PSScriptRoot 'InstanceMutex.TestHelpers.ps1')
$existingMutexName = Get-PCRoomManagerInstanceMutexNameFromSource -AppScriptPath $appSource
$existingMutex = $null
try {
    $existingMutex = [System.Threading.Mutex]::OpenExisting($existingMutexName)
} catch [System.Threading.WaitHandleCannotBeOpenedException] {
    Write-Verbose "既存のPCRoomManager Mutexはありません。"
}
if ($existingMutex) {
    $existingMutex.Dispose()
    throw "PCRoomManagerが起動しています。通常終了してから実行してください。"
}

$portProbe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback,0)
try {
    $portProbe.Start()
    $mockPort = ([System.Net.IPEndPoint]$portProbe.LocalEndpoint).Port
} finally {
    $portProbe.Stop()
}
if ($mockPort -lt 1) { throw "疑似Release API用の空きポートを取得できませんでした。" }

$dockerVersion = & docker compose version 2>&1
if ($LASTEXITCODE -ne 0) { throw "Docker Compose v2を利用できません: $dockerVersion" }
$dockerInfo = & docker info --format '{{.ServerVersion}}' 2>&1
if ($LASTEXITCODE -ne 0) { throw "Docker Engineに接続できません: $dockerInfo" }

$testId = [guid]::NewGuid().ToString("N")
$projectName = "pcrm-decline-" + $testId.Substring(0,12)
$containerName = "pcrm-decline-" + $testId.Substring(0,12)
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-Decline-" + $testId)
$appRoot = Join-Path $tempRoot "app"
$distRoot = Join-Path $tempRoot "dist"
$composeFile = Join-Path $tempRoot "compose.decline.yaml"
$targetScript = Join-Path $appRoot "PCRoomManager.ps1"
$updaterPath = Join-Path $appRoot "Update-Application.ps1"
$logPath = Join-Path (Join-Path $tempRoot "Logs") "PCRoomManager.log"
$apiUrl = "http://127.0.0.1:$mockPort/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest"
$powershellExe = Join-Path $PSHOME "powershell.exe"
$composeStarted = $false
$appProcess = $null
$testPassed = $false
$pcListPath = Join-Path $appRoot "pc_list.json"
$configPath = Join-Path $appRoot "config.json"

function Write-TestHost {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification='対話型E2Eテストの進捗と判定結果をホストへ色付き表示するために使用します。')]
    param(
        [Parameter(Position=0)][AllowNull()][AllowEmptyString()][object]$Object,
        [System.ConsoleColor]$ForegroundColor
    )
    if ($PSBoundParameters.ContainsKey('ForegroundColor')) {
        Write-Host $Object -ForegroundColor $ForegroundColor
    } else {
        Write-Host $Object
    }
}

function Invoke-TestCompose {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='一意のComposeプロジェクト名と一時Composeファイルに限定した隔離テスト環境の操作です。')]
    param([string[]]$Arguments)
    & docker compose --project-name $projectName --file $composeFile @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "専用Docker Composeの実行に失敗しました: $($Arguments -join ' ') (ExitCode=$LASTEXITCODE)"
    }
}

function Wait-TestApi {
    $deadline = [DateTime]::UtcNow.AddSeconds(45)
    $lastError = $null
    do {
        Start-Sleep -Milliseconds 500
        try {
            $health = Invoke-RestMethod -Uri "http://127.0.0.1:$mockPort/healthz" -TimeoutSec 2
            if ($health.status -eq "ok" -and $health.scenario -eq "normal" -and $health.version -eq "0.0.1") {
                return
            }
        } catch {
            $lastError = $_.Exception.Message
        }
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "疑似Release APIの起動確認に失敗しました: $lastError"
}

try {
    Write-TestHost "=== PCRoomManager 更新拒否・隔離E2Eテスト ===" -ForegroundColor Cyan
    Write-TestHost "更新確認ダイアログで「いいえ」を選択し、旧版アプリが継続することを確認します。"
    Write-TestHost "本番アプリ・本番設定・本番dist・GitHub Releaseは変更しません。"
    Write-TestHost "実PC操作ボタンは押さないでください。"
    Write-TestHost ""

    [void](New-Item -ItemType Directory -Path $appRoot -Force)
    [void](New-Item -ItemType Directory -Path $distRoot -Force)

    $testPcList = @(
        [ordered]@{ Name="E2E-DECLINE-TEST-01"; IP="192.0.2.20"; MAC="00-00-00-00-00-00"; X=20; Y=110 },
        [ordered]@{ Name="E2E-DECLINE-TEST-02"; IP="192.0.2.21"; MAC="00-00-00-00-00-00"; X=138; Y=110 }
    )
    [IO.File]::WriteAllText($pcListPath,(ConvertTo-Json -InputObject $testPcList -Depth 4),(New-Object Text.UTF8Encoding($false)))
    $testConfig = [ordered]@{ ProtectEnabled=$false; TeacherPCs=@(); WindowWidth=1100; WindowHeight=780 }
    [IO.File]::WriteAllText($configPath,(ConvertTo-Json -InputObject $testConfig -Depth 4),(New-Object Text.UTF8Encoding($false)))
    $pcListHashBefore = (Get-FileHash -LiteralPath $pcListPath -Algorithm SHA256).Hash
    $configHashBefore = (Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash

    $sourceText = [IO.File]::ReadAllText($appSource,[Text.Encoding]::UTF8)
    $urlPattern = '(?m)^(\s*RELEASE_API_URL\s*=\s*)"https://api\.github\.com/repos/RsClad-STUDIO/PCRoomManager/releases/latest"'
    if ([regex]::Matches($sourceText,$urlPattern).Count -ne 1) {
        throw "RELEASE_API_URLを一意に特定できません。安全のため中止します。"
    }
    $testAppText = [regex]::Replace($sourceText,$urlPattern,('$1"' + $apiUrl + '"'))
    [IO.File]::WriteAllText($targetScript,$testAppText,(New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $updaterSource -Destination $updaterPath

    $buildContext = $mockRoot.Replace('\','/')
    $dataPath = $distRoot.Replace('\','/')
    $composeLines = @(
        "services:"
        "  mock-release:"
        "    build:"
        ('      context: "' + $buildContext + '"')
        "      dockerfile: Dockerfile"
        ('    container_name: ' + $containerName)
        "    ports:"
        ('      - "127.0.0.1:' + $mockPort + ':' + $mockPort + '"')
        "    environment:"
        '      MOCK_VERSION: "0.0.1"'
        '      MOCK_SCENARIO: "normal"'
        ('      MOCK_PORT: "' + $mockPort + '"')
        "    volumes:"
        ('      - "' + $dataPath + ':/data:ro"')
        '    restart: "no"'
    )
    [IO.File]::WriteAllText($composeFile,($composeLines -join [Environment]::NewLine),(New-Object Text.UTF8Encoding($false)))

    $composeStarted = $true
    Invoke-TestCompose -Arguments @("up","-d","--build")
    Wait-TestApi
    $releaseApi = Invoke-RestMethod -Uri $apiUrl -TimeoutSec 5
    if ([string]$releaseApi.tag_name -ne "v0.0.1" -or @($releaseApi.assets).Count -lt 2) {
        throw "疑似Release APIの更新情報が想定と一致しません。"
    }
    Write-TestHost "[PASS] Docker疑似Release APIが更新あり（0.0.1）を返しました。" -ForegroundColor Green

    $appHashBefore = (Get-FileHash -LiteralPath $targetScript -Algorithm SHA256).Hash
    $appProcess = Start-Process -FilePath $powershellExe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $targetScript) -PassThru

    Write-TestHost ""
    Write-TestHost "更新確認ダイアログが表示されたら、必ず「いいえ(N)」を選択してください。" -ForegroundColor Yellow
    Write-TestHost "「はい」は選択しないでください。今回はダウンロード・Updater起動を行いません。"
    $answer = Read-Host "「いいえ」を選択してダイアログが閉じた後、NO と入力してください"
    if ($answer -cne "NO") { throw "ユーザーによる「いいえ」選択の確認入力がNOではありません。" }

    $appProcess.Refresh()
    if ($appProcess.HasExited) { throw "更新拒否後にアプリが終了しています。旧版継続に失敗しました。" }
    if (-not (Test-Path -LiteralPath $logPath -PathType Leaf)) { throw "アプリログが見つかりません: $logPath" }
    $logText = [IO.File]::ReadAllText($logPath)
    $availableLog = "オンライン更新確認完了: 更新あり (現在: 0.0.0-dev, 最新: 0.0.1, HTTP: 200)"
    $declinedLog = "ユーザーが更新を拒否しました。現在のバージョンを継続します。"
    if (-not $logText.Contains($availableLog)) { throw "更新ありを検出したログがありません。" }
    if (-not $logText.Contains($declinedLog)) { throw "更新拒否を記録したログがありません。" }
    if ($logText.Contains("更新処理を別プロセスへ引き継ぎました")) { throw "更新拒否後にUpdaterへの引き継ぎログが存在します。" }
    if ($logText.Contains("更新ダウンロードを開始")) { throw "更新拒否後にダウンロード開始ログが存在します。" }

    if ((Get-FileHash -LiteralPath $targetScript -Algorithm SHA256).Hash -ne $appHashBefore) {
        throw "更新拒否後にアプリ本体が変更されています。"
    }
    if ((Get-FileHash -LiteralPath $pcListPath -Algorithm SHA256).Hash -ne $pcListHashBefore) {
        throw "更新拒否後にpc_list.jsonが変更されています。"
    }
    if ((Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash -ne $configHashBefore) {
        throw "更新拒否後にconfig.jsonが変更されています。"
    }
    if (Test-Path -LiteralPath ($targetScript + ".previous")) {
        throw "更新拒否後に.previousが作成されています。"
    }

    $updaterProcesses = @(
        Get-CimInstance -ClassName Win32_Process -ErrorAction Stop |
        Where-Object {
            $_.CommandLine -and
            $_.CommandLine -match '(?i)Update-Application\.ps1'
        }
    )
    if ($updaterProcesses.Count -gt 0) { throw "更新拒否後にUpdaterプロセスが起動しています。" }

    $mockLogs = & docker compose --project-name $projectName --file $composeFile logs --no-color mock-release 2>&1
    if ($LASTEXITCODE -ne 0) { throw "疑似Release APIのアクセスログを取得できませんでした。" }
    if (($mockLogs -join [Environment]::NewLine) -match 'GET /assets/') {
        throw "更新拒否後にReleaseアセットへのダウンロード要求が発生しています。"
    }

    Write-TestHost "[PASS] 更新確認ダイアログで「いいえ」を選択しました。" -ForegroundColor Green
    Write-TestHost "[PASS] 旧版アプリは終了せず、そのまま継続しています。" -ForegroundColor Green
    Write-TestHost "[PASS] 更新拒否ログを確認しました。" -ForegroundColor Green
    Write-TestHost "[PASS] ZIP/SHA-256アセットのダウンロード要求はありません。" -ForegroundColor Green
    Write-TestHost "[PASS] Updaterプロセス・引き継ぎ・.previous作成はありません。" -ForegroundColor Green
    Write-TestHost "[PASS] アプリ本体・config.json・pc_list.jsonは変更されていません。" -ForegroundColor Green
    Write-TestHost ""
    Write-TestHost "ここでテスト用アプリのメイン画面が通常どおり操作可能なことを確認してください。"
    Write-TestHost "実PC操作ボタンは押さず、テスト用アプリを通常終了してください。" -ForegroundColor Yellow
    [void](Read-Host "テスト用アプリを通常終了してからEnterを押してください")

    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        Start-Sleep -Milliseconds 500
        $appProcess.Refresh()
    } while (-not $appProcess.HasExited -and [DateTime]::UtcNow -lt $deadline)
    if (-not $appProcess.HasExited) { throw "テスト用アプリが30秒以内に終了しませんでした。PID=$($appProcess.Id)" }

    $testPassed = $true
    Write-TestHost "[PASS] 更新拒否後の旧版アプリを通常終了しました。" -ForegroundColor Green
}
catch {
    Write-TestHost ("[FAIL] " + $_.Exception.Message) -ForegroundColor Red
}
finally {
    if ($composeStarted) {
        try { Invoke-TestCompose -Arguments @("down","--remove-orphans") }
        catch { Write-Warning "今回作成した疑似Release APIコンテナの停止に失敗しました: $($_.Exception.Message)" }
    }
    Write-TestHost ""
    Write-TestHost "診断・結果確認用の隔離フォルダーを保持しています:" -ForegroundColor Yellow
    Write-TestHost $tempRoot
    Write-TestHost "本番アプリ・本番設定・本番distは変更していません。"
}

if (-not $testPassed) { exit 1 }
Write-TestHost ""
Write-TestHost "更新拒否・隔離E2Eテスト完了。" -ForegroundColor Green
exit 0
