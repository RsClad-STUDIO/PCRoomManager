param(
    [Parameter(Mandatory=$true)][string]$TargetScriptPath,
    [Parameter(Mandatory=$true)][string]$ArchivePath,
    [Parameter(Mandatory=$true)][string]$ExpectedVersion,
    [Parameter(Mandatory=$true)][int]$ParentProcessId,
    [switch]$NonInteractive
)

$ErrorActionPreference = "Stop"

$publicKeyXml = "<RSAKeyValue><Modulus>wONZzwC/kEPqEm4ddyWsH81vIfyRx8hDdd7x17mUZownXVySCZ5uha07lIwuU7zWnVKqjRfxjtD6s+TlaHzEbBeUyri5iGVB9l/zbDQNxX4t35Nh+bx/U2kghUy0zKXZwd4mdK/zyFNudVimSP327Iu8bJZ1t9ZvdvfEng3qcmS/SvnkfedQHjl/yRjk2lawbYhAvqgUHJhPjSj6toprE7lwK1XJxeB00TJs6huVgSxiDHQ0YvkmOcXdyOat61eotNabBMg+I8KfA9S4e8fo+/vCHnAbQPQPsnKTXc2WT1zxT6T7TTaKr/IZbl1aAwm25Busw2CsT4zf4m/ioHC8BQ==</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>"
$backupPath = "$TargetScriptPath.previous"
$tempScriptPath = "$TargetScriptPath.update-$([guid]::NewGuid().ToString('N'))"
$replacementStarted = $false
$stagePath = $null
$archiveTempRoot = $null

function Write-UpdaterLog {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部Updaterログ関数です。ログ追記は確認なしで実施する必要があります。')]
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [ValidateSet("INFO","WARN","ERROR")][string]$Level = "INFO"
    )

    $mutex = $null
    $locked = $false
    try {
        # アプリ本体と同じ Logs\PCRoomManager.log に追記する。
        $appDirectory = Split-Path -Parent $TargetScriptPath
        $logDirectory = Join-Path (Split-Path -Parent $appDirectory) "Logs"
        if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $logDirectory -Force -ErrorAction Stop)
        }
        $logPath = Join-Path $logDirectory "PCRoomManager.log"
        $line = "[{0}][{1}] [Updater] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"),$Level,$Message

        # アプリ本体と同じMutexを使い、同時書き込みを避ける。
        $mutex = [System.Threading.Mutex]::new($false, "Local\PCRoomManager.Log")
        try { $locked = $mutex.WaitOne(3000) }
        catch [System.Threading.AbandonedMutexException] { $locked = $true }
        if ($locked) {
            Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8 -ErrorAction Stop
        }
    } catch {
        # ログ失敗で更新処理そのものを中断させない。
        $null = $_
    } finally {
        if ($locked -and $mutex) { try { $mutex.ReleaseMutex() } catch { $null = $_ } }
        if ($mutex) { $mutex.Dispose() }
    }
}

Write-UpdaterLog -Message ("Updater started. Version={0}" -f $ExpectedVersion)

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

function Show-UpdateSuccess {
    param(
        [Parameter(Mandatory=$true)][string]$Version,
        [switch]$NonInteractive
    )

    if ($NonInteractive) {
        Write-Output ("UPDATER_SUCCESS: " + $Version)
        return
    }

    $message = "更新が正常に完了しました。" + [Environment]::NewLine + [Environment]::NewLine +
        ("バージョン: {0}" -f $Version)
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show(
            $message,
            "PCRoomManager 更新完了",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
    } catch {
        # 通知表示の失敗で更新成功をロールバック扱いにしない。
        Write-Warning ("更新完了ダイアログを表示できませんでした: " + $_.Exception.Message)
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

    Write-UpdaterLog -Message "Parent application exited; continuing update."

    $stagePath = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Stage-" + [guid]::NewGuid().ToString("N"))
    Add-Type -AssemblyName System.IO.Compression
    $zipStream = $null
    $zipArchive = $null
    try {
        $zipStream = [IO.File]::Open($ArchivePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        $zipArchive = [System.IO.Compression.ZipArchive]::new($zipStream,[IO.Compression.ZipArchiveMode]::Read,$false)
        $allowedNames = @("PCRoomManager.ps1","Update-Application.ps1","release-manifest.json","release-manifest.sig")
        $limits = @{"PCRoomManager.ps1"=8MB;"Update-Application.ps1"=2MB;"release-manifest.json"=64KB;"release-manifest.sig"=4KB}
        if ($zipArchive.Entries.Count -ne 4) { throw "ZIPのファイル数が不正です。" }
        $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $zipEntries = @{}
        [long]$totalUncompressed = 0
        foreach ($entry in $zipArchive.Entries) {
            $entryName = [string]$entry.FullName
            if ([string]::IsNullOrWhiteSpace($entryName) -or $entryName.Contains("/") -or $entryName.Contains("\") -or $entryName.Contains(":") -or $entryName.StartsWith(".") -or $entryName -cnotin $allowedNames) { throw ("ZIP内の許可されていないエントリ: " + $entryName) }
            if (-not $seen.Add($entryName)) { throw ("ZIP内に重複エントリがあります: " + $entryName) }
            if ($entry.Length -gt $limits[$entryName]) { throw ("ZIP内ファイルのサイズ上限超過: " + $entryName) }
            $totalUncompressed += $entry.Length
            if ($totalUncompressed -gt 12MB) { throw "ZIPの合計展開サイズが12 MiBを超えています。" }
            $zipEntries[$entryName] = $entry
        }
        foreach ($requiredName in $allowedNames) { if (-not $zipEntries.ContainsKey($requiredName)) { throw ("ZIP内に必要なファイルがありません: " + $requiredName) } }
        $readEntry = { param($entry,[long]$limit) if ($entry.Length -gt $limit) { throw "ZIP内ファイルのサイズ上限超過" }; $stream=$entry.Open(); $memory=New-Object IO.MemoryStream; try { [byte[]]$buffer=New-Object byte[] 8192; [long]$count=0; while (($read=$stream.Read($buffer,0,$buffer.Length)) -gt 0) { $count += $read; if ($count -gt $limit) { throw "ZIP展開サイズ上限超過" }; $memory.Write($buffer,0,$read) }; if ($count -ne $entry.Length) { throw "ZIPエントリのサイズ不一致" }; return ,$memory.ToArray() } finally { $memory.Dispose(); $stream.Dispose() } }
        $manifestBytes = & $readEntry $zipEntries["release-manifest.json"] 64KB
        $signatureText = [Text.Encoding]::UTF8.GetString((& $readEntry $zipEntries["release-manifest.sig"] 4KB)).Trim()
        try { $signatureBytes = [Convert]::FromBase64String($signatureText) } catch { throw "リリース署名ファイルのBase64形式が不正です。" }
        $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
        $sha256 = New-Object Security.Cryptography.SHA256CryptoServiceProvider
        try { $rsa.FromXmlString($publicKeyXml); if (-not $rsa.VerifyData($manifestBytes,$sha256,$signatureBytes)) { throw "リリースマニフェストの電子署名が無効です。" } } finally { $sha256.Dispose(); $rsa.Dispose() }
        $manifestCheck = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($manifestBytes))
        if ([string]$manifestCheck.version -ne $ExpectedVersion -or [string]$manifestCheck.appFile -cne "PCRoomManager.ps1" -or [string]$manifestCheck.updaterFile -cne "Update-Application.ps1" -or -not [regex]::IsMatch([string]$manifestCheck.appSha256,"^[A-Fa-f0-9]{64}$") -or -not [regex]::IsMatch([string]$manifestCheck.updaterSha256,"^[A-Fa-f0-9]{64}$")) { throw "署名済みマニフェストの内容が不正です。" }
        $appBytes = & $readEntry $zipEntries["PCRoomManager.ps1"] 8MB
        $updaterBytes = & $readEntry $zipEntries["Update-Application.ps1"] 2MB
        $appHasher = [Security.Cryptography.SHA256]::Create(); $updaterHasher = [Security.Cryptography.SHA256]::Create()
        try { $appHash = [BitConverter]::ToString($appHasher.ComputeHash($appBytes)).Replace("-",""); $updaterHash = [BitConverter]::ToString($updaterHasher.ComputeHash($updaterBytes)).Replace("-","") } finally { $appHasher.Dispose(); $updaterHasher.Dispose() }
        if ($appHash -ine [string]$manifestCheck.appSha256 -or $updaterHash -ine [string]$manifestCheck.updaterSha256) { throw "アプリケーションまたはUpdaterのSHA-256検証に失敗しました。" }
        $runningUpdaterHash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash
        if ($runningUpdaterHash -ine [string]$manifestCheck.updaterSha256) { throw "実行中UpdaterのSHA-256検証に失敗しました。" }
        [void](New-Item -ItemType Directory -Path $stagePath -ErrorAction Stop)
        [IO.File]::WriteAllBytes((Join-Path $stagePath "PCRoomManager.ps1"),$appBytes)
        [IO.File]::WriteAllBytes((Join-Path $stagePath "Update-Application.ps1"),$updaterBytes)
        [IO.File]::WriteAllBytes((Join-Path $stagePath "release-manifest.json"),$manifestBytes)
        [IO.File]::WriteAllBytes((Join-Path $stagePath "release-manifest.sig"),[Text.Encoding]::UTF8.GetBytes($signatureText))
    } finally { if ($zipArchive) { $zipArchive.Dispose() }; if ($zipStream) { $zipStream.Dispose() } }

    $manifestPath = Join-Path $stagePath "release-manifest.json"
    $newScriptPath = Join-Path $stagePath "PCRoomManager.ps1"
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $newScriptPath -PathType Leaf)) {
        throw "更新パッケージの構成が正しくありません。"
    }

    $signaturePath = Join-Path $stagePath "release-manifest.sig"
    $newUpdaterPath = Join-Path $stagePath "Update-Application.ps1"
    if (-not (Test-Path -LiteralPath $signaturePath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $newUpdaterPath -PathType Leaf)) {
        throw "署名またはUpdaterファイルがありません。署名付きパッケージのみ更新できます。"
    }

    $manifestBytes = [IO.File]::ReadAllBytes($manifestPath)
    $signatureText = [IO.File]::ReadAllText($signaturePath).Trim()
    try { $signatureBytes = [Convert]::FromBase64String($signatureText) }
    catch { throw "release-manifest.sig のBase64形式が不正です。" }
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    $sha256 = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    try {
        $rsa.FromXmlString($publicKeyXml)
        if (-not $rsa.VerifyData($manifestBytes,$sha256,$signatureBytes)) {
            throw "リリースマニフェストの電子署名が無効です。"
        }
    } finally {
        $sha256.Dispose()
        $rsa.Dispose()
    }

    $manifest = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($manifestBytes))
    if ([string]$manifest.version -ne $ExpectedVersion -or
        [string]$manifest.appFile -cne "PCRoomManager.ps1" -or
        [string]$manifest.updaterFile -cne "Update-Application.ps1" -or
        [string]$manifest.appSha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
        [string]$manifest.updaterSha256 -notmatch '^[A-Fa-f0-9]{64}$') {
        throw "署名済みマニフェストのバージョン・ファイル名・ハッシュ形式が不正です。"
    }

    $actualAppHash = (Get-FileHash -LiteralPath $newScriptPath -Algorithm SHA256).Hash
    $actualUpdaterHash = (Get-FileHash -LiteralPath $newUpdaterPath -Algorithm SHA256).Hash
    $runningUpdaterHash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash
    if ($actualAppHash -ine [string]$manifest.appSha256) {
        throw "アプリケーション本体のSHA-256検証に失敗しました。"
    }
    if ($actualUpdaterHash -ine [string]$manifest.updaterSha256 -or
        $runningUpdaterHash -ine [string]$manifest.updaterSha256) {
        throw "UpdaterのSHA-256検証に失敗しました。"
    }

    Write-UpdaterLog -Message "Manifest signature and application/Updater SHA-256 validation passed."

    # 旧版を保持してから、同じフォルダー内の一時ファイルで置き換える。
    Write-UpdaterLog -Message "Replacing the application script; previous-version backup will be retained."
    if (Test-Path -LiteralPath $backupPath) {
        Remove-Item -LiteralPath $backupPath -Force
    }
    [IO.File]::Copy($newScriptPath, $tempScriptPath, $true)
    [IO.File]::Replace($tempScriptPath, $TargetScriptPath, $backupPath)
    $replacementStarted = $true
    Write-UpdaterLog -Message "Application script replacement completed."

    $powerShellExe = Join-Path $PSHOME "powershell.exe"
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $TargetScriptPath
    $newProcess = Start-Process -FilePath $powerShellExe -ArgumentList $arguments -PassThru -ErrorAction Stop
    Start-Sleep -Seconds 3
    $newProcess.Refresh()
    if ($newProcess.HasExited) {
        throw "更新後のアプリケーションが起動直後に終了しました。旧版へ戻します。"
    }

    Write-UpdaterLog -Message ("Update completed successfully. NewProcessId={0}" -f $newProcess.Id)
    Show-UpdateSuccess -Version $ExpectedVersion -NonInteractive:$NonInteractive
    Write-Output "PCRoomManager $ExpectedVersion updated successfully."
} catch {
    $failure = $_.Exception.Message
    Write-UpdaterLog -Level ERROR -Message ("Update failed: {0}" -f $failure)
    if ($replacementStarted -and (Test-Path -LiteralPath $backupPath)) {
        try {
            [IO.File]::Copy($backupPath, $TargetScriptPath, $true)
            $powerShellExe = Join-Path $PSHOME "powershell.exe"
            $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $TargetScriptPath
            Start-Process -FilePath $powerShellExe -ArgumentList $arguments -ErrorAction Stop
            $failure += [Environment]::NewLine + "旧バージョンを復元して起動しました。"
            Write-UpdaterLog -Level WARN -Message "Previous version restored and restart requested."
        } catch {
            $failure += [Environment]::NewLine + "旧バージョンの復元にも失敗しました: $($_.Exception.Message)"
            Write-UpdaterLog -Level ERROR -Message ("Previous-version rollback failed: {0}" -f $_.Exception.Message)
        }
    } else {
        if ($replacementStarted) {
            Write-UpdaterLog -Level ERROR -Message "Application replacement occurred but the previous-version backup is missing; automatic rollback was not possible."
        } else {
            Write-UpdaterLog -Level WARN -Message "Update stopped before application replacement; the installed script was not changed."
        }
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
