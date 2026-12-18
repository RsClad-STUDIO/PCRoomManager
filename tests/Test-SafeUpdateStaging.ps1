[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$updaterPath = Join-Path $repoRoot "Update-Application.ps1"
if (-not (Test-Path -LiteralPath $updaterPath -PathType Leaf)) {
    throw "Update-Application.ps1 が見つかりません: $updaterPath"
}

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $updaterPath,
    [ref]$tokens,
    [ref]$parseErrors
)
if ($parseErrors.Count -gt 0) {
    throw ("UpdaterのParser検証に失敗しました: " + ($parseErrors | Out-String))
}

$requiredFunctions = @(
    "Assert-NoReparsePointInPath",
    "Assert-SafeStagingDirectoryAcl",
    "Assert-SufficientStagingSpace",
    "New-SafeUpdateStagingDirectory"
)
foreach ($functionName in $requiredFunctions) {
    $node = $ast.Find({
        param($candidate)
        $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $candidate.Name -eq $functionName
    }, $true)
    if (-not $node) { throw "Updater内に必要な関数がありません: $functionName" }
    Set-Item -Path ("Function:\{0}" -f $functionName) -Value $node.Body.GetScriptBlock()
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Staging-Test-" + [guid]::NewGuid().ToString("N"))
$localRoot = Join-Path $testRoot "LocalAppData"
$managerRoot = Join-Path $localRoot "PCRoomManager"
$stagingRoot = Join-Path $managerRoot "UpdateStaging"
$currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$passed = 0
$failed = 0

function Write-TestResult {
    param([string]$Name,[bool]$Success,[string]$Detail)
    if ($Success) {
        $script:passed++
        Write-Host ("[PASS] {0}: {1}" -f $Name,$Detail)
    } else {
        $script:failed++
        Write-Host ("[FAIL] {0}: {1}" -f $Name,$Detail)
    }
}

function Invoke-ExpectedStagingFailure {
    [CmdletBinding(SupportsShouldProcess=$true)]
    param([string]$Name,[string]$Root,[long]$MinimumFreeBytes = 16MB,[long]$AvailableFreeBytes = -1)
    if (-not $PSCmdlet.ShouldProcess($Root,"Create staging area for rejection test")) { return $false }
    try {
        $null = New-SafeUpdateStagingDirectory -LocalAppDataPath $Root -MinimumFreeBytes $MinimumFreeBytes -AvailableFreeBytes $AvailableFreeBytes
        Write-TestResult -Name $Name -Success $false -Detail "拒否されるべき条件でステージング領域が作成されました。"
        return $false
    } catch {
        Write-TestResult -Name $Name -Success $true -Detail $_.Exception.Message
        return $true
    }
}

try {
    [void](New-Item -ItemType Directory -Path $localRoot -Force)

    # 正常なユーザー専用領域では一意なトランザクションディレクトリを作成できる。
    $createdStage = New-SafeUpdateStagingDirectory -LocalAppDataPath $localRoot
    $stageIsScoped = $createdStage.StartsWith(($stagingRoot + [IO.Path]::DirectorySeparatorChar),[StringComparison]::OrdinalIgnoreCase)
    $stageExists = Test-Path -LiteralPath $createdStage -PathType Container
    Write-TestResult -Name "LocalAppData staging success" -Success ($stageIsScoped -and $stageExists) -Detail ("Path={0}" -f $createdStage)
    if ($stageExists) { [IO.Directory]::Delete($createdStage,$false) }

    # Everyoneへの書込許可がある場合は、事前検査で拒否する。
    [void](New-Item -ItemType Directory -Path $stagingRoot -Force)
    $acl = Get-Acl -LiteralPath $stagingRoot
    $originalAcl = Get-Acl -LiteralPath $stagingRoot
    try {
        $everyone = New-Object Security.Principal.SecurityIdentifier("S-1-1-0")
        $rule = New-Object Security.AccessControl.FileSystemAccessRule(
            $everyone,
            [Security.AccessControl.FileSystemRights]::Modify,
            ([Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit),
            [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow
        )
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $stagingRoot -AclObject $acl
        $null = Invoke-ExpectedStagingFailure -Name "Broad write ACE rejected" -Root $localRoot
    } catch {
        throw
    } finally {
        Set-Acl -LiteralPath $stagingRoot -AclObject $originalAcl
    }

    # 現在のユーザーへの明示的な書込拒否は、実際のCreateNew書込検査で検出する。
    $acl = Get-Acl -LiteralPath $stagingRoot
    $originalAcl = Get-Acl -LiteralPath $stagingRoot
    try {
        $userSid = New-Object Security.Principal.SecurityIdentifier($currentSid)
        $denyRule = New-Object Security.AccessControl.FileSystemAccessRule(
            $userSid,
            [Security.AccessControl.FileSystemRights]::Modify,
            ([Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit),
            [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Deny
        )
        $acl.AddAccessRule($denyRule)
        Set-Acl -LiteralPath $stagingRoot -AclObject $acl
        $null = Invoke-ExpectedStagingFailure -Name "Effective write denial rejected" -Root $localRoot
    } catch {
        throw
    } finally {
        Set-Acl -LiteralPath $stagingRoot -AclObject $originalAcl
    }

    # junction経由のステージング先は、パス全体の再解析ポイント検査で拒否する。
    $junctionRoot = Join-Path $testRoot "JunctionCase"
    $junctionLocal = Join-Path $junctionRoot "LocalAppData"
    $junctionTarget = Join-Path $junctionRoot "Outside"
    $junctionManager = Join-Path $junctionLocal "PCRoomManager"
    $junctionStage = Join-Path $junctionManager "UpdateStaging"
    [void](New-Item -ItemType Directory -Path $junctionTarget -Force)
    [void](New-Item -ItemType Directory -Path $junctionManager -Force)
    $command = 'mklink /J "{0}" "{1}"' -f $junctionStage,$junctionTarget
    & $env:ComSpec /c $command | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "隔離テスト用junctionを作成できませんでした。" }
    $null = Invoke-ExpectedStagingFailure -Name "Reparse point rejected" -Root $junctionLocal

    # 実ディスクを消費せず、空き容量不足の境界値を注入して中止を確認する。
    $beforeCount = @(Get-ChildItem -LiteralPath $stagingRoot -Directory -ErrorAction SilentlyContinue).Count
    $null = Invoke-ExpectedStagingFailure -Name "Insufficient free space rejected" -Root $localRoot -MinimumFreeBytes 16MB -AvailableFreeBytes 0
    $afterCount = @(Get-ChildItem -LiteralPath $stagingRoot -Directory -ErrorAction SilentlyContinue).Count
    Write-TestResult -Name "No transaction directory on insufficient space" -Success ($beforeCount -eq $afterCount) -Detail ("Before={0}; After={1}" -f $beforeCount,$afterCount)
}
catch {
    Write-TestResult -Name "Harness" -Success $false -Detail $_.Exception.Message
}
finally {
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ""
Write-Host ("===== Staging security tests: {0} PASS / {1} FAIL =====" -f $passed,$failed)
if ($failed -gt 0 -or $passed -ne 6) { exit 1 }
exit 0
