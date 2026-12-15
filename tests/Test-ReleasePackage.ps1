#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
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
    foreach ($name in @("Build-Release.ps1","PCRoomManager.ps1","Update-Application.ps1")) {
        Copy-Item -LiteralPath (Join-Path $repoRoot $name) -Destination (Join-Path $testRoot $name)
    }
    foreach ($name in @("PCRoomManager.ps1","Update-Application.ps1")) {
        $keyFile = Join-Path $testRoot $name
        $keyText = [IO.File]::ReadAllText($keyFile,[Text.Encoding]::UTF8)
        $keyPattern = '(?m)^(\$publicKeyXml\s*=\s*")[^"\r\n]+(")\r?
        [IO.File]::WriteAllText($keyFile,$keyText,(New-Object Text.UTF8Encoding($true)))
    }

    $version = "9.8.7"
    $buildScript = Join-Path $testRoot "Build-Release.ps1"
    $powerShellExe = Join-Path $PSHOME "powershell.exe"
    $stdoutPath = Join-Path $testRoot "build.stdout.txt"
    $stderrPath = Join-Path $testRoot "build.stderr.txt"
    $arguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File {0} -Version {1} -SigningKeyPath {2}' -f (ConvertTo-QuotedArgument $buildScript),$version,(ConvertTo-QuotedArgument $privateKeyPath)
    $process = Start-Process -FilePath $powerShellExe -ArgumentList $arguments -PassThru -WindowStyle Hidden -Wait -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
    if ($process.ExitCode -ne 0) {
        $details = if (Test-Path -LiteralPath $stderrPath) { [IO.File]::ReadAllText($stderrPath).Trim() } else { "ExitCode=$($process.ExitCode)" }
        throw "リリースパッケージ生成に失敗しました: $details"
    }

    $zipName = "PCRoomManager-v$version.zip"
    $zipPath = Join-Path (Join-Path $testRoot "dist") $zipName
    $checksumPath = "$zipPath.sha256"
    if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf) -or -not (Test-Path -LiteralPath $checksumPath -PathType Leaf)) {
        throw "ZIPまたはSHA-256ファイルが生成されていません。"
    }

    $expectedEntries = @("PCRoomManager.ps1","Update-Application.ps1","release-manifest.json","release-manifest.sig")
    $expandedPath = Join-Path $testRoot "expanded"
    Expand-Archive -LiteralPath $zipPath -DestinationPath $expandedPath -Force
    $actualEntries = @(Get-ChildItem -LiteralPath $expandedPath -File | ForEach-Object { $_.Name } | Sort-Object)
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
    $releaseAppPath = Join-Path $expandedPath "PCRoomManager.ps1"
    $releaseUpdaterPath = Join-Path $expandedPath "Update-Application.ps1"
    $appHash = (Get-FileHash -LiteralPath $releaseAppPath -Algorithm SHA256).Hash
    $updaterHash = (Get-FileHash -LiteralPath $releaseUpdaterPath -Algorithm SHA256).Hash
    $appText = [IO.File]::ReadAllText($releaseAppPath)
    $versionMatch = ($manifest.version -eq $version) -and ($manifest.appFile -ceq "PCRoomManager.ps1") -and ($manifest.appSha256 -ceq $appHash) -and ($manifest.updaterFile -ceq "Update-Application.ps1") -and ($manifest.updaterSha256 -ceq $updaterHash) -and ($appText -match '(?m)^\s*APP_VERSION\s*=\s*"' + [regex]::Escape($version) + '"')
    Write-TestResult -Name "manifest-version-hashes" -Success $versionMatch -Detail "Version・APP_VERSION・appSha256・updaterSha256を照合"
    if (-not $versionMatch) { throw "manifestとアプリ/Updaterのバージョンまたはハッシュが一致しません。" }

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

        $keyMatches = [regex]::Matches($keyText,$keyPattern)
        if ($keyMatches.Count -ne 1) { throw "テスト用公開鍵の差し替え対象が1か所ではありません: $name ($($keyMatches.Count))" }
        $keyText = [regex]::Replace($keyText,$keyPattern,('$1' + $publicKeyXml + '$2'))
        [IO.File]::WriteAllText($keyFile,$keyText,(New-Object Text.UTF8Encoding($true)))
    }

    $version = "9.8.7"
    $buildScript = Join-Path $testRoot "Build-Release.ps1"
    $powerShellExe = Join-Path $PSHOME "powershell.exe"
    $stdoutPath = Join-Path $testRoot "build.stdout.txt"
    $stderrPath = Join-Path $testRoot "build.stderr.txt"
    $arguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File {0} -Version {1} -SigningKeyPath {2}' -f (ConvertTo-QuotedArgument $buildScript),$version,(ConvertTo-QuotedArgument $privateKeyPath)
    $process = Start-Process -FilePath $powerShellExe -ArgumentList $arguments -PassThru -WindowStyle Hidden -Wait -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
    if ($process.ExitCode -ne 0) {
        $details = if (Test-Path -LiteralPath $stderrPath) { [IO.File]::ReadAllText($stderrPath).Trim() } else { "ExitCode=$($process.ExitCode)" }
        throw "リリースパッケージ生成に失敗しました: $details"
    }

    $zipName = "PCRoomManager-v$version.zip"
    $zipPath = Join-Path (Join-Path $testRoot "dist") $zipName
    $checksumPath = "$zipPath.sha256"
    if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf) -or -not (Test-Path -LiteralPath $checksumPath -PathType Leaf)) {
        throw "ZIPまたはSHA-256ファイルが生成されていません。"
    }

    $expectedEntries = @("PCRoomManager.ps1","Update-Application.ps1","release-manifest.json","release-manifest.sig")
    $expandedPath = Join-Path $testRoot "expanded"
    Expand-Archive -LiteralPath $zipPath -DestinationPath $expandedPath -Force
    $actualEntries = @(Get-ChildItem -LiteralPath $expandedPath -File | ForEach-Object { $_.Name } | Sort-Object)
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
    $releaseAppPath = Join-Path $expandedPath "PCRoomManager.ps1"
    $releaseUpdaterPath = Join-Path $expandedPath "Update-Application.ps1"
    $appHash = (Get-FileHash -LiteralPath $releaseAppPath -Algorithm SHA256).Hash
    $updaterHash = (Get-FileHash -LiteralPath $releaseUpdaterPath -Algorithm SHA256).Hash
    $appText = [IO.File]::ReadAllText($releaseAppPath)
    $versionMatch = ($manifest.version -eq $version) -and ($manifest.appFile -ceq "PCRoomManager.ps1") -and ($manifest.appSha256 -ceq $appHash) -and ($manifest.updaterFile -ceq "Update-Application.ps1") -and ($manifest.updaterSha256 -ceq $updaterHash) -and ($appText -match '(?m)^\s*APP_VERSION\s*=\s*"' + [regex]::Escape($version) + '"')
    Write-TestResult -Name "manifest-version-hashes" -Success $versionMatch -Detail "Version・APP_VERSION・appSha256・updaterSha256を照合"
    if (-not $versionMatch) { throw "manifestとアプリ/Updaterのバージョンまたはハッシュが一致しません。" }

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
