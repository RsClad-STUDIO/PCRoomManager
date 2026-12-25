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
foreach ($functionName in @("Select-UpdateRelease","Format-UpdateVersionLabel")) {
    $nodes = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName },$true))
    if ($nodes.Count -ne 1) { throw "$functionName を一意に取得できません: $($nodes.Count) 件" }
    . ([scriptblock]::Create($nodes[0].Extent.Text))
}
$script:passed = 0
$script:failed = 0
function Write-TestResult { [CmdletBinding(PositionalBinding=$false)] param([Parameter(Mandatory=$true)][string]$Name,[Parameter(Mandatory=$true)][bool]$Success,[Parameter(Mandatory=$true)][string]$Detail); if($Success){$script:passed++;Write-Output ("[PASS] {0}: {1}" -f $Name,$Detail)}else{$script:failed++;Write-Output ("[FAIL] {0}: {1}" -f $Name,$Detail)} }
function Get-ReleaseFixture {
    [CmdletBinding(PositionalBinding=$false)]
    [OutputType([hashtable])]
    param([Parameter(Mandatory=$true)][string]$Version,[Parameter(Mandatory=$true)][bool]$Prerelease,[bool]$Draft=$false,[bool]$AssetsValid=$true)
    $tag="v$Version";$assets=@()
    if($AssetsValid){$assets=@(
        @{name="PCRoomManager-$tag.zip";browser_download_url="https://github.com/RsClad-STUDIO/PCRoomManager/releases/download/$tag/PCRoomManager-$tag.zip"},
        @{name="PCRoomManager-$tag.zip.sha256";browser_download_url="https://github.com/RsClad-STUDIO/PCRoomManager/releases/download/$tag/PCRoomManager-$tag.zip.sha256"}
    )}
    return @{tag_name=$tag;prerelease=$Prerelease;draft=$Draft;assets=$assets;body="test"}
}
try {
    $betaLabel=Format-UpdateVersionLabel -Version "0.0.9" -IsBeta $true
    Write-TestResult -Name "beta-version-label" -Success ($betaLabel -ceq "0.0.9 Beta") -Detail "BetaはバージョンにBetaを付ける"
    $stableLabel=Format-UpdateVersionLabel -Version "0.0.9" -IsBeta $false
    Write-TestResult -Name "stable-version-label" -Success ($stableLabel -ceq "0.0.9") -Detail "Stableは数字のみ表示"
    $versionLabelAssignments = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left.Extent.Text -eq '$Script:VersionLabel.Text'
    },$true))
    $versionLabelWired = ($versionLabelAssignments.Count -eq 1 -and
        $versionLabelAssignments[0].Right.Extent.Text.Contains("Format-UpdateVersionLabel") -and
        $versionLabelAssignments[0].Right.Extent.Text.Contains("APP_VERSION") -and
        $versionLabelAssignments[0].Right.Extent.Text.Contains("UPDATE_CHANNEL"))
    Write-TestResult -Name "status-bar-version-channel-wiring" -Success $versionLabelWired -Detail "右下のバージョン表示は共通Formatterとアプリの更新チャンネルを使用"
    $releases=@((Get-ReleaseFixture -Version "1.2.0" -Prerelease $false),(Get-ReleaseFixture -Version "1.3.0" -Prerelease $true),(Get-ReleaseFixture -Version "1.1.0" -Prerelease $false),(Get-ReleaseFixture -Version "1.5.0" -Prerelease $true -Draft $true),(Get-ReleaseFixture -Version "1.6.0" -Prerelease $true -Draft $false -AssetsValid $false),(Get-ReleaseFixture -Version "1.4.0" -Prerelease $false))
    $betaPrerelease=Select-UpdateRelease -Releases @($releases[0],$releases[1]) -Channel beta -CurrentVersion "1.0.0"
    Write-TestResult -Name "beta-selects-prerelease" -Success ($betaPrerelease.Available -and $betaPrerelease.Version -eq "1.3.0" -and $betaPrerelease.Prerelease) -Detail "Betaは公開Prereleaseを候補に含める"
    $beta=Select-UpdateRelease -Releases $releases -Channel beta -CurrentVersion "1.0.0"
    Write-TestResult -Name "beta-selects-newest-overall" -Success ($beta.Available -and $beta.Version -eq "1.4.0" -and -not $beta.Prerelease) -Detail "BetaはPrereleaseとStableのうち最も新しい版を選択"
    $stable=Select-UpdateRelease -Releases $releases -Channel stable -CurrentVersion "1.0.0"
    Write-TestResult -Name "stable-excludes-prerelease" -Success ($stable.Available -and $stable.Version -eq "1.4.0" -and -not $stable.Prerelease) -Detail "StableはPrereleaseを除外"
    $betaStable=Select-UpdateRelease -Releases $releases -Channel beta -CurrentVersion "1.3.0"
    Write-TestResult -Name "beta-to-newer-stable" -Success ($betaStable.Available -and $betaStable.Version -eq "1.4.0" -and -not $betaStable.Prerelease) -Detail "Betaは新しいStableへ更新可能"
    $none=Select-UpdateRelease -Releases @((Get-ReleaseFixture -Version "1.0.0" -Prerelease $false),(Get-ReleaseFixture -Version "0.9.9" -Prerelease $true)) -Channel beta -CurrentVersion "1.0.0"
    Write-TestResult -Name "same-and-older-ignored" -Success (-not $none.Available) -Detail "同一・旧版を選択しない"
    $empty=Select-UpdateRelease -Releases @() -Channel stable -CurrentVersion "1.0.0"
    Write-TestResult -Name "empty-release-list" -Success (-not $empty.Available) -Detail "空のRelease一覧を更新なしとして扱う"
    $bad=Get-ReleaseFixture -Version "2.0.0" -Prerelease $false;$bad.tag_name="release-2.0.0"
    $fallback=Select-UpdateRelease -Releases @($bad,(Get-ReleaseFixture -Version "1.9.0" -Prerelease $false)) -Channel stable -CurrentVersion "1.0.0"
    Write-TestResult -Name "invalid-tag-skipped" -Success ($fallback.Available -and $fallback.Version -eq "1.9.0") -Detail "不正タグをスキップ"
    $missing=Select-UpdateRelease -Releases @((Get-ReleaseFixture -Version "1.8.0" -Prerelease $false -Draft $false -AssetsValid $false)) -Channel stable -CurrentVersion "1.0.0"
    Write-TestResult -Name "missing-assets-skipped" -Success (-not $missing.Available) -Detail "必須アセットなしをスキップ"
    $duplicate=Get-ReleaseFixture -Version "2.1.0" -Prerelease $false;$duplicate.assets += $duplicate.assets[0]
    $dup=Select-UpdateRelease -Releases @($duplicate) -Channel stable -CurrentVersion "1.0.0"
    Write-TestResult -Name "duplicate-assets-skipped" -Success (-not $dup.Available) -Detail "重複アセット名をスキップ"
} catch { Write-Output ("[FAIL] Selection test: {0}" -f $_.Exception.Message);$script:failed++ }
Write-Output ("===== Release channel selection: {0} PASS / {1} FAIL =====" -f $script:passed,$script:failed)
if($script:failed -gt 0){exit 1};exit 0
