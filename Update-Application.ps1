param(
    [Parameter(Mandatory=$true)][string]$TargetScriptPath,
    [Parameter(Mandatory=$true)][string]$ArchivePath,
    [Parameter(Mandatory=$true)][string]$ExpectedVersion,
    [Parameter(Mandatory=$true)][int]$ParentProcessId,
    [switch]$NonInteractive
)

$ErrorActionPreference = "Stop"

$publicKeyXml = "<RSAKeyValue><Modulus>wONZzwC/kEPqEm4ddyWsH81vIfyRx8hDdd7x17mUZownXVySCZ5uha07lIwuU7zWnVKqjRfxjtD6s+TlaHzEbBeUyri5iGVB9l/zbDQNxX4t35Nh+bx/U2kghUy0zKXZwd4mdK/zyFNudVimSP327Iu8bJZ1t9ZvdvfEng3qcmS/SvnkfedQHjl/yRjk2lawbYhAvqgUHJhPjSj6toprE7lwK1XJxeB00TJs6huVgSxiDHQ0YvkmOcXdyOat61eotNabBMg+I8KfA9S4e8fo+/vCHnAbQPQPsnKTXc2WT1zxT6T7TTaKr/IZbl1aAwm25Busw2CsT4zf4m/ioHC8BQ==</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>"
$TargetScriptPath = [IO.Path]::GetFullPath($TargetScriptPath)
$targetDirectory = Split-Path -Parent $TargetScriptPath
if ([string]::Equals((Split-Path -Leaf $targetDirectory), 'プログラム', [StringComparison]::OrdinalIgnoreCase)) {
    $appRoot = Split-Path -Parent $targetDirectory
} else {
    $appRoot = $targetDirectory
}
$programDirectory = Join-Path $appRoot 'プログラム'
$installedAppPath = Join-Path $programDirectory 'PCRoomManager.ps1'
$logDirectory = Join-Path $appRoot 'ログ'
$migrationStatePath = Join-Path (Join-Path $appRoot '状態') '移行状態.json'
$legacyLayout = -not [string]::Equals((Split-Path -Leaf $targetDirectory), 'プログラム', [StringComparison]::OrdinalIgnoreCase)
$updaterLogFileName = if ($legacyLayout -and -not (Test-Path -LiteralPath $migrationStatePath -PathType Leaf)) { 'Updater.log' } else { 'PCRoomManager.log' }
$backupPath = $null
$stagePath = $null
$archiveTempRoot = $null
$appliedRecords = New-Object 'System.Collections.Generic.List[object]'
$backupRecords = New-Object 'System.Collections.Generic.List[object]'
$newProcess = $null
$transactionStatePath = Join-Path (Join-Path $appRoot '状態') '更新状態.json'

function Write-UpdaterLog {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部Updaterログ関数です。ログ追記は確認なしで実施する必要があります。')]
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [ValidateSet("INFO","WARN","ERROR")][string]$Level = "INFO"
    )

    $mutex = $null
    $locked = $false
    try {
        # アプリ本体と同じルートの日本語ログフォルダーへ追記する。
        Assert-NoReparsePointInPath -Path $appRoot
        if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $logDirectory -Force -ErrorAction Stop)
        }
        Assert-NoReparsePointInPath -Path $logDirectory
        $logPath = Join-Path $logDirectory $updaterLogFileName
        Assert-NoReparsePointInPath -Path $logPath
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


function Get-UpdateZipEntryByte {
    param([Parameter(Mandatory=$true)][object]$Entry,[Parameter(Mandatory=$true)][long]$MaximumBytes)
    if ($Entry.Length -lt 0 -or $Entry.Length -gt $MaximumBytes) {
        throw ("ZIP内ファイルのサイズ上限を超えています: {0}" -f $Entry.FullName)
    }
    $stream = $null
    $memory = $null
    try {
        $stream = $Entry.Open()
        $memory = New-Object IO.MemoryStream
        [byte[]]$buffer = New-Object byte[] 8192
        [long]$count = 0
        while (($read = $stream.Read($buffer,0,$buffer.Length)) -gt 0) {
            $count += $read
            if ($count -gt $MaximumBytes) { throw "ZIP内ファイルの展開サイズ上限を超えています。" }
            $memory.Write($buffer,0,$read)
        }
        if ($count -ne $Entry.Length) { throw "ZIPエントリの実サイズが一致しません。" }
        return ,$memory.ToArray()
    } finally {
        if ($memory) { $memory.Dispose() }
        if ($stream) { $stream.Dispose() }
    }
}

function Test-ExtractPortableReleaseArchive {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='署名済みアーカイブを隔離ステージングへ展開する内部処理です。')]
    param(
        [string]$ArchivePath,
        [string]$DestinationPath,
        [string]$ExpectedVersion,
        [string]$PublicKeyXml,
        [string]$RunningUpdaterPath
    )

    if ((Get-Item -LiteralPath $ArchivePath).Length -gt 64MB) {
        throw "更新ZIPが最大サイズ64 MiBを超えています。"
    }
    Add-Type -AssemblyName System.IO.Compression
    $stream = $null
    $archive = $null
    $rsa = $null
    $sha = $null
    $expectedPaths = @(
        "PCRoomManager.vbs",
        "プログラム/PCRoomManager.ps1",
        "プログラム/Update-Application.ps1",
        "プログラム/モジュール/PortableLayout.psm1"
    )
    $expectedDirectories = @("プログラム/","プログラム/モジュール/")
    $limits = @{
        "PCRoomManager.vbs" = 32KB
        "プログラム/PCRoomManager.ps1" = 8MB
        "プログラム/Update-Application.ps1" = 2MB
        "プログラム/モジュール/PortableLayout.psm1" = 1MB
        "release-manifest.json" = 64KB
        "release-manifest.sig" = 4KB
    }

    try {
        $stream = [IO.File]::Open($ArchivePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        $archive = [System.IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Read,$false)
        $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $entries = @{}
        [long]$totalSize = 0

        foreach ($entry in $archive.Entries) {
            $name = ([string]$entry.FullName).Replace([char]92,[char]47)
            if ([string]::IsNullOrWhiteSpace($name) -or $name.Contains("\") -or $name.Contains(":") -or
                $name.StartsWith("/") -or $name -match '(^|/)\.\.?(/|$)' -or $name -match '[\. ](/|$)') {
                throw ("ZIP内に不正な相対パスがあります: {0}" -f $name)
            }
            $normalized = $name.Normalize([Text.NormalizationForm]::FormKC)
            if (-not $seen.Add($normalized)) {
                throw ("ZIP内に大小文字またはUnicode正規化の重複があります: {0}" -f $name)
            }

            $unixType = ($entry.ExternalAttributes -shr 16) -band 0xF000
            if ($unixType -eq 0xA000 -or (($entry.ExternalAttributes -band 0xFFFF) -band [int][IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw ("ZIP内にシンボリックリンクまたは再解析ポイントがあります: {0}" -f $name)
            }

            if ($name.EndsWith("/",[StringComparison]::Ordinal)) {
                if ($name -cnotin $expectedDirectories) {
                    throw ("ZIP内に許可されていないディレクトリがあります: {0}" -f $name)
                }
                continue
            }
            if ($name -cnotin (@($expectedPaths) + @("release-manifest.json","release-manifest.sig"))) {
                throw ("ZIP内に許可されていないファイルがあります: {0}" -f $name)
            }
            if ($entry.Length -gt $limits[$name]) {
                throw ("ZIP内ファイルのサイズ上限を超えています: {0}" -f $name)
            }
            $totalSize += $entry.Length
            if ($totalSize -gt 12MB) { throw "ZIPの合計展開サイズが12 MiBを超えています。" }
            $entries[$name] = $entry
        }

        foreach ($required in (@($expectedPaths) + @("release-manifest.json","release-manifest.sig"))) {
            if (-not $entries.ContainsKey($required)) {
                throw ("ZIP内に必要なファイルがありません: {0}" -f $required)
            }
        }

        $manifestBytes = Get-UpdateZipEntryByte $entries["release-manifest.json"] 64KB
        $signatureText = [Text.Encoding]::UTF8.GetString((Get-UpdateZipEntryByte $entries["release-manifest.sig"] 4KB)).Trim()
        try { $signatureBytes = [Convert]::FromBase64String($signatureText) }
        catch { throw "リリース署名ファイルのBase64形式が不正です。" }

        $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
        $sha = New-Object Security.Cryptography.SHA256CryptoServiceProvider
        try {
            $rsa.FromXmlString($PublicKeyXml)
            if (-not $rsa.VerifyData($manifestBytes,$sha,$signatureBytes)) {
                throw "リリースマニフェストの電子署名が無効です。"
            }
        } finally {
            $sha.Dispose(); $sha = $null
            $rsa.Dispose(); $rsa = $null
        }

        $manifest = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($manifestBytes))
        if ($manifest.schemaVersion -ne 2 -or [string]$manifest.artifactId -cne "portable-app" -or [string]$manifest.version -ne $ExpectedVersion -or
            [string]$manifest.channel -notin @("beta","stable") -or @($manifest.files).Count -ne $expectedPaths.Count) {
            throw "署名済みマニフェストのスキーマ・バージョン・ファイル一覧が不正です。"
        }

        $manifestFiles = @{}
        foreach ($file in @($manifest.files)) {
            $path = [string]$file.path
            if ($path -cnotin $expectedPaths -or $manifestFiles.ContainsKey($path) -or
                [string]$file.sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                (($file.size -isnot [long]) -and ($file.size -isnot [int])) -or
                [long]$file.size -lt 0 -or [long]$file.size -gt $limits[$path]) {
                throw ("署名済みマニフェストのファイル項目が不正です: {0}" -f $path)
            }
            $manifestFiles[$path] = $file
        }

        foreach ($path in $expectedPaths) {
            if (-not $manifestFiles.ContainsKey($path)) {
                throw ("マニフェストに必要なファイルがありません: {0}" -f $path)
            }
            $entry = $entries[$path]
            if ([long]$entry.Length -ne [long]$manifestFiles[$path].size) {
                throw ("ZIPとマニフェストのファイルサイズが一致しません: {0}" -f $path)
            }
            $bytes = Get-UpdateZipEntryByte $entry $limits[$path]
            $hasher = [Security.Cryptography.SHA256]::Create()
            try { $hash = [BitConverter]::ToString($hasher.ComputeHash($bytes)).Replace("-","") }
            finally { $hasher.Dispose() }
            if ($hash -ine [string]$manifestFiles[$path].sha256) {
                throw ("ファイルのSHA-256検証に失敗しました: {0}" -f $path)
            }
            if ($path -ceq "プログラム/Update-Application.ps1") {
                $runningHash = (Get-FileHash -LiteralPath $RunningUpdaterPath -Algorithm SHA256).Hash
                if ($runningHash -ine [string]$manifestFiles[$path].sha256) {
                    throw "実行中UpdaterのSHA-256検証に失敗しました。"
                }
            }
        }

        if (Test-Path -LiteralPath $DestinationPath) {
            throw "ステージング展開先が既に存在します。"
        }
        [void](New-Item -ItemType Directory -Path $DestinationPath -ErrorAction Stop)
        foreach ($path in $expectedPaths) {
            $bytes = Get-UpdateZipEntryByte $entries[$path] $limits[$path]
            $destinationFile = Join-Path $DestinationPath ($path.Replace("/",[IO.Path]::DirectorySeparatorChar))
            $destinationDirectory = Split-Path -Parent $destinationFile
            if (-not (Test-Path -LiteralPath $destinationDirectory -PathType Container)) {
                [void](New-Item -ItemType Directory -Path $destinationDirectory -Force -ErrorAction Stop)
            }
            [IO.File]::WriteAllBytes($destinationFile,$bytes)
        }
        [IO.File]::WriteAllBytes((Join-Path $DestinationPath "release-manifest.json"),$manifestBytes)
        [IO.File]::WriteAllText((Join-Path $DestinationPath "release-manifest.sig"),$signatureText,(New-Object Text.UTF8Encoding($false)))
        return $manifest
    } finally {
        if ($sha) { $sha.Dispose() }
        if ($rsa) { $rsa.Dispose() }
        if ($archive) { $archive.Dispose() }
        if ($stream) { $stream.Dispose() }
    }
}

function Copy-UpdateVerifiedFile {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='更新前スナップショット専用の検証付きコピー処理です。')]
    param([string]$SourcePath,[string]$DestinationPath,[string]$ExpectedHash)
    $parent = Split-Path -Parent $DestinationPath
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop)
    }
    Assert-NoReparsePointInPath -Path $SourcePath
    Assert-NoReparsePointInPath -Path $parent
    if (Test-Path -LiteralPath $DestinationPath) {
        throw ("バックアップ先を上書きしないため中止しました: {0}" -f $DestinationPath)
    }
    [IO.File]::Copy($SourcePath,$DestinationPath,$false)
    $actual = (Get-FileHash -LiteralPath $DestinationPath -Algorithm SHA256).Hash
    if ($actual -ine $ExpectedHash) {
        try { [IO.File]::Delete($DestinationPath) } catch { $null = $_ }
        throw ("コピー後のSHA-256が一致しません: {0}" -f $DestinationPath)
    }
}

function Write-UpdateTransactionState {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='Updater内部のトランザクション状態を記録します。')]
    param([string]$Status,[string]$BackupDirectory,[object[]]$Files,[string]$ErrorMessage)
    $stateDirectory = Split-Path -Parent $transactionStatePath
    if (-not (Test-Path -LiteralPath $stateDirectory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $stateDirectory -Force -ErrorAction Stop)
    }
    Assert-NoReparsePointInPath -Path $stateDirectory
    Assert-NoReparsePointInPath -Path $transactionStatePath
    $state = [ordered]@{
        schemaVersion = 1
        version = $ExpectedVersion
        status = $Status
        updatedAt = [DateTime]::UtcNow.ToString("o")
        backupPath = $BackupDirectory
        files = @($Files)
        error = $ErrorMessage
    }
    $temp = $transactionStatePath + "." + [guid]::NewGuid().ToString("N") + ".tmp"
    try {
        [IO.File]::WriteAllText($temp,(ConvertTo-Json -InputObject $state -Depth 8),(New-Object Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $transactionStatePath -PathType Leaf) {
            try {
                [IO.File]::Replace($temp,$transactionStatePath,$null,$true)
            } catch {
                $stateSwap = $transactionStatePath + ".replace-" + [guid]::NewGuid().ToString("N")
                [IO.File]::Move($transactionStatePath,$stateSwap)
                try {
                    [IO.File]::Move($temp,$transactionStatePath)
                    try { [IO.File]::Delete($stateSwap) } catch { Write-UpdaterLog -Level WARN -Message ("古い更新状態ファイルを削除できませんでした: " + $stateSwap) }
                } catch {
                    if ((Test-Path -LiteralPath $stateSwap -PathType Leaf) -and -not (Test-Path -LiteralPath $transactionStatePath -PathType Leaf)) {
                        [IO.File]::Move($stateSwap,$transactionStatePath)
                    }
                    throw
                }
            }
        } else {
            [IO.File]::Move($temp,$transactionStatePath)
        }
    } finally {
        if (Test-Path -LiteralPath $temp -PathType Leaf) {
            Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
        }
    }
}

function Restore-UpdateSnapshot {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='更新トランザクション失敗時の内部ロールバック処理です。')]
    param([object[]]$Records)
    $errors = New-Object 'System.Collections.Generic.List[string]'
    for ($recordIndex = $Records.Count - 1; $recordIndex -ge 0; $recordIndex--) {
        $record = $Records[$recordIndex]
        try {
            $target = [string]$record.TargetPath
            if ($record.Existed) {
                if (-not (Test-Path -LiteralPath $record.BackupPath -PathType Leaf)) {
                    throw ("復元用バックアップがありません: {0}" -f $record.BackupPath)
                }
                if (Test-Path -LiteralPath $target -PathType Leaf) {
                    $currentHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
                    if ($currentHash -ine [string]$record.NewSha256) {
                        throw ("更新後ファイルが想定外の内容に変更されているため上書きしません: {0}" -f $target)
                    }
                }
                $temp = $target + ".rollback-" + [guid]::NewGuid().ToString("N")
                [IO.File]::Copy([string]$record.BackupPath,$temp,$false)
                $expected = [string]$record.Sha256
                $actual = (Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash
                if ($actual -ine $expected) { throw ("復元ファイルのSHA-256が一致しません: {0}" -f $target) }
                if (Test-Path -LiteralPath $target -PathType Leaf) {
                    $swap = $target + ".rollback-old-" + [guid]::NewGuid().ToString("N")
                    try {
                        [IO.File]::Replace($temp,$target,$swap,$true)
                        try { [IO.File]::Delete($swap) } catch { Write-UpdaterLog -Level WARN -Message ("旧ファイルの一時退避を削除できませんでした: " + $swap) }
                    } catch {
                        if (Test-Path -LiteralPath $swap -PathType Leaf) {
                            if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
                                [IO.File]::Move($swap,$target)
                            }
                            throw
                        }
                        if (Test-Path -LiteralPath $target -PathType Leaf) {
                            [IO.File]::Move($target,$swap)
                            try {
                                [IO.File]::Move($temp,$target)
                                try { [IO.File]::Delete($swap) } catch { Write-UpdaterLog -Level WARN -Message ("ロールバック後の一時退避を削除できませんでした: " + $swap) }
                            } catch {
                                if ((Test-Path -LiteralPath $swap -PathType Leaf) -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
                                    [IO.File]::Move($swap,$target)
                                }
                                throw
                            }
                        } else {
                            throw
                        }
                    }
                } else {
                    [IO.File]::Move($temp,$target)
                }
            } else {
                if (Test-Path -LiteralPath $target -PathType Leaf) {
                    $currentHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
                    if ($currentHash -ine [string]$record.NewSha256) {
                        throw ("更新で追加したファイルが想定外の内容に変更されているため削除しません: {0}" -f $target)
                    }
                    [IO.File]::Delete($target)
                }
            }
        } catch {
            $errors.Add($_.Exception.Message)
        }
    }
    if ($errors.Count -gt 0) {
        throw ("一部ファイルのロールバックに失敗しました: " + ($errors -join " / "))
    }
}

try {
    # ArchivePathはUpdater専用の一時フォルダー内にある場合だけ後始末する。
    $tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $candidateTempRoot = [IO.Path]::GetFullPath((Split-Path -Parent $ArchivePath))
    $candidateParent = [IO.Path]::GetDirectoryName($candidateTempRoot)
    $candidateName = [IO.Path]::GetFileName($candidateTempRoot)
    if ([string]::Equals($candidateParent.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar),$tempBase,[StringComparison]::OrdinalIgnoreCase) -and
        $candidateName.StartsWith("PCRoomManager-Update-",[StringComparison]::OrdinalIgnoreCase)) {
        $archiveTempRoot = $candidateTempRoot
    }
    # BootstrapがLocalAppDataに作成したGUID専用領域も、検証・更新完了後にUpdater自身が削除する。
    $localRoot = [IO.Path]::GetFullPath([Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $bootstrapRoot = Join-Path (Join-Path $localRoot "PCRoomManager") "BootstrapStaging"
    $normalizedBootstrapRoot = [IO.Path]::GetFullPath($bootstrapRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    if ([string]::Equals($candidateParent,$normalizedBootstrapRoot,[StringComparison]::OrdinalIgnoreCase) -and
        $candidateName -match '^[0-9a-fA-F]{32}
    if (-not (Test-Path -LiteralPath $TargetScriptPath -PathType Leaf)) {
        throw ("更新元アプリケーションが見つかりません: {0}" -f $TargetScriptPath)
    }
    if (-not (Test-Path -LiteralPath $ArchivePath -PathType Leaf)) {
        throw "更新ZIPが見つかりません。"
    }

    $deadline = (Get-Date).AddSeconds(90)
    while ($true) {
        $parent = Get-Process -Id $ParentProcessId -ErrorAction SilentlyContinue
        if (-not $parent) { break }
        if ((Get-Date) -ge $deadline) {
            throw "アプリケーションの終了を90秒以内に確認できませんでした。更新を中止しました。"
        }
        Start-Sleep -Milliseconds 300
    }
    Write-UpdaterLog -Message "Parent application exited; continuing portable update."

    Assert-NoReparsePointInPath -Path $appRoot
    Write-UpdaterLog -Message ("Updater started. Version={0}" -f $ExpectedVersion)
    if (-not (Test-Path -LiteralPath $programDirectory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $programDirectory -Force -ErrorAction Stop)
    }
    Assert-NoReparsePointInPath -Path $programDirectory

    $stagePath = New-SafeUpdateStagingDirectory
    Write-UpdaterLog -Message ("Secure staging directory selected: {0}" -f $stagePath)
    $packageStagePath = Join-Path $stagePath "package"
    $manifest = Test-ExtractPortableReleaseArchive -ArchivePath $ArchivePath -DestinationPath $packageStagePath -ExpectedVersion $ExpectedVersion -PublicKeyXml $publicKeyXml -RunningUpdaterPath $PSCommandPath
    Assert-NoReparsePointInPath -Path $stagePath
    Assert-SafeStagingDirectoryAcl -Path $stagePath -ExpectedOwnerSid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    Assert-SafeStagingDirectoryAcl -Path $packageStagePath -ExpectedOwnerSid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)

    $backupDirectory = Join-Path $appRoot "バックアップ"
    if (-not (Test-Path -LiteralPath $backupDirectory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $backupDirectory -ErrorAction Stop)
    }
    Assert-NoReparsePointInPath -Path $backupDirectory
    $backupBase = Join-Path $backupDirectory "更新前"
    if (-not (Test-Path -LiteralPath $backupBase -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $backupBase -ErrorAction Stop)
    }
    Assert-NoReparsePointInPath -Path $backupBase
    $backupName = "{0}_{1}" -f $ExpectedVersion,(Get-Date -Format "yyyyMMdd-HHmmss-fff")
    $backupPath = Join-Path $backupBase $backupName
    if (Test-Path -LiteralPath $backupPath) {
        throw ("更新前バックアップ先が既に存在します。上書きしません: {0}" -f $backupPath)
    }
    [void](New-Item -ItemType Directory -Path $backupPath -ErrorAction Stop)

    [long]$requiredBackupBytes = 16MB
    foreach ($file in @($manifest.files)) {
        $relative = ([string]$file.path).Replace("/",[IO.Path]::DirectorySeparatorChar)
        $target = Join-Path $appRoot $relative
        Assert-NoReparsePointInPath -Path $target
        if (Test-Path -LiteralPath $target) {
            if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
                throw ("更新対象と同名のフォルダーが存在します: {0}" -f $target)
            }
            $requiredBackupBytes += (Get-Item -LiteralPath $target).Length
        }
    }
    if ($TargetScriptPath -ine $installedAppPath -and (Test-Path -LiteralPath $TargetScriptPath -PathType Leaf)) {
        $requiredBackupBytes += (Get-Item -LiteralPath $TargetScriptPath).Length
    }
    $targetDrive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($appRoot))
    if ($targetDrive.AvailableFreeSpace -lt $requiredBackupBytes) {
        throw ("更新先の空き容量が不足しています。必要={0} bytes / 空き={1} bytes" -f $requiredBackupBytes,$targetDrive.AvailableFreeSpace)
    }

    # 更新対象の現行ファイルをすべてバックアップし、ハッシュを照合してから切替を始める。
    foreach ($file in @($manifest.files)) {
        $relative = ([string]$file.path).Replace("/",[IO.Path]::DirectorySeparatorChar)
        $target = Join-Path $appRoot $relative
        $existed = Test-Path -LiteralPath $target -PathType Leaf
        $backupFile = Join-Path $backupPath $relative
        $hash = $null
        if ($existed) {
            $hash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
            Copy-UpdateVerifiedFile -SourcePath $target -DestinationPath $backupFile -ExpectedHash $hash
        }
        $backupRecords.Add([PSCustomObject]@{
            RelativePath = [string]$file.path
            TargetPath = $target
            Existed = [bool]$existed
            BackupPath = $backupFile
            Sha256 = $hash
            NewSha256 = [string]$file.sha256
        })
    }

    $legacyAppBackup = $null
    if ($TargetScriptPath -ine $installedAppPath -and (Test-Path -LiteralPath $TargetScriptPath -PathType Leaf)) {
        $legacyAppBackup = Join-Path $backupPath "旧配置\PCRoomManager.ps1"
        $legacyHash = (Get-FileHash -LiteralPath $TargetScriptPath -Algorithm SHA256).Hash
        Copy-UpdateVerifiedFile -SourcePath $TargetScriptPath -DestinationPath $legacyAppBackup -ExpectedHash $legacyHash
    }

    $backupManifest = [ordered]@{
        schemaVersion = 1
        version = $ExpectedVersion
        createdUtc = [DateTime]::UtcNow.ToString("o")
        files = @($backupRecords.ToArray())
        legacyAppBackup = $legacyAppBackup
    }
    [IO.File]::WriteAllText((Join-Path $backupPath "backup-manifest.json"),(ConvertTo-Json -InputObject $backupManifest -Depth 8),(New-Object Text.UTF8Encoding($false)))
    foreach ($record in $backupRecords) {
        if ($record.Existed) {
            $verify = (Get-FileHash -LiteralPath $record.BackupPath -Algorithm SHA256).Hash
            if ($verify -ine [string]$record.Sha256) { throw ("更新前バックアップの検証に失敗しました: {0}" -f $record.RelativePath) }
        }
    }

    Write-UpdateTransactionState -Status "BackupReady" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $null
    Write-UpdaterLog -Message ("Verified update snapshot created: {0}" -f $backupPath)
    Write-UpdateTransactionState -Status "Applying" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $null

    foreach ($file in @($manifest.files)) {
        $relative = ([string]$file.path).Replace("/",[IO.Path]::DirectorySeparatorChar)
        $staged = Join-Path $packageStagePath $relative
        $target = Join-Path $appRoot $relative
        $parentDirectory = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $parentDirectory -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $parentDirectory -Force -ErrorAction Stop)
        }
        Assert-NoReparsePointInPath -Path $parentDirectory

        $temp = $target + ".update-" + [guid]::NewGuid().ToString("N")
        [IO.File]::Copy($staged,$temp,$false)
        $stagedHash = (Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash
        if ($stagedHash -ine [string]$file.sha256) {
            [IO.File]::Delete($temp)
            throw ("切替直前のSHA-256検証に失敗しました: {0}" -f $relative)
        }

        if (Test-Path -LiteralPath $target -PathType Leaf) {
            $swap = $target + ".replace-" + [guid]::NewGuid().ToString("N")
            try {
                [IO.File]::Replace($temp,$target,$swap,$true)
                try { [IO.File]::Delete($swap) } catch { Write-UpdaterLog -Level WARN -Message ("旧ファイルの一時退避を削除できませんでした: " + $swap) }
            } catch {
                if (Test-Path -LiteralPath $swap -PathType Leaf) {
                    if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
                        [IO.File]::Move($swap,$target)
                    }
                    if (Test-Path -LiteralPath $temp -PathType Leaf) { [IO.File]::Delete($temp) }
                    throw
                }
                if (Test-Path -LiteralPath $target -PathType Leaf) {
                    [IO.File]::Move($target,$swap)
                    try {
                        [IO.File]::Move($temp,$target)
                        try { [IO.File]::Delete($swap) } catch { Write-UpdaterLog -Level WARN -Message ("更新後の一時退避を削除できませんでした: " + $swap) }
                    } catch {
                        if ((Test-Path -LiteralPath $swap -PathType Leaf) -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
                            [IO.File]::Move($swap,$target)
                        }
                        if (Test-Path -LiteralPath $temp -PathType Leaf) { [IO.File]::Delete($temp) }
                        throw
                    }
                } else {
                    throw
                }
            }
        } else {
            [IO.File]::Move($temp,$target)
        }

        $appliedRecords.Add(($backupRecords | Where-Object { $_.TargetPath -ieq $target } | Select-Object -First 1))
        Write-UpdaterLog -Message ("Updated managed file: {0}" -f $relative)
    }

    $powerShellExecutableName = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh.exe" } else { "powershell.exe" }
    $powerShellExe = Join-Path $PSHOME $powerShellExecutableName
    $arguments = '-NoProfile -STA -File "{0}" -UpdateCompletedVersion "{1}" -UpdateCompletedChannel "{2}"' -f $installedAppPath,$ExpectedVersion,[string]$manifest.channel
    $newProcess = Start-Process -FilePath $powerShellExe -ArgumentList $arguments -PassThru -ErrorAction Stop
    Start-Sleep -Seconds 3
    $newProcess.Refresh()
    if ($newProcess.HasExited) {
        throw "更新後のアプリケーションが起動直後に終了しました。旧版へ戻します。"
    }

    Write-UpdateTransactionState -Status "Committed" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $null
    Write-UpdaterLog -Message ("Portable update completed. NewProcessId={0}" -f $newProcess.Id)
    Show-UpdateSuccess -Version $ExpectedVersion -NonInteractive:$NonInteractive
    Write-Output ("PCRoomManager {0} updated successfully." -f $ExpectedVersion)
} catch {
    $failure = $_.Exception.Message
    Write-UpdaterLog -Level ERROR -Message ("Update failed: {0}" -f $failure)
    if ($appliedRecords.Count -gt 0) {
        try {
            if ($newProcess) {
                $newProcess.Refresh()
                if (-not $newProcess.HasExited) {
                    Stop-Process -Id $newProcess.Id -Force -ErrorAction Stop
                    try { Wait-Process -Id $newProcess.Id -Timeout 5 -ErrorAction SilentlyContinue } catch { $null = $_ }
                }
            }
            Restore-UpdateSnapshot -Records @($appliedRecords.ToArray())
            Write-UpdateTransactionState -Status "RolledBack" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $failure
            Write-UpdaterLog -Level WARN -Message "Update snapshot restored."
            if (Test-Path -LiteralPath $TargetScriptPath -PathType Leaf) {
                $powerShellExecutableName = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh.exe" } else { "powershell.exe" }
                $powerShellExe = Join-Path $PSHOME $powerShellExecutableName
                $arguments = '-NoProfile -STA -File "{0}"' -f $TargetScriptPath
                Start-Process -FilePath $powerShellExe -ArgumentList $arguments -ErrorAction Stop
                $failure += [Environment]::NewLine + "旧アプリケーションを再起動しました。"
            }
        } catch {
            $failure += [Environment]::NewLine + "ロールバックに失敗しました: $($_.Exception.Message)"
            try {
                Write-UpdateTransactionState -Status "RecoveryRequired" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $failure
            } catch { $null = $_ }
            Write-UpdaterLog -Level ERROR -Message ("Rollback failed; recovery is required: {0}" -f $_.Exception.Message)
        }
    } else {
        if ($backupPath) {
            try { Write-UpdateTransactionState -Status "FailedBeforeApply" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $failure } catch { $null = $_ }
        }
        Write-UpdaterLog -Level WARN -Message "Update stopped before any managed file was replaced."
    }
    Show-UpdateFailure -Message ("更新を完了できませんでした。" + [Environment]::NewLine + [Environment]::NewLine + $failure) -NonInteractive:$NonInteractive
} finally {
    if ($stagePath -and (Test-Path -LiteralPath $stagePath -PathType Container)) {
        Remove-Item -LiteralPath $stagePath -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($archiveTempRoot -and (Test-Path -LiteralPath $archiveTempRoot -PathType Container)) {
        Remove-Item -LiteralPath $archiveTempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
) {
        Assert-NoReparsePointInPath -Path $candidateTempRoot
        Assert-SafeStagingDirectoryAcl -Path $candidateTempRoot -ExpectedOwnerSid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
        $archiveTempRoot = $candidateTempRoot
    }

    if (-not (Test-Path -LiteralPath $TargetScriptPath -PathType Leaf)) {
        throw ("更新元アプリケーションが見つかりません: {0}" -f $TargetScriptPath)
    }
    if (-not (Test-Path -LiteralPath $ArchivePath -PathType Leaf)) {
        throw "更新ZIPが見つかりません。"
    }

    $deadline = (Get-Date).AddSeconds(90)
    while ($true) {
        $parent = Get-Process -Id $ParentProcessId -ErrorAction SilentlyContinue
        if (-not $parent) { break }
        if ((Get-Date) -ge $deadline) {
            throw "アプリケーションの終了を90秒以内に確認できませんでした。更新を中止しました。"
        }
        Start-Sleep -Milliseconds 300
    }
    Write-UpdaterLog -Message "Parent application exited; continuing portable update."

    Assert-NoReparsePointInPath -Path $appRoot
    Write-UpdaterLog -Message ("Updater started. Version={0}" -f $ExpectedVersion)
    if (-not (Test-Path -LiteralPath $programDirectory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $programDirectory -Force -ErrorAction Stop)
    }
    Assert-NoReparsePointInPath -Path $programDirectory

    $stagePath = New-SafeUpdateStagingDirectory
    Write-UpdaterLog -Message ("Secure staging directory selected: {0}" -f $stagePath)
    $packageStagePath = Join-Path $stagePath "package"
    $manifest = Test-ExtractPortableReleaseArchive -ArchivePath $ArchivePath -DestinationPath $packageStagePath -ExpectedVersion $ExpectedVersion -PublicKeyXml $publicKeyXml -RunningUpdaterPath $PSCommandPath
    Assert-NoReparsePointInPath -Path $stagePath
    Assert-SafeStagingDirectoryAcl -Path $stagePath -ExpectedOwnerSid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    Assert-SafeStagingDirectoryAcl -Path $packageStagePath -ExpectedOwnerSid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)

    $backupDirectory = Join-Path $appRoot "バックアップ"
    if (-not (Test-Path -LiteralPath $backupDirectory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $backupDirectory -ErrorAction Stop)
    }
    Assert-NoReparsePointInPath -Path $backupDirectory
    $backupBase = Join-Path $backupDirectory "更新前"
    if (-not (Test-Path -LiteralPath $backupBase -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $backupBase -ErrorAction Stop)
    }
    Assert-NoReparsePointInPath -Path $backupBase
    $backupName = "{0}_{1}" -f $ExpectedVersion,(Get-Date -Format "yyyyMMdd-HHmmss-fff")
    $backupPath = Join-Path $backupBase $backupName
    if (Test-Path -LiteralPath $backupPath) {
        throw ("更新前バックアップ先が既に存在します。上書きしません: {0}" -f $backupPath)
    }
    [void](New-Item -ItemType Directory -Path $backupPath -ErrorAction Stop)

    [long]$requiredBackupBytes = 16MB
    foreach ($file in @($manifest.files)) {
        $relative = ([string]$file.path).Replace("/",[IO.Path]::DirectorySeparatorChar)
        $target = Join-Path $appRoot $relative
        Assert-NoReparsePointInPath -Path $target
        if (Test-Path -LiteralPath $target) {
            if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
                throw ("更新対象と同名のフォルダーが存在します: {0}" -f $target)
            }
            $requiredBackupBytes += (Get-Item -LiteralPath $target).Length
        }
    }
    if ($TargetScriptPath -ine $installedAppPath -and (Test-Path -LiteralPath $TargetScriptPath -PathType Leaf)) {
        $requiredBackupBytes += (Get-Item -LiteralPath $TargetScriptPath).Length
    }
    $targetDrive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($appRoot))
    if ($targetDrive.AvailableFreeSpace -lt $requiredBackupBytes) {
        throw ("更新先の空き容量が不足しています。必要={0} bytes / 空き={1} bytes" -f $requiredBackupBytes,$targetDrive.AvailableFreeSpace)
    }

    # 更新対象の現行ファイルをすべてバックアップし、ハッシュを照合してから切替を始める。
    foreach ($file in @($manifest.files)) {
        $relative = ([string]$file.path).Replace("/",[IO.Path]::DirectorySeparatorChar)
        $target = Join-Path $appRoot $relative
        $existed = Test-Path -LiteralPath $target -PathType Leaf
        $backupFile = Join-Path $backupPath $relative
        $hash = $null
        if ($existed) {
            $hash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
            Copy-UpdateVerifiedFile -SourcePath $target -DestinationPath $backupFile -ExpectedHash $hash
        }
        $backupRecords.Add([PSCustomObject]@{
            RelativePath = [string]$file.path
            TargetPath = $target
            Existed = [bool]$existed
            BackupPath = $backupFile
            Sha256 = $hash
            NewSha256 = [string]$file.sha256
        })
    }

    $legacyAppBackup = $null
    if ($TargetScriptPath -ine $installedAppPath -and (Test-Path -LiteralPath $TargetScriptPath -PathType Leaf)) {
        $legacyAppBackup = Join-Path $backupPath "旧配置\PCRoomManager.ps1"
        $legacyHash = (Get-FileHash -LiteralPath $TargetScriptPath -Algorithm SHA256).Hash
        Copy-UpdateVerifiedFile -SourcePath $TargetScriptPath -DestinationPath $legacyAppBackup -ExpectedHash $legacyHash
    }

    $backupManifest = [ordered]@{
        schemaVersion = 1
        version = $ExpectedVersion
        createdUtc = [DateTime]::UtcNow.ToString("o")
        files = @($backupRecords.ToArray())
        legacyAppBackup = $legacyAppBackup
    }
    [IO.File]::WriteAllText((Join-Path $backupPath "backup-manifest.json"),(ConvertTo-Json -InputObject $backupManifest -Depth 8),(New-Object Text.UTF8Encoding($false)))
    foreach ($record in $backupRecords) {
        if ($record.Existed) {
            $verify = (Get-FileHash -LiteralPath $record.BackupPath -Algorithm SHA256).Hash
            if ($verify -ine [string]$record.Sha256) { throw ("更新前バックアップの検証に失敗しました: {0}" -f $record.RelativePath) }
        }
    }

    Write-UpdateTransactionState -Status "BackupReady" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $null
    Write-UpdaterLog -Message ("Verified update snapshot created: {0}" -f $backupPath)
    Write-UpdateTransactionState -Status "Applying" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $null

    foreach ($file in @($manifest.files)) {
        $relative = ([string]$file.path).Replace("/",[IO.Path]::DirectorySeparatorChar)
        $staged = Join-Path $packageStagePath $relative
        $target = Join-Path $appRoot $relative
        $parentDirectory = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $parentDirectory -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $parentDirectory -Force -ErrorAction Stop)
        }
        Assert-NoReparsePointInPath -Path $parentDirectory

        $temp = $target + ".update-" + [guid]::NewGuid().ToString("N")
        [IO.File]::Copy($staged,$temp,$false)
        $stagedHash = (Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash
        if ($stagedHash -ine [string]$file.sha256) {
            [IO.File]::Delete($temp)
            throw ("切替直前のSHA-256検証に失敗しました: {0}" -f $relative)
        }

        if (Test-Path -LiteralPath $target -PathType Leaf) {
            $swap = $target + ".replace-" + [guid]::NewGuid().ToString("N")
            try {
                [IO.File]::Replace($temp,$target,$swap,$true)
                try { [IO.File]::Delete($swap) } catch { Write-UpdaterLog -Level WARN -Message ("旧ファイルの一時退避を削除できませんでした: " + $swap) }
            } catch {
                if (Test-Path -LiteralPath $swap -PathType Leaf) {
                    if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
                        [IO.File]::Move($swap,$target)
                    }
                    if (Test-Path -LiteralPath $temp -PathType Leaf) { [IO.File]::Delete($temp) }
                    throw
                }
                if (Test-Path -LiteralPath $target -PathType Leaf) {
                    [IO.File]::Move($target,$swap)
                    try {
                        [IO.File]::Move($temp,$target)
                        try { [IO.File]::Delete($swap) } catch { Write-UpdaterLog -Level WARN -Message ("更新後の一時退避を削除できませんでした: " + $swap) }
                    } catch {
                        if ((Test-Path -LiteralPath $swap -PathType Leaf) -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
                            [IO.File]::Move($swap,$target)
                        }
                        if (Test-Path -LiteralPath $temp -PathType Leaf) { [IO.File]::Delete($temp) }
                        throw
                    }
                } else {
                    throw
                }
            }
        } else {
            [IO.File]::Move($temp,$target)
        }

        $appliedRecords.Add(($backupRecords | Where-Object { $_.TargetPath -ieq $target } | Select-Object -First 1))
        Write-UpdaterLog -Message ("Updated managed file: {0}" -f $relative)
    }

    $powerShellExecutableName = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh.exe" } else { "powershell.exe" }
    $powerShellExe = Join-Path $PSHOME $powerShellExecutableName
    $arguments = '-NoProfile -STA -File "{0}" -UpdateCompletedVersion "{1}" -UpdateCompletedChannel "{2}"' -f $installedAppPath,$ExpectedVersion,[string]$manifest.channel
    $newProcess = Start-Process -FilePath $powerShellExe -ArgumentList $arguments -PassThru -ErrorAction Stop
    Start-Sleep -Seconds 3
    $newProcess.Refresh()
    if ($newProcess.HasExited) {
        throw "更新後のアプリケーションが起動直後に終了しました。旧版へ戻します。"
    }

    Write-UpdateTransactionState -Status "Committed" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $null
    Write-UpdaterLog -Message ("Portable update completed. NewProcessId={0}" -f $newProcess.Id)
    Show-UpdateSuccess -Version $ExpectedVersion -NonInteractive:$NonInteractive
    Write-Output ("PCRoomManager {0} updated successfully." -f $ExpectedVersion)
} catch {
    $failure = $_.Exception.Message
    Write-UpdaterLog -Level ERROR -Message ("Update failed: {0}" -f $failure)
    if ($appliedRecords.Count -gt 0) {
        try {
            if ($newProcess) {
                $newProcess.Refresh()
                if (-not $newProcess.HasExited) {
                    Stop-Process -Id $newProcess.Id -Force -ErrorAction Stop
                    try { Wait-Process -Id $newProcess.Id -Timeout 5 -ErrorAction SilentlyContinue } catch { $null = $_ }
                }
            }
            Restore-UpdateSnapshot -Records @($appliedRecords.ToArray())
            Write-UpdateTransactionState -Status "RolledBack" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $failure
            Write-UpdaterLog -Level WARN -Message "Update snapshot restored."
            if (Test-Path -LiteralPath $TargetScriptPath -PathType Leaf) {
                $powerShellExecutableName = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh.exe" } else { "powershell.exe" }
                $powerShellExe = Join-Path $PSHOME $powerShellExecutableName
                $arguments = '-NoProfile -STA -File "{0}"' -f $TargetScriptPath
                Start-Process -FilePath $powerShellExe -ArgumentList $arguments -ErrorAction Stop
                $failure += [Environment]::NewLine + "旧アプリケーションを再起動しました。"
            }
        } catch {
            $failure += [Environment]::NewLine + "ロールバックに失敗しました: $($_.Exception.Message)"
            try {
                Write-UpdateTransactionState -Status "RecoveryRequired" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $failure
            } catch { $null = $_ }
            Write-UpdaterLog -Level ERROR -Message ("Rollback failed; recovery is required: {0}" -f $_.Exception.Message)
        }
    } else {
        if ($backupPath) {
            try { Write-UpdateTransactionState -Status "FailedBeforeApply" -BackupDirectory $backupPath -Files @($backupRecords.ToArray()) -ErrorMessage $failure } catch { $null = $_ }
        }
        Write-UpdaterLog -Level WARN -Message "Update stopped before any managed file was replaced."
    }
    Show-UpdateFailure -Message ("更新を完了できませんでした。" + [Environment]::NewLine + [Environment]::NewLine + $failure) -NonInteractive:$NonInteractive
} finally {
    if ($stagePath -and (Test-Path -LiteralPath $stagePath -PathType Container)) {
        Remove-Item -LiteralPath $stagePath -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($archiveTempRoot -and (Test-Path -LiteralPath $archiveTempRoot -PathType Container)) {
        Remove-Item -LiteralPath $archiveTempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
