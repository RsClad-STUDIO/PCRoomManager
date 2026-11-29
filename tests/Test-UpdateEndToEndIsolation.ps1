#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(30,300)]
    [int]$StartupTimeoutSeconds = 120
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$appSource = Join-Path $repoRoot "PCRoomManager.ps1"
$updaterSource = Join-Path $repoRoot "Update-Application.ps1"
$mockRoot = Join-Path $PSScriptRoot "mock-release"
$version = "0.0.1"
$apiUrl = $null

if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -lt 1) {
    throw "Windows PowerShell 5.1で実行してください。"
}
foreach ($path in @($appSource,$updaterSource,(Join-Path $mockRoot "compose.yaml"),(Join-Path $mockRoot "Dockerfile"),(Join-Path $mockRoot "server.py"))) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "必要なファイルが見つかりません: $path" }
}
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw "docker コマンドが見つかりません。" }

# Write-TestHostは対話型テストの進捗・結果を色付きで表示するために使用する。
function Write-TestHost {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification='対話型E2Eテストの進捗と判定結果をホストへ色付き表示するため、Write-TestHostを意図的に使用します。')]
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

$existingMutex = $null
try {
    $existingMutex = [System.Threading.Mutex]::OpenExisting("Local\PCRoomManager.Instance")
} catch [System.Threading.WaitHandleCannotBeOpenedException] {
    # 既存Mutexがない状態は、アプリが起動していない正常な状態。
    Write-Verbose "既存のPCRoomManager Mutexはありません。テストを続行します。"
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
$apiUrl = "http://127.0.0.1:$mockPort/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest"

$dockerVersion = & docker compose version 2>&1
if ($LASTEXITCODE -ne 0) { throw "Docker Compose v2を利用できません: $dockerVersion" }
$dockerInfo = & docker info --format '{{.ServerVersion}}' 2>&1
if ($LASTEXITCODE -ne 0) { throw "Docker Engineに接続できません: $dockerInfo" }

$testId = [guid]::NewGuid().ToString("N")
$projectName = "pcrm-e2e-" + $testId.Substring(0,12)
$containerName = "pcrm-e2e-" + $testId.Substring(0,12)
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-E2E-" + $testId)
$appRoot = Join-Path $tempRoot "app"
$packageRoot = Join-Path $tempRoot "package"
$distRoot = Join-Path $tempRoot "dist"
$composeFile = Join-Path $tempRoot "compose.e2e.yaml"
$targetScript = Join-Path $appRoot "PCRoomManager.ps1"
$zipName = "PCRoomManager-v$version.zip"
$zipPath = Join-Path $distRoot $zipName
$checksumPath = "$zipPath.sha256"
$logPath = Join-Path (Join-Path $tempRoot "Logs") "PCRoomManager.log"
$powershellExe = Join-Path $PSHOME "powershell.exe"
$composeStarted = $false
$oldAppProcess = $null
$newAppProcessId = 0
$testPassed = $false

function Invoke-TestCompose {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='隔離テスト専用のDocker Compose操作です。固有のComposeプロジェクト名と一時Composeファイルに対象を限定します。')]
    param([string[]]$Arguments)
    & docker compose -p $projectName -f $composeFile @Arguments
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
            if ($health.status -eq "ok" -and $health.scenario -eq "normal" -and $health.version -eq $version) {
                return
            }
        } catch { $lastError = $_.Exception.Message }
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "疑似Release APIの起動確認に失敗しました: $lastError"
}

function Get-IsolatedAppProcess {
    # UpdaterログのPIDが短時間で終了・再利用された場合に備え、
    # 隔離先スクリプトを実行しているPowerShellプロセスをコマンドラインで照合する。
    $escapedTarget = [string]$targetScript
    $processes = Get-CimInstance -ClassName Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction Stop
    foreach ($processInfo in $processes) {
        if ($processInfo.CommandLine -and
            $processInfo.CommandLine.IndexOf($escapedTarget,[StringComparison]::OrdinalIgnoreCase) -ge 0) {
            $process = Get-Process -Id ([int]$processInfo.ProcessId) -ErrorAction SilentlyContinue
            if ($process) { return $process }
        }
    }
    return $null
}

try {
    Write-TestHost "=== PCRoomManager エンドツーエンド隔離更新テスト ===" -ForegroundColor Cyan
    Write-TestHost "更新対象は専用一時フォルダーのみです。"
    Write-TestHost "本番ソース、dist、config.json、pc_list.json、GitHub Releaseは変更しません。"
    Write-TestHost "実PCへの操作は行わないでください。"
    Write-TestHost ""

    [void](New-Item -ItemType Directory -Path $appRoot -Force)
    [void](New-Item -ItemType Directory -Path $packageRoot -Force)
    [void](New-Item -ItemType Directory -Path $distRoot -Force)

    $testPcList = @(
        [ordered]@{ Name="E2E-UPDATE-TEST-01"; IP="192.0.2.10"; MAC="00-00-00-00-00-00"; X=20; Y=110 },
        [ordered]@{ Name="E2E-UPDATE-TEST-02"; IP="192.0.2.11"; MAC="00-00-00-00-00-00"; X=138; Y=110 }
    )
    $pcListPath = Join-Path $appRoot "pc_list.json"
    $configPath = Join-Path $appRoot "config.json"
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
    $versionPattern = '(?m)^(\s*APP_VERSION\s*=\s*)"0\.0\.0-dev"'
    if ([regex]::Matches($testAppText,$versionPattern).Count -ne 1) {
        throw "APP_VERSIONの開発版定義を一意に特定できません。安全のため中止します。"
    }
    $releaseAppText = [regex]::Replace($testAppText,$versionPattern,('$1"' + $version + '"'))

    [IO.File]::WriteAllText($targetScript,$testAppText,(New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $updaterSource -Destination (Join-Path $appRoot "Update-Application.ps1")

    $releaseAppPath = Join-Path $packageRoot "PCRoomManager.ps1"
    [IO.File]::WriteAllText($releaseAppPath,$releaseAppText,(New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $updaterSource -Destination (Join-Path $packageRoot "Update-Application.ps1")
    $releaseAppHash = (Get-FileHash -LiteralPath $releaseAppPath -Algorithm SHA256).Hash
    $manifest = [ordered]@{
        version = $version
        appFile = "PCRoomManager.ps1"
        appSha256 = $releaseAppHash
        createdUtc = [DateTime]::UtcNow.ToString("o")
    }
    [IO.File]::WriteAllText(
        (Join-Path $packageRoot "release-manifest.json"),
        (ConvertTo-Json -InputObject $manifest -Depth 3),
        (New-Object Text.UTF8Encoding($false))
    )
    Compress-Archive -Path (Join-Path $packageRoot "*") -DestinationPath $zipPath -CompressionLevel Optimal
    $zipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText($checksumPath,("$zipHash  $zipName" + [Environment]::NewLine),(New-Object Text.UTF8Encoding($false)))
    $oldAppHash = (Get-FileHash -LiteralPath $targetScript -Algorithm SHA256).Hash

    $buildContext = $mockRoot.Replace('\','/')
    $dataPath = $distRoot.Replace('\','/')
    $composeText = @"
services:
  mock-release:
    build:
      context: "$buildContext"
      dockerfile: Dockerfile
    container_name: $containerName
    ports:
      - "127.0.0.1:${mockPort}:${mockPort}"
    environment:
      MOCK_VERSION: "$version"
      MOCK_SCENARIO: "normal"
      MOCK_PORT: "$mockPort"
    volumes:
      - "${dataPath}:/data:ro"
    restart: "no"
"@
    [IO.File]::WriteAllText($composeFile,$composeText,(New-Object Text.UTF8Encoding($false)))
    $composeStarted = $true
    Invoke-TestCompose -Arguments @("up","-d","--build")
    Wait-TestApi

    $releaseApi = Invoke-RestMethod -Uri $apiUrl -TimeoutSec 5
    $expectedZipUrl = "http://127.0.0.1:$mockPort/assets/$zipName"
    $expectedHashUrl = "http://127.0.0.1:$mockPort/assets/$zipName.sha256"
    if ([string]$releaseApi.tag_name -ne "v$version" -or
        -not (@($releaseApi.assets | Where-Object { $_.browser_download_url -eq $expectedZipUrl }).Count) -or
        -not (@($releaseApi.assets | Where-Object { $_.browser_download_url -eq $expectedHashUrl }).Count)) {
        throw "疑似Release APIのアセット情報が想定と一致しません。"
    }

    Write-TestHost "[PASS] テスト用Releaseパッケージ・manifest・SHA-256を生成しました。" -ForegroundColor Green
    Write-TestHost "[PASS] Docker疑似Release APIが正常応答しました。" -ForegroundColor Green
    Write-TestHost "テスト用アプリを起動します: $appRoot"
    $oldAppProcess = Start-Process -FilePath $powershellExe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $targetScript) -PassThru

    Write-TestHost ""
    Write-TestHost "更新確認ダイアログが表示されたら、今回は「はい(Y)」を選択してください。" -ForegroundColor Yellow
    Write-TestHost "更新後の画面が表示されるまで、このコンソールを閉じないでください。"
    [void](Read-Host "更新確認ダイアログで「はい」を選択した後、元のテストアプリが閉じたらEnterを押してください")

    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    do {
        Start-Sleep -Milliseconds 300
        $oldAppProcess.Refresh()
    } while (-not $oldAppProcess.HasExited -and [DateTime]::UtcNow -lt $deadline)
    if (-not $oldAppProcess.HasExited) {
        throw "更新承認後、旧版テストアプリが90秒以内に終了しませんでした。ダイアログや画面を確認してください。"
    }
    Write-TestHost "[PASS] 更新承認後に旧版アプリが終了しました。" -ForegroundColor Green

    $deadline = [DateTime]::UtcNow.AddSeconds($StartupTimeoutSeconds)
    $successMatch = $null
    do {
        Start-Sleep -Milliseconds 500
        if (Test-Path -LiteralPath $logPath -PathType Leaf) {
            $updaterLog = [IO.File]::ReadAllText($logPath)
            $successMatch = [regex]::Match($updaterLog,"Update completed successfully\. NewProcessId=(\d+)")
            if ($updaterLog -match "\[Updater\] Update failed:") {
                throw "Updaterが更新に失敗しました。ログと隔離フォルダーを確認してください。"
            }
        }
    } while (-not $successMatch.Success -and [DateTime]::UtcNow -lt $deadline)
    if (-not $successMatch.Success) {
        throw "Updater成功ログをタイムアウト内に確認できませんでした。ログと隔離フォルダーを保持します。"
    }
    $updaterReportedProcessId = [int]$successMatch.Groups[1].Value
    $newAppProcess = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    do {
        $newAppProcess = Get-Process -Id $updaterReportedProcessId -ErrorAction SilentlyContinue
        if (-not $newAppProcess) {
        # 失敗時点の対象プロセス情報を保存し、PID消失と検索不一致を区別する。
        $processDiagnosticPath = Join-Path $tempRoot "process-diagnostics.txt"
        try {
            $reportedProcess = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $updaterReportedProcessId" -ErrorAction SilentlyContinue
            $matchingProcesses = @(
                Get-CimInstance -ClassName Win32_Process -ErrorAction Stop |
                Where-Object {
                    ($_.Name -match '^(powershell|pwsh)\.exe$') -and
                    (
                        ([int]$_.ProcessId -eq $updaterReportedProcessId) -or
                        ($_.CommandLine -and $_.CommandLine.IndexOf($targetScript,[StringComparison]::OrdinalIgnoreCase) -ge 0)
                    )
                } |
                Select-Object ProcessId,ParentProcessId,Name,CreationDate,ExecutablePath,CommandLine
            )
            $diagnosticText = @(
                "CapturedAt=$(Get-Date -Format o)"
                "TargetScript=$targetScript"
                "UpdaterReportedProcessId=$updaterReportedProcessId"
                "ReportedPidProcess:"
                ($reportedProcess | Format-List * | Out-String)
                "MatchingPowerShellProcesses:"
                ($matchingProcesses | Format-List * | Out-String)
            ) -join [Environment]::NewLine
            [IO.File]::WriteAllText($processDiagnosticPath,$diagnosticText,(New-Object Text.UTF8Encoding($false)))
        } catch {
            Write-Warning "プロセス診断情報の保存に失敗しました: $($_.Exception.Message)"
        }
        throw "新版アプリのプロセスを特定できません。Updater記録PID=$updaterReportedProcessId、対象スクリプト=$targetScript、診断ファイル=$processDiagnosticPath"
    }
    $newAppProcessId = [int]$newAppProcess.Id
    if ($newAppProcessId -ne $updaterReportedProcessId) {
        Write-Warning "Updater記録PID=$updaterReportedProcessId は現在見つかりません。隔離先スクリプトのコマンドラインと一致したPID=$newAppProcessId を確認対象にします。"
    }

    $installedHash = (Get-FileHash -LiteralPath $targetScript -Algorithm SHA256).Hash
    $backupPath = "$targetScript.previous"
    if ($installedHash -ne $releaseAppHash) { throw "置換後アプリのSHA-256が配布パッケージと一致しません。" }
    if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) { throw "旧版バックアップ .previous が見つかりません。" }
    if ((Get-FileHash -LiteralPath $backupPath -Algorithm SHA256).Hash -ne $oldAppHash) {
        throw "旧版バックアップのSHA-256が更新前ファイルと一致しません。"
    }
    if ((Get-FileHash -LiteralPath $pcListPath -Algorithm SHA256).Hash -ne $pcListHashBefore) {
        throw "更新中にテスト用pc_list.jsonが変更されました。"
    }
    if ((Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash -ne $configHashBefore) {
        throw "更新中にテスト用config.jsonが変更されました。"
    }
    $installedText = [IO.File]::ReadAllText($targetScript,[Text.Encoding]::UTF8)
    if (-not [regex]::IsMatch($installedText,'(?m)^\s*APP_VERSION\s*=\s*"0\.0\.1"')) {
        throw "置換後アプリのAPP_VERSIONが0.0.1ではありません。"
    }
    $newAppProcess.Refresh()
    if ($newAppProcess.HasExited) { throw "新版アプリが起動直後に終了しました。" }

    Write-TestHost ""
    Write-TestHost "[PASS] ZIPダウンロード・SHA-256・manifest検証を経由しました。" -ForegroundColor Green
    Write-TestHost "[PASS] 実Updaterが隔離コピーを新版へ置換しました。" -ForegroundColor Green
    Write-TestHost "[PASS] .previousに更新前アプリが保持されています。" -ForegroundColor Green
    Write-TestHost "[PASS] config.json / pc_list.jsonは更新前後で同一です。" -ForegroundColor Green
    Write-TestHost "[PASS] 新版APP_VERSION=0.0.1、起動PID=$newAppProcessId を確認しました。" -ForegroundColor Green
    Write-TestHost ""
    Write-TestHost "新版GUIでE2E-UPDATE-TEST-01 / 02の2台が表示されることを確認してください。"
    Write-TestHost "実PC操作ボタンは押さないでください。"
    [void](Read-Host "新版アプリを通常終了してからEnterを押してください")

    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while ((Get-Process -Id $newAppProcessId -ErrorAction SilentlyContinue) -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 500
    }
    if (Get-Process -Id $newAppProcessId -ErrorAction SilentlyContinue) {
        throw "新版テストアプリが終了していません。隔離フォルダーを保持します。PID=$newAppProcessId"
    }

    $testPassed = $true
    Write-TestHost "[PASS] 新版テストアプリが正常終了しました。" -ForegroundColor Green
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
Write-TestHost "エンドツーエンド隔離更新テスト完了。" -ForegroundColor Green
exit 0
) -and
                    (
                        ([int]$_.ProcessId -eq $updaterReportedProcessId) -or
                        ($_.CommandLine -and $_.CommandLine.IndexOf($targetScript,[StringComparison]::OrdinalIgnoreCase) -ge 0)
                    )
                } |
                Select-Object ProcessId,ParentProcessId,Name,CreationDate,ExecutablePath,CommandLine |
                Format-List | Out-String
            )
            $reportedProcess = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $updaterReportedProcessId" -ErrorAction SilentlyContinue
            $diagnosticText = @(
                "CapturedAt=$(Get-Date -Format o)"
                "TargetScript=$targetScript"
                "UpdaterReportedProcessId=$updaterReportedProcessId"
                "ReportedPidProcess:"
                ($reportedProcess | Select-Object ProcessId,ParentProcessId,Name,CreationDate,ExecutablePath,CommandLine | Format-List | Out-String)
                "MatchingPowerShellProcesses:"
                ($processSnapshot -join [Environment]::NewLine)
            ) -join [Environment]::NewLine
            [IO.File]::WriteAllText($processDiagnosticPath,$diagnosticText,(New-Object Text.UTF8Encoding($false)))
        } catch {
            Write-Warning "プロセス診断情報の保存に失敗しました: $($_.Exception.Message)"
        }
        throw "新版アプリのプロセスを特定できません。Updater記録PID=$updaterReportedProcessId、対象スクリプト=$targetScript、診断ファイル=$processDiagnosticPath"
    }
    $newAppProcessId = [int]$newAppProcess.Id
    if ($newAppProcessId -ne $updaterReportedProcessId) {
        Write-Warning "Updater記録PID=$updaterReportedProcessId は現在見つかりません。隔離先スクリプトのコマンドラインと一致したPID=$newAppProcessId を確認対象にします。"
    }

    $installedHash = (Get-FileHash -LiteralPath $targetScript -Algorithm SHA256).Hash
    $backupPath = "$targetScript.previous"
    if ($installedHash -ne $releaseAppHash) { throw "置換後アプリのSHA-256が配布パッケージと一致しません。" }
    if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) { throw "旧版バックアップ .previous が見つかりません。" }
    if ((Get-FileHash -LiteralPath $backupPath -Algorithm SHA256).Hash -ne $oldAppHash) {
        throw "旧版バックアップのSHA-256が更新前ファイルと一致しません。"
    }
    if ((Get-FileHash -LiteralPath $pcListPath -Algorithm SHA256).Hash -ne $pcListHashBefore) {
        throw "更新中にテスト用pc_list.jsonが変更されました。"
    }
    if ((Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash -ne $configHashBefore) {
        throw "更新中にテスト用config.jsonが変更されました。"
    }
    $installedText = [IO.File]::ReadAllText($targetScript,[Text.Encoding]::UTF8)
    if (-not [regex]::IsMatch($installedText,'(?m)^\s*APP_VERSION\s*=\s*"0\.0\.1"')) {
        throw "置換後アプリのAPP_VERSIONが0.0.1ではありません。"
    }
    $newAppProcess.Refresh()
    if ($newAppProcess.HasExited) { throw "新版アプリが起動直後に終了しました。" }

    Write-TestHost ""
    Write-TestHost "[PASS] ZIPダウンロード・SHA-256・manifest検証を経由しました。" -ForegroundColor Green
    Write-TestHost "[PASS] 実Updaterが隔離コピーを新版へ置換しました。" -ForegroundColor Green
    Write-TestHost "[PASS] .previousに更新前アプリが保持されています。" -ForegroundColor Green
    Write-TestHost "[PASS] config.json / pc_list.jsonは更新前後で同一です。" -ForegroundColor Green
    Write-TestHost "[PASS] 新版APP_VERSION=0.0.1、起動PID=$newAppProcessId を確認しました。" -ForegroundColor Green
    Write-TestHost ""
    Write-TestHost "新版GUIでE2E-UPDATE-TEST-01 / 02の2台が表示されることを確認してください。"
    Write-TestHost "実PC操作ボタンは押さないでください。"
    [void](Read-Host "新版アプリを通常終了してからEnterを押してください")

    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while ((Get-Process -Id $newAppProcessId -ErrorAction SilentlyContinue) -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 500
    }
    if (Get-Process -Id $newAppProcessId -ErrorAction SilentlyContinue) {
        throw "新版テストアプリが終了していません。隔離フォルダーを保持します。PID=$newAppProcessId"
    }

    $testPassed = $true
    Write-TestHost "[PASS] 新版テストアプリが正常終了しました。" -ForegroundColor Green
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
Write-TestHost "エンドツーエンド隔離更新テスト完了。" -ForegroundColor Green
exit 0
