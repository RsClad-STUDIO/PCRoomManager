#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
# PowerShell's progress renderer can throw IndexOutOfRangeException in Out-LineOutput
# in some hosts. This test expands ZIP archives, so disable progress rendering locally.
$global:ProgressPreference = "SilentlyContinue"
$repoRoot = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Release-Package-Test-" + [guid]::NewGuid().ToString("N"))
$passed = 0
$failed = 0
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Release-Package-Test-" + [guid]::NewGuid().ToString("N"))
$passed = 0
$failed = 0

function Write-TestResult {
    param([string]$Name,[bool]$Success,[string]$Detail)
    if ($Success) {
        $script:passed++
        Write-Output ("[PASS] {0}: {1}" -f $Name,$Detail)
    } else {
        $script:failed++
        Write-Output ("[FAIL] {0}: {1}" -f $Name,$Detail)
    }
}

function ConvertTo-QuotedArgument {
    param([string]$Value)
    return '"' + $Value.Replace('"','\"') + '"'
}

try {
    [void](New-Item -ItemType Directory -Path $testRoot -Force)
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider(2048)
    $privateKeyPath = Join-Path $testRoot "test-private-key.xml"
    $publicKeyXml = $rsa.ToXmlString($false)
    [IO.File]::WriteAllText($privateKeyPath,$rsa.ToXmlString($true),(New-Object Text.UTF8Encoding($false)))
    foreach ($name in @("Build-Release.ps1","PCRoomManager.ps1","Update-Application.ps1","Bootstrap-Update.ps1","Recover-UpdateTransaction.ps1")) {
        Copy-Item -LiteralPath (Join-Path $repoRoot $name) -Destination (Join-Path $testRoot $name)
    }
    $testModuleDirectory = Join-Path $testRoot "プログラム\モジュール"
    [void](New-Item -ItemType Directory -Path $testModuleDirectory -Force)
    Copy-Item -LiteralPath (Join-Path $repoRoot "プログラム\モジュール\PortableLayout.psm1") -Destination (Join-Path $testModuleDirectory "PortableLayout.psm1")
    foreach ($name in @("PCRoomManager.ps1","Update-Application.ps1","Bootstrap-Update.ps1")) {
        $keyFile = Join-Path $testRoot $name
        $keyText = [IO.File]::ReadAllText($keyFile,[Text.Encoding]::UTF8)
        $keyPattern = '(?m)^(\$publicKeyXml\s*=\s*")[^"\r\n]+(")\r?$'
        $keyMatches = [regex]::Matches($keyText,$keyPattern)
        if ($keyMatches.Count -ne 1) { throw "テスト用公開鍵の差し替え対象が1か所ではありません: $name ($($keyMatches.Count))" }
        $keyText = [regex]::Replace($keyText,$keyPattern,('$1' + $publicKeyXml + '$2'))
        [IO.File]::WriteAllText($keyFile,$keyText,(New-Object Text.UTF8Encoding($true)))
    }

    $legacyUpdaterFixture = Join-Path $repoRoot "tests\fixtures\v0.0.9\Update-Application.ps1"
    $bootstrapSourcePath = Join-Path $testRoot "Bootstrap-Update.ps1"

    $version = "9.8.7"
    $buildScript = Join-Path $testRoot "Build-Release.ps1"
    $powerShellExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    if (-not (Test-Path -LiteralPath $powerShellExe -PathType Leaf)) { throw "Windows PowerShell 5.1 が見つかりません: $powerShellExe" }
    $stdoutPath = Join-Path $testRoot "build.stdout.txt"
    $stderrPath = Join-Path $testRoot "build.stderr.txt"
    $arguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File {0} -Version {1} -SigningKeyPath {2} -Channel Beta -BootstrapSourcePath {3} -LegacyUpdaterSourcePath {4}' -f (ConvertTo-QuotedArgument $buildScript),$version,(ConvertTo-QuotedArgument $privateKeyPath),(ConvertTo-QuotedArgument $bootstrapSourcePath),(ConvertTo-QuotedArgument $legacyUpdaterFixture)
    $process = Start-Process -FilePath $powerShellExe -ArgumentList $arguments -PassThru -WindowStyle Hidden -Wait -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
    if ($process.ExitCode -ne 0) {
        $details = if (Test-Path -LiteralPath $stderrPath) { [IO.File]::ReadAllText($stderrPath).Trim() } else { "ExitCode=$($process.ExitCode)" }
        throw "リリースパッケージ生成に失敗しました: $details"
    }

    $zipName = "PCRoomManager-v$version-portable.zip"
    $zipPath = Join-Path (Join-Path $testRoot "dist") $zipName
    $checksumPath = "$zipPath.sha256"
    $legacyZipPath = Join-Path (Join-Path $testRoot "dist") "PCRoomManager-v$version.zip"
    if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf) -or -not (Test-Path -LiteralPath $checksumPath -PathType Leaf)) {
        throw "ZIPまたはSHA-256ファイルが生成されていません。"
    }

    if (-not (Test-Path -LiteralPath $legacyZipPath -PathType Leaf) -or -not (Test-Path -LiteralPath ($legacyZipPath + ".sha256") -PathType Leaf)) {
        throw "旧互換ZIPまたはSHA-256ファイルが生成されていません。"
    }
    $legacyExpandedPath = Join-Path $testRoot "legacy-expanded"
    Expand-Archive -LiteralPath $legacyZipPath -DestinationPath $legacyExpandedPath -Force
    $legacyEntries = @(Get-ChildItem -LiteralPath $legacyExpandedPath -File -Recurse | ForEach-Object { $_.FullName.Substring($legacyExpandedPath.Length + 1).Replace('\','/') } | Sort-Object)
    $legacyExpectedEntries = @("PCRoomManager.ps1","Update-Application.ps1","release-manifest.json","release-manifest.sig")
    $legacyEntryMatch = (@($legacyEntries) -join "|") -ceq (@($legacyExpectedEntries | Sort-Object) -join "|")
    Write-TestResult -Name "legacy-package-content" -Success $legacyEntryMatch -Detail ("Entries=" + ($legacyEntries -join ","))
    if (-not $legacyEntryMatch) { throw "旧互換ZIPの固定4エントリが一致しません。" }

    $legacyManifestBytes = [IO.File]::ReadAllBytes((Join-Path $legacyExpandedPath "release-manifest.json"))
    $legacySignature = [Convert]::FromBase64String([IO.File]::ReadAllText((Join-Path $legacyExpandedPath "release-manifest.sig")).Trim())
    $sha256 = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    try { $legacySignatureValid = $rsa.VerifyData($legacyManifestBytes,$sha256,$legacySignature) } finally { $sha256.Dispose() }
    $legacyManifest = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($legacyManifestBytes))
    $fixtureUpdaterHash = (Get-FileHash -LiteralPath $legacyUpdaterFixture -Algorithm SHA256).Hash
    $legacyContractValid = $legacySignatureValid -and $legacyManifest.version -eq $version -and
        $legacyManifest.appFile -ceq "PCRoomManager.ps1" -and
        $legacyManifest.updaterFile -ceq "Update-Application.ps1" -and
        $legacyManifest.updaterSha256 -ieq $fixtureUpdaterHash -and
        (Test-Path -LiteralPath (Join-Path $legacyExpandedPath "PCRoomManager.ps1") -PathType Leaf)
    Write-TestResult -Name "legacy-manifest-v1" -Success $legacyContractValid -Detail "Manifest v1署名・必須フィールド・公開v0.0.9 Updaterハッシュを照合"
    if (-not $legacyContractValid) { throw "旧互換ArtifactのManifest v1契約が一致しません。" }

    $bootstrapPackaged = [IO.File]::ReadAllText((Join-Path $legacyExpandedPath "PCRoomManager.ps1"))
    $bootstrapTokensResolved = $bootstrapPackaged.Contains('$bootstrapVersion = "9.8.7"') -and
        $bootstrapPackaged.Contains('$bootstrapChannel = "beta"') -and
        $bootstrapPackaged.Contains('$portableAsset = "PCRoomManager-v9.8.7-portable.zip"')
    Write-TestResult -Name "bootstrap-release-binding" -Success $bootstrapTokensResolved -Detail "Bootstrapのversion/channel/portable asset名を同一リリースへ固定"
    if (-not $bootstrapTokensResolved) { throw "BootstrapのRelease情報が置換されていません。" }

    $expectedEntries = @("Recover-UpdateTransaction.ps1","PCRoomManager.vbs","release-manifest.json","release-manifest.sig","プログラム/PCRoomManager.ps1","プログラム/Update-Application.ps1","プログラム/モジュール/PortableLayout.psm1")
    $expandedPath = Join-Path $testRoot "expanded"
    Expand-Archive -LiteralPath $zipPath -DestinationPath $expandedPath -Force
    $actualEntries = @(Get-ChildItem -LiteralPath $expandedPath -File -Recurse | ForEach-Object { $_.FullName.Substring($expandedPath.Length + 1).Replace('\','/') } | Sort-Object)
    $entryMatch = (@($actualEntries) -join "|") -ceq (@($expectedEntries | Sort-Object) -join "|")
    Write-TestResult -Name "package-content" -Success $entryMatch -Detail ("Entries=" + ($actualEntries -join ","))
    if (-not $entryMatch) { throw "配布ZIPのファイル構成が一致しません。" }

    $manifestPath = Join-Path $expandedPath "release-manifest.json"
    $manifestBytes = [IO.File]::ReadAllBytes($manifestPath)
    $signatureBytes = [Convert]::FromBase64String([IO.File]::ReadAllText((Join-Path $expandedPath "release-manifest.sig")).Trim())
    $sha256 = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    try { $signatureValid = $rsa.VerifyData($manifestBytes,$sha256,$signatureBytes) } finally { $sha256.Dispose() }
    Write-TestResult -Name "manifest-signature" -Success $signatureValid -Detail "テスト用RSA公開鍵で生バイト列の署名を検証"
    if (-not $signatureValid) { throw "リリースマニフェストの署名が一致しません。" }
    $tamperedSignature = [byte[]]$signatureBytes.Clone()
    $tamperedSignature[0] = [byte]($tamperedSignature[0] -bxor 1)
    $sha256 = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    try { $tamperedSignatureRejected = -not $rsa.VerifyData($manifestBytes,$sha256,$tamperedSignature) } finally { $sha256.Dispose() }
    Write-TestResult -Name "tampered-signature-rejected" -Success $tamperedSignatureRejected -Detail "署名の1ビット改変を拒否"
    if (-not $tamperedSignatureRejected) { throw "改変された署名を拒否できませんでした。" }

    $manifest = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($manifestBytes))
    $appPathInPackage = "プログラム/PCRoomManager.ps1"
    $updaterPathInPackage = "プログラム/Update-Application.ps1"
    $modulePathInPackage = "プログラム/モジュール/PortableLayout.psm1"
    $releaseAppPath = Join-Path $expandedPath ($appPathInPackage.Replace("/",[IO.Path]::DirectorySeparatorChar))
    $releaseUpdaterPath = Join-Path $expandedPath ($updaterPathInPackage.Replace("/",[IO.Path]::DirectorySeparatorChar))
    $releaseModulePath = Join-Path $expandedPath ($modulePathInPackage.Replace("/",[IO.Path]::DirectorySeparatorChar))
    $releaseLauncherPath = Join-Path $expandedPath "PCRoomManager.vbs"
    $appText = [IO.File]::ReadAllText($releaseAppPath)
    $manifestFiles = @{}
    foreach ($file in @($manifest.files)) { $manifestFiles[[string]$file.path] = $file }
    $fileHashesValid = $true
    foreach ($path in @("Recover-UpdateTransaction.ps1","PCRoomManager.vbs",$appPathInPackage,$updaterPathInPackage,$modulePathInPackage)) {
        $fullPath = Join-Path $expandedPath ($path.Replace("/",[IO.Path]::DirectorySeparatorChar))
        $hash = (Get-FileHash -LiteralPath $fullPath -Algorithm SHA256).Hash
        if (-not $manifestFiles.ContainsKey($path) -or
            $manifestFiles[$path].sha256 -ine $hash -or
            [long]$manifestFiles[$path].size -ne (Get-Item -LiteralPath $fullPath).Length) {
            $fileHashesValid = $false
        }
    }
    $launcherText = [IO.File]::ReadAllText($releaseLauncherPath)
    $shownHandlerHasEventParameters = $appText -match '(?s)\$form\.Add_Shown\(\{\s*param\(\$eventSource,\s*\$e\)'
    $guiVisibilityContract = $appText.Contains('public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);') -and
        $shownHandlerHasEventParameters -and
        $appText.Contains('[void][PCRoomManagerWindowVisibility]::ShowWindowAsync($eventSource.Handle, 9)') -and
        $launcherText.Contains('shell.Run commandLine, 0, False')
    Write-TestResult -Name "main-window-visible-with-hidden-console" -Success $guiVisibilityContract -Detail "非表示起動のVBSと、Shown後にメインフォームを復元するWin32呼び出しを照合"
    if (-not $guiVisibilityContract) { throw "通常起動時のGUI表示／コンソール非表示契約が一致しません。" }

    # Windows PowerShell 5.1 + .NET WinFormsでShownイベントを実際に発火させ、
    # PowerShellスクリプトブロックがsender/event argsを受け取れることをSTAプロセスで検証する。
    $eventRuntimeScriptPath = Join-Path $testRoot "Test-WinFormsShownEvent.ps1"
    $eventRuntimeStdout = Join-Path $testRoot "winforms-event.stdout.txt"
    $eventRuntimeStderr = Join-Path $testRoot "winforms-event.stderr.txt"
    $eventRuntimeScript = @'
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms
$form = New-Object System.Windows.Forms.Form
$form.ShowInTaskbar = $false
$form.Opacity = 0
$form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized
$script:receivedSender = $null
$script:receivedArgs = $null
$form.Add_Shown({
    param($eventSource, $e)
    $script:receivedSender = $eventSource
    $script:receivedArgs = $e
})
try {
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()
    if (-not [object]::ReferenceEquals($script:receivedSender, $form)) {
        throw "Shownイベントのsenderがフォーム自身ではありません。"
    }
    if ($script:receivedArgs -isnot [System.EventArgs]) {
        throw "ShownイベントのEventArgsを受け取れていません。"
    }
    Write-Output "[PASS] WinForms Shown event sender/EventArgs binding"
} finally {
    $form.Close()
    $form.Dispose()
}
'@
    [IO.File]::WriteAllText($eventRuntimeScriptPath,$eventRuntimeScript,(New-Object Text.UTF8Encoding($true)))
    $eventRuntimeArguments = '-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File {0}' -f (ConvertTo-QuotedArgument $eventRuntimeScriptPath)
    $eventRuntimeProcess = Start-Process -FilePath $powerShellExe -ArgumentList $eventRuntimeArguments -PassThru -WindowStyle Hidden -Wait -RedirectStandardOutput $eventRuntimeStdout -RedirectStandardError $eventRuntimeStderr
    $eventRuntimeOutput = if (Test-Path -LiteralPath $eventRuntimeStdout) { [IO.File]::ReadAllText($eventRuntimeStdout).Trim() } else { "" }
    if ($eventRuntimeProcess.ExitCode -ne 0 -or -not $eventRuntimeOutput.Contains("[PASS] WinForms Shown event sender/EventArgs binding")) {
        $eventRuntimeError = if (Test-Path -LiteralPath $eventRuntimeStderr) { [IO.File]::ReadAllText($eventRuntimeStderr).Trim() } else { "" }
        throw "WinForms Shownイベント実行テストに失敗しました: $eventRuntimeOutput $eventRuntimeError"
    }
    Write-TestResult -Name "winforms-shown-event-runtime" -Success $true -Detail "Windows PowerShell 5.1 / .NET WinForms / STAでShownを発火しsenderとEventArgsを実取得"
    $versionMatch = ($manifest.schemaVersion -eq 2) -and ($manifest.artifactId -ceq "portable-app") -and ($manifest.version -eq $version) -and
        ($manifest.channel -ceq "beta") -and (@($manifest.files).Count -eq 5) -and $fileHashesValid -and
        ($appText -match '(?m)^\s*APP_VERSION\s*=\s*"' + [regex]::Escape($version) + '"') -and
        ($appText -match '(?m)^\s*UPDATE_CHANNEL\s*=\s*"beta"') -and
        ($launcherText.Contains('プログラム\PCRoomManager.ps1')) -and ($launcherText.Contains('Recover-UpdateTransaction.ps1')) -and
        (Test-Path -LiteralPath $releaseUpdaterPath -PathType Leaf) -and
        (Test-Path -LiteralPath $releaseModulePath -PathType Leaf)
    Write-TestResult -Name "manifest-version-hashes" -Success $versionMatch -Detail "Manifest v2 portable-app・4ファイルのサイズ/SHA-256・APP_VERSION・UPDATE_CHANNEL・VBS起動先を照合"
    if (-not $versionMatch) { throw "manifestとアプリ/Updaterのバージョンまたはハッシュが一致しません。" }
    # アプリ側のダウンロード検証関数を実ソースから取り出し、Windows区切り文字を含むZIPを検証する。
    $downloadScriptMatch = [regex]::Match($appText, '(?s)\$downloadScript\s*=\s*@''(?<Script>.*?)''@')
    if (-not $downloadScriptMatch.Success) { throw "アプリ側の更新ダウンロードスクリプトを取得できません。" }
    $embeddedTokens = $null
    $embeddedErrors = $null
    $embeddedAst = [System.Management.Automation.Language.Parser]::ParseInput(
        $downloadScriptMatch.Groups["Script"].Value,
        [ref]$embeddedTokens,
        [ref]$embeddedErrors
    )
    if ($embeddedErrors.Count -gt 0) { throw "アプリ側更新スクリプトのParser検証に失敗しました。" }
    foreach ($functionName in @("Get-ReleaseZipEntryBytes","Test-ExtractSignedReleaseArchive")) {
        $functionAst = $embeddedAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
        }, $true)
        if (-not $functionAst) { throw "アプリ側更新検証関数が見つかりません: $functionName" }
        Set-Item -Path ("Function:\{0}" -f $functionName) -Value $functionAst.Body.GetScriptBlock()
    }

    $windowsSeparatorZip = Join-Path $testRoot "windows-separator-release.zip"
    $windowsSeparatorDestination = Join-Path $testRoot "windows-separator-expanded"
    $fixtureStream = $null
    $fixtureArchive = $null
    try {
        $fixtureStream = [IO.File]::Open($windowsSeparatorZip,[IO.FileMode]::CreateNew,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        $fixtureArchive = [System.IO.Compression.ZipArchive]::new($fixtureStream,[System.IO.Compression.ZipArchiveMode]::Create,$true)
        $fixtureEntries = @(
            @{ ZipPath = "プログラム\"; SourcePath = $null },
            @{ ZipPath = "プログラム\モジュール\"; SourcePath = $null },
            @{ ZipPath = "Recover-UpdateTransaction.ps1"; SourcePath = (Join-Path $expandedPath "Recover-UpdateTransaction.ps1") },
            @{ ZipPath = "PCRoomManager.vbs"; SourcePath = $releaseLauncherPath },
            @{ ZipPath = "プログラム\PCRoomManager.ps1"; SourcePath = $releaseAppPath },
            @{ ZipPath = "プログラム\Update-Application.ps1"; SourcePath = $releaseUpdaterPath },
            @{ ZipPath = "プログラム\モジュール\PortableLayout.psm1"; SourcePath = $releaseModulePath },
            @{ ZipPath = "release-manifest.json"; SourcePath = $manifestPath },
            @{ ZipPath = "release-manifest.sig"; SourcePath = (Join-Path $expandedPath "release-manifest.sig") }
        )
        foreach ($fixture in $fixtureEntries) {
            $entry = $fixtureArchive.CreateEntry($fixture.ZipPath,[System.IO.Compression.CompressionLevel]::Optimal)
            if ($null -eq $fixture.SourcePath) { continue }
            $entryStream = $entry.Open()
            try {
                $bytes = [IO.File]::ReadAllBytes($fixture.SourcePath)
                $entryStream.Write($bytes,0,$bytes.Length)
            } finally {
                $entryStream.Dispose()
            }
        }
    } finally {
        if ($fixtureArchive) { $fixtureArchive.Dispose() }
        if ($fixtureStream) { $fixtureStream.Dispose() }
    }

    $null = Test-ExtractSignedReleaseArchive -ArchivePath $windowsSeparatorZip -DestinationPath $windowsSeparatorDestination -ExpectedVersion $version -PublicKeyXml $publicKeyXml
    $windowsSeparatorFilesValid = $true
    foreach ($path in @("Recover-UpdateTransaction.ps1","PCRoomManager.vbs",$appPathInPackage,$updaterPathInPackage,$modulePathInPackage)) {
        $extractedPath = Join-Path $windowsSeparatorDestination ($path.Replace("/",[IO.Path]::DirectorySeparatorChar))
        $sourcePath = Join-Path $expandedPath ($path.Replace("/",[IO.Path]::DirectorySeparatorChar))
        if (-not (Test-Path -LiteralPath $extractedPath -PathType Leaf) -or
            (Get-FileHash -LiteralPath $extractedPath -Algorithm SHA256).Hash -ine (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash) {
            $windowsSeparatorFilesValid = $false
        }
    }
    Write-TestResult -Name "application-windows-zip-separators" -Success $windowsSeparatorFilesValid -Detail "アプリ側の署名・Manifest・SHA-256検証でWindows区切り文字を正規化して展開"
    if (-not $windowsSeparatorFilesValid) { throw "Windows区切り文字を含む配布ZIPをアプリ側で正しく検証・展開できませんでした。" }


    $zipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $checksumText = [IO.File]::ReadAllText($checksumPath).Trim()
    $checksumMatch = $checksumText -ceq "$zipHash  $zipName"
    Write-TestResult -Name "zip-checksum" -Success $checksumMatch -Detail "ZIP SHA-256とチェックサムファイルを照合"
    if (-not $checksumMatch) { throw "ZIPチェックサムが一致しません。" }

    $originalZipHash = $zipHash
    $originalChecksumHash = (Get-FileHash -LiteralPath $checksumPath -Algorithm SHA256).Hash
    $second = Start-Process -FilePath $powerShellExe -ArgumentList $arguments -PassThru -WindowStyle Hidden -Wait -RedirectStandardOutput (Join-Path $testRoot "collision.stdout.txt") -RedirectStandardError (Join-Path $testRoot "collision.stderr.txt")
    $afterZipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $afterChecksumHash = (Get-FileHash -LiteralPath $checksumPath -Algorithm SHA256).Hash
    $collisionSafe = ($second.ExitCode -ne 0) -and ($afterZipHash -ceq $originalZipHash) -and ($afterChecksumHash -ceq $originalChecksumHash)
    Write-TestResult -Name "existing-artifact-protection" -Success $collisionSafe -Detail "同一バージョン再生成を拒否し既存ZIP/SHA-256を保持"
    if (-not $collisionSafe) { throw "既存成果物の保護に失敗しました。" }
} catch {
    Write-Output ("[FAIL] release-package-test: {0}" -f $_.Exception.Message)
    $script:failed++
} finally {
    if ($rsa) { $rsa.Dispose() }
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Output ("===== Release package test: {0} PASS / {1} FAIL =====" -f $passed,$failed)
if ($failed -gt 0) { exit 1 }
exit 0