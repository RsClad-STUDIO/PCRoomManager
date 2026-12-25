#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$fixturePath = Join-Path $PSScriptRoot "fixtures\v0.0.9\Update-Application.ps1"
$expectedBlobSha = "b265c7fd0f65967d9c8d8a73f914b5afecfeea1a"
$passed = 0
$failed = 0

if (-not (Test-Path -LiteralPath $fixturePath -PathType Leaf)) {
    throw "v0.0.9互換fixtureが見つかりません: $fixturePath"
}

$fixtureBytes = [IO.File]::ReadAllBytes($fixturePath)

# Gitのtext checkoutでCRLFへ変換された場合も、Git Blobと同じLFへ正規化する。
# UTF-8 BOMを含む先頭バイトや、それ以外のバイト列はそのまま保持する。
$normalizedFixtureBytes = New-Object 'System.Collections.Generic.List[byte]'
for ($index = 0; $index -lt $fixtureBytes.Length; $index++) {
    if ($fixtureBytes[$index] -eq 13 -and
        ($index + 1) -lt $fixtureBytes.Length -and
        $fixtureBytes[$index + 1] -eq 10) {
        $normalizedFixtureBytes.Add([byte]10)
        $index++
        continue
    }

    $normalizedFixtureBytes.Add($fixtureBytes[$index])
}
$fixtureBytes = $normalizedFixtureBytes.ToArray()

$gitHeader = [Text.Encoding]::ASCII.GetBytes(("blob {0}`0" -f $fixtureBytes.Length))
$gitObjectBytes = New-Object byte[] ($gitHeader.Length + $fixtureBytes.Length)
[Buffer]::BlockCopy($gitHeader,0,$gitObjectBytes,0,$gitHeader.Length)
[Buffer]::BlockCopy($fixtureBytes,0,$gitObjectBytes,$gitHeader.Length,$fixtureBytes.Length)
$gitSha1 = New-Object System.Security.Cryptography.SHA1CryptoServiceProvider
try { $actualBlobSha = [BitConverter]::ToString($gitSha1.ComputeHash($gitObjectBytes)).Replace("-","").ToLowerInvariant() } finally { $gitSha1.Dispose() }
if ($actualBlobSha -cne $expectedBlobSha) {
    throw "v0.0.9 Updater fixtureのGit Blob SHAが公開版と一致しません: $actualBlobSha"
}
$passed++
Write-Output "[PASS] v0.0.9 updater fixture Git Blob SHA"

$tokens = $null
$parseErrors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($fixturePath,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    foreach ($parseError in $parseErrors) {
        Write-Output ("[FAIL] Parser: line {0}: {1}" -f $parseError.Extent.StartLineNumber,$parseError.Message)
    }
    throw "v0.0.9 Updater fixtureのParser検証に失敗しました。"
}
$passed++
Write-Output "[PASS] v0.0.9 updater fixture parses"

$source = [IO.File]::ReadAllText($fixturePath,[Text.Encoding]::UTF8)
$contractChecks = [ordered]@{
    "fixed-four-entry-archive" = $source.Contains('$allowedNames = @("PCRoomManager.ps1","Update-Application.ps1","release-manifest.json","release-manifest.sig")') -and
        $source.Contains('$zipArchive.Entries.Count -ne 4')
    "legacy-manifest-fields" = $source.Contains('$manifestCheck.version') -and
        $source.Contains('$manifestCheck.appFile') -and
        $source.Contains('$manifestCheck.updaterFile') -and
        $source.Contains('$manifestCheck.appSha256') -and
        $source.Contains('$manifestCheck.updaterSha256')
    "running-updater-pinned" = $source.Contains('$runningUpdaterHash -ine [string]$manifestCheck.updaterSha256')
    "single-app-replacement" = $source.Contains('$TargetScriptPath') -and
        $source.Contains('$tempScriptPath') -and
        $source.Contains('$backupPath')
    "no-manifest-v2-assumption" = -not $source.Contains('schemaVersion')
}
foreach ($entry in $contractChecks.GetEnumerator()) {
    if ($entry.Value) {
        $passed++
        Write-Output ("[PASS] {0}" -f $entry.Key)
    } else {
        $failed++
        Write-Output ("[FAIL] {0}" -f $entry.Key)
    }
}

Write-Output ("===== v0.0.9 compatibility contract: {0} PASS / {1} FAIL =====" -f $passed,$failed)
if ($failed -gt 0) { exit 1 }
exit 0
