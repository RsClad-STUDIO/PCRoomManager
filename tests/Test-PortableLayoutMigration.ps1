#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $repoRoot 'プログラム\モジュール\PortableLayout.psm1'
if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
    throw "PortableLayout.psm1 が見つかりません: $modulePath"
}
Import-Module $modulePath -Force

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('PCRoomManager-Portable-Layout-' + [guid]::NewGuid().ToString('N'))
$passed = 0
$failed = 0

function Write-TestResult {
    [CmdletBinding(PositionalBinding=$false)]
    param([Parameter(Mandatory=$true)][string]$Name,[Parameter(Mandatory=$true)][bool]$Success,[Parameter(Mandatory=$true)][string]$Detail)
    if ($Success) {
        $script:passed++
        Write-Output ("[PASS] {0}: {1}" -f $Name,$Detail)
    } else {
        $script:failed++
        Write-Output ("[FAIL] {0}: {1}" -f $Name,$Detail)
    }
}

try {
    $appRoot = Join-Path $testRoot 'PCRoomManager'
    $legacyLogDirectory = Join-Path $testRoot 'Logs'
    [void](New-Item -ItemType Directory -Path $appRoot -Force)
    [void](New-Item -ItemType Directory -Path $legacyLogDirectory -Force)

    $oldLayout = Get-PCRoomManagerPortablePath -AppScriptPath (Join-Path $appRoot 'PCRoomManager.ps1')
    $newLayout = Get-PCRoomManagerPortablePath -AppScriptPath (Join-Path $appRoot 'プログラム\PCRoomManager.ps1')
    $pathResolution = (
        $oldLayout.AppRoot -eq $appRoot -and
        $newLayout.AppRoot -eq $appRoot -and
        $newLayout.ProgramDirectory -eq (Join-Path $appRoot 'プログラム') -and
        $newLayout.PcListPath -eq (Join-Path $appRoot '利用者データ\PC一覧.json') -and
        $newLayout.LogDirectory -eq (Join-Path $appRoot 'ログ')
    )
    Write-TestResult -Name 'path-resolution-japanese-layout' -Success $pathResolution -Detail '旧配置・新配置の両方で同じアプリルートと日本語パスを解決'
    if (-not $pathResolution) { throw 'パス解決テストに失敗しました。' }

    $oldPcList = '[{"Name":"ROOM-PC-01","IP":"192.0.2.10"}]'
    $oldConfig = '{"ProtectEnabled":true,"TeacherPCs":["ROOM-PC-01"]}'
    [IO.File]::WriteAllText((Join-Path $appRoot 'pc_list.json'),$oldPcList,(New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $appRoot 'config.json'),$oldConfig,(New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $appRoot 'classroom.png'),'background-test',(New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $legacyLogDirectory 'PCRoomManager.log'),'legacy-log',(New-Object Text.UTF8Encoding($false)))
    [void](New-Item -ItemType Directory -Path (Join-Path $appRoot '利用者データ') -Force)
    $existingConfig = '{"ProtectEnabled":false}'
    [IO.File]::WriteAllText((Join-Path $appRoot '利用者データ\設定.json'),$existingConfig,(New-Object Text.UTF8Encoding($false)))

    $result = Invoke-PCRoomManagerLegacyMigration -AppRoot $appRoot -LegacyDataDirectory $appRoot -LegacyLogDirectory $legacyLogDirectory -Timestamp '20261224-120000-000'
    $pcListCopied = (Test-Path -LiteralPath (Join-Path $appRoot '利用者データ\PC一覧.json')) -and
        ((Get-FileHash -LiteralPath (Join-Path $appRoot 'pc_list.json') -Algorithm SHA256).Hash -ceq
         (Get-FileHash -LiteralPath (Join-Path $appRoot '利用者データ\PC一覧.json') -Algorithm SHA256).Hash)
    $backgroundCopied = Test-Path -LiteralPath (Join-Path $appRoot '利用者データ\背景画像\classroom.png')
    $logCopied = Test-Path -LiteralPath (Join-Path $appRoot 'ログ\PCRoomManager.log')
    $conflictPreserved = ([IO.File]::ReadAllText((Join-Path $appRoot '利用者データ\設定.json')) -ceq $existingConfig) -and
        ($result.Conflicts.Count -eq 1)
    $backupExists = ($result.BackupPath -and (Test-Path -LiteralPath (Join-Path $result.BackupPath '旧データ\config.json'))) -and
        (Test-Path -LiteralPath (Join-Path $result.BackupPath '旧ログ\PCRoomManager.log'))
    $sourcePreserved = (Test-Path -LiteralPath (Join-Path $appRoot 'pc_list.json')) -and
        (Test-Path -LiteralPath (Join-Path $legacyLogDirectory 'PCRoomManager.log'))
    $migrationPassed = $pcListCopied -and $backgroundCopied -and $logCopied -and $conflictPreserved -and $backupExists -and $sourcePreserved
    Write-TestResult -Name 'migration-backup-copy-conflict-protection' -Success $migrationPassed -Detail '事前バックアップ・SHA-256照合・競合非上書き・旧ファイル保持'
    if (-not $migrationPassed) { throw '移行処理テストに失敗しました。' }

    $statePath = Join-Path $appRoot '状態\移行状態.json'
    $state = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($statePath,[Text.Encoding]::UTF8))
    $stateValid = ($state.schemaVersion -eq 1) -and ($state.status -eq 'CompletedWithConflicts') -and ($state.sourceFilesPreserved -eq $true)
    Write-TestResult -Name 'migration-state-record' -Success $stateValid -Detail '移行結果と競合を状態ファイルへ記録'
    if (-not $stateValid) { throw '移行状態記録テストに失敗しました。' }

    $repeatResult = Invoke-PCRoomManagerLegacyMigration -AppRoot $appRoot -LegacyDataDirectory $appRoot -LegacyLogDirectory $legacyLogDirectory
    $idempotent = ($repeatResult.BackupPath -eq $result.BackupPath) -and
        ($repeatResult.Status -eq $result.Status) -and
        (@(Get-ChildItem -LiteralPath (Join-Path $appRoot 'バックアップ\移行前') -Directory).Count -eq 1)
    Write-TestResult -Name 'migration-idempotent' -Success $idempotent -Detail '通常起動で移行済み処理を繰り返さず、バックアップを増殖させない'
    if (-not $idempotent) { throw '移行の冪等性テストに失敗しました。' }

    $secondTimestampRejected = $false
    try {
        $null = Invoke-PCRoomManagerLegacyMigration -AppRoot $appRoot -LegacyDataDirectory $appRoot -LegacyLogDirectory $legacyLogDirectory -Timestamp '20261224-120000-000' -Retry
    } catch {
        $secondTimestampRejected = $_.Exception.Message -match '既に存在'
    }
    Write-TestResult -Name 'migration-backup-collision-safe' -Success $secondTimestampRejected -Detail '同一バックアップ先への再実行で上書きを拒否'
    if (-not $secondTimestampRejected) { throw 'バックアップ衝突保護テストに失敗しました。' }
} finally {
    Remove-Module PortableLayout -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Output ("===== Portable layout test: {0} PASS / {1} FAIL =====" -f $passed,$failed)
if ($failed -gt 0) { exit 1 }
exit 0
