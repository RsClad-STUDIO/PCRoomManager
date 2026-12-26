#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$AppRoot,
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'
$script:AllowedPaths = @(
    'Recover-UpdateTransaction.ps1',
    'PCRoomManager.vbs',
    'プログラム/PCRoomManager.ps1',
    'プログラム/Update-Application.ps1',
    'プログラム/モジュール/PortableLayout.psm1'
)
$script:StatePath = $null
$script:TrustedState = $null

function Get-Sha256 {
    param([Parameter(Mandatory=$true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
}

function Assert-NoReparsePoint {
    param([Parameter(Mandatory=$true)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($full)
    $current = $root
    foreach ($part in ($full.Substring($root.Length) -split '[\\/]' | Where-Object { $_ })) {
        $current = Join-Path $current $part
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw ('再解析ポイントを含むパスを拒否しました: ' + $current)
            }
        }
    }
}

function Resolve-SafeRelativePath {
    param(
        [Parameter(Mandatory=$true)][string]$BasePath,
        [Parameter(Mandatory=$true)][string]$RelativePath
    )
    if ([string]::IsNullOrWhiteSpace($RelativePath) -or $RelativePath.Contains('\') -or
        $RelativePath.Contains(':') -or $RelativePath.StartsWith('/') -or
        $RelativePath -match '(^|/)\.\.?(/|$)' -or $RelativePath -notin $script:AllowedPaths) {
        throw ('許可されていない相対パスです: ' + $RelativePath)
    }
    $full = [IO.Path]::GetFullPath((Join-Path $BasePath ($RelativePath.Replace('/',[IO.Path]::DirectorySeparatorChar))))
    $prefix = [IO.Path]::GetFullPath($BasePath).TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) {
        throw ('appRoot外へのパス逸脱を拒否しました: ' + $RelativePath)
    }
    return $full
}

function Write-StateAtomic {
    [CmdletBinding()]
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='復旧journalを原子的に記録する内部処理です。')]
    param([Parameter(Mandatory=$true)][object]$State)
    $temp = $script:StatePath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temp,(ConvertTo-Json -InputObject $State -Depth 10),(New-Object Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $script:StatePath -PathType Leaf) {
            $swap = $script:StatePath + '.' + [guid]::NewGuid().ToString('N') + '.bak'
            [IO.File]::Replace($temp,$script:StatePath,$swap,$true)
            if (Test-Path -LiteralPath $swap) { [IO.File]::Delete($swap) }
        } else {
            [IO.File]::Move($temp,$script:StatePath)
        }
    } finally {
        if (Test-Path -LiteralPath $temp -PathType Leaf) { [IO.File]::Delete($temp) }
    }
}

function Set-RecoveryRequired {
    [CmdletBinding()]
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='安全停止状態をjournalへ記録する内部処理です。')]
    param([object]$State,[string]$Reason)
    $State.status = 'RecoveryRequired'
    $State.error = $Reason
    $State.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $State
    throw $Reason
}

function Restore-VerifiedBackup {
    [CmdletBinding()]
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='検証済みスナップショットからの内部復旧処理です。')]
    param(
        [Parameter(Mandatory=$true)][string]$BackupFile,
        [Parameter(Mandatory=$true)][string]$TargetFile,
        [Parameter(Mandatory=$true)][string]$ExpectedHash
    )
    $temp = $TargetFile + '.recovery-' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::Copy($BackupFile,$temp,$false)
        if ((Get-Sha256 -Path $temp) -cne $ExpectedHash) {
            throw ('復元用一時ファイルのSHA-256が一致しません: ' + $TargetFile)
        }
        if (Test-Path -LiteralPath $TargetFile -PathType Leaf) {
            $swap = $TargetFile + '.recovery-old-' + [guid]::NewGuid().ToString('N')
            [IO.File]::Replace($temp,$TargetFile,$swap,$true)
            if (Test-Path -LiteralPath $swap) { [IO.File]::Delete($swap) }
        } else {
            [IO.File]::Move($temp,$TargetFile)
        }
    } finally {
        if (Test-Path -LiteralPath $temp -PathType Leaf) { [IO.File]::Delete($temp) }
    }
}

try {
    $appRoot = [IO.Path]::GetFullPath($AppRoot)
    if (-not (Test-Path -LiteralPath $appRoot -PathType Container)) { throw 'appRootが存在しません。' }
    Assert-NoReparsePoint -Path $appRoot
    $script:StatePath = Join-Path (Join-Path $appRoot '状態') '更新状態.json'
    if (-not (Test-Path -LiteralPath $script:StatePath -PathType Leaf)) {
        Write-Output 'RECOVERY_NOT_REQUIRED'
        exit 0
    }
    Assert-NoReparsePoint -Path $script:StatePath
    $state = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($script:StatePath,[Text.Encoding]::UTF8))
    if ($state.schemaVersion -eq 1) {
        if ([string]$state.status -in @('Committed','RolledBack','FailedBeforeApply')) {
            Write-Output 'RECOVERY_NOT_REQUIRED'
            exit 0
        }
        throw 'schemaVersion 1の未完了transactionは自動復旧できません。既存状態を変更せず停止しました。'
    }
    if ($state.schemaVersion -ne 2) { throw '未対応の更新状態schemaです。状態ファイルは変更していません。' }
    if ([string]$state.status -in @('Committed','RolledBack','FailedBeforeApply')) {
        Write-Output 'RECOVERY_NOT_REQUIRED'
        exit 0
    }
    if ([string]$state.status -notin @('BackupReady','Applying','Recovering','RecoveryRequired')) {
        throw '未対応のtransaction状態です。'
    }
    $parsedTransactionId = [guid]::Empty
    if (-not [guid]::TryParse([string]$state.transactionId,[ref]$parsedTransactionId)) {
        throw 'transactionIdがGUID形式ではありません。'
    }
    $backupRelative = [string]$state.backupPath
    if ($backupRelative -notmatch '^バックアップ/更新前/(?:[A-Za-z0-9._-]+_)?[0-9a-fA-F-]{36}$') {
        throw 'バックアップ相対パスが許可形式ではありません。'
    }
    $backupRoot = [IO.Path]::GetFullPath((Join-Path $appRoot ($backupRelative.Replace('/',[IO.Path]::DirectorySeparatorChar))))
    Assert-NoReparsePoint -Path $backupRoot
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) { throw 'transaction backup directory is missing.' }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $backupOwner = (Get-Acl -LiteralPath $backupRoot -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($backupOwner -ine $currentSid) { throw 'バックアップディレクトリの所有者が現在のユーザーと一致しません。' }
    $backupManifestPath = Join-Path $backupRoot 'backup-manifest.json'
    Assert-NoReparsePoint -Path $backupManifestPath
    if (-not (Test-Path -LiteralPath $backupManifestPath -PathType Leaf)) { throw 'backup manifest is missing.' }
    $backupManifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($backupManifestPath,[Text.Encoding]::UTF8))
    if ($backupManifest.schemaVersion -ne 2 -or [string]$backupManifest.transactionId -cne [string]$state.transactionId) {
        throw 'backup manifest schemaまたはtransactionIdが一致しません。'
    }
    if (@($backupManifest.files).Count -ne @($state.files).Count) { throw 'journalとbackup manifestのファイル数が一致しません。' }

    $manifestByPath = @{}
    foreach ($entry in @($backupManifest.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or $manifestByPath.ContainsKey($path)) { throw ('backup manifestのpathが不正です: ' + $path) }
        $manifestByPath[$path] = $entry
    }

    $validated = New-Object 'System.Collections.Generic.List[object]'
    $statePaths = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($entry in @($state.files)) {
        $path = [string]$entry.path
        if (-not $statePaths.Add($path)) { throw ('journalに重複pathがあります: ' + $path) }
        if ($path -cnotin $script:AllowedPaths -or -not $manifestByPath.ContainsKey($path)) { throw ('journalのpathが不正です: ' + $path) }
        $backupEntry = $manifestByPath[$path]
        foreach ($field in @('existed','oldSha256','newSha256','backupRelativePath')) {
            if ([string]$entry.$field -cne [string]$backupEntry.$field) { throw ('journalとbackup manifestが一致しません: ' + $path) }
        }
        if ([string]$entry.newSha256 -notmatch '^[0-9a-fA-F]{64}$' -or
            ([bool]$entry.existed -and [string]$entry.oldSha256 -notmatch '^[0-9a-fA-F]{64}$')) {
            throw ('journal hashが不正です: ' + $path)
        }
        $target = Resolve-SafeRelativePath -BasePath $appRoot -RelativePath $path
        Assert-NoReparsePoint -Path $target
        $backupFile = $null
        if ([bool]$entry.existed) {
            $backupRelativeFile = [string]$entry.backupRelativePath
            if ($backupRelativeFile -cne $path) { throw ('backup相対パスが不正です: ' + $path) }
            $backupFile = [IO.Path]::GetFullPath((Join-Path $backupRoot ($backupRelativeFile.Replace('/',[IO.Path]::DirectorySeparatorChar))))
            Assert-NoReparsePoint -Path $backupFile
            if (-not (Test-Path -LiteralPath $backupFile -PathType Leaf) -or (Get-Sha256 -Path $backupFile) -cne [string]$entry.oldSha256) {
                throw ('検証済みバックアップがありません、またはSHA-256不一致です: ' + $path)
            }
        } elseif (-not [string]::IsNullOrEmpty([string]$entry.backupRelativePath)) {
            throw ('新規ファイルにbackup pathが指定されています: ' + $path)
        }
        $validated.Add([PSCustomObject]@{ Entry=$entry; Target=$target; Backup=$backupFile })
    }

    # 全targetを先に検査し、未知hashがある場合は1ファイルも変更しない。
    foreach ($item in $validated) {
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        if ($exists) {
            $currentHash = Get-Sha256 -Path $target
            if ([bool]$entry.existed) {
                if ($currentHash -cne [string]$entry.oldSha256 -and $currentHash -cne [string]$entry.newSha256) {
                    Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
                }
            } elseif ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
        }
    }

    $script:StatePath = [IO.Path]::GetFullPath($script:StatePath)
    $state.status = 'Recovering'
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state

    for ($index=$validated.Count-1; $index -ge 0; $index--) {
        $item = $validated[$index]
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        $currentHash = if ($exists) { Get-Sha256 -Path $target } else { $null }
        if ([bool]$entry.existed) {
            if ($currentHash -ceq [string]$entry.oldSha256) { continue }
            if ($null -ne $currentHash -and $currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
            }
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
            Assert-NoReparsePoint -Path $parent
            Restore-VerifiedBackup -BackupFile $item.Backup -TargetFile $target -ExpectedHash ([string]$entry.oldSha256)
        } else {
            if (-not $exists) { continue }
            if ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
            [IO.File]::Delete($target)
        }
        $entry.recovered = $true
        $state.updatedAt = [DateTime]::UtcNow.ToString('o')
        Write-StateAtomic -State $state
    }
    $state.status = 'RolledBack'
    $state.error = $null
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state
    Write-Output 'RECOVERY_ROLLED_BACK'
    exit 0
} catch {
    $message = $_.Exception.Message
    if ($NonInteractive) { [Console]::Error.WriteLine(('RECOVERY_FAILURE: ' + $message)) }
    else { Write-Error $message }
    exit 20
}) {
        throw 'バックアップ相対パスが許可形式ではありません。'
    }
    $backupRoot = [IO.Path]::GetFullPath((Join-Path $appRoot ($backupRelative.Replace('/',[IO.Path]::DirectorySeparatorChar))))
    Assert-NoReparsePoint -Path $backupRoot
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) { throw 'transaction backup directory is missing.' }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $backupOwner = (Get-Acl -LiteralPath $backupRoot -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($backupOwner -ine $currentSid) { throw 'バックアップディレクトリの所有者が現在のユーザーと一致しません。' }

    $backupManifestPath = Join-Path $backupRoot 'backup-manifest.json'
    Assert-NoReparsePoint -Path $backupManifestPath
    if (-not (Test-Path -LiteralPath $backupManifestPath -PathType Leaf)) { throw 'backup manifest is missing.' }
    $backupManifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($backupManifestPath,[Text.Encoding]::UTF8))
    if ($backupManifest.schemaVersion -ne 2 -or [string]$backupManifest.transactionId -cne [string]$state.transactionId) {
        throw 'backup manifest schemaまたはtransactionIdが一致しません。'
    }
    if (@($backupManifest.files).Count -ne @($state.files).Count) { throw 'journalとbackup manifestのファイル数が一致しません。' }

    $manifestByPath = @{}
    foreach ($entry in @($backupManifest.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or $manifestByPath.ContainsKey($path)) { throw ('backup manifestのpathが不正です: ' + $path) }
        $manifestByPath[$path] = $entry
    }

    $validated = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in @($state.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or -not $manifestByPath.ContainsKey($path)) { throw ('journalのpathが不正です: ' + $path) }
        $backupEntry = $manifestByPath[$path]
        foreach ($field in @('existed','oldSha256','newSha256','backupRelativePath')) {
            if ([string]$entry.$field -cne [string]$backupEntry.$field) { throw ('journalとbackup manifestが一致しません: ' + $path) }
        }
        if ([string]$entry.newSha256 -notmatch '^[0-9a-fA-F]{64}$' -or
            ([bool]$entry.existed -and [string]$entry.oldSha256 -notmatch '^[0-9a-fA-F]{64}$')) {
            throw ('journal hashが不正です: ' + $path)
        }
        $target = Resolve-SafeRelativePath -BasePath $appRoot -RelativePath $path
        Assert-NoReparsePoint -Path $target
        $backupFile = $null
        if ([bool]$entry.existed) {
            $backupRelativeFile = [string]$entry.backupRelativePath
            if ($backupRelativeFile -cne $path) { throw ('backup相対パスが不正です: ' + $path) }
            $backupFile = [IO.Path]::GetFullPath((Join-Path $backupRoot ($backupRelativeFile.Replace('/',[IO.Path]::DirectorySeparatorChar))))
            Assert-NoReparsePoint -Path $backupFile
            if (-not (Test-Path -LiteralPath $backupFile -PathType Leaf) -or (Get-Sha256 -Path $backupFile) -cne [string]$entry.oldSha256) {
                throw ('検証済みバックアップがありません、またはSHA-256不一致です: ' + $path)
            }
        } elseif (-not [string]::IsNullOrEmpty([string]$entry.backupRelativePath)) {
            throw ('新規ファイルにbackup pathが指定されています: ' + $path)
        }
        $validated.Add([PSCustomObject]@{ Entry=$entry; Target=$target; Backup=$backupFile })
    }

    $script:StatePath = [IO.Path]::GetFullPath($script:StatePath)
    $state.status = 'Recovering'
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state

    for ($index=$validated.Count-1; $index -ge 0; $index--) {
        $item = $validated[$index]
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        $currentHash = if ($exists) { Get-Sha256 -Path $target } else { $null }
        if ([bool]$entry.existed) {
            if ($currentHash -ceq [string]$entry.oldSha256) { continue }
            if ($null -ne $currentHash -and $currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
            }
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
            Assert-NoReparsePoint -Path $parent
            Restore-VerifiedBackup -BackupFile $item.Backup -TargetFile $target -ExpectedHash ([string]$entry.oldSha256)
        } else {
            if (-not $exists) { continue }
            if ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
            [IO.File]::Delete($target)
        }
        $entry.recovered = $true
        $state.updatedAt = [DateTime]::UtcNow.ToString('o')
        Write-StateAtomic -State $state
    }
    $state.status = 'RolledBack'
    $state.error = $null
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state
    Write-Output 'RECOVERY_ROLLED_BACK'
    exit 0
} catch {
    $message = $_.Exception.Message
    if ($NonInteractive) { [Console]::Error.WriteLine(('RECOVERY_FAILURE: ' + $message)) }
    else { Write-Error $message }
    exit 20
} -or @($state.files).Count -lt 1 -or @($state.files).Count -gt 5) {
        throw 'transaction journalの必須項目が不正です。'
    }
    $script:TrustedState = $state
    $backupRelative = [string]$state.backupPath
    if ($backupRelative -notmatch '^バックアップ/更新前/(?:[A-Za-z0-9._-]+_)?[0-9a-fA-F-]{36}$') {
        throw 'バックアップ相対パスが許可形式ではありません。'
    }
    $backupRoot = [IO.Path]::GetFullPath((Join-Path $appRoot ($backupRelative.Replace('/',[IO.Path]::DirectorySeparatorChar))))
    Assert-NoReparsePoint -Path $backupRoot
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) { throw 'transaction backup directory is missing.' }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $backupOwner = (Get-Acl -LiteralPath $backupRoot -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($backupOwner -ine $currentSid) { throw 'バックアップディレクトリの所有者が現在のユーザーと一致しません。' }

    $backupManifestPath = Join-Path $backupRoot 'backup-manifest.json'
    Assert-NoReparsePoint -Path $backupManifestPath
    if (-not (Test-Path -LiteralPath $backupManifestPath -PathType Leaf)) { throw 'backup manifest is missing.' }
    $backupManifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($backupManifestPath,[Text.Encoding]::UTF8))
    if ($backupManifest.schemaVersion -ne 2 -or [string]$backupManifest.transactionId -cne [string]$state.transactionId) {
        throw 'backup manifest schemaまたはtransactionIdが一致しません。'
    }
    if (@($backupManifest.files).Count -ne @($state.files).Count) { throw 'journalとbackup manifestのファイル数が一致しません。' }

    $manifestByPath = @{}
    foreach ($entry in @($backupManifest.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or $manifestByPath.ContainsKey($path)) { throw ('backup manifestのpathが不正です: ' + $path) }
        $manifestByPath[$path] = $entry
    }

    $validated = New-Object 'System.Collections.Generic.List[object]'
    $statePaths = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($entry in @($state.files)) {
        $path = [string]$entry.path
        if (-not $statePaths.Add($path)) { throw ('journalに重複pathがあります: ' + $path) }
        if ($path -cnotin $script:AllowedPaths -or -not $manifestByPath.ContainsKey($path)) { throw ('journalのpathが不正です: ' + $path) }
        $backupEntry = $manifestByPath[$path]
        foreach ($field in @('existed','oldSha256','newSha256','backupRelativePath')) {
            if ([string]$entry.$field -cne [string]$backupEntry.$field) { throw ('journalとbackup manifestが一致しません: ' + $path) }
        }
        if ([string]$entry.newSha256 -notmatch '^[0-9a-fA-F]{64}$' -or
            ([bool]$entry.existed -and [string]$entry.oldSha256 -notmatch '^[0-9a-fA-F]{64}$')) {
            throw ('journal hashが不正です: ' + $path)
        }
        $target = Resolve-SafeRelativePath -BasePath $appRoot -RelativePath $path
        Assert-NoReparsePoint -Path $target
        $backupFile = $null
        if ([bool]$entry.existed) {
            $backupRelativeFile = [string]$entry.backupRelativePath
            if ($backupRelativeFile -cne $path) { throw ('backup相対パスが不正です: ' + $path) }
            $backupFile = [IO.Path]::GetFullPath((Join-Path $backupRoot ($backupRelativeFile.Replace('/',[IO.Path]::DirectorySeparatorChar))))
            Assert-NoReparsePoint -Path $backupFile
            if (-not (Test-Path -LiteralPath $backupFile -PathType Leaf) -or (Get-Sha256 -Path $backupFile) -cne [string]$entry.oldSha256) {
                throw ('検証済みバックアップがありません、またはSHA-256不一致です: ' + $path)
            }
        } elseif (-not [string]::IsNullOrEmpty([string]$entry.backupRelativePath)) {
            throw ('新規ファイルにbackup pathが指定されています: ' + $path)
        }
        $validated.Add([PSCustomObject]@{ Entry=$entry; Target=$target; Backup=$backupFile })
    }

    # 全targetを先に検査し、未知hashがある場合は1ファイルも変更しない。
    foreach ($item in $validated) {
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        if ($exists) {
            $currentHash = Get-Sha256 -Path $target
            if ([bool]$entry.existed) {
                if ($currentHash -cne [string]$entry.oldSha256 -and $currentHash -cne [string]$entry.newSha256) {
                    Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
                }
            } elseif ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
        }
    }

    $script:StatePath = [IO.Path]::GetFullPath($script:StatePath)
    $state.status = 'Recovering'
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state

    for ($index=$validated.Count-1; $index -ge 0; $index--) {
        $item = $validated[$index]
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        $currentHash = if ($exists) { Get-Sha256 -Path $target } else { $null }
        if ([bool]$entry.existed) {
            if ($currentHash -ceq [string]$entry.oldSha256) { continue }
            if ($null -ne $currentHash -and $currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
            }
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
            Assert-NoReparsePoint -Path $parent
            Restore-VerifiedBackup -BackupFile $item.Backup -TargetFile $target -ExpectedHash ([string]$entry.oldSha256)
        } else {
            if (-not $exists) { continue }
            if ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
            [IO.File]::Delete($target)
        }
        $entry.recovered = $true
        $state.updatedAt = [DateTime]::UtcNow.ToString('o')
        Write-StateAtomic -State $state
    }
    $state.status = 'RolledBack'
    $state.error = $null
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state
    Write-Output 'RECOVERY_ROLLED_BACK'
    exit 0
} catch {
    $message = $_.Exception.Message
    if ($NonInteractive) { [Console]::Error.WriteLine(('RECOVERY_FAILURE: ' + $message)) }
    else { Write-Error $message }
    exit 20
}) {
        throw 'バックアップ相対パスが許可形式ではありません。'
    }
    $backupRoot = [IO.Path]::GetFullPath((Join-Path $appRoot ($backupRelative.Replace('/',[IO.Path]::DirectorySeparatorChar))))
    Assert-NoReparsePoint -Path $backupRoot
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) { throw 'transaction backup directory is missing.' }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $backupOwner = (Get-Acl -LiteralPath $backupRoot -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($backupOwner -ine $currentSid) { throw 'バックアップディレクトリの所有者が現在のユーザーと一致しません。' }

    $backupManifestPath = Join-Path $backupRoot 'backup-manifest.json'
    Assert-NoReparsePoint -Path $backupManifestPath
    if (-not (Test-Path -LiteralPath $backupManifestPath -PathType Leaf)) { throw 'backup manifest is missing.' }
    $backupManifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($backupManifestPath,[Text.Encoding]::UTF8))
    if ($backupManifest.schemaVersion -ne 2 -or [string]$backupManifest.transactionId -cne [string]$state.transactionId) {
        throw 'backup manifest schemaまたはtransactionIdが一致しません。'
    }
    if (@($backupManifest.files).Count -ne @($state.files).Count) { throw 'journalとbackup manifestのファイル数が一致しません。' }

    $manifestByPath = @{}
    foreach ($entry in @($backupManifest.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or $manifestByPath.ContainsKey($path)) { throw ('backup manifestのpathが不正です: ' + $path) }
        $manifestByPath[$path] = $entry
    }

    $validated = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in @($state.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or -not $manifestByPath.ContainsKey($path)) { throw ('journalのpathが不正です: ' + $path) }
        $backupEntry = $manifestByPath[$path]
        foreach ($field in @('existed','oldSha256','newSha256','backupRelativePath')) {
            if ([string]$entry.$field -cne [string]$backupEntry.$field) { throw ('journalとbackup manifestが一致しません: ' + $path) }
        }
        if ([string]$entry.newSha256 -notmatch '^[0-9a-fA-F]{64}$' -or
            ([bool]$entry.existed -and [string]$entry.oldSha256 -notmatch '^[0-9a-fA-F]{64}$')) {
            throw ('journal hashが不正です: ' + $path)
        }
        $target = Resolve-SafeRelativePath -BasePath $appRoot -RelativePath $path
        Assert-NoReparsePoint -Path $target
        $backupFile = $null
        if ([bool]$entry.existed) {
            $backupRelativeFile = [string]$entry.backupRelativePath
            if ($backupRelativeFile -cne $path) { throw ('backup相対パスが不正です: ' + $path) }
            $backupFile = [IO.Path]::GetFullPath((Join-Path $backupRoot ($backupRelativeFile.Replace('/',[IO.Path]::DirectorySeparatorChar))))
            Assert-NoReparsePoint -Path $backupFile
            if (-not (Test-Path -LiteralPath $backupFile -PathType Leaf) -or (Get-Sha256 -Path $backupFile) -cne [string]$entry.oldSha256) {
                throw ('検証済みバックアップがありません、またはSHA-256不一致です: ' + $path)
            }
        } elseif (-not [string]::IsNullOrEmpty([string]$entry.backupRelativePath)) {
            throw ('新規ファイルにbackup pathが指定されています: ' + $path)
        }
        $validated.Add([PSCustomObject]@{ Entry=$entry; Target=$target; Backup=$backupFile })
    }

    $script:StatePath = [IO.Path]::GetFullPath($script:StatePath)
    $state.status = 'Recovering'
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state

    for ($index=$validated.Count-1; $index -ge 0; $index--) {
        $item = $validated[$index]
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        $currentHash = if ($exists) { Get-Sha256 -Path $target } else { $null }
        if ([bool]$entry.existed) {
            if ($currentHash -ceq [string]$entry.oldSha256) { continue }
            if ($null -ne $currentHash -and $currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
            }
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
            Assert-NoReparsePoint -Path $parent
            Restore-VerifiedBackup -BackupFile $item.Backup -TargetFile $target -ExpectedHash ([string]$entry.oldSha256)
        } else {
            if (-not $exists) { continue }
            if ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
            [IO.File]::Delete($target)
        }
        $entry.recovered = $true
        $state.updatedAt = [DateTime]::UtcNow.ToString('o')
        Write-StateAtomic -State $state
    }
    $state.status = 'RolledBack'
    $state.error = $null
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state
    Write-Output 'RECOVERY_ROLLED_BACK'
    exit 0
} catch {
    $message = $_.Exception.Message
    if ($script:TrustedState -and [string]$script:TrustedState.status -notin @('Committed','RolledBack','FailedBeforeApply','RecoveryRequired')) {
        try {
            $script:TrustedState.status = 'RecoveryRequired'
            $script:TrustedState.error = $message
            $script:TrustedState.updatedAt = [DateTime]::UtcNow.ToString('o')
            Write-StateAtomic -State $script:TrustedState
        } catch { $null = $_ }
    }
    if ($NonInteractive) { [Console]::Error.WriteLine(('RECOVERY_FAILURE: ' + $message)) }
    else { Write-Error $message }
    exit 20
}) {
        throw 'transactionIdがGUID形式ではありません。'
    }
    $backupRelative = [string]$state.backupPath
    if ($backupRelative -notmatch '^バックアップ/更新前/(?:[A-Za-z0-9._-]+_)?[0-9a-fA-F-]{36}$') {
        throw 'バックアップ相対パスが許可形式ではありません。'
    }
    $backupRoot = [IO.Path]::GetFullPath((Join-Path $appRoot ($backupRelative.Replace('/',[IO.Path]::DirectorySeparatorChar))))
    Assert-NoReparsePoint -Path $backupRoot
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) { throw 'transaction backup directory is missing.' }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $backupOwner = (Get-Acl -LiteralPath $backupRoot -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($backupOwner -ine $currentSid) { throw 'バックアップディレクトリの所有者が現在のユーザーと一致しません。' }
    $backupManifestPath = Join-Path $backupRoot 'backup-manifest.json'
    Assert-NoReparsePoint -Path $backupManifestPath
    if (-not (Test-Path -LiteralPath $backupManifestPath -PathType Leaf)) { throw 'backup manifest is missing.' }
    $backupManifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($backupManifestPath,[Text.Encoding]::UTF8))
    if ($backupManifest.schemaVersion -ne 2 -or [string]$backupManifest.transactionId -cne [string]$state.transactionId) {
        throw 'backup manifest schemaまたはtransactionIdが一致しません。'
    }
    if (@($backupManifest.files).Count -ne @($state.files).Count) { throw 'journalとbackup manifestのファイル数が一致しません。' }

    $manifestByPath = @{}
    foreach ($entry in @($backupManifest.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or $manifestByPath.ContainsKey($path)) { throw ('backup manifestのpathが不正です: ' + $path) }
        $manifestByPath[$path] = $entry
    }

    $validated = New-Object 'System.Collections.Generic.List[object]'
    $statePaths = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($entry in @($state.files)) {
        $path = [string]$entry.path
        if (-not $statePaths.Add($path)) { throw ('journalに重複pathがあります: ' + $path) }
        if ($path -cnotin $script:AllowedPaths -or -not $manifestByPath.ContainsKey($path)) { throw ('journalのpathが不正です: ' + $path) }
        $backupEntry = $manifestByPath[$path]
        foreach ($field in @('existed','oldSha256','newSha256','backupRelativePath')) {
            if ([string]$entry.$field -cne [string]$backupEntry.$field) { throw ('journalとbackup manifestが一致しません: ' + $path) }
        }
        if ([string]$entry.newSha256 -notmatch '^[0-9a-fA-F]{64}$' -or
            ([bool]$entry.existed -and [string]$entry.oldSha256 -notmatch '^[0-9a-fA-F]{64}$')) {
            throw ('journal hashが不正です: ' + $path)
        }
        $target = Resolve-SafeRelativePath -BasePath $appRoot -RelativePath $path
        Assert-NoReparsePoint -Path $target
        $backupFile = $null
        if ([bool]$entry.existed) {
            $backupRelativeFile = [string]$entry.backupRelativePath
            if ($backupRelativeFile -cne $path) { throw ('backup相対パスが不正です: ' + $path) }
            $backupFile = [IO.Path]::GetFullPath((Join-Path $backupRoot ($backupRelativeFile.Replace('/',[IO.Path]::DirectorySeparatorChar))))
            Assert-NoReparsePoint -Path $backupFile
            if (-not (Test-Path -LiteralPath $backupFile -PathType Leaf) -or (Get-Sha256 -Path $backupFile) -cne [string]$entry.oldSha256) {
                throw ('検証済みバックアップがありません、またはSHA-256不一致です: ' + $path)
            }
        } elseif (-not [string]::IsNullOrEmpty([string]$entry.backupRelativePath)) {
            throw ('新規ファイルにbackup pathが指定されています: ' + $path)
        }
        $validated.Add([PSCustomObject]@{ Entry=$entry; Target=$target; Backup=$backupFile })
    }

    # 全targetを先に検査し、未知hashがある場合は1ファイルも変更しない。
    foreach ($item in $validated) {
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        if ($exists) {
            $currentHash = Get-Sha256 -Path $target
            if ([bool]$entry.existed) {
                if ($currentHash -cne [string]$entry.oldSha256 -and $currentHash -cne [string]$entry.newSha256) {
                    Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
                }
            } elseif ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
        }
    }

    $script:StatePath = [IO.Path]::GetFullPath($script:StatePath)
    $state.status = 'Recovering'
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state

    for ($index=$validated.Count-1; $index -ge 0; $index--) {
        $item = $validated[$index]
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        $currentHash = if ($exists) { Get-Sha256 -Path $target } else { $null }
        if ([bool]$entry.existed) {
            if ($currentHash -ceq [string]$entry.oldSha256) { continue }
            if ($null -ne $currentHash -and $currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
            }
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
            Assert-NoReparsePoint -Path $parent
            Restore-VerifiedBackup -BackupFile $item.Backup -TargetFile $target -ExpectedHash ([string]$entry.oldSha256)
        } else {
            if (-not $exists) { continue }
            if ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
            [IO.File]::Delete($target)
        }
        $entry.recovered = $true
        $state.updatedAt = [DateTime]::UtcNow.ToString('o')
        Write-StateAtomic -State $state
    }
    $state.status = 'RolledBack'
    $state.error = $null
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state
    Write-Output 'RECOVERY_ROLLED_BACK'
    exit 0
} catch {
    $message = $_.Exception.Message
    if ($NonInteractive) { [Console]::Error.WriteLine(('RECOVERY_FAILURE: ' + $message)) }
    else { Write-Error $message }
    exit 20
}) {
        throw 'バックアップ相対パスが許可形式ではありません。'
    }
    $backupRoot = [IO.Path]::GetFullPath((Join-Path $appRoot ($backupRelative.Replace('/',[IO.Path]::DirectorySeparatorChar))))
    Assert-NoReparsePoint -Path $backupRoot
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) { throw 'transaction backup directory is missing.' }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $backupOwner = (Get-Acl -LiteralPath $backupRoot -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($backupOwner -ine $currentSid) { throw 'バックアップディレクトリの所有者が現在のユーザーと一致しません。' }

    $backupManifestPath = Join-Path $backupRoot 'backup-manifest.json'
    Assert-NoReparsePoint -Path $backupManifestPath
    if (-not (Test-Path -LiteralPath $backupManifestPath -PathType Leaf)) { throw 'backup manifest is missing.' }
    $backupManifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($backupManifestPath,[Text.Encoding]::UTF8))
    if ($backupManifest.schemaVersion -ne 2 -or [string]$backupManifest.transactionId -cne [string]$state.transactionId) {
        throw 'backup manifest schemaまたはtransactionIdが一致しません。'
    }
    if (@($backupManifest.files).Count -ne @($state.files).Count) { throw 'journalとbackup manifestのファイル数が一致しません。' }

    $manifestByPath = @{}
    foreach ($entry in @($backupManifest.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or $manifestByPath.ContainsKey($path)) { throw ('backup manifestのpathが不正です: ' + $path) }
        $manifestByPath[$path] = $entry
    }

    $validated = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in @($state.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or -not $manifestByPath.ContainsKey($path)) { throw ('journalのpathが不正です: ' + $path) }
        $backupEntry = $manifestByPath[$path]
        foreach ($field in @('existed','oldSha256','newSha256','backupRelativePath')) {
            if ([string]$entry.$field -cne [string]$backupEntry.$field) { throw ('journalとbackup manifestが一致しません: ' + $path) }
        }
        if ([string]$entry.newSha256 -notmatch '^[0-9a-fA-F]{64}$' -or
            ([bool]$entry.existed -and [string]$entry.oldSha256 -notmatch '^[0-9a-fA-F]{64}$')) {
            throw ('journal hashが不正です: ' + $path)
        }
        $target = Resolve-SafeRelativePath -BasePath $appRoot -RelativePath $path
        Assert-NoReparsePoint -Path $target
        $backupFile = $null
        if ([bool]$entry.existed) {
            $backupRelativeFile = [string]$entry.backupRelativePath
            if ($backupRelativeFile -cne $path) { throw ('backup相対パスが不正です: ' + $path) }
            $backupFile = [IO.Path]::GetFullPath((Join-Path $backupRoot ($backupRelativeFile.Replace('/',[IO.Path]::DirectorySeparatorChar))))
            Assert-NoReparsePoint -Path $backupFile
            if (-not (Test-Path -LiteralPath $backupFile -PathType Leaf) -or (Get-Sha256 -Path $backupFile) -cne [string]$entry.oldSha256) {
                throw ('検証済みバックアップがありません、またはSHA-256不一致です: ' + $path)
            }
        } elseif (-not [string]::IsNullOrEmpty([string]$entry.backupRelativePath)) {
            throw ('新規ファイルにbackup pathが指定されています: ' + $path)
        }
        $validated.Add([PSCustomObject]@{ Entry=$entry; Target=$target; Backup=$backupFile })
    }

    $script:StatePath = [IO.Path]::GetFullPath($script:StatePath)
    $state.status = 'Recovering'
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state

    for ($index=$validated.Count-1; $index -ge 0; $index--) {
        $item = $validated[$index]
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        $currentHash = if ($exists) { Get-Sha256 -Path $target } else { $null }
        if ([bool]$entry.existed) {
            if ($currentHash -ceq [string]$entry.oldSha256) { continue }
            if ($null -ne $currentHash -and $currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
            }
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
            Assert-NoReparsePoint -Path $parent
            Restore-VerifiedBackup -BackupFile $item.Backup -TargetFile $target -ExpectedHash ([string]$entry.oldSha256)
        } else {
            if (-not $exists) { continue }
            if ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
            [IO.File]::Delete($target)
        }
        $entry.recovered = $true
        $state.updatedAt = [DateTime]::UtcNow.ToString('o')
        Write-StateAtomic -State $state
    }
    $state.status = 'RolledBack'
    $state.error = $null
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state
    Write-Output 'RECOVERY_ROLLED_BACK'
    exit 0
} catch {
    $message = $_.Exception.Message
    if ($NonInteractive) { [Console]::Error.WriteLine(('RECOVERY_FAILURE: ' + $message)) }
    else { Write-Error $message }
    exit 20
} -or @($state.files).Count -lt 1 -or @($state.files).Count -gt 5) {
        throw 'transaction journalの必須項目が不正です。'
    }
    $script:TrustedState = $state
    $backupRelative = [string]$state.backupPath
    if ($backupRelative -notmatch '^バックアップ/更新前/(?:[A-Za-z0-9._-]+_)?[0-9a-fA-F-]{36}$') {
        throw 'バックアップ相対パスが許可形式ではありません。'
    }
    $backupRoot = [IO.Path]::GetFullPath((Join-Path $appRoot ($backupRelative.Replace('/',[IO.Path]::DirectorySeparatorChar))))
    Assert-NoReparsePoint -Path $backupRoot
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) { throw 'transaction backup directory is missing.' }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $backupOwner = (Get-Acl -LiteralPath $backupRoot -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($backupOwner -ine $currentSid) { throw 'バックアップディレクトリの所有者が現在のユーザーと一致しません。' }

    $backupManifestPath = Join-Path $backupRoot 'backup-manifest.json'
    Assert-NoReparsePoint -Path $backupManifestPath
    if (-not (Test-Path -LiteralPath $backupManifestPath -PathType Leaf)) { throw 'backup manifest is missing.' }
    $backupManifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($backupManifestPath,[Text.Encoding]::UTF8))
    if ($backupManifest.schemaVersion -ne 2 -or [string]$backupManifest.transactionId -cne [string]$state.transactionId) {
        throw 'backup manifest schemaまたはtransactionIdが一致しません。'
    }
    if (@($backupManifest.files).Count -ne @($state.files).Count) { throw 'journalとbackup manifestのファイル数が一致しません。' }

    $manifestByPath = @{}
    foreach ($entry in @($backupManifest.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or $manifestByPath.ContainsKey($path)) { throw ('backup manifestのpathが不正です: ' + $path) }
        $manifestByPath[$path] = $entry
    }

    $validated = New-Object 'System.Collections.Generic.List[object]'
    $statePaths = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($entry in @($state.files)) {
        $path = [string]$entry.path
        if (-not $statePaths.Add($path)) { throw ('journalに重複pathがあります: ' + $path) }
        if ($path -cnotin $script:AllowedPaths -or -not $manifestByPath.ContainsKey($path)) { throw ('journalのpathが不正です: ' + $path) }
        $backupEntry = $manifestByPath[$path]
        foreach ($field in @('existed','oldSha256','newSha256','backupRelativePath')) {
            if ([string]$entry.$field -cne [string]$backupEntry.$field) { throw ('journalとbackup manifestが一致しません: ' + $path) }
        }
        if ([string]$entry.newSha256 -notmatch '^[0-9a-fA-F]{64}$' -or
            ([bool]$entry.existed -and [string]$entry.oldSha256 -notmatch '^[0-9a-fA-F]{64}$')) {
            throw ('journal hashが不正です: ' + $path)
        }
        $target = Resolve-SafeRelativePath -BasePath $appRoot -RelativePath $path
        Assert-NoReparsePoint -Path $target
        $backupFile = $null
        if ([bool]$entry.existed) {
            $backupRelativeFile = [string]$entry.backupRelativePath
            if ($backupRelativeFile -cne $path) { throw ('backup相対パスが不正です: ' + $path) }
            $backupFile = [IO.Path]::GetFullPath((Join-Path $backupRoot ($backupRelativeFile.Replace('/',[IO.Path]::DirectorySeparatorChar))))
            Assert-NoReparsePoint -Path $backupFile
            if (-not (Test-Path -LiteralPath $backupFile -PathType Leaf) -or (Get-Sha256 -Path $backupFile) -cne [string]$entry.oldSha256) {
                throw ('検証済みバックアップがありません、またはSHA-256不一致です: ' + $path)
            }
        } elseif (-not [string]::IsNullOrEmpty([string]$entry.backupRelativePath)) {
            throw ('新規ファイルにbackup pathが指定されています: ' + $path)
        }
        $validated.Add([PSCustomObject]@{ Entry=$entry; Target=$target; Backup=$backupFile })
    }

    # 全targetを先に検査し、未知hashがある場合は1ファイルも変更しない。
    foreach ($item in $validated) {
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        if ($exists) {
            $currentHash = Get-Sha256 -Path $target
            if ([bool]$entry.existed) {
                if ($currentHash -cne [string]$entry.oldSha256 -and $currentHash -cne [string]$entry.newSha256) {
                    Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
                }
            } elseif ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
        }
    }

    $script:StatePath = [IO.Path]::GetFullPath($script:StatePath)
    $state.status = 'Recovering'
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state

    for ($index=$validated.Count-1; $index -ge 0; $index--) {
        $item = $validated[$index]
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        $currentHash = if ($exists) { Get-Sha256 -Path $target } else { $null }
        if ([bool]$entry.existed) {
            if ($currentHash -ceq [string]$entry.oldSha256) { continue }
            if ($null -ne $currentHash -and $currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
            }
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
            Assert-NoReparsePoint -Path $parent
            Restore-VerifiedBackup -BackupFile $item.Backup -TargetFile $target -ExpectedHash ([string]$entry.oldSha256)
        } else {
            if (-not $exists) { continue }
            if ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
            [IO.File]::Delete($target)
        }
        $entry.recovered = $true
        $state.updatedAt = [DateTime]::UtcNow.ToString('o')
        Write-StateAtomic -State $state
    }
    $state.status = 'RolledBack'
    $state.error = $null
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state
    Write-Output 'RECOVERY_ROLLED_BACK'
    exit 0
} catch {
    $message = $_.Exception.Message
    if ($NonInteractive) { [Console]::Error.WriteLine(('RECOVERY_FAILURE: ' + $message)) }
    else { Write-Error $message }
    exit 20
}) {
        throw 'バックアップ相対パスが許可形式ではありません。'
    }
    $backupRoot = [IO.Path]::GetFullPath((Join-Path $appRoot ($backupRelative.Replace('/',[IO.Path]::DirectorySeparatorChar))))
    Assert-NoReparsePoint -Path $backupRoot
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) { throw 'transaction backup directory is missing.' }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $backupOwner = (Get-Acl -LiteralPath $backupRoot -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($backupOwner -ine $currentSid) { throw 'バックアップディレクトリの所有者が現在のユーザーと一致しません。' }

    $backupManifestPath = Join-Path $backupRoot 'backup-manifest.json'
    Assert-NoReparsePoint -Path $backupManifestPath
    if (-not (Test-Path -LiteralPath $backupManifestPath -PathType Leaf)) { throw 'backup manifest is missing.' }
    $backupManifest = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($backupManifestPath,[Text.Encoding]::UTF8))
    if ($backupManifest.schemaVersion -ne 2 -or [string]$backupManifest.transactionId -cne [string]$state.transactionId) {
        throw 'backup manifest schemaまたはtransactionIdが一致しません。'
    }
    if (@($backupManifest.files).Count -ne @($state.files).Count) { throw 'journalとbackup manifestのファイル数が一致しません。' }

    $manifestByPath = @{}
    foreach ($entry in @($backupManifest.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or $manifestByPath.ContainsKey($path)) { throw ('backup manifestのpathが不正です: ' + $path) }
        $manifestByPath[$path] = $entry
    }

    $validated = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in @($state.files)) {
        $path = [string]$entry.path
        if ($path -cnotin $script:AllowedPaths -or -not $manifestByPath.ContainsKey($path)) { throw ('journalのpathが不正です: ' + $path) }
        $backupEntry = $manifestByPath[$path]
        foreach ($field in @('existed','oldSha256','newSha256','backupRelativePath')) {
            if ([string]$entry.$field -cne [string]$backupEntry.$field) { throw ('journalとbackup manifestが一致しません: ' + $path) }
        }
        if ([string]$entry.newSha256 -notmatch '^[0-9a-fA-F]{64}$' -or
            ([bool]$entry.existed -and [string]$entry.oldSha256 -notmatch '^[0-9a-fA-F]{64}$')) {
            throw ('journal hashが不正です: ' + $path)
        }
        $target = Resolve-SafeRelativePath -BasePath $appRoot -RelativePath $path
        Assert-NoReparsePoint -Path $target
        $backupFile = $null
        if ([bool]$entry.existed) {
            $backupRelativeFile = [string]$entry.backupRelativePath
            if ($backupRelativeFile -cne $path) { throw ('backup相対パスが不正です: ' + $path) }
            $backupFile = [IO.Path]::GetFullPath((Join-Path $backupRoot ($backupRelativeFile.Replace('/',[IO.Path]::DirectorySeparatorChar))))
            Assert-NoReparsePoint -Path $backupFile
            if (-not (Test-Path -LiteralPath $backupFile -PathType Leaf) -or (Get-Sha256 -Path $backupFile) -cne [string]$entry.oldSha256) {
                throw ('検証済みバックアップがありません、またはSHA-256不一致です: ' + $path)
            }
        } elseif (-not [string]::IsNullOrEmpty([string]$entry.backupRelativePath)) {
            throw ('新規ファイルにbackup pathが指定されています: ' + $path)
        }
        $validated.Add([PSCustomObject]@{ Entry=$entry; Target=$target; Backup=$backupFile })
    }

    $script:StatePath = [IO.Path]::GetFullPath($script:StatePath)
    $state.status = 'Recovering'
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state

    for ($index=$validated.Count-1; $index -ge 0; $index--) {
        $item = $validated[$index]
        $entry = $item.Entry
        $target = $item.Target
        $exists = Test-Path -LiteralPath $target
        if ($exists -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
            Set-RecoveryRequired -State $state -Reason ('復旧対象が通常ファイルではありません: ' + $entry.path)
        }
        $currentHash = if ($exists) { Get-Sha256 -Path $target } else { $null }
        if ([bool]$entry.existed) {
            if ($currentHash -ceq [string]$entry.oldSha256) { continue }
            if ($null -ne $currentHash -and $currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('未知のSHA-256を検出したため上書きしません: ' + $entry.path)
            }
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
            Assert-NoReparsePoint -Path $parent
            Restore-VerifiedBackup -BackupFile $item.Backup -TargetFile $target -ExpectedHash ([string]$entry.oldSha256)
        } else {
            if (-not $exists) { continue }
            if ($currentHash -cne [string]$entry.newSha256) {
                Set-RecoveryRequired -State $state -Reason ('新規追加ファイルのSHA-256が未知のため削除しません: ' + $entry.path)
            }
            [IO.File]::Delete($target)
        }
        $entry.recovered = $true
        $state.updatedAt = [DateTime]::UtcNow.ToString('o')
        Write-StateAtomic -State $state
    }
    $state.status = 'RolledBack'
    $state.error = $null
    $state.updatedAt = [DateTime]::UtcNow.ToString('o')
    Write-StateAtomic -State $state
    Write-Output 'RECOVERY_ROLLED_BACK'
    exit 0
} catch {
    $message = $_.Exception.Message
    if ($script:TrustedState -and [string]$script:TrustedState.status -notin @('Committed','RolledBack','FailedBeforeApply','RecoveryRequired')) {
        try {
            $script:TrustedState.status = 'RecoveryRequired'
            $script:TrustedState.error = $message
            $script:TrustedState.updatedAt = [DateTime]::UtcNow.ToString('o')
            Write-StateAtomic -State $script:TrustedState
        } catch { $null = $_ }
    }
    if ($NonInteractive) { [Console]::Error.WriteLine(('RECOVERY_FAILURE: ' + $message)) }
    else { Write-Error $message }
    exit 20
}