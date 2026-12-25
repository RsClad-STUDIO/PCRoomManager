#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$fixturePath = Join-Path $PSScriptRoot "fixtures\v0.0.9\Update-Application.ps1"
$expectedSha256 = "B265C7FD0F65967D9C8D8A73F914B5AFECFEEA1A"
$passed = 0
$failed = 0

if (-not (Test-Path -LiteralPath $fixturePath -PathType Leaf)) {
    throw "v0.0.9互換fixtureが見つかりません: $fixturePath"
}

$actualSha256 = (Get-FileHash -LiteralPath $fixturePath -Algorithm SHA256).Hash
if ($actualSha256 -cne $expectedSha256) {
    throw "v0.0.9 Updater fixtureのSHA-256が公開版のBlob固定値と一致しません: $actualSha256"
}
$passed++
Write-Output "[PASS] v0.0.9 updater fixture SHA-256"

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($fixturePath,[ref]$tokens,[ref]$parseErrors)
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
