[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$appSource = Join-Path $repoRoot "PCRoomManager.ps1"
$updaterSource = Join-Path $repoRoot "Update-Application.ps1"

if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -lt 1) {
    throw "この検証スクリプトはWindows PowerShell 5.1で実行してください。"
}
if (-not (Test-Path -LiteralPath $appSource -PathType Leaf)) {
    throw "PCRoomManager.ps1 が見つかりません: $appSource"
}
if (-not (Test-Path -LiteralPath $updaterSource -PathType Leaf)) {
    throw "Update-Application.ps1 が見つかりません: $updaterSource"
}

# 既存アプリとテストアプリの多重起動を防止する。既存インスタンスがあれば何も変更せず中止。
. (Join-Path $PSScriptRoot 'InstanceMutex.TestHelpers.ps1')
$existingMutexName = Get-PCRoomManagerInstanceMutexNameFromSource -AppScriptPath $appSource
$existingInstanceMutex = $null
try { $existingInstanceMutex = [System.Threading.Mutex]::OpenExisting($existingMutexName) } catch { }
if ($existingInstanceMutex) {
    $existingInstanceMutex.Dispose()
    throw "PCRoomManagerが既に起動しています。既存アプリを通常終了してから再実行してください。"
}

$version = "0.0.1-test"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-AppUpdate-Isolation-" + [guid]::NewGuid().ToString("N"))
$appRoot = Join-Path $tempRoot "PCRoomManager"
$packageRoot = Join-Path $tempRoot "package"
$downloadRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-" + [guid]::NewGuid().ToString("N"))
$logPath = Join-Path (Join-Path $tempRoot "Logs") "PCRoomManager.log"
$targetScript = Join-Path $appRoot "PCRoomManager.ps1"
$archivePath = Join-Path $downloadRoot "package.zip"
$updaterStdout = Join-Path $tempRoot "updater.stdout.txt"
$updaterStderr = Join-Path $tempRoot "updater.stderr.txt"
$parentProcess = $null
$updaterProcess = $null
$appProcessId = 0
$preserveTempRoot = $false
$testPassed = $false

function ConvertTo-QuotedArgument {
    param([Parameter(Mandatory=$true)][string]$Value)
    return '"' + $Value.Replace('"','\"') + '"'
}

try {
    Write-Host "=== PCRoomManager 本体・隔離更新受け入れテスト ===" -ForegroundColor Cyan
    Write-Host "対象は次の一時フォルダーに限定されます:"
    Write-Host $appRoot
    Write-Host "本番フォルダー、既存のpc_list.json/config.json、リモートPCは変更しません。"
    Write-Host ""

    [void](New-Item -ItemType Directory -Path $appRoot -Force)
    [void](New-Item -ItemType Directory -Path $packageRoot -Force)
    [void](New-Item -ItemType Directory -Path $downloadRoot -Force)

    # 本番設定を複製せず、TEST-NET-1予約アドレスを使った無害なテスト台帳を作る。
    $testPcList = @(
        [ordered]@{ Name = "ISOLATION-TEST-01"; IP = "192.0.2.10"; MAC = "00-00-00-00-00-00"; X = 20; Y = 110 },
        [ordered]@{ Name = "ISOLATION-TEST-02"; IP = "192.0.2.11"; MAC = "00-00-00-00-00-00"; X = 138; Y = 110 }
    )
    [IO.File]::WriteAllText(
        (Join-Path $appRoot "pc_list.json"),
        (ConvertTo-Json -InputObject $testPcList -Depth 4),
        (New-Object Text.UTF8Encoding($false))
    )
    $testConfig = [ordered]@{
        ProtectEnabled = $false
        TeacherPCs = @()
        WindowWidth = 1100
        WindowHeight = 780
    }
    [IO.File]::WriteAllText(
        (Join-Path $appRoot "config.json"),
        (ConvertTo-Json -InputObject $testConfig -Depth 4),
        (New-Object Text.UTF8Encoding($false))
    )

    # 初期状態のアプリ一式を隔離フォルダーへ配置する。
    Copy-Item -LiteralPath $appSource -Destination $targetScript
    Copy-Item -LiteralPath $updaterSource -Destination (Join-Path $appRoot "Update-Application.ps1")

    # 配布ZIPを一時領域内に生成する。リポジトリのソースやdistは変更しない。
    $appText = [IO.File]::ReadAllText($appSource, [Text.Encoding]::UTF8)
    $versionPattern = '(?m)^(\s*APP_VERSION\s*=\s*)"0\.0\.0-dev"'
    $versionMatches = [regex]::Matches($appText, $versionPattern)
    if ($versionMatches.Count -ne 1) {
        throw "APP_VERSIONの開発版定義が1か所見つかりません。配布物を作成せず中止します。"
    }
    $releaseAppText = [regex]::Replace($appText, $versionPattern, ('$1"' + $version + '"'))
    $packageApp = Join-Path $packageRoot "PCRoomManager.ps1"
    [IO.File]::WriteAllText($packageApp, $releaseAppText, (New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $updaterSource -Destination (Join-Path $packageRoot "Update-Application.ps1")

    $appHash = (Get-FileHash -LiteralPath $packageApp -Algorithm SHA256).Hash
    $manifest = [ordered]@{
        version = $version
        appFile = "PCRoomManager.ps1"
        appSha256 = $appHash
        createdUtc = [DateTime]::UtcNow.ToString("o")
    }
    [IO.File]::WriteAllText(
        (Join-Path $packageRoot "release-manifest.json"),
        (ConvertTo-Json -InputObject $manifest -Depth 3),
        (New-Object Text.UTF8Encoding($false))
    )
    Compress-Archive -Path (Join-Path $packageRoot "*") -DestinationPath $archivePath -CompressionLevel Optimal

    $expectedHash = (Get-FileHash -LiteralPath $packageApp -Algorithm SHA256).Hash
    $initialHash = (Get-FileHash -LiteralPath $targetScript -Algorithm SHA256).Hash
    if ($initialHash -eq $expectedHash) {
        throw "更新前後のアプリ本体が同一です。更新検証にならないため中止します。"
    }

    # Updaterの親プロセス待機を再現するためだけのダミープロセス。
    $powershellExe = Join-Path $PSHOME "powershell.exe"
    $parentProcess = Start-Process -FilePath $powershellExe -ArgumentList '-NoProfile -Command "Start-Sleep -Seconds 120"' -PassThru -WindowStyle Hidden
    Start-Sleep -Milliseconds 400

    $arguments = @(
        "-NoProfile",
        "-ExecutionPolicy Bypass",
        "-File $(ConvertTo-QuotedArgument $updaterSource)",
        "-TargetScriptPath $(ConvertTo-QuotedArgument $targetScript)",
        "-ArchivePath $(ConvertTo-QuotedArgument $archivePath)",
        "-ExpectedVersion $version",
        "-ParentProcessId $($parentProcess.Id)",
        "-NonInteractive"
    ) -join " "
    $updaterProcess = Start-Process -FilePath $powershellExe -ArgumentList $arguments -PassThru -WindowStyle Hidden -RedirectStandardOutput $updaterStdout -RedirectStandardError $updaterStderr

    Start-Sleep -Milliseconds 500
    Stop-Process -Id $parentProcess.Id -Force -ErrorAction SilentlyContinue
    $parentProcess = $null

    $deadline = (Get-Date).AddSeconds(45)
    do {
        Start-Sleep -Milliseconds 250
        $updaterProcess.Refresh()
    } while (-not $updaterProcess.HasExited -and (Get-Date) -lt $deadline)

    if (-not $updaterProcess.HasExited) {
        throw "Updaterが45秒以内に終了しませんでした。隔離フォルダーを保持します。"
    }

    $actualHash = (Get-FileHash -LiteralPath $targetScript -Algorithm SHA256).Hash
    $hashMatched = ($actualHash -eq $expectedHash)
    $logText = if (Test-Path -LiteralPath $logPath -PathType Leaf) { [IO.File]::ReadAllText($logPath) } else { "" }
    $successLogged = $logText.Contains("Update completed successfully.")
    $match = [regex]::Match($logText, "NewProcessId=(\d+)")
    if ($match.Success) { $appProcessId = [int]$match.Groups[1].Value }

    if (-not $hashMatched -or -not $successLogged -or $appProcessId -le 0) {
        $preserveTempRoot = $true
        $stdoutText = if (Test-Path -LiteralPath $updaterStdout) { [IO.File]::ReadAllText($updaterStdout) } else { "" }
        $stderrText = if (Test-Path -LiteralPath $updaterStderr) { [IO.File]::ReadAllText($updaterStderr) } else { "" }
        throw ("更新結果の検証に失敗しました。HashMatch={0}; SuccessLog={1}; AppProcessId={2}; UpdaterExit={3}; stdout={4}; stderr={5}" -f $hashMatched,$successLogged,$appProcessId,$updaterProcess.ExitCode,$stdoutText,$stderrText)
    }

    $appProcess = Get-Process -Id $appProcessId -ErrorAction SilentlyContinue
    if (-not $appProcess) {
        $preserveTempRoot = $true
        throw "更新後アプリのプロセスが確認できません。隔離フォルダーを保持します。"
    }

    Write-Host ""
    Write-Host "[PASS] 実Updaterによる隔離コピーの置換を確認しました。" -ForegroundColor Green
    Write-Host "[PASS] 更新後ファイルのSHA-256が配布パッケージと一致しました。" -ForegroundColor Green
    Write-Host "[PASS] Updaterログに更新成功と起動PIDが記録されています。" -ForegroundColor Green
    Write-Host ""
    Write-Host "起動したPCRoomManagerの画面を確認してください。"
    Write-Host "- 座席が2台（ISOLATION-TEST-01 / 02）表示されること"
    Write-Host "- バージョンが $version であること（画面またはログで確認可能な場合）"
    Write-Host "- 実PC操作ボタンは押さないでください。テスト用IPは予約アドレスです。"
    Write-Host ""
    [void](Read-Host "画面確認後、テスト用アプリを通常の方法で閉じてからEnterを押してください")

    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Process -Id $appProcessId -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
    }
    if (Get-Process -Id $appProcessId -ErrorAction SilentlyContinue) {
        $preserveTempRoot = $true
        throw "テスト用アプリがまだ起動しています。安全のため隔離フォルダーを削除しません。PID=$appProcessId"
    }

    $testPassed = $true
    Write-Host "[PASS] テスト用アプリが正常終了しました。" -ForegroundColor Green
}
catch {
    Write-Host ("[FAIL] " + $_.Exception.Message) -ForegroundColor Red
    if (-not $preserveTempRoot) { $preserveTempRoot = $true }
}
finally {
    if ($parentProcess) {
        Stop-Process -Id $parentProcess.Id -Force -ErrorAction SilentlyContinue
    }
    if ($preserveTempRoot) {
        Write-Host ""
        Write-Host "診断・復旧確認のため、隔離フォルダーを保持しています:" -ForegroundColor Yellow
        Write-Host $tempRoot
    } else {
        if (Test-Path -LiteralPath $tempRoot -PathType Container) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if (Test-Path -LiteralPath $downloadRoot -PathType Container) {
        Remove-Item -LiteralPath $downloadRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if (-not $testPassed) { exit 1 }
Write-Host ""
Write-Host "隔離更新受け入れテスト完了。実Updaterによる置換・起動・画面確認が完了しました。" -ForegroundColor Green
exit 0
