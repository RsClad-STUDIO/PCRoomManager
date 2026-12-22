param(
    [Parameter(Mandatory=$true)]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$Version,
    [Parameter(Mandatory=$true)]
    [ValidateNotNullOrEmpty()]
    [string]$SigningKeyPath,
    [Parameter(Mandatory=$true)]
    [ValidateSet("Beta","Stable")]
    [string]$Channel
)

Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$appSource = Join-Path $repoRoot "PCRoomManager.ps1"
$updaterSource = Join-Path $repoRoot "Update-Application.ps1"
$distPath = Join-Path $repoRoot "dist"
$packagePath = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Release-" + [guid]::NewGuid().ToString("N"))
$zipName = "PCRoomManager-v$Version.zip"
$zipPath = Join-Path $distPath $zipName

if (-not (Test-Path -LiteralPath $appSource -PathType Leaf)) { throw "PCRoomManager.ps1 が見つかりません。" }
if (-not (Test-Path -LiteralPath $updaterSource -PathType Leaf)) { throw "Update-Application.ps1 が見つかりません。" }
if (-not (Test-Path -LiteralPath $SigningKeyPath -PathType Leaf)) { throw "署名用秘密鍵が見つかりません: $SigningKeyPath" }

$rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
try {
    $rsa.FromXmlString([IO.File]::ReadAllText($SigningKeyPath,[Text.Encoding]::UTF8))
    $privateParameters = $rsa.ExportParameters($true)
    if ($rsa.KeySize -ne 2048 -or -not $privateParameters.D -or $privateParameters.D.Length -eq 0) {
        throw "署名鍵は秘密パラメーターを含むRSA-2048鍵である必要があります。"
    }
} catch {
    $rsa.Dispose()
    throw ("署名用秘密鍵を読み込めません: " + $_.Exception.Message)
}

$appText = [IO.File]::ReadAllText($appSource, [Text.Encoding]::UTF8)
$updaterText = [IO.File]::ReadAllText($updaterSource, [Text.Encoding]::UTF8)
$appKeyMatch = [regex]::Match($appText,'(?m)^\$publicKeyXml\s*=\s*"(?<Key><RSAKeyValue>.*?</RSAKeyValue>)"')
$updaterKeyMatch = [regex]::Match($updaterText,'(?m)^\$publicKeyXml\s*=\s*"(?<Key><RSAKeyValue>.*?</RSAKeyValue>)"')
if (-not $appKeyMatch.Success -or -not $updaterKeyMatch.Success -or
    $appKeyMatch.Groups["Key"].Value -cne $updaterKeyMatch.Groups["Key"].Value) {
    throw "アプリとUpdaterに組み込まれた公開鍵が一致しません。"
}
$embeddedRsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
try {
    $embeddedRsa.FromXmlString($appKeyMatch.Groups["Key"].Value)
    $signingPublic = $rsa.ExportParameters($false)
    $embeddedPublic = $embeddedRsa.ExportParameters($false)
    if ([Convert]::ToBase64String($signingPublic.Modulus) -cne [Convert]::ToBase64String($embeddedPublic.Modulus) -or
        [Convert]::ToBase64String($signingPublic.Exponent) -cne [Convert]::ToBase64String($embeddedPublic.Exponent)) {
        throw "指定された秘密鍵はアプリ/Updaterに組み込まれた公開鍵と一致しません。"
    }
} finally {
    $embeddedRsa.Dispose()
}
$versionPattern = '(?m)^(\s*APP_VERSION\s*=\s*)"0\.0\.0-dev"'
$versionMatches = [regex]::Matches($appText, $versionPattern)
if ($versionMatches.Count -ne 1) { throw "APP_VERSION の開発版定義が1か所見つかりません。ソースを確認してください。" }
$appText = [regex]::Replace($appText, $versionPattern, ('$1"' + $Version + '"'))
$channelPattern = '(?m)^(\s*UPDATE_CHANNEL\s*=\s*)"stable"'
$channelMatches = [regex]::Matches($appText, $channelPattern)
if ($channelMatches.Count -ne 1) { throw "UPDATE_CHANNEL の定義が1か所見つかりません。ソースを確認してください。" }
$appText = [regex]::Replace($appText, $channelPattern, ('$1"' + $Channel.ToLowerInvariant() + '"'))

try {
    [void](New-Item -ItemType Directory -Path $distPath -Force)
    $checksumPath = "$zipPath.sha256"
    if ((Test-Path -LiteralPath $zipPath) -or (Test-Path -LiteralPath $checksumPath)) {
        throw "同じバージョンの成果物が既に存在します。既存ファイルを保護するため上書きしません: $zipName"
    }
    [void](New-Item -ItemType Directory -Path $packagePath -Force)
    $releaseAppPath = Join-Path $packagePath "PCRoomManager.ps1"
    [IO.File]::WriteAllText($releaseAppPath, $appText, (New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $updaterSource -Destination (Join-Path $packagePath "Update-Application.ps1")

    $releaseUpdaterPath = Join-Path $packagePath "Update-Application.ps1"
    $appHash = (Get-FileHash -LiteralPath $releaseAppPath -Algorithm SHA256).Hash
    $updaterHash = (Get-FileHash -LiteralPath $releaseUpdaterPath -Algorithm SHA256).Hash
    $manifest = [ordered]@{
        version = $Version
        channel = $Channel.ToLowerInvariant()
        appFile = "PCRoomManager.ps1"
        appSha256 = $appHash
        updaterFile = "Update-Application.ps1"
        updaterSha256 = $updaterHash
        createdUtc = [DateTime]::UtcNow.ToString("o")
    }
    $manifestJson = ConvertTo-Json -InputObject $manifest -Depth 3
    $manifestPath = Join-Path $packagePath "release-manifest.json"
    [IO.File]::WriteAllText($manifestPath,$manifestJson,(New-Object Text.UTF8Encoding($false)))
    $manifestBytes = [IO.File]::ReadAllBytes($manifestPath)
    $sha256 = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    try {
        $signatureBytes = $rsa.SignData($manifestBytes,$sha256)
    } finally {
        $sha256.Dispose()
    }
    [IO.File]::WriteAllText(
        (Join-Path $packagePath "release-manifest.sig"),
        [Convert]::ToBase64String($signatureBytes),
        (New-Object Text.UTF8Encoding($false))
    )

    # Use .NET ZipFile instead of Compress-Archive. The latter writes progress
    # records through the host UI and can fail in nested/redirected PowerShell
    # hosts even when the archive operation itself is otherwise valid.
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    [System.IO.Compression.ZipFile]::CreateFromDirectory(
        $packagePath,
        $zipPath,
        [System.IO.Compression.CompressionLevel]::Optimal,
        $false
    )

    $zipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText(
        $checksumPath,
        "$zipHash  $zipName" + [Environment]::NewLine,
        (New-Object Text.UTF8Encoding($false))
    )

    Write-Output "Release package created:"
    Write-Output $zipPath
    Write-Output $checksumPath
    Write-Output "GitHub Release tag: v$Version"
} finally {
    if ($rsa) { $rsa.Dispose() }
    if (Test-Path -LiteralPath $packagePath) {
        Remove-Item -LiteralPath $packagePath -Recurse -Force -ErrorAction SilentlyContinue
    }
}
