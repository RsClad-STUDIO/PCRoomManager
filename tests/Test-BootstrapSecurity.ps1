#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$bootstrapPath = Join-Path $repoRoot "Bootstrap-Update.ps1"
$updaterPath = Join-Path $repoRoot "Update-Application.ps1"
$passed = 0
$failed = 0

function Write-TestResult {
    param([string]$Name,[bool]$Success)
    if ($Success) { $script:passed++; Write-Output ("[PASS] " + $Name) }
    else { $script:failed++; Write-Output ("[FAIL] " + $Name) }
}

foreach ($path in @($bootstrapPath,$updaterPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw ("検証対象がありません: " + $path) }
}
$tokens = $null
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($bootstrapPath,[ref]$tokens,[ref]$errors)
Write-TestResult -Name "bootstrap-powershell-5.1-parser" -Success ($errors.Count -eq 0)
$source = [IO.File]::ReadAllText($bootstrapPath,[Text.Encoding]::UTF8)
$updater = [IO.File]::ReadAllText($updaterPath,[Text.Encoding]::UTF8)
$checks = [ordered]@{
    "release-version-channel-asset-bound" = (@("__PCR_VERSION__","__PCR_CHANNEL__","__PCR_PORTABLE_ASSET__") | ForEach-Object { [regex]::Matches($source,[regex]::Escape($_)).Count -eq 1 }) -notcontains $false
    "fixed-same-tag-release-url" = $source.Contains('https://github.com/RsClad-STUDIO/PCRoomManager/releases/download/v$bootstrapVersion/$portableAsset')
    "manual-redirect-validation" = $source.Contains('$request.AllowAutoRedirect = $false') -and $source.Contains('$redirect -le 5')
    "github-cdn-host-allowlist" = $source.Contains('"release-assets.githubusercontent.com","objects.githubusercontent.com"')
    "signed-manifest-verification" = $source.Contains('$rsa.VerifyData($manifestBytes,$sha,$signature)')
    "portable-artifact-binding" = $source.Contains('[string]$manifest.artifactId -cne "portable-app"')
    "version-and-channel-binding" = $source.Contains('[string]$manifest.version -cne $bootstrapVersion') -and $source.Contains('[string]$manifest.channel -cne $bootstrapChannel')
    "all-managed-file-hashes" = $source.Contains('$hasher.ComputeHash($bytes)') -and $source.Contains('[string]$manifestFiles[$path].sha256')
    "localappdata-acl-staging" = $source.Contains('BootstrapStaging') -and $source.Contains('$security.SetAccessRuleProtection($true,$false)') -and $source.Contains('$security.SetOwner($sid)')
    "legacy-app-rollback-on-bootstrap-failure" = $source.Contains("Restore-LegacyApplicationAfterBootstrapFailure") -and $source.Contains('$TargetPath + ".previous"')
    "verified-updater-handoff" = $source.Contains(' -TargetScriptPath "{1}" -ArchivePath "{2}"') -and $source.Contains('$handoffStarted = $true')
    "legacy-updater-health-check-grace" = $source.Contains('if ($UpdateCompletedVersion) { Start-Sleep -Seconds 4 }')
    "updater-cleans-bootstrap-stage" = $updater.Contains('"BootstrapStaging"') -and $updater.Contains('$archiveTempRoot = $candidateTempRoot')
    "no-implicit-webrequest-redirect" = -not $source.Contains('Invoke-WebRequest')
}
foreach ($entry in $checks.GetEnumerator()) { Write-TestResult -Name $entry.Key -Success ([bool]$entry.Value) }

Write-Output ("===== Bootstrap security contract: {0} PASS / {1} FAIL =====" -f $passed,$failed)
if ($failed -gt 0) { exit 1 }
exit 0
