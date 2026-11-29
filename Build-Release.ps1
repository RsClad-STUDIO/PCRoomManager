param(
    [Parameter(Mandatory=$true)]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$Version
)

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

$appText = [IO.File]::ReadAllText($appSource, [Text.Encoding]::UTF8)
$versionPattern = '(?m)^(\s*APP_VERSION\s*=\s*)"0\.0\.0-dev"'
$versionMatches = [regex]::Matches($appText, $versionPattern)
if ($versionMatches.Count -ne 1) { throw "APP_VERSION の開発版定義が1か所見つかりません。ソースを確認してください。" }
$appText = [regex]::Replace($appText, $versionPattern, ('$1"' + $Version + '"'))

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

    $appHash = (Get-FileHash -LiteralPath $releaseAppPath -Algorithm SHA256).Hash
    $manifest = [ordered]@{
        version = $Version
        appFile = "PCRoomManager.ps1"
        appSha256 = $appHash
        createdUtc = [DateTime]::UtcNow.ToString("o")
    }
    $manifestJson = ConvertTo-Json -InputObject $manifest -Depth 3
    [IO.File]::WriteAllText(
        (Join-Path $packagePath "release-manifest.json"),
        $manifestJson,
        (New-Object Text.UTF8Encoding($false))
    )

    Compress-Archive -Path (Join-Path $packagePath "*") -DestinationPath $zipPath -CompressionLevel Optimal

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
    if (Test-Path -LiteralPath $packagePath) {
        Remove-Item -LiteralPath $packagePath -Recurse -Force -ErrorAction SilentlyContinue
    }
}
