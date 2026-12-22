#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$WorkspacePath,
    [string]$SigningKeyPath = (Join-Path $HOME 'Documents\PCRoomManagerSigning\private-key.xml'),
    [switch]$PrepareOnly
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$sourceRoot = $null
$buildRoot = $null
$runtimeRoot = $null
$legacyApi = 'http://127.0.0.1:8080/api/repos/RsClad-STUDIO/PCRoomManager/releases?per_page=20'
$ps51 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

if ([string]::IsNullOrWhiteSpace($WorkspacePath)) {
    $suffix = [guid]::NewGuid().ToString('N').Substring(0,8)
    $WorkspacePath = Join-Path $env:LOCALAPPDATA ("PCRoomManager-ChannelTest-Synthetic-20261222-" + $suffix)
}
$WorkspacePath = [IO.Path]::GetFullPath($WorkspacePath)
$sourceRoot = Join-Path $WorkspacePath 'source'
$buildRoot = Join-Path $WorkspacePath 'initial-build'
$runtimeRoot = Join-Path $WorkspacePath 'runtime\PCRoomManager-0.0.4'

if (Test-Path -LiteralPath $WorkspacePath) {
    throw "Workspace already exists. Existing files will not be overwritten: $WorkspacePath"
}
if (-not (Test-Path -LiteralPath $repoRoot -PathType Container)) {
    throw "Repository root not found: $repoRoot"
}
if (-not (Test-Path -LiteralPath $SigningKeyPath -PathType Leaf)) {
    throw "Signing key not found: $SigningKeyPath"
}
if (-not (Test-Path -LiteralPath $ps51 -PathType Leaf)) {
    throw 'Windows PowerShell 5.1 is required to build the test packages.'
}

$requiredFiles = @(
    'PCRoomManager.ps1',
    'Update-Application.ps1',
    'Build-Release.ps1',
    'tests\Invoke-ChannelAcceptance.ps1',
    'tests\mock-release\server.py',
    'tests\mock-release\Dockerfile',
    'tests\mock-release\compose.yaml'
)
foreach ($relativePath in $requiredFiles) {
    $candidate = Join-Path $repoRoot $relativePath
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "Required repository file missing: $candidate"
    }
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Git is required to verify the source revision.'
}
$branchName = (& git -C $repoRoot branch --show-current)
if ($LASTEXITCODE -ne 0 -or ([string]$branchName).Trim() -cne 'fix/initial-issue-remediation') {
    throw 'Run this initializer from the existing fix/initial-issue-remediation branch.'
}
$trackedStatus = @(& git -C $repoRoot status --porcelain --untracked-files=no)
if ($LASTEXITCODE -ne 0) {
    throw 'Unable to verify the tracked working-tree state.'
}
if ($trackedStatus.Count -gt 0) {
    throw 'Tracked local changes exist. Preserve them and synchronize only after reviewing the working tree.'
}
$sourceRevision = (& git -C $repoRoot rev-parse HEAD)
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace([string]$sourceRevision)) {
    throw 'Unable to determine the source commit.'
}
$sourceRevision = ([string]$sourceRevision).Trim()

[void](New-Item -ItemType Directory -Path $WorkspacePath)
[void](New-Item -ItemType Directory -Path $sourceRoot)
[void](New-Item -ItemType Directory -Path (Join-Path $sourceRoot 'tests\mock-release'))
[void](New-Item -ItemType Directory -Path $buildRoot)
[void](New-Item -ItemType Directory -Path $runtimeRoot)

foreach ($name in @('PCRoomManager.ps1','Update-Application.ps1','Build-Release.ps1')) {
    Copy-Item -LiteralPath (Join-Path $repoRoot $name) -Destination (Join-Path $sourceRoot $name)
    Copy-Item -LiteralPath (Join-Path $sourceRoot $name) -Destination (Join-Path $buildRoot $name)
}
Copy-Item -LiteralPath (Join-Path $repoRoot 'tests\Invoke-ChannelAcceptance.ps1') -Destination (Join-Path $sourceRoot 'tests\Invoke-ChannelAcceptance.ps1')
foreach ($name in @('server.py','Dockerfile','compose.yaml')) {
    Copy-Item -LiteralPath (Join-Path $repoRoot ('tests\mock-release\' + $name)) -Destination (Join-Path $sourceRoot ('tests\mock-release\' + $name))
}

$appPath = Join-Path $buildRoot 'PCRoomManager.ps1'
$appText = [IO.File]::ReadAllText($appPath,[Text.Encoding]::UTF8)
$apiPattern = '(?m)^(\s*RELEASE_API_URL\s*=\s*)"[^"]+"'
if ([regex]::Matches($appText,$apiPattern).Count -ne 1) {
    throw 'RELEASE_API_URL definition is not unique in the isolated build copy.'
}
$appText = [regex]::Replace($appText,$apiPattern,('$1"' + $legacyApi + '"'))
[IO.File]::WriteAllText($appPath,$appText,[Text.UTF8Encoding]::new($true))

$builder = Join-Path $buildRoot 'Build-Release.ps1'
& $ps51 -NoLogo -NoProfile -ExecutionPolicy Bypass -File $builder -Version '0.0.4' -SigningKeyPath $SigningKeyPath -Channel 'Beta'
if ($LASTEXITCODE -ne 0) {
    throw "Synthetic 0.0.4 Beta package build failed. ExitCode=$LASTEXITCODE"
}

$distPath = Join-Path $buildRoot 'dist'
$zipPath = Join-Path $distPath 'PCRoomManager-v0.0.4.zip'
$checksumPath = "$zipPath.sha256"
if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $checksumPath -PathType Leaf)) {
    throw 'Synthetic 0.0.4 package or checksum was not generated.'
}
$expectedZipHash = [regex]::Match([IO.File]::ReadAllText($checksumPath).Trim(),'^[A-Fa-f0-9]{64}').Value
$actualZipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash
if (-not $expectedZipHash -or $actualZipHash -ine $expectedZipHash) {
    throw 'Synthetic 0.0.4 ZIP checksum verification failed.'
}

Expand-Archive -LiteralPath $zipPath -DestinationPath $runtimeRoot
$runtimeApp = Join-Path $runtimeRoot 'PCRoomManager.ps1'
$runtimeUpdater = Join-Path $runtimeRoot 'Update-Application.ps1'
$manifestPath = Join-Path $runtimeRoot 'release-manifest.json'
$signaturePath = Join-Path $runtimeRoot 'release-manifest.sig'
foreach ($path in @($runtimeApp,$runtimeUpdater,$manifestPath,$signaturePath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Synthetic package is missing a required file: $path"
    }
}

$manifestBytes = [IO.File]::ReadAllBytes($manifestPath)
$manifest = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($manifestBytes))
if ([string]$manifest.version -cne '0.0.4' -or
    [string]$manifest.channel -cne 'beta' -or
    [string]$manifest.appFile -cne 'PCRoomManager.ps1' -or
    [string]$manifest.updaterFile -cne 'Update-Application.ps1') {
    throw 'Synthetic baseline manifest metadata is invalid.'
}
$appHash = (Get-FileHash -LiteralPath $runtimeApp -Algorithm SHA256).Hash
$updaterHash = (Get-FileHash -LiteralPath $runtimeUpdater -Algorithm SHA256).Hash
if ($appHash -ine [string]$manifest.appSha256 -or
    $updaterHash -ine [string]$manifest.updaterSha256) {
    throw 'Synthetic baseline app/updater SHA-256 does not match its manifest.'
}

$runtimeAppText = [IO.File]::ReadAllText($runtimeApp,[Text.Encoding]::UTF8)
if ($runtimeAppText -notmatch '(?m)^\s*APP_VERSION\s*=\s*"0\.0\.4"' -or
    $runtimeAppText -notmatch '(?m)^\s*UPDATE_CHANNEL\s*=\s*"beta"' -or
    $runtimeAppText -notmatch [regex]::Escape($legacyApi)) {
    throw 'Synthetic baseline app version, channel, or legacy API URL is incorrect.'
}

$updaterText = [IO.File]::ReadAllText($runtimeUpdater,[Text.Encoding]::UTF8)
$keyMatch = [regex]::Match($updaterText,'(?m)^\$publicKeyXml\s*=\s*"(?<Key><RSAKeyValue>.*?</RSAKeyValue>)"')
if (-not $keyMatch.Success) {
    throw 'Embedded updater public key was not found.'
}
$rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
$sha256 = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
try {
    $rsa.FromXmlString($keyMatch.Groups['Key'].Value)
    $signatureText = [IO.File]::ReadAllText($signaturePath,[Text.Encoding]::UTF8).Trim()
    $signatureBytes = [Convert]::FromBase64String($signatureText)
    if (-not $rsa.VerifyData($manifestBytes,$sha256,$signatureBytes)) {
        throw 'Synthetic baseline manifest signature verification failed.'
    }
} finally {
    $sha256.Dispose()
    $rsa.Dispose()
}

$baselineRecord = [ordered]@{
    baselineType = 'synthetic-current-source'
    version = '0.0.4'
    channel = 'beta'
    createdUtc = [DateTime]::UtcNow.ToString('o')
    sourceRevision = $sourceRevision
    appSha256 = $appHash
    updaterSha256 = $updaterHash
    packageSha256 = $actualZipHash
    releaseApiUrl = $legacyApi
    historicalCompatibilityClaim = $false
}
$baselineRecordPath = Join-Path $WorkspacePath 'SyntheticBaseline.json'
[IO.File]::WriteAllText(
    $baselineRecordPath,
    (ConvertTo-Json -InputObject $baselineRecord -Depth 4),
    (New-Object Text.UTF8Encoding($false))
)

Write-Output '[PASS] Synthetic 0.0.4 Beta baseline created.'
Write-Output '[PASS] Package checksum, app/updater hashes, and manifest signature verified.'
Write-Output '[INFO] This is a newly generated test baseline, not the historical 0.0.4 release.'
Write-Output ("Workspace: " + $WorkspacePath)
Write-Output ("Runtime: " + $runtimeRoot)
Write-Output ("Source revision: " + $sourceRevision)

if (-not $PrepareOnly) {
    $acceptanceScript = Join-Path $sourceRoot 'tests\Invoke-ChannelAcceptance.ps1'
    & $acceptanceScript -WorkspacePath $WorkspacePath -SigningKeyPath $SigningKeyPath
} else {
    Write-Output ''
    Write-Output 'Preparation only. Run the following command to start the isolated acceptance test:'
    Write-Output ('& "' + (Join-Path $sourceRoot 'tests\Invoke-ChannelAcceptance.ps1') + '" -WorkspacePath "' + $WorkspacePath + '" -SigningKeyPath "' + $SigningKeyPath + '"')
}
