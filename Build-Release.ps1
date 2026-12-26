param(
    [Parameter(Mandatory=$true)]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$Version,
    [Parameter(Mandatory=$true)]
    [ValidateNotNullOrEmpty()]
    [string]$SigningKeyPath,
    [Parameter(Mandatory=$true)]
    [ValidateSet("Beta","Stable")]
    [string]$Channel,
    [Parameter(Mandatory=$true)]
    [ValidateNotNullOrEmpty()]
    [string]$BootstrapSourcePath,
    [string]$LegacyUpdaterSourcePath = (Join-Path $PSScriptRoot "tests\fixtures\v0.0.9\Update-Application.ps1")
)

$ErrorActionPreference = "Stop"

# Get-FileHashを含む標準コマンドを、NoProfile環境でも確実に利用できるようにする。
Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
$repoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$appSource = Join-Path $repoRoot "PCRoomManager.ps1"
$updaterSource = Join-Path $repoRoot "Update-Application.ps1"
$moduleSource = Join-Path $repoRoot "プログラム\モジュール\PortableLayout.psm1"
$recoverySource = Join-Path $repoRoot "Recover-UpdateTransaction.ps1"
$distPath = Join-Path $repoRoot "dist"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Release-" + [guid]::NewGuid().ToString("N"))
$legacyZipName = "PCRoomManager-v$Version.zip"
$portableZipName = "PCRoomManager-v$Version-portable.zip"
$legacyZipPath = Join-Path $distPath $legacyZipName
$portableZipPath = Join-Path $distPath $portableZipName
$stagedLegacyZipPath = Join-Path $tempRoot $legacyZipName
$stagedPortableZipPath = Join-Path $tempRoot $portableZipName
$publishedPaths = New-Object 'System.Collections.Generic.List[string]'

foreach ($source in @($appSource,$updaterSource,$moduleSource,$recoverySource,$BootstrapSourcePath,$LegacyUpdaterSourcePath)) {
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

$appText = [IO.File]::ReadAllText($appSource,[Text.Encoding]::UTF8)
$updaterText = [IO.File]::ReadAllText($updaterSource,[Text.Encoding]::UTF8)
$appKeyMatch = [regex]::Match($appText,'(?m)^\$publicKeyXml\s*=\s*"(?<Key><RSAKeyValue>.*?</RSAKeyValue>)"')
$updaterKeyMatch = [regex]::Match($updaterText,'(?m)^\$publicKeyXml\s*=\s*"(?<Key><RSAKeyValue>.*?</RSAKeyValue>)"')
if (-not $appKeyMatch.Success -or -not $updaterKeyMatch.Success -or
    $appKeyMatch.Groups["Key"].Value -cne $updaterKeyMatch.Groups["Key"].Value) {
    $rsa.Dispose()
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

$bootstrapText = [IO.File]::ReadAllText($BootstrapSourcePath,[Text.Encoding]::UTF8)
$bootstrapKeyMatch = [regex]::Match($bootstrapText,'(?m)^\$publicKeyXml\s*=\s*"(?<Key><RSAKeyValue>.*?</RSAKeyValue>)"')
if (-not $bootstrapKeyMatch.Success -or $bootstrapKeyMatch.Groups["Key"].Value -cne $appKeyMatch.Groups["Key"].Value) {
    $rsa.Dispose()
    throw "Bootstrapに組み込まれた公開鍵がアプリ/Updaterと一致しません。"
}
$bootstrapTokens = @(
    @{ Name = "version"; Token = "__PCR_VERSION__"; Value = $Version },
    @{ Name = "channel"; Token = "__PCR_CHANNEL__"; Value = $Channel.ToLowerInvariant() },
    @{ Name = "portableAsset"; Token = "__PCR_PORTABLE_ASSET__"; Value = $portableZipName }
)
foreach ($token in $bootstrapTokens) {
    if ([regex]::Matches($bootstrapText,[regex]::Escape($token.Token)).Count -ne 1) {
        $rsa.Dispose()
        throw ("Bootstrapの置換トークンは1か所必要です: {0}" -f $token.Token)
    }
    $bootstrapText = $bootstrapText.Replace($token.Token,[string]$token.Value)
}

$versionPattern = '(?m)^(\s*APP_VERSION\s*=\s*)"0\.0\.0-dev"'
$versionMatches = [regex]::Matches($appText,$versionPattern)
if ($versionMatches.Count -ne 1) { $rsa.Dispose(); throw "APP_VERSION の開発版定義が1か所見つかりません。ソースを確認してください。" }
$appText = [regex]::Replace($appText,$versionPattern,('$1"' + $Version + '"'))
$channelPattern = '(?m)^(\s*UPDATE_CHANNEL\s*=\s*)"stable"'
$channelMatches = [regex]::Matches($appText,$channelPattern)
if ($channelMatches.Count -ne 1) { $rsa.Dispose(); throw "UPDATE_CHANNEL の定義が1か所見つかりません。ソースを確認してください。" }
$appText = [regex]::Replace($appText,$channelPattern,('$1"' + $Channel.ToLowerInvariant() + '"'))

$launcherText = @'
Option Explicit
Dim shell, fso, rootPath, appPath, windowsRoot, architecture, powershellPath, commandLine, recoveryPath, recoveryExitCode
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
recoveryPath = fso.BuildPath(rootPath, "Recover-UpdateTransaction.ps1")
If Not fso.FileExists(recoveryPath) Then
    MsgBox "更新復旧コンポーネントが見つかりません。" & vbCrLf & recoveryPath, vbCritical, "PCRoomManager"
    WScript.Quit 20
End If
commandLine = """" & powershellPath & """ -NoProfile -NonInteractive -ExecutionPolicy Bypass -File """ & recoveryPath & """ -AppRoot """ & rootPath & """ -NonInteractive"
recoveryExitCode = shell.Run(commandLine, 0, True)
If recoveryExitCode <> 0 Then
    MsgBox "前回の更新を安全に復旧できませんでした。状態ファイルとバックアップを確認してください。" & vbCrLf & "終了コード: " & recoveryExitCode, vbCritical, "PCRoomManager 更新復旧"
    WScript.Quit recoveryExitCode
End If
commandLine = """" & powershellPath & """ -NoProfile -STA -File """ & appPath & """"
shell.Run commandLine, 0, False
'@

function Write-SignedArchive {
    param(
        [Parameter(Mandatory=$true)][string]$StagePath,
        [Parameter(Mandatory=$true)][string]$ZipPath,
        [Parameter(Mandatory=$true)][string]$ChecksumPath,
        [Parameter(Mandatory=$true)][System.Collections.IDictionary]$Manifest
    )
    $manifestPath = Join-Path $StagePath "release-manifest.json"
    [IO.File]::WriteAllText($manifestPath,(ConvertTo-Json -InputObject $Manifest -Depth 8),(New-Object Text.UTF8Encoding($false)))
    $manifestBytes = [IO.File]::ReadAllBytes($manifestPath)
    $sha256 = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    try { $signatureBytes = $rsa.SignData($manifestBytes,$sha256) } finally { $sha256.Dispose() }
    [IO.File]::WriteAllText((Join-Path $StagePath "release-manifest.sig"),[Convert]::ToBase64String($signatureBytes),(New-Object Text.UTF8Encoding($false)))
    [System.IO.Compression.ZipFile]::CreateFromDirectory($StagePath,$ZipPath,[System.IO.Compression.CompressionLevel]::Optimal,$false)
    $zipHash = (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText($ChecksumPath,"$zipHash  $([IO.Path]::GetFileName($ZipPath))" + [Environment]::NewLine,(New-Object Text.UTF8Encoding($false)))
}

try {
    [void](New-Item -ItemType Directory -Path $distPath -Force)
    foreach ($artifact in @(@{Zip=$legacyZipPath;Name=$legacyZipName},@{Zip=$portableZipPath;Name=$portableZipName})) {
        if ((Test-Path -LiteralPath $artifact.Zip) -or (Test-Path -LiteralPath ($artifact.Zip + ".sha256"))) {
            throw ("同じバージョンの成果物が既に存在します。既存ファイルを保護するため上書きしません: {0}" -f $artifact.Name)
        }
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $legacyStage = Join-Path $tempRoot "legacy"
    $portableStage = Join-Path $tempRoot "portable"
    [void](New-Item -ItemType Directory -Path $legacyStage -Force)
    [void](New-Item -ItemType Directory -Path $portableStage -Force)

    # v0.0.9 Updaterが認識する固定4エントリのManifest v1互換Artifact。
    $legacyAppPath = Join-Path $legacyStage "PCRoomManager.ps1"
    $legacyUpdaterPath = Join-Path $legacyStage "Update-Application.ps1"
    [IO.File]::WriteAllText($legacyAppPath,$bootstrapText,(New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $LegacyUpdaterSourcePath -Destination $legacyUpdaterPath
    $legacyManifest = [ordered]@{
        version = $Version
        appFile = "PCRoomManager.ps1"
        updaterFile = "Update-Application.ps1"
        appSha256 = (Get-FileHash -LiteralPath $legacyAppPath -Algorithm SHA256).Hash.ToLowerInvariant()
        updaterSha256 = (Get-FileHash -LiteralPath $legacyUpdaterPath -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    Write-SignedArchive -StagePath $legacyStage -ZipPath $stagedLegacyZipPath -ChecksumPath ($stagedLegacyZipPath + ".sha256") -Manifest $legacyManifest
    $legacyEntries = @(Get-ChildItem -LiteralPath $legacyStage -File | ForEach-Object { $_.Name } | Sort-Object)
    $legacyExpected = @("PCRoomManager.ps1","Update-Application.ps1","release-manifest.json","release-manifest.sig")
    if ((@($legacyEntries) -join "|") -cne (@($legacyExpected | Sort-Object) -join "|")) {
        throw "旧互換Artifactの固定4ファイル構成が一致しません。"
    }

    # 新ポータブルArtifactは現行のManifest v2と4管理ファイルを維持する。
    $programDirectory = Join-Path $portableStage "プログラム"
    $moduleDirectory = Join-Path $programDirectory "モジュール"
    [void](New-Item -ItemType Directory -Path $moduleDirectory -Force)
    $releaseAppPath = Join-Path $programDirectory "PCRoomManager.ps1"
    $releaseUpdaterPath = Join-Path $programDirectory "Update-Application.ps1"
    $releaseModulePath = Join-Path $moduleDirectory "PortableLayout.psm1"
    $releaseRecoveryPath = Join-Path $portableStage "Recover-UpdateTransaction.ps1"
    $releaseLauncherPath = Join-Path $portableStage "PCRoomManager.vbs"
    [IO.File]::WriteAllText($releaseAppPath,$appText,(New-Object Text.UTF8Encoding($true)))
    Copy-Item -LiteralPath $updaterSource -Destination $releaseUpdaterPath
    Copy-Item -LiteralPath $moduleSource -Destination $releaseModulePath
    Copy-Item -LiteralPath $recoverySource -Destination $releaseRecoveryPath
    [IO.File]::WriteAllText($releaseLauncherPath,$launcherText,(New-Object Text.UnicodeEncoding($false,$true)))

    $releaseFiles = @(
        @{ Path = "Recover-UpdateTransaction.ps1"; FullPath = $releaseRecoveryPath },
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
    $portableManifest = [ordered]@{
        schemaVersion = 2
        artifactId = "portable-app"
        version = $Version
        channel = $Channel.ToLowerInvariant()
        files = $manifestFiles
        createdUtc = [DateTime]::UtcNow.ToString("o")
    }
    Write-SignedArchive -StagePath $portableStage -ZipPath $stagedPortableZipPath -ChecksumPath ($stagedPortableZipPath + ".sha256") -Manifest $portableManifest

    # 両Artifactの生成が成功してからdistへ配置する。途中失敗時は今回作成した出力だけを戻す。
    $publishPairs = @(
        @{ Source = $stagedLegacyZipPath; Target = $legacyZipPath },
        @{ Source = ($stagedLegacyZipPath + ".sha256"); Target = ($legacyZipPath + ".sha256") },
        @{ Source = $stagedPortableZipPath; Target = $portableZipPath },
        @{ Source = ($stagedPortableZipPath + ".sha256"); Target = ($portableZipPath + ".sha256") }
    )
    foreach ($pair in $publishPairs) {
        if (Test-Path -LiteralPath $pair.Target) {
            throw ("出力先が生成中に作成されました。既存ファイルを保護するため停止します: {0}" -f $pair.Target)
        }
        [IO.File]::Move([string]$pair.Source,[string]$pair.Target)
        $publishedPaths.Add([string]$pair.Target)
    }

    Write-Output "Release artifacts created:"
    Write-Output $legacyZipPath
    Write-Output ($legacyZipPath + ".sha256")
    Write-Output $portableZipPath
    Write-Output ($portableZipPath + ".sha256")
    Write-Output "GitHub Release tag: v$Version"
} catch {
    foreach ($publishedPath in $publishedPaths) {
        if (Test-Path -LiteralPath $publishedPath -PathType Leaf) {
            Remove-Item -LiteralPath $publishedPath -Force -ErrorAction SilentlyContinue
        }
    }
    throw
} finally {
    if ($rsa) { $rsa.Dispose() }
    if (Test-Path -LiteralPath $tempRoot -PathType Container) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
