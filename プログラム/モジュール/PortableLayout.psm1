#requires -Version 5.1
Set-StrictMode -Version Latest

<#
.SYNOPSIS
アプリケーション配置先からポータブル版の各種パスを解決します。
.DESCRIPTION
旧配置と「プログラム」配下の新配置の両方に対応し、アプリケーションルート基準の保存先を返します。
.PARAMETER AppScriptPath
PCRoomManager.ps1 のフルパスです。
.OUTPUTS
System.Management.Automation.PSCustomObject
#>
function Get-PCRoomManagerPortablePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [ValidateNotNullOrEmpty()]
        [string]$AppScriptPath
    )

    $fullScriptPath = [IO.Path]::GetFullPath($AppScriptPath)
    $scriptDirectory = Split-Path -Parent $fullScriptPath
    if ([string]::Equals((Split-Path -Leaf $scriptDirectory), 'プログラム', [StringComparison]::OrdinalIgnoreCase)) {
        $appRoot = Split-Path -Parent $scriptDirectory
        $programDirectory = $scriptDirectory
    } else {
        # 旧配置からの起動時も、既存アプリフォルダーを移行ルートとして扱う。
        $appRoot = $scriptDirectory
        $programDirectory = Join-Path $appRoot 'プログラム'
    }

    $userDataDirectory = Join-Path $appRoot '利用者データ'
    $logDirectory = Join-Path $appRoot 'ログ'
    $updateDataDirectory = Join-Path $appRoot '更新データ'
    $backupDirectory = Join-Path $appRoot 'バックアップ'
    $updateBackupDirectory = Join-Path $backupDirectory '更新前'
    $migrationBackupDirectory = Join-Path $backupDirectory '移行前'
    $stateDirectory = Join-Path $appRoot '状態'
    $descriptionDirectory = Join-Path $appRoot '説明書'

    return [PSCustomObject]@{
        AppRoot = $appRoot
        ProgramDirectory = $programDirectory
        ModuleDirectory = Join-Path $programDirectory 'モジュール'
        ResourceDirectory = Join-Path $programDirectory 'リソース'
        IconDirectory = Join-Path (Join-Path $programDirectory 'リソース') 'アイコン'
        InitialBackgroundPath = Join-Path (Join-Path $programDirectory 'リソース') '初期背景.png'
        UserDataDirectory = $userDataDirectory
        PcListPath = Join-Path $userDataDirectory 'PC一覧.json'
        ConfigPath = Join-Path $userDataDirectory '設定.json'
        BackgroundDirectory = Join-Path $userDataDirectory '背景画像'
        LogDirectory = $logDirectory
        LogPath = Join-Path $logDirectory 'PCRoomManager.log'
        UpdateDataDirectory = $updateDataDirectory
        DownloadDirectory = Join-Path $updateDataDirectory 'ダウンロード'
        ExtractionDirectory = Join-Path $updateDataDirectory '展開'
        UpdateProcessStateDirectory = Join-Path $updateDataDirectory '処理状態'
        BackupDirectory = $backupDirectory
        UpdateBackupDirectory = $updateBackupDirectory
        MigrationBackupDirectory = $migrationBackupDirectory
        StateDirectory = $stateDirectory
        VersionStatePath = Join-Path $stateDirectory 'バージョン.json'
        MigrationStatePath = Join-Path $stateDirectory '移行状態.json'
        UpdateStatePath = Join-Path $stateDirectory '更新状態.json'
        DescriptionDirectory = $descriptionDirectory
        LegacyDataDirectory = $appRoot
        LegacyLogDirectory = Join-Path (Split-Path -Parent $appRoot) 'Logs'
    }
}

function Assert-PCRoomManagerNoReparsePoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    $current = [IO.Path]::GetFullPath($Path)
    while (-not [string]::IsNullOrWhiteSpace($current)) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw ("再解析ポイントを含むパスは移行対象にできません: {0}" -f $current)
            }
        }
        $parent = [IO.Path]::GetDirectoryName($current)
        if ([string]::IsNullOrWhiteSpace($parent) -or
            [string]::Equals($parent, $current, [StringComparison]::OrdinalIgnoreCase)) {
            break
        }
        $current = $parent
    }
}

function Get-PCRoomManagerLegacyFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][string]$LegacyDataDirectory,
        [Parameter(Mandatory=$true)][string]$LegacyLogDirectory
    )

    $files = New-Object 'System.Collections.Generic.List[object]'
    $dataMappings = @(
        @{ Source = 'pc_list.json'; Destination = '利用者データ\PC一覧.json'; Backup = '旧データ\pc_list.json' },
        @{ Source = 'config.json'; Destination = '利用者データ\設定.json'; Backup = '旧データ\config.json' },
        @{ Source = 'classroom.png'; Destination = '利用者データ\背景画像\classroom.png'; Backup = '旧データ\classroom.png' },
        @{ Source = 'classroom.jpg'; Destination = '利用者データ\背景画像\classroom.jpg'; Backup = '旧データ\classroom.jpg' },
        @{ Source = 'classroom.jpeg'; Destination = '利用者データ\背景画像\classroom.jpeg'; Backup = '旧データ\classroom.jpeg' },
        @{ Source = 'log.txt'; Destination = 'ログ\PCRoomManager.log'; Backup = '旧データ\log.txt' }
    )

    foreach ($mapping in $dataMappings) {
        $sourcePath = Join-Path $LegacyDataDirectory $mapping.Source
        if (Test-Path -LiteralPath $sourcePath -PathType Leaf) {
            Assert-PCRoomManagerNoReparsePoint -Path $sourcePath
            $files.Add([PSCustomObject]@{
                SourcePath = $sourcePath
                DestinationRelativePath = $mapping.Destination
                BackupRelativePath = $mapping.Backup
            })
        }
    }

    if (Test-Path -LiteralPath $LegacyLogDirectory -PathType Container) {
        Assert-PCRoomManagerNoReparsePoint -Path $LegacyLogDirectory
        $root = [IO.Path]::GetFullPath($LegacyLogDirectory).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
        $pending = New-Object 'System.Collections.Generic.Stack[string]'
        $pending.Push($root)
        while ($pending.Count -gt 0) {
            $directory = $pending.Pop()
            Assert-PCRoomManagerNoReparsePoint -Path $directory
            foreach ($entry in [IO.Directory]::GetFileSystemEntries($directory)) {
                $attributes = [IO.File]::GetAttributes($entry)
                if (($attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw ("旧ログ内に再解析ポイントがあるため移行を中止しました: {0}" -f $entry)
                }
                if (($attributes -band [IO.FileAttributes]::Directory) -ne 0) {
                    $pending.Push($entry)
                    continue
                }
                $relative = $entry.Substring($root.Length).TrimStart([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
                $relative = $relative.Replace([IO.Path]::DirectorySeparatorChar, '\').Replace([IO.Path]::AltDirectorySeparatorChar, '\')
                $files.Add([PSCustomObject]@{
                    SourcePath = $entry
                    DestinationRelativePath = Join-Path 'ログ' $relative
                    BackupRelativePath = Join-Path '旧ログ' $relative
                })
            }
        }
    }

    return $files.ToArray()
}

function Copy-PCRoomManagerVerifiedFile {
    [CmdletBinding()]
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='移行専用の内部コピー処理で、呼び出し元が事前バックアップと競合検査を行います。')]
    param(
        [Parameter(Mandatory=$true)][string]$SourcePath,
        [Parameter(Mandatory=$true)][string]$DestinationPath
    )

    Assert-PCRoomManagerNoReparsePoint -Path $SourcePath
    $destinationDirectory = Split-Path -Parent $DestinationPath
    if (-not (Test-Path -LiteralPath $destinationDirectory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $destinationDirectory -Force -ErrorAction Stop)
    }
    Assert-PCRoomManagerNoReparsePoint -Path $destinationDirectory
    if (Test-Path -LiteralPath $DestinationPath) {
        throw ("既存ファイルを上書きしないためコピーを中止しました: {0}" -f $DestinationPath)
    }

    try {
        [IO.File]::Copy($SourcePath, $DestinationPath, $false)
        $sourceHash = (Get-FileHash -LiteralPath $SourcePath -Algorithm SHA256).Hash
        $destinationHash = (Get-FileHash -LiteralPath $DestinationPath -Algorithm SHA256).Hash
        if ($sourceHash -cne $destinationHash) {
            throw ("コピー後のSHA-256が一致しません: {0}" -f $DestinationPath)
        }
        [IO.File]::SetLastWriteTimeUtc($DestinationPath, [IO.File]::GetLastWriteTimeUtc($SourcePath))
        return $destinationHash
    } catch {
        if (Test-Path -LiteralPath $DestinationPath -PathType Leaf) {
            try { [IO.File]::Delete($DestinationPath) } catch { $null = $_ }
        }
        throw
    }
}

<#
.SYNOPSIS
旧配置の利用者データとログをポータブル版のフォルダー構成へ移行します。
.DESCRIPTION
移行前バックアップとSHA-256検証を行い、既存ファイルを上書きせずにコピーします。旧ファイルは削除しません。
.PARAMETER AppRoot
アプリケーションのルートフォルダーです。
.PARAMETER LegacyDataDirectory
旧版のデータファイルが存在するフォルダーです。省略時はAppRootを使用します。
.PARAMETER LegacyLogDirectory
旧版のログフォルダーです。省略時はAppRootの親にあるLogsを使用します。
.PARAMETER Timestamp
移行前バックアップの一意な日時識別子です。
.PARAMETER Retry
以前の移行状態を再利用せず、移行を再試行します。
.OUTPUTS
System.Management.Automation.PSCustomObject
#>
function Invoke-PCRoomManagerLegacyMigration {
    [CmdletBinding()]
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='アプリ初回起動時の旧データ移行処理です。事前バックアップ・ハッシュ検証・競合時非上書きを必須とします。')]
    param(
        [Parameter(Mandatory=$true)][ValidateNotNullOrEmpty()][string]$AppRoot,
        [string]$LegacyDataDirectory,
        [string]$LegacyLogDirectory,
        [string]$Timestamp,
        [switch]$Retry
    )

    $appRootFull = [IO.Path]::GetFullPath($AppRoot)
    if ([string]::IsNullOrWhiteSpace($LegacyDataDirectory)) { $LegacyDataDirectory = $appRootFull }
    if ([string]::IsNullOrWhiteSpace($LegacyLogDirectory)) {
        $LegacyLogDirectory = Join-Path (Split-Path -Parent $appRootFull) 'Logs'
    }

    Assert-PCRoomManagerNoReparsePoint -Path $appRootFull
    $paths = Get-PCRoomManagerPortablePath -AppScriptPath (Join-Path (Join-Path $appRootFull 'プログラム') 'PCRoomManager.ps1')
    foreach ($directory in @(
        $paths.ProgramDirectory,
        $paths.ModuleDirectory,
        $paths.ResourceDirectory,
        $paths.IconDirectory,
        $paths.UserDataDirectory,
        $paths.BackgroundDirectory,
        $paths.LogDirectory,
        $paths.BackupDirectory,
        $paths.UpdateBackupDirectory,
        $paths.MigrationBackupDirectory,
        $paths.StateDirectory,
        $paths.UpdateDataDirectory,
        $paths.DownloadDirectory,
        $paths.ExtractionDirectory,
        $paths.UpdateProcessStateDirectory,
        $paths.DescriptionDirectory
    )) {
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $directory -Force -ErrorAction Stop)
        }
        Assert-PCRoomManagerNoReparsePoint -Path $directory
    }

    foreach ($managedPath in @(
        $paths.PcListPath,
        $paths.ConfigPath,
        $paths.LogPath,
        (Join-Path $paths.BackgroundDirectory 'classroom.png'),
        (Join-Path $paths.BackgroundDirectory 'classroom.jpg'),
        (Join-Path $paths.BackgroundDirectory 'classroom.jpeg'),
        $paths.InitialBackgroundPath
    )) {
        Assert-PCRoomManagerNoReparsePoint -Path $managedPath
    }
    Assert-PCRoomManagerNoReparsePoint -Path $paths.MigrationStatePath
    if ((Test-Path -LiteralPath $paths.MigrationStatePath -PathType Leaf) -and -not $Retry) {
        try {
            $previousState = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($paths.MigrationStatePath, [Text.Encoding]::UTF8))
            if ($previousState.schemaVersion -ne 1 -or
                [string]$previousState.status -notin @('Completed','CompletedWithConflicts','NoLegacyFiles')) {
                throw '移行状態ファイルのスキーマまたは状態が不正です。'
            }
            return [PSCustomObject]@{
                Status = [string]$previousState.status
                BackupPath = [string]$previousState.backupPath
                Migrated = @($previousState.migrated)
                AlreadyPresent = @($previousState.alreadyPresent)
                Conflicts = @($previousState.conflicts)
                SourceFilesPreserved = [bool]$previousState.sourceFilesPreserved
            }
        } catch {
            throw ("既存の移行状態を安全に読み込めません。状態ファイルを保持して中止しました: " + $_.Exception.Message)
        }
    }

    $legacyFiles = @(Get-PCRoomManagerLegacyFile -LegacyDataDirectory $LegacyDataDirectory -LegacyLogDirectory $LegacyLogDirectory)
    if ($legacyFiles.Count -eq 0) {
        $result = [PSCustomObject]@{
            Status = 'NoLegacyFiles'
            BackupPath = $null
            Migrated = @()
            AlreadyPresent = @()
            Conflicts = @()
            SourceFilesPreserved = $true
        }
    } else {
        if ([string]::IsNullOrWhiteSpace($Timestamp)) { $Timestamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff' }
        if ($Timestamp -notmatch '^[0-9]{8}-[0-9]{6}-[0-9]{3}$') {
            throw '移行バックアップの日時識別子が不正です。'
        }
        $backupPath = Join-Path $paths.MigrationBackupDirectory $Timestamp
        if (Test-Path -LiteralPath $backupPath) {
            throw ("移行バックアップ先が既に存在します。上書きせず中止しました: {0}" -f $backupPath)
        }
        [void](New-Item -ItemType Directory -Path $backupPath -ErrorAction Stop)

        # 先に旧ファイル一式をバックアップし、全件のハッシュ検証が終わるまで移行先へコピーしない。
        foreach ($file in $legacyFiles) {
            $backupDestination = Join-Path $backupPath $file.BackupRelativePath
            $null = Copy-PCRoomManagerVerifiedFile -SourcePath $file.SourcePath -DestinationPath $backupDestination
        }

        $migrated = New-Object 'System.Collections.Generic.List[object]'
        $alreadyPresent = New-Object 'System.Collections.Generic.List[object]'
        $conflicts = New-Object 'System.Collections.Generic.List[object]'
        foreach ($file in $legacyFiles) {
            $destination = Join-Path $appRootFull $file.DestinationRelativePath
            Assert-PCRoomManagerNoReparsePoint -Path $destination
            if (Test-Path -LiteralPath $destination -PathType Leaf) {
                $sourceHash = (Get-FileHash -LiteralPath $file.SourcePath -Algorithm SHA256).Hash
                $destinationHash = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash
                if ($sourceHash -ceq $destinationHash) {
                    $alreadyPresent.Add($destination)
                } else {
                    $conflicts.Add([PSCustomObject]@{
                        SourcePath = $file.SourcePath
                        DestinationPath = $destination
                        Reason = 'DestinationExistsWithDifferentContent'
                    })
                }
                continue
            }
            $hash = Copy-PCRoomManagerVerifiedFile -SourcePath $file.SourcePath -DestinationPath $destination
            $migrated.Add([PSCustomObject]@{
                SourcePath = $file.SourcePath
                DestinationPath = $destination
                Sha256 = $hash
            })
        }

        $result = [PSCustomObject]@{
            Status = if ($conflicts.Count -gt 0) { 'CompletedWithConflicts' } else { 'Completed' }
            BackupPath = $backupPath
            Migrated = @($migrated.ToArray())
            AlreadyPresent = @($alreadyPresent.ToArray())
            Conflicts = @($conflicts.ToArray())
            SourceFilesPreserved = $true
        }
    }

    $state = [ordered]@{
        schemaVersion = 1
        updatedAt = [DateTime]::UtcNow.ToString('o')
        status = $result.Status
        backupPath = $result.BackupPath
        migrated = @($result.Migrated)
        alreadyPresent = @($result.AlreadyPresent)
        conflicts = @($result.Conflicts)
        sourceFilesPreserved = $true
    }
    $stateJson = ConvertTo-Json -InputObject $state -Depth 8
    $temporaryStatePath = $paths.MigrationStatePath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temporaryStatePath, $stateJson, (New-Object Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $paths.MigrationStatePath -PathType Leaf) {
            try {
                [IO.File]::Replace($temporaryStatePath, $paths.MigrationStatePath, $null, $true)
            } catch {
                $stateSwap = $paths.MigrationStatePath + '.replace-' + [guid]::NewGuid().ToString('N')
                [IO.File]::Move($paths.MigrationStatePath, $stateSwap)
                try {
                    [IO.File]::Move($temporaryStatePath, $paths.MigrationStatePath)
                    try { [IO.File]::Delete($stateSwap) } catch { $null = $_ }
                } catch {
                    if ((Test-Path -LiteralPath $stateSwap -PathType Leaf) -and -not (Test-Path -LiteralPath $paths.MigrationStatePath -PathType Leaf)) {
                        [IO.File]::Move($stateSwap, $paths.MigrationStatePath)
                    }
                    throw
                }
            }
        } else {
            [IO.File]::Move($temporaryStatePath, $paths.MigrationStatePath)
        }
    } finally {
        if (Test-Path -LiteralPath $temporaryStatePath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryStatePath -Force -ErrorAction SilentlyContinue
        }
    }

    return $result
}

Export-ModuleMember -Function Get-PCRoomManagerPortablePath, Invoke-PCRoomManagerLegacyMigration
