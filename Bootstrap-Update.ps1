#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$UpdateCompletedVersion,
    [switch]$NonInteractive
)

$ErrorActionPreference = "Stop"
Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
Import-Module Microsoft.PowerShell.Security -ErrorAction Stop
$publicKeyXml = "<RSAKeyValue><Modulus>wONZzwC/kEPqEm4ddyWsH81vIfyRx8hDdd7x17mUZownXVySCZ5uha07lIwuU7zWnVKqjRfxjtD6s+TlaHzEbBeUyri5iGVB9l/zbDQNxX4t35Nh+bx/U2kghUy0zKXZwd4mdK/zyFNudVimSP327Iu8bJZ1t9ZvdvfEng3qcmS/SvnkfedQHjl/yRjk2lawbYhAvqgUHJhPjSj6toprE7lwK1XJxeB00TJs6huVgSxiDHQ0YvkmOcXdyOat61eotNabBMg+I8KfA9S4e8fo+/vCHnAbQPQPsnKTXc2WT1zxT6T7TTaKr/IZbl1aAwm25Busw2CsT4zf4m/ioHC8BQ==</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>"
$bootstrapVersion = "__PCR_VERSION__"
$bootstrapChannel = "__PCR_CHANNEL__"
$portableAsset = "__PCR_PORTABLE_ASSET__"

function Show-BootstrapFailure {
    param([string]$Message,[switch]$NonInteractive)
    if ($NonInteractive) { Write-Output ("BOOTSTRAP_FAILURE: " + $Message); return }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [Windows.Forms.MessageBox]::Show(
            $Message,"PCRoomManager 更新エラー",
            [Windows.Forms.MessageBoxButtons]::OK,
            [Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } catch { Write-Warning $Message }
}

function Restore-LegacyApplicationAfterBootstrapFailure {
    param([string]$TargetPath)
    $backupPath = $TargetPath + ".previous"
    if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $TargetPath -PathType Leaf)) {
        return $false
    }
    $runningHash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash
    $targetHash = (Get-FileHash -LiteralPath $TargetPath -Algorithm SHA256).Hash
    if ($runningHash -ine $targetHash) {
        throw "Bootstrap実行ファイルが更新後に変更されているため、旧アプリへ戻しません。"
    }
    $tempPath = $TargetPath + ".restore-" + [guid]::NewGuid().ToString("N")
    $replaceBackupPath = $TargetPath + ".bootstrap-" + [guid]::NewGuid().ToString("N") + ".bak"
    try {
        [IO.File]::Copy($backupPath,$tempPath,$false)
        # File.Replaceには有効な退避先パスを渡し、置換前のBootstrapを一時退避する。
        [IO.File]::Replace($tempPath,$TargetPath,$replaceBackupPath,$true)
        return $true
    } finally {
        if (Test-Path -LiteralPath $tempPath -PathType Leaf) {
            [IO.File]::Delete($tempPath)
        }
        if (Test-Path -LiteralPath $replaceBackupPath -PathType Leaf) {
            try { [IO.File]::Delete($replaceBackupPath) } catch { $null = $_ }
        }
    }
}

function Assert-BootstrapNoReparsePoint {
    param([Parameter(Mandatory=$true)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($full)
    $current = $root
    foreach ($part in ($full.Substring($root.Length) -split '[\\/]' | Where-Object { $_ })) {
        $current = Join-Path $current $part
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw ("再解析ポイントを含むパスは使用できません: " + $current)
            }
        }
    }
}

function Initialize-BootstrapStagingDirectory {
    $local = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    $envLocal = [Environment]::GetEnvironmentVariable("LOCALAPPDATA")
    if ([string]::IsNullOrWhiteSpace($local) -or [string]::IsNullOrWhiteSpace($envLocal)) {
        throw "ユーザー専用のLocalAppDataを特定できません。"
    }
    $local = [IO.Path]::GetFullPath($local).TrimEnd('\')
    $envLocal = [IO.Path]::GetFullPath($envLocal).TrimEnd('\')
    if (-not [string]::Equals($local,$envLocal,[StringComparison]::OrdinalIgnoreCase)) {
        throw "LOCALAPPDATAとWindowsが返すパスが一致しません。"
    }
    Assert-BootstrapNoReparsePoint -Path $local
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $root = Join-Path $local "PCRoomManager\BootstrapStaging"
    foreach ($dir in @((Join-Path $local "PCRoomManager"),$root)) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $dir -ErrorAction Stop)
        }
        Assert-BootstrapNoReparsePoint -Path $dir
        $acl = Get-Acl -LiteralPath $dir -ErrorAction Stop
        if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -ine $sid.Value) {
            throw ("ステージング領域の所有者が現在のユーザーではありません: " + $dir)
        }
        foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
                $rule.IdentityReference.Value -in @("S-1-1-0","S-1-5-11","S-1-5-32-545") -and
                ($rule.FileSystemRights -band ([Security.AccessControl.FileSystemRights]::Write -bor [Security.AccessControl.FileSystemRights]::Modify -bor [Security.AccessControl.FileSystemRights]::FullControl)) -ne 0) {
                throw ("不特定ユーザーに書込権限を与えるACLがあります: " + $dir)
            }
        }
    }
    $path = Join-Path $root ([guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $path -ErrorAction Stop)
    try {
        $security = New-Object Security.AccessControl.DirectorySecurity
        $security.SetAccessRuleProtection($true,$false)
        $security.SetOwner($sid)
        $inherit = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
        $prop = [Security.AccessControl.PropagationFlags]::None
        $allow = [Security.AccessControl.AccessControlType]::Allow
        $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid,[Security.AccessControl.FileSystemRights]::FullControl,$inherit,$prop,$allow)))
        $system = New-Object Security.Principal.SecurityIdentifier("S-1-5-18")
        $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($system,[Security.AccessControl.FileSystemRights]::FullControl,$inherit,$prop,$allow)))
        Set-Acl -LiteralPath $path -AclObject $security -ErrorAction Stop
        $check = Get-Acl -LiteralPath $path -ErrorAction Stop
        if ($check.GetOwner([Security.Principal.SecurityIdentifier]).Value -ine $sid.Value) {
            throw "作成したステージング領域の所有者を確認できません。"
        }
        Assert-BootstrapNoReparsePoint -Path $path
        return $path
    } catch {
        try { [IO.Directory]::Delete($path,$true) } catch { $null = $_ }
        throw
    }
}

function Assert-BootstrapDownloadUri {
    param([string]$Url,[string]$ExpectedPath)
    $uri = $null
    if (-not [Uri]::TryCreate($Url,[UriKind]::Absolute,[ref]$uri)) { throw "ダウンロードURLが不正です。" }
    if ($uri.UserInfo -or $uri.Fragment -or $uri.Scheme -cne "https" -or $uri.Port -ne 443) {
        throw "HTTPS以外、ユーザー情報またはフラグメントを含むURLは許可されません。"
    }
    if ($uri.Host -ceq "github.com") {
        if ($uri.Query -or $uri.AbsolutePath -cne $ExpectedPath) { throw "GitHubリリースURLが固定値と一致しません。" }
    } elseif ($uri.Host -in @("release-assets.githubusercontent.com","objects.githubusercontent.com")) {
        if (-not $uri.Query -or $uri.AbsolutePath -notmatch '^/.+') { throw "GitHub CDN URLの形式が不正です。" }
    } else {
        throw ("許可されていないダウンロードホストです: " + $uri.Host)
    }
    return $uri
}

function Save-BootstrapDownload {
    param([string]$Url,[string]$DestinationPath,[string]$ExpectedPath,[long]$MaximumBytes)
    $current = $Url
    for ($redirect = 0; $redirect -le 5; $redirect++) {
        $uri = Assert-BootstrapDownloadUri -Url $current -ExpectedPath $ExpectedPath
        $request = [Net.HttpWebRequest]::Create($uri)
        $request.Method = "GET"
        $request.UserAgent = "PCRoomManager-Bootstrap"
        $request.Accept = "application/octet-stream"
        $request.Timeout = 30000
        $request.ReadWriteTimeout = 30000
        $request.AllowAutoRedirect = $false
        $response = $null
        $inputStream = $null
        $outputStream = $null
        try {
            try { $response = $request.GetResponse() }
            catch [Net.WebException] {
                if ($_.Exception.Response) { $response = [Net.HttpWebResponse]$_.Exception.Response } else { throw }
            }
            $status = [int]$response.StatusCode
            if ($status -in @(301,302,303,307,308)) {
                if ($redirect -ge 5) { throw "リダイレクト回数が上限を超えました。" }
                $location = [string]$response.Headers["Location"]
                if ([string]::IsNullOrWhiteSpace($location)) { throw "リダイレクト先がありません。" }
                $current = ([Uri]::new($uri,$location)).AbsoluteUri
                continue
            }
            if ($status -ne 200) { throw ("ダウンロードのHTTPステータスが不正です: " + $status) }
            if ($response.ContentLength -gt $MaximumBytes) { throw "ダウンロードサイズが上限を超えています。" }
            $inputStream = $response.GetResponseStream()
            $outputStream = [IO.File]::Open($DestinationPath,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
            [byte[]]$buffer = New-Object byte[] 65536
            [long]$received = 0
            while (($count = $inputStream.Read($buffer,0,$buffer.Length)) -gt 0) {
                $received += $count
                if ($received -gt $MaximumBytes) { throw "受信サイズが上限を超えています。" }
                $outputStream.Write($buffer,0,$count)
            }
            if ($response.ContentLength -ge 0 -and $received -ne $response.ContentLength) {
                throw "ダウンロードが途中で終了しました。"
            }
            $outputStream.Flush()
            return
        } finally {
            if ($outputStream) { $outputStream.Dispose() }
            if ($inputStream) { $inputStream.Dispose() }
            if ($response) { $response.Dispose() }
        }
    }
    throw "ダウンロードに失敗しました。"
}

function Read-BootstrapZipEntry {
    param([object]$Entry,[long]$MaximumBytes)
    if ($Entry.Length -lt 0 -or $Entry.Length -gt $MaximumBytes) {
        throw ("ZIP内ファイルのサイズ上限を超えています: " + $Entry.FullName)
    }
    $stream = $null
    $memory = $null
    try {
        $stream = $Entry.Open()
        $memory = New-Object IO.MemoryStream
        [byte[]]$buffer = New-Object byte[] 8192
        [long]$total = 0
        while (($count = $stream.Read($buffer,0,$buffer.Length)) -gt 0) {
            $total += $count
            if ($total -gt $MaximumBytes) { throw "ZIP展開サイズが上限を超えています。" }
            $memory.Write($buffer,0,$count)
        }
        if ($total -ne $Entry.Length) { throw "ZIP内ファイルの実サイズが一致しません。" }
        return ,$memory.ToArray()
    } finally {
        if ($memory) { $memory.Dispose() }
        if ($stream) { $stream.Dispose() }
    }
}

function Test-BootstrapPortableArchive {
    param([string]$ArchivePath,[string]$DestinationPath)
    if ((Get-Item -LiteralPath $ArchivePath).Length -gt 64MB) { throw "portable ZIPが64 MiBを超えています。" }
    Add-Type -AssemblyName System.IO.Compression
    $expectedFiles = @(
        "Recover-UpdateTransaction.ps1",
        "PCRoomManager.vbs",
        "プログラム/PCRoomManager.ps1",
        "プログラム/Update-Application.ps1",
        "プログラム/モジュール/PortableLayout.psm1"
    )
    $expectedDirectories = @("プログラム/","プログラム/モジュール/")
    $limits = @{
        "Recover-UpdateTransaction.ps1" = 256KB
        "PCRoomManager.vbs" = 32KB
        "プログラム/PCRoomManager.ps1" = 8MB
        "プログラム/Update-Application.ps1" = 2MB
        "プログラム/モジュール/PortableLayout.psm1" = 1MB
        "release-manifest.json" = 64KB
        "release-manifest.sig" = 4KB
    }
    $stream = $null
    $archive = $null
    $rsa = $null
    $sha = $null
    try {
        $stream = [IO.File]::Open($ArchivePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        $archive = New-Object System.IO.Compression.ZipArchive($stream,[System.IO.Compression.ZipArchiveMode]::Read,$false)
        $entries = @{}
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        [long]$total = 0
        foreach ($entry in $archive.Entries) {
            $name = ([string]$entry.FullName).Replace([char]92,[char]47)
            if ([string]::IsNullOrWhiteSpace($name) -or $name.Contains("\") -or $name.Contains(":") -or $name.StartsWith("/") -or $name -match '(^|/)\.\.?(/|$)' -or $name -match '[\. ](/|$)') {
                throw ("ZIP内に不正なパスがあります: " + $name)
            }
            if (-not $seen.Add($name.Normalize([Text.NormalizationForm]::FormKC))) { throw ("ZIP内に重複エントリがあります: " + $name) }
            $unixType = ($entry.ExternalAttributes -shr 16) -band 0xF000
            if ($unixType -eq 0xA000 -or (($entry.ExternalAttributes -band 0xFFFF) -band [int][IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw ("ZIP内にリンクまたは再解析ポイントがあります: " + $name)
            }
            if ($name.EndsWith("/",[StringComparison]::Ordinal)) {
                if ($name -cnotin $expectedDirectories) { throw ("許可されていないZIPディレクトリです: " + $name) }
                continue
            }
            if ($name -cnotin (@($expectedFiles)+@("release-manifest.json","release-manifest.sig"))) {
                throw ("許可されていないZIPファイルです: " + $name)
            }
            if ($entry.Length -gt $limits[$name]) { throw ("ZIP内ファイルの上限を超えています: " + $name) }
            $total += $entry.Length
            if ($total -gt 12MB) { throw "ZIPの合計展開サイズが12 MiBを超えています。" }
            $entries[$name] = $entry
        }
        $expectedEntries = @($expectedFiles)+@("release-manifest.json","release-manifest.sig")
        if ($entries.Count -ne $expectedEntries.Count) { throw "portable ZIPのファイル数が一致しません。" }
        foreach ($name in $expectedEntries) { if (-not $entries.ContainsKey($name)) { throw ("必要なファイルがありません: " + $name) } }

        $manifestBytes = Read-BootstrapZipEntry $entries["release-manifest.json"] 64KB
        $signatureText = [Text.Encoding]::UTF8.GetString((Read-BootstrapZipEntry $entries["release-manifest.sig"] 4KB)).Trim()
        try { $signature = [Convert]::FromBase64String($signatureText) } catch { throw "署名ファイルのBase64形式が不正です。" }
        $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
        $sha = New-Object Security.Cryptography.SHA256CryptoServiceProvider
        try {
            $rsa.FromXmlString($publicKeyXml)
            if (-not $rsa.VerifyData($manifestBytes,$sha,$signature)) { throw "portable ZIPの署名が無効です。" }
        } finally { $sha.Dispose(); $sha = $null; $rsa.Dispose(); $rsa = $null }

        $manifest = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($manifestBytes))
        if ($manifest.schemaVersion -ne 2 -or [string]$manifest.artifactId -cne "portable-app" -or
            [string]$manifest.version -cne $bootstrapVersion -or [string]$manifest.channel -cne $bootstrapChannel -or
            @($manifest.files).Count -ne $expectedFiles.Count) {
            throw "署名済みマニフェストのartifactId・バージョン・チャンネル・ファイル一覧が不正です。"
        }
        $manifestFiles = @{}
        foreach ($file in @($manifest.files)) {
            $path = [string]$file.path
            if ($path -cnotin $expectedFiles -or $manifestFiles.ContainsKey($path) -or
                [string]$file.sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
                $file.size -isnot [long] -and $file.size -isnot [int] -or
                [long]$file.size -lt 0 -or [long]$file.size -gt $limits[$path]) {
                throw ("署名済みマニフェストの項目が不正です: " + $path)
            }
            $manifestFiles[$path] = $file
        }
        foreach ($path in $expectedFiles) {
            if (-not $manifestFiles.ContainsKey($path)) { throw ("マニフェストに必要なファイルがありません: " + $path) }
            $entry = $entries[$path]
            if ([long]$entry.Length -ne [long]$manifestFiles[$path].size) { throw ("ファイルサイズが一致しません: " + $path) }
            $bytes = Read-BootstrapZipEntry $entry $limits[$path]
            $hasher = [Security.Cryptography.SHA256]::Create()
            try { $actualHash = [BitConverter]::ToString($hasher.ComputeHash($bytes)).Replace("-","") } finally { $hasher.Dispose() }
            if ($actualHash -ine [string]$manifestFiles[$path].sha256) { throw ("SHA-256が一致しません: " + $path) }
            if ($path -ceq "プログラム/Update-Application.ps1") { $updaterBytes = $bytes }
        }
        if (-not $updaterBytes -or $updaterBytes.Length -eq 0) { throw "検証済みUpdaterを取得できません。" }
        [IO.File]::WriteAllBytes((Join-Path $DestinationPath "Update-Application.ps1"),$updaterBytes)
        return (Join-Path $DestinationPath "Update-Application.ps1")
    } finally {
        if ($sha) { $sha.Dispose() }
        if ($rsa) { $rsa.Dispose() }
        if ($archive) { $archive.Dispose() }
        if ($stream) { $stream.Dispose() }
    }
}

$stagingPath = $null
$handoffStarted = $false
try {
    if ($bootstrapVersion -notmatch '^\d+\.\d+\.\d+$' -or $bootstrapChannel -notin @("beta","stable") -or
        $portableAsset -cne ("PCRoomManager-v" + $bootstrapVersion + "-portable.zip")) {
        throw "Bootstrapに固定されたリリース情報が不正です。"
    }
    if ($UpdateCompletedVersion -and $UpdateCompletedVersion -cne $bootstrapVersion) {
        throw "旧Updaterから渡されたバージョンがBootstrapの固定値と一致しません。"
    }
    $targetScriptPath = [IO.Path]::GetFullPath($PSCommandPath)
    if (-not (Test-Path -LiteralPath $targetScriptPath -PathType Leaf)) { throw "Bootstrapの実行ファイルが見つかりません。" }
    $stagingPath = Initialize-BootstrapStagingDirectory
    $expectedPath = "/RsClad-STUDIO/PCRoomManager/releases/download/v$bootstrapVersion/$portableAsset"
    $downloadUrl = "https://github.com/RsClad-STUDIO/PCRoomManager/releases/download/v$bootstrapVersion/$portableAsset"
    $zipPath = Join-Path $stagingPath $portableAsset
    Save-BootstrapDownload -Url $downloadUrl -DestinationPath $zipPath -ExpectedPath $expectedPath -MaximumBytes 64MB
    $updaterPath = Test-BootstrapPortableArchive -ArchivePath $zipPath -DestinationPath $stagingPath
    $powerShellExe = Join-Path $PSHOME "powershell.exe"
    if (-not (Test-Path -LiteralPath $powerShellExe -PathType Leaf)) { throw "Windows PowerShell実行ファイルが見つかりません。" }
    $argumentLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -TargetScriptPath "{1}" -ArchivePath "{2}" -ExpectedVersion "{3}" -ParentProcessId {4} -NonInteractive' -f $updaterPath,$targetScriptPath,$zipPath,$bootstrapVersion,$PID
    $process = Start-Process -FilePath $powerShellExe -ArgumentList $argumentLine -WindowStyle Hidden -PassThru -ErrorAction Stop
    if (-not $process -or $process.Id -le 0) { throw "新Updaterを起動できませんでした。" }
    Start-Sleep -Milliseconds 500
    $process.Refresh()
    if ($process.HasExited) { throw "新Updaterが起動直後に終了しました。" }
    $handoffStarted = $true
    Write-Output ("BOOTSTRAP_HANDOFF: Version={0}; UpdaterPID={1}" -f $bootstrapVersion,$process.Id)
    # v0.0.9旧Updaterは、置換後アプリが3秒後も動作中か確認する。
    # 新UpdaterはBootstrapの終了を待つため、旧Updaterの確認完了後にBootstrapを終了する。
    if ($UpdateCompletedVersion) { Start-Sleep -Seconds 4 }
} catch {
    $failureMessage = $_.Exception.Message
    try {
        if (Restore-LegacyApplicationAfterBootstrapFailure -TargetPath ([IO.Path]::GetFullPath($PSCommandPath))) {
            $failureMessage += [Environment]::NewLine + "旧アプリケーションを復元しました。"
        }
    } catch {
        $failureMessage += [Environment]::NewLine + ("旧アプリケーションの復元にも失敗しました: " + $_.Exception.Message)
    }
    Show-BootstrapFailure -Message ("新Updaterへの移行を開始できませんでした。" + [Environment]::NewLine + $failureMessage) -NonInteractive:$NonInteractive
} finally {
    # ZIPは新Updaterが読み終わるまで必要なため、Updater側のfinallyで専用領域ごと削除する。
    if ($stagingPath -and -not $handoffStarted) {
        try { Remove-Item -LiteralPath $stagingPath -Recurse -Force -ErrorAction SilentlyContinue } catch { $null = $_ }
    }
}
