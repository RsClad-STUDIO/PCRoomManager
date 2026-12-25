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

    # GUI通知は、表示状態が確立した更新後アプリ自身のUIスレッドへ引き継ぐ。
    Write-UpdaterLog -Message ("Completion notification delegated to application UI. Version={0}" -f $Version)
}


function Assert-NoReparsePointInPath {
    param([Parameter(Mandatory=$true)][string]$Path)

    $fullPath = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($fullPath)
    if ([string]::IsNullOrWhiteSpace($root)) {
        throw ("パスのルートを特定できません: " + $Path)
    }

    $current = $root
    $rootItem = Get-Item -LiteralPath $current -Force -ErrorAction Stop
    if (($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw ("パスのルートが再解析ポイントです: " + $current)
    }

    $relative = $fullPath.Substring($root.Length)
    foreach ($segment in ($relative -split '[\\/]' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
        $current = Join-Path $current $segment
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw ("ステージング経路に再解析ポイントがあります: " + $current)
            }
        }
    }
}

function Assert-SafeStagingDirectoryAcl {
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$ExpectedOwnerSid
    )

    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $ownerSid = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if (-not [string]::Equals($ownerSid,$ExpectedOwnerSid,[StringComparison]::OrdinalIgnoreCase)) {
        throw ("ステージングディレクトリの所有者が現在のユーザーではありません: " + $Path)
    }

    $broadSids = @("S-1-1-0","S-1-5-11","S-1-5-32-545")
    $writeMask = [Security.AccessControl.FileSystemRights]::Write -bor
        [Security.AccessControl.FileSystemRights]::Modify -bor
        [Security.AccessControl.FileSystemRights]::FullControl -bor
        [Security.AccessControl.FileSystemRights]::CreateFiles -bor
        [Security.AccessControl.FileSystemRights]::CreateDirectories -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership

    $rules = $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])
    foreach ($rule in $rules) {
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
        if ($rule.IdentityReference.Value -notin $broadSids) { continue }
        if (($rule.FileSystemRights -band $writeMask) -ne 0) {
            throw ("不特定ユーザーに書込権限を与えるACLが存在します: " + $Path)
        }
    }
}

function Assert-SufficientStagingSpace {
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [long]$MinimumFreeBytes = 16MB,
        [long]$AvailableFreeBytes = -1
    )

    if ($AvailableFreeBytes -lt 0) {
        $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path))
        $AvailableFreeBytes = $drive.AvailableFreeSpace
    }
    if ($AvailableFreeBytes -lt $MinimumFreeBytes) {
        throw ("ステージング領域の空き容量が不足しています。必要={0} bytes / 空き={1} bytes" -f $MinimumFreeBytes,$AvailableFreeBytes)
    }
}

function New-SafeUpdateStagingDirectory {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='Updater内部の隔離ステージング領域を作成する関数です。')]
    param(
        [string]$LocalAppDataPath,
        [long]$MinimumFreeBytes = 16MB,
        [long]$AvailableFreeBytes = -1
    )

    # LocalAppDataPathは隔離テストでのみ指定する。通常のUpdater実行ではWindows APIと環境変数の一致を必須とする。
    if ([string]::IsNullOrWhiteSpace($LocalAppDataPath)) {
        $localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
        $environmentPath = [Environment]::GetEnvironmentVariable("LOCALAPPDATA")
        if ([string]::IsNullOrWhiteSpace($localAppData) -or [string]::IsNullOrWhiteSpace($environmentPath)) {
            throw "ユーザー専用のLocalAppDataを特定できないため、安全なステージング領域を作成できません。"
        }

        $localRoot = [IO.Path]::GetFullPath($localAppData).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
        $environmentRoot = [IO.Path]::GetFullPath($environmentPath).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
        if (-not [string]::Equals($localRoot,$environmentRoot,[StringComparison]::OrdinalIgnoreCase)) {
            throw "LOCALAPPDATAとWindowsが返すユーザー専用領域が一致しません。更新を中止しました。"
        }
    } else {
        $localRoot = [IO.Path]::GetFullPath($LocalAppDataPath).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    }

    if (-not (Test-Path -LiteralPath $localRoot -PathType Container)) {
        throw "ユーザー専用のステージング基点が存在しません。"
    }

    $driveRoot = [IO.Path]::GetPathRoot($localRoot)
    $drive = [IO.DriveInfo]::new($driveRoot)
    if ($drive.DriveType -ne [IO.DriveType]::Fixed) {
        throw "ステージング先はローカル固定ディスク上である必要があります。"
    }

    # LocalAppDataに至る全祖先を検査し、junction / symlink経由の脱出を拒否する。
    Assert-NoReparsePointInPath -Path $localRoot

    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $managerRoot = Join-Path $localRoot "PCRoomManager"
    $stagingRoot = Join-Path $managerRoot "UpdateStaging"
    foreach ($directory in @($managerRoot,$stagingRoot)) {
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $directory -ErrorAction Stop)
        }
        Assert-NoReparsePointInPath -Path $directory
        Assert-SafeStagingDirectoryAcl -Path $directory -ExpectedOwnerSid $currentSid
    }

    Assert-SufficientStagingSpace -Path $localRoot -MinimumFreeBytes $MinimumFreeBytes -AvailableFreeBytes $AvailableFreeBytes

    $transactionPath = Join-Path $stagingRoot ([guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $transactionPath -ErrorAction Stop)
    try {
        Assert-NoReparsePointInPath -Path $transactionPath
        Assert-SafeStagingDirectoryAcl -Path $transactionPath -ExpectedOwnerSid $currentSid

        # 作成後にも親階層を再確認し、検査前後の差し替えリスクを小さくする。
        Assert-NoReparsePointInPath -Path $localRoot
        Assert-SafeStagingDirectoryAcl -Path $managerRoot -ExpectedOwnerSid $currentSid
        Assert-SafeStagingDirectoryAcl -Path $stagingRoot -ExpectedOwnerSid $currentSid

        $probePath = Join-Path $transactionPath (".write-test-" + [guid]::NewGuid().ToString("N"))
        try {
            [byte[]]$probeBytes = New-Object byte[] 4096
            for ($index=0; $index -lt $probeBytes.Length; $index++) { $probeBytes[$index] = [byte](($index * 31) % 256) }
            $stream = [IO.File]::Open($probePath,[IO.FileMode]::CreateNew,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
            try {
                $stream.Write($probeBytes,0,$probeBytes.Length)
                $stream.Flush($true)
                $stream.Position = 0
                [byte[]]$readBack = New-Object byte[] $probeBytes.Length
                $readCount = $stream.Read($readBack,0,$readBack.Length)
                if ($readCount -ne $probeBytes.Length) { throw "ステージング領域の読み戻しサイズが一致しません。" }
                for ($index=0; $index -lt $probeBytes.Length; $index++) {
                    if ($readBack[$index] -ne $probeBytes[$index]) { throw "ステージング領域の読み戻し内容が一致しません。" }
                }
            } finally { $stream.Dispose() }
            [IO.File]::Delete($probePath)
            if (Test-Path -LiteralPath $probePath) { throw "ステージング事前検査ファイルを削除できませんでした。" }
        } finally {
            if (Test-Path -LiteralPath $probePath) { [IO.File]::Delete($probePath) }
        }
    } catch {
        try { [IO.Directory]::Delete($transactionPath,$false) } catch { $null = $_ }
        throw ("ステージング領域の安全性・書込検査に失敗しました: " + $_.Exception.Message)
    }

    return $transactionPath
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

    $stagePath = New-SafeUpdateStagingDirectory
    Write-UpdaterLog -Message ("Secure staging directory selected: {0}" -f $stagePath)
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
        if (-not (Test-Path -LiteralPath $stagePath -PathType Container)) { throw "ステージング領域が存在しません。" }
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

    # 展開後・置換直前にステージング経路とACLを再検査する。
    $stagingOwnerSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $normalizedStagePath = [IO.Path]::GetFullPath($stagePath).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $normalizedLocalRoot = [IO.Path]::GetFullPath([Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    if (-not $normalizedStagePath.StartsWith(($normalizedLocalRoot + [IO.Path]::DirectorySeparatorChar),[StringComparison]::OrdinalIgnoreCase)) {
        throw "検証済みステージング領域がLocalAppDataの外側へ移動しています。"
    }
    Assert-NoReparsePointInPath -Path $stagePath
    Assert-SafeStagingDirectoryAcl -Path (Split-Path -Parent (Split-Path -Parent $stagePath)) -ExpectedOwnerSid $stagingOwnerSid
    Assert-SafeStagingDirectoryAcl -Path (Split-Path -Parent $stagePath) -ExpectedOwnerSid $stagingOwnerSid
    Assert-SafeStagingDirectoryAcl -Path $stagePath -ExpectedOwnerSid $stagingOwnerSid
    foreach ($stagedFile in @($manifestPath,$signaturePath,$newScriptPath,$newUpdaterPath)) {
        $stagedItem = Get-Item -LiteralPath $stagedFile -Force -ErrorAction Stop
        if (($stagedItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw ("ステージング内のファイルが再解析ポイントに置き換わっています: " + $stagedFile)
        }
    }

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
    $arguments = '-NoProfile -ExecutionPolicy Bypass -STA -File "{0}" -UpdateCompletedVersion "{1}"' -f $TargetScriptPath,$ExpectedVersion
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
            $arguments = '-NoProfile -ExecutionPolicy Bypass -STA -File "{0}"' -f $TargetScriptPath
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
