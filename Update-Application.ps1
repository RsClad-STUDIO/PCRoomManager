param(
    [Parameter(Mandatory=$true)][string]$TargetScriptPath,
    [Parameter(Mandatory=$true)][string]$ArchivePath,
    [Parameter(Mandatory=$true)][string]$ExpectedVersion,
    [Parameter(Mandatory=$true)][int]$ParentProcessId,
    [switch]$NonInteractive
)

$ErrorActionPreference = "Stop"
$backupPath = "$TargetScriptPath.previous"
$tempScriptPath = "$TargetScriptPath.update-$([guid]::NewGuid().ToString('N'))"
$replacementStarted = $false
$stagePath = $null
$archiveTempRoot = $null

function Show-UpdateFailure {
    param(
        [string]$Message,
        [switch]$NonInteractive
    )
    if ($NonInteractive) {
        Write-Output ("UPDATER_FAILURE: " + $Message)
        return
    }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show(
            $Message,
            "PCRoomManager 更新エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } catch {
        Write-Warning ("更新エラーダイアログを表示できませんでした: " + $_.Exception.Message)
        Write-Warning $Message
    }
}

try {
    # ArchivePathはアプリ側が作成した専用一時フォルダー内にある場合だけ後始末する。
    $tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $candidateTempRoot = [IO.Path]::GetFullPath((Split-Path -Parent $ArchivePath))
    $candidateParent = [IO.Path]::GetDirectoryName($candidateTempRoot)
    $candidateName = [IO.Path]::GetFileName($candidateTempRoot)
    if ([string]::Equals($candidateParent.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar), $tempBase, [StringComparison]::OrdinalIgnoreCase) -and
        $candidateName.StartsWith("PCRoomManager-Update-", [StringComparison]::OrdinalIgnoreCase)) {
        $archiveTempRoot = $candidateTempRoot
    }

    if (-not (Test-Path -LiteralPath $TargetScriptPath -PathType Leaf)) {
        throw "更新対象のアプリケーションが見つかりません: $TargetScriptPath"
    }
    if (-not (Test-Path -LiteralPath $ArchivePath -PathType Leaf)) {
        throw "ダウンロードした更新パッケージが見つかりません。"
    }

    # 起動中のアプリが終了してから、実行ファイルを置き換える。
    $deadline = (Get-Date).AddSeconds(90)
    while ($true) {
        $parent = Get-Process -Id $ParentProcessId -ErrorAction SilentlyContinue
        if (-not $parent) { break }
        if ((Get-Date) -ge $deadline) {
            throw "アプリケーションの終了を90秒以内に確認できませんでした。更新を中止しました。"
        }
        Start-Sleep -Milliseconds 300
    }

    $stagePath = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Stage-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $stagePath -Force)
    Expand-Archive -LiteralPath $ArchivePath -DestinationPath $stagePath -Force

    $manifestPath = Join-Path $stagePath "release-manifest.json"
    $newScriptPath = Join-Path $stagePath "PCRoomManager.ps1"
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $newScriptPath -PathType Leaf)) {
        throw "更新パッケージの構成が正しくありません。"
    }

    $manifest = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8)
    if ([string]$manifest.version -ne $ExpectedVersion -or
        [string]$manifest.appFile -ne "PCRoomManager.ps1") {
        throw "更新パッケージのバージョンまたはファイル名が一致しません。"
    }
    $actualAppHash = (Get-FileHash -LiteralPath $newScriptPath -Algorithm SHA256).Hash
    if ($actualAppHash -ne [string]$manifest.appSha256) {
        throw "アプリケーション本体のSHA-256検証に失敗しました。"
    }

    # 旧版を保持してから、同じフォルダー内の一時ファイルで置き換える。
    if (Test-Path -LiteralPath $backupPath) {
        Remove-Item -LiteralPath $backupPath -Force
    }
    [IO.File]::Copy($newScriptPath, $tempScriptPath, $true)
    [IO.File]::Replace($tempScriptPath, $TargetScriptPath, $backupPath)
    $replacementStarted = $true

    $powerShellExe = Join-Path $PSHOME "powershell.exe"
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $TargetScriptPath
    $newProcess = Start-Process -FilePath $powerShellExe -ArgumentList $arguments -PassThru -ErrorAction Stop
    Start-Sleep -Seconds 3
    $newProcess.Refresh()
    if ($newProcess.HasExited) {
        throw "更新後のアプリケーションが起動直後に終了しました。旧版へ戻します。"
    }

    Write-Output "PCRoomManager $ExpectedVersion updated successfully."
} catch {
    $failure = $_.Exception.Message
    if ($replacementStarted -and (Test-Path -LiteralPath $backupPath)) {
        try {
            [IO.File]::Copy($backupPath, $TargetScriptPath, $true)
            $powerShellExe = Join-Path $PSHOME "powershell.exe"
            $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $TargetScriptPath
            Start-Process -FilePath $powerShellExe -ArgumentList $arguments -ErrorAction Stop
            $failure += [Environment]::NewLine + "旧バージョンを復元して起動しました。"
        } catch {
            $failure += [Environment]::NewLine + "旧バージョンの復元にも失敗しました: $($_.Exception.Message)"
        }
    } else {
        if (Test-Path -LiteralPath $tempScriptPath) {
            Remove-Item -LiteralPath $tempScriptPath -Force -ErrorAction SilentlyContinue
        }
    }
    Show-UpdateFailure -Message ("更新を完了できませんでした。" + [Environment]::NewLine + [Environment]::NewLine + $failure) -NonInteractive:$NonInteractive
} finally {
    # 展開先と、このUpdater専用のダウンロード一時フォルダーを必ず後始末する。
    if ($stagePath -and (Test-Path -LiteralPath $stagePath -PathType Container)) {
        Remove-Item -LiteralPath $stagePath -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($archiveTempRoot -and (Test-Path -LiteralPath $archiveTempRoot -PathType Container)) {
        Remove-Item -LiteralPath $archiveTempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
