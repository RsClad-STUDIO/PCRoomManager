#requires -Version 5.1
[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$appPath = Join-Path $repoRoot "PCRoomManager.ps1"
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($appPath,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "PCRoomManager.ps1 のParserエラー: $($parseErrors[0].Message)" }
$nodes = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Select-UpdateRelease" },$true))
if ($nodes.Count -ne 1) { throw "Select-UpdateRelease を一意に取得できません: $($nodes.Count) 件" }
. ([scriptblock]::Create($nodes[0].Extent.Text))
$script:passed = 0
$script:failed = 0
function Write-TestResult { param([string]$Name,[bool]$Success,[string]$Detail); if($Success){$script:passed++;Write-Output ("[PASS] {0}: {1}" -f $Name,$Detail)}else{$script:failed++;Write-Output ("[FAIL] {0}: {1}" -f $Name,$Detail)} }
function New-ReleaseFixture {
    param([string]$Version,[bool]$Prerelease,[bool]$Draft=$false,[bool]$AssetsValid=$true)
    $tag="v$Version";$assets=@()
    if($AssetsValid){$assets=@(
        @{name="PCRoomManager-$tag.zip";browser_download_url="https://github.com/RsClad-STUDIO/PCRoomManager/releases/download/$tag/PCRoomManager-$tag.zip"},
        @{name="PCRoomManager-$tag.zip.sha256";browser_download_url="https://github.com/RsClad-STUDIO/PCRoomManager/releases/download/$tag/PCRoomManager-$tag.zip.sha256"}
    )}
    return @{tag_name=$tag;prerelease=$Prerelease;draft=$Draft;assets=$assets;body="test"}
}
try {
    $releases=@((New-ReleaseFixture "1.2.0" $false),(New-ReleaseFixture "1.3.0" $true),(New-ReleaseFixture "1.1.0" $false),(New-ReleaseFixture "1.5.0" $true $true),(New-ReleaseFixture "1.6.0" $true $false $false),(New-ReleaseFixture "1.4.0" $false))
    $betaPrerelease=Select-UpdateRelease -Releases @($releases[0],$releases[1]) -Channel beta -CurrentVersion "1.0.0"
    Write-TestResult "beta-selects-prerelease" ($betaPrerelease.Available -and $betaPrerelease.Version -eq "1.3.0" -and $betaPrerelease.Prerelease) "Betaは公開Prereleaseを候補に含める"
    $beta=Select-UpdateRelease -Releases $releases -Channel beta -CurrentVersion "1.0.0"
    Write-TestResult "beta-selects-newest-overall" ($beta.Available -and $beta.Version -eq "1.4.0" -and -not $beta.Prerelease) "BetaはPrereleaseとStableのうち最も新しい版を選択"
    $stable=Select-UpdateRelease -Releases $releases -Channel stable -CurrentVersion "1.0.0"
    Write-TestResult "stable-excludes-prerelease" ($stable.Available -and $stable.Version -eq "1.4.0" -and -not $stable.Prerelease) "StableはPrereleaseを除外"
    $betaStable=Select-UpdateRelease -Releases $releases -Channel beta -CurrentVersion "1.3.0"
    Write-TestResult "beta-to-newer-stable" ($betaStable.Available -and $betaStable.Version -eq "1.4.0" -and -not $betaStable.Prerelease) "Betaは新しいStableへ更新可能"
    $none=Select-UpdateRelease -Releases @((New-ReleaseFixture "1.0.0" $false),(New-ReleaseFixture "0.9.9" $true)) -Channel beta -CurrentVersion "1.0.0"
    Write-TestResult "same-and-older-ignored" (-not $none.Available) "同一・旧版を選択しない"
    $empty=Select-UpdateRelease -Releases @() -Channel stable -CurrentVersion "1.0.0"
    Write-TestResult "empty-release-list" (-not $empty.Available) "空のRelease一覧を更新なしとして扱う"
    $bad=New-ReleaseFixture "2.0.0" $false;$bad.tag_name="release-2.0.0"
    $fallback=Select-UpdateRelease -Releases @($bad,(New-ReleaseFixture "1.9.0" $false)) -Channel stable -CurrentVersion "1.0.0"
    Write-TestResult "invalid-tag-skipped" ($fallback.Available -and $fallback.Version -eq "1.9.0") "不正タグをスキップ"
    $missing=Select-UpdateRelease -Releases @((New-ReleaseFixture "1.8.0" $false $false $false)) -Channel stable -CurrentVersion "1.0.0"
    Write-TestResult "missing-assets-skipped" (-not $missing.Available) "必須アセットなしをスキップ"
    $duplicate=New-ReleaseFixture "2.1.0" $false;$duplicate.assets += $duplicate.assets[0]
    $dup=Select-UpdateRelease -Releases @($duplicate) -Channel stable -CurrentVersion "1.0.0"
    Write-TestResult "duplicate-assets-skipped" (-not $dup.Available) "重複アセット名をスキップ"
} catch { Write-Output ("[FAIL] Selection test: {0}" -f $_.Exception.Message);$script:failed++ }
Write-Output ("===== Release channel selection: {0} PASS / {1} FAIL =====" -f $script:passed,$script:failed)
if($script:failed -gt 0){exit 1};exit 0
