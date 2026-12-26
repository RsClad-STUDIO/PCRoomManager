#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$recoveryPath = Join-Path $repoRoot 'Recover-UpdateTransaction.ps1'
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('PCRoomManager-Recovery-' + [guid]::NewGuid().ToString('N'))
$passed = 0
$failed = 0

function Write-TestResult {
    param([string]$Name,[bool]$Success,[string]$Detail='')
    if ($Success) { $script:passed++; Write-Output ('[PASS] ' + $Name) }
    else {
        $script:failed++
        if ([string]::IsNullOrWhiteSpace($Detail) -and -not [string]::IsNullOrWhiteSpace($script:lastRecoveryDiagnostics)) { $Detail = $script:lastRecoveryDiagnostics }
        Write-Output ('[FAIL] ' + $Name + ' ' + $Detail)
    }
}
function Get-Hash([string]$Path) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Invoke-Recovery([string]$Root) {
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $processArguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -AppRoot "{1}" -NonInteractive' -f $recoveryPath,$Root
    $stdoutPath = Join-Path $Root 'stdout.txt'
    $stderrPath = Join-Path $Root 'stderr.txt'
    $p = Start-Process -FilePath $exe -ArgumentList $processArguments -PassThru -Wait -WindowStyle Hidden -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
    $stdout = if (Test-Path -LiteralPath $stdoutPath) { [IO.File]::ReadAllText($stdoutPath) } else { '' }
    $stderr = if (Test-Path -LiteralPath $stderrPath) { [IO.File]::ReadAllText($stderrPath) } else { '' }
    $script:lastRecoveryDiagnostics = ('ExitCode={0}; STDOUT={1}; STDERR={2}' -f $p.ExitCode,$stdout.Trim(),$stderr.Trim())
    return $p.ExitCode
}
function New-Scenario {
    [CmdletBinding()]
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='隔離Runtimeのfixtureを生成するテスト専用関数です。')]
    param([string]$Name,[bool]$Existed=$true,[string]$TargetState='new')
    $root = Join-Path $testRoot $Name
    $backup = Join-Path $root 'バックアップ\更新前\11111111-1111-4111-8111-111111111111'
    $stateDir = Join-Path $root '状態'
    [void](New-Item -ItemType Directory -Path $backup -Force)
    [void](New-Item -ItemType Directory -Path $stateDir -Force)
    $relative = 'プログラム/PCRoomManager.ps1'
    $target = Join-Path $root 'プログラム\PCRoomManager.ps1'
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force)
    $oldText = 'old-content-' + $Name
    $newText = 'new-content-' + $Name
    $oldPath = Join-Path $backup $relative.Replace('/','\')
    if ($Existed) { [void](New-Item -ItemType Directory -Path (Split-Path -Parent $oldPath) -Force); [IO.File]::WriteAllText($oldPath,$oldText) }
    if ($TargetState -eq 'new') { [IO.File]::WriteAllText($target,$newText) }
    elseif ($TargetState -eq 'old') { [IO.File]::WriteAllText($target,$oldText) }
    elseif ($TargetState -eq 'unknown') { [IO.File]::WriteAllText($target,'third-party-change') }
    $oldHash = if ($Existed) { Get-Hash $oldPath } else { $null }
    $newFixture = Join-Path $root 'new.fixture'
    [IO.File]::WriteAllText($newFixture,$newText)
    $newHash = Get-Hash $newFixture
    $file = [ordered]@{
        path=$relative; existed=$Existed; oldSha256=$oldHash; newSha256=$newHash
        backupRelativePath=$(if($Existed){$relative}else{$null}); intent=$true; applied=$true
    }
    $manifest = [ordered]@{ schemaVersion=2; transactionId='11111111-1111-4111-8111-111111111111'; version='9.9.9'; files=@($file) }
    $state = [ordered]@{
        schemaVersion=2; transactionId='11111111-1111-4111-8111-111111111111'
        version='9.9.9'; status='Applying'; updatedAt=[DateTime]::UtcNow.ToString('o')
        backupPath='バックアップ/更新前/11111111-1111-4111-8111-111111111111'
        files=@($file); error=$null
    }
    [IO.File]::WriteAllText((Join-Path $backup 'backup-manifest.json'),(ConvertTo-Json $manifest -Depth 8),(New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $stateDir '更新状態.json'),(ConvertTo-Json $state -Depth 8),(New-Object Text.UTF8Encoding($false)))
    return [PSCustomObject]@{Root=$root;Target=$target;OldText=$oldText;StatePath=(Join-Path $stateDir '更新状態.json')}
}

try {
    if (-not (Test-Path -LiteralPath $recoveryPath -PathType Leaf)) { throw 'Recovery helperがありません。' }
    $null = New-Item -ItemType Directory -Path $testRoot -Force

    $s = New-Scenario -Name 'restore-new'
    $exit = Invoke-Recovery $s.Root
    $state = ConvertFrom-Json ([IO.File]::ReadAllText($s.StatePath))
    Write-TestResult 'new-hash-restored-from-backup' ($exit -eq 0 -and [IO.File]::ReadAllText($s.Target) -ceq $s.OldText -and $state.status -ceq 'RolledBack')

    $s = New-Scenario -Name 'already-old' -TargetState 'old'
    $exit = Invoke-Recovery $s.Root
    Write-TestResult 'old-hash-is-idempotent' ($exit -eq 0 -and [IO.File]::ReadAllText($s.Target) -ceq $s.OldText)

    $s = New-Scenario -Name 'unknown-hash' -TargetState 'unknown'
    $before = Get-Hash $s.Target
    $exit = Invoke-Recovery $s.Root
    $state = ConvertFrom-Json ([IO.File]::ReadAllText($s.StatePath))
    Write-TestResult 'unknown-hash-is-not-overwritten' ($exit -eq 20 -and (Get-Hash $s.Target) -ceq $before -and $state.status -ceq 'RecoveryRequired')

    $s = New-Scenario -Name 'new-file'
    $target = Join-Path $s.Root 'プログラム\Update-Application.ps1'
    [IO.File]::WriteAllText($target,'newly-added')
    $newHash = Get-Hash $target
    $state = ConvertFrom-Json ([IO.File]::ReadAllText($s.StatePath))
    $manifest = ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $s.Root 'バックアップ\更新前\11111111-1111-4111-8111-111111111111\backup-manifest.json')))
    $entry = [ordered]@{path='プログラム/Update-Application.ps1';existed=$false;oldSha256=$null;newSha256=$newHash;backupRelativePath=$null;intent=$true;applied=$true}
    $state.files += [PSCustomObject]$entry
    $manifest.files += [PSCustomObject]$entry
    [IO.File]::WriteAllText($s.StatePath,(ConvertTo-Json $state -Depth 10),(New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $s.Root 'バックアップ\更新前\11111111-1111-4111-8111-111111111111\backup-manifest.json'),(ConvertTo-Json $manifest -Depth 10),(New-Object Text.UTF8Encoding($false)))
    $exit = Invoke-Recovery $s.Root
    Write-TestResult 'new-file-removed-only-on-new-hash' ($exit -eq 0 -and -not (Test-Path -LiteralPath $target))

    $s = New-Scenario -Name 'bad-backup'
    [IO.File]::WriteAllText((Join-Path $s.Root 'バックアップ\更新前\11111111-1111-4111-8111-111111111111\プログラム\PCRoomManager.ps1'),'tampered')
    $exit = Invoke-Recovery $s.Root
    Write-TestResult 'tampered-backup-rejected' ($exit -eq 20 -and (Test-Path -LiteralPath $s.Target))

    $s = New-Scenario -Name 'schema-one'
    $state = ConvertFrom-Json ([IO.File]::ReadAllText($s.StatePath))
    $state.schemaVersion = 1
    [IO.File]::WriteAllText($s.StatePath,(ConvertTo-Json $state -Depth 10),(New-Object Text.UTF8Encoding($false)))
    $before = Get-Hash $s.Target
    $exit = Invoke-Recovery $s.Root
    Write-TestResult 'schema-one-nonterminal-fails-closed' ($exit -eq 20 -and (Get-Hash $s.Target) -ceq $before)

    $s = New-Scenario -Name 'missing-backup'
    $backupFile = Join-Path $s.Root 'バックアップ\更新前\11111111-1111-4111-8111-111111111111\プログラム\PCRoomManager.ps1'
    [IO.File]::Delete($backupFile)
    $before = Get-Hash $s.Target
    $exit = Invoke-Recovery $s.Root
    $state = ConvertFrom-Json ([IO.File]::ReadAllText($s.StatePath))
    Write-TestResult 'missing-backup-fails-before-target-change' ($exit -eq 20 -and (Get-Hash $s.Target) -ceq $before -and $state.status -ceq 'RecoveryRequired')

    $s = New-Scenario -Name 'path-traversal'
    $state = ConvertFrom-Json ([IO.File]::ReadAllText($s.StatePath))
    $state.files[0].path = '../outside.txt'
    [IO.File]::WriteAllText($s.StatePath,(ConvertTo-Json $state -Depth 10),(New-Object Text.UTF8Encoding($false)))
    $before = Get-Hash $s.Target
    $exit = Invoke-Recovery $s.Root
    Write-TestResult 'path-traversal-is-rejected' ($exit -eq 20 -and (Get-Hash $s.Target) -ceq $before)

    $s = New-Scenario -Name 'unknown-schema'
    $state = ConvertFrom-Json ([IO.File]::ReadAllText($s.StatePath))
    $state.schemaVersion = 77
    [IO.File]::WriteAllText($s.StatePath,(ConvertTo-Json $state -Depth 10),(New-Object Text.UTF8Encoding($false)))
    $before = Get-Hash $s.Target
    $exit = Invoke-Recovery $s.Root
    Write-TestResult 'unknown-schema-fails-closed' ($exit -eq 20 -and (Get-Hash $s.Target) -ceq $before)

    $s = New-Scenario -Name 'new-file-unknown'
    $target = Join-Path $s.Root 'プログラム\Update-Application.ps1'
    [IO.File]::WriteAllText($target,'third-party-content')
    $newHash = Get-Hash $target
    $state = ConvertFrom-Json ([IO.File]::ReadAllText($s.StatePath))
    $manifestPath = Join-Path $s.Root 'バックアップ\更新前\11111111-1111-4111-8111-111111111111\backup-manifest.json'
    $manifest = ConvertFrom-Json ([IO.File]::ReadAllText($manifestPath))
    $entry = [ordered]@{path='プログラム/Update-Application.ps1';existed=$false;oldSha256=$null;newSha256=$newHash;backupRelativePath=$null;intent=$true;applied=$true}
    $state.files += [PSCustomObject]$entry
    $manifest.files += [PSCustomObject]$entry
    [IO.File]::WriteAllText($s.StatePath,(ConvertTo-Json $state -Depth 10),(New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText($manifestPath,(ConvertTo-Json $manifest -Depth 10),(New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText($target,'changed-after-update')
    $changedHash = Get-Hash $target
    $exit = Invoke-Recovery $s.Root
    Write-TestResult 'new-file-unknown-hash-is-not-deleted' ($exit -eq 20 -and (Get-Hash $target) -ceq $changedHash)

    $s = New-Scenario -Name 'corrupt-state'
    [IO.File]::WriteAllText($s.StatePath,'{broken')
    $before = Get-Hash $s.Target
    $exit = Invoke-Recovery $s.Root
    Write-TestResult 'corrupt-state-is-not-rewritten' ($exit -eq 20 -and (Get-Hash $s.Target) -ceq $before -and [IO.File]::ReadAllText($s.StatePath) -ceq '{broken')

    $s = New-Scenario -Name 'legacy-terminal'
    $state = ConvertFrom-Json ([IO.File]::ReadAllText($s.StatePath))
    $state.schemaVersion = 1
    $state.status = 'Committed'
    [IO.File]::WriteAllText($s.StatePath,(ConvertTo-Json $state -Depth 10),(New-Object Text.UTF8Encoding($false)))
    $exit = Invoke-Recovery $s.Root
    Write-TestResult 'schema-one-terminal-is-ignored' ($exit -eq 0)
} catch {
    Write-TestResult -Name 'recovery-harness' -Success $false -Detail $_.Exception.Message
} finally {
    if (Test-Path -LiteralPath $testRoot -PathType Container) { Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue }
}
Write-Output ('===== Transaction recovery tests: {0} PASS / {1} FAIL =====' -f $passed,$failed)
if ($failed -gt 0 -or $passed -ne 12) { exit 1 }
exit 0