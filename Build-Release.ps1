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
$moduleSource = Join-Path $repoRoot "プログラム\モジュール\PortableLayout.psm1"
$distPath = Join-Path $repoRoot "dist"
$packagePath = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Release-" + [guid]::NewGuid().ToString("N"))
$zipName = "PCRoomManager-v$Version.zip"
$zipPath = Join-Path $distPath $zipName

foreach ($source in @($appSource,$updaterSource,$moduleSource)) {
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
        throw ("リリースに必要なファイルが見つかりません: {0}" -f $source)
    }
}
if (-not (Test-Path -LiteralPath $SigningKeyPath -PathType Leaf)) {
    throw "署名用秘密鍵が見つかりません: $SigningKeyPath"
}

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

$launcherText = @'
Option Explicit

Dim shell, fso, rootPath, appPath, windowsRoot, architecture, powershellPath, commandLine
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

rootPath = fso.GetParentFolderName(WScript.ScriptFullName)
appPath = fso.BuildPath(rootPath, "プログラム\PCRoomManager.ps1")
If Not fso.FileExists(appPath) Then
    MsgBox "アプリケーション本体が見つかりません。" & vbCrLf & appPath, vbCritical, "PCRoomManager"
    WScript.Quit 1
End If

windowsRoot = shell.ExpandEnvironmentStrings("%SystemRoot%")
architecture = shell.ExpandEnvironmentStrings("%PROCESSOR_ARCHITEW6432%")
If architecture <> "" And architecture <> "%PROCESSOR_ARCHITEW6432%" Then
    powershellPath = windowsRoot & "\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
Else
    powershellPath = windowsRoot & "\System32\WindowsPowerShell\v1.0\powershell.exe"
End If
If Not fso.FileExists(powershellPath) Then
    MsgBox "Windows PowerShell 5.1 が見つかりません。" & vbCrLf & powershellPath, vbCritical, "PCRoomManager"
    WScript.Quit 1
End If

commandLine = """" & powershellPath & """ -NoProfile -STA -File """ & appPath & """"
shell.Run commandLine, 0, False
'@

try {
    [void](New-Item -ItemType Directory -Path $distPath -Force)
    $checksumPath = "$zipPath.sha256"
    if ((Test-Path -LiteralPath $zipPath) -or (Test-Path -LiteralPath $checksumPath)) {
        throw "同じバージョンの成果物が既に存在します。既存ファイルを保護するため上書きしません: $zipName"
    }

    [void](New-Item -ItemType Directory -Path $packagePath -Force)
    $programDirectory = Join-Path $packagePath "プログラム"
    $moduleDirectory = Join-Path $programDirectory "モジュール"
    [void](New-Item -ItemType Directory -Path $moduleDirectory -Force)

    $releaseAppPath = Join-Path $programDirectory "PCRoomManager.ps1"
    $releaseUpdaterPath = Join-Path $programDirectory "Update-Application.ps1"
    $releaseModulePath = Join-Path $moduleDirectory "PortableLayout.psm1"
    $releaseLauncherPath = Join-Path $packagePath "PCRoomManager.vbs"

    [IO.File]::WriteAllText($releaseAppPath, $appText, (New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $updaterSource -Destination $releaseUpdaterPath
    Copy-Item -LiteralPath $moduleSource -Destination $releaseModulePath
    [IO.File]::WriteAllText($releaseLauncherPath, $launcherText, (New-Object Text.UnicodeEncoding($false,$true)))

    $releaseFiles = @(
        @{ Path = "PCRoomManager.vbs"; FullPath = $releaseLauncherPath },
        @{ Path = "プログラム/PCRoomManager.ps1"; FullPath = $releaseAppPath },
        @{ Path = "プログラム/Update-Application.ps1"; FullPath = $releaseUpdaterPath },
        @{ Path = "プログラム/モジュール/PortableLayout.psm1"; FullPath = $releaseModulePath }
    )
    $manifestFiles = @(
        foreach ($file in $releaseFiles) {
            [ordered]@{
                path = $file.Path
                size = (Get-Item -LiteralPath $file.FullPath).Length
                sha256 = (Get-FileHash -LiteralPath $file.FullPath -Algorithm SHA256).Hash.ToLowerInvariant()
            }
        }
    )

    $manifest = [ordered]@{
        schemaVersion = 2
        version = $Version
        channel = $Channel.ToLowerInvariant()
        files = $manifestFiles
        createdUtc = [DateTime]::UtcNow.ToString("o")
    }
    $manifestJson = ConvertTo-Json -InputObject $manifest -Depth 6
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
