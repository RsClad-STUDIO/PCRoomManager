#requires -Version 5.1
$ErrorActionPreference = 'Stop'

function Test-MutexCanBeAcquiredByChildProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [ValidateNotNullOrEmpty()]
        [string]$MutexName
    )

    $workerScript = Join-Path $PSScriptRoot 'Invoke-InstanceMutexProbe.ps1'
    $powershellPath = Join-Path $PSHOME 'powershell.exe'
    $arguments = @(
        '-NoProfile'
        '-NonInteractive'
        '-ExecutionPolicy'
        'Bypass'
        '-File'
        ('"{0}"' -f $workerScript)
        '-MutexName'
        ('"{0}"' -f $MutexName)
    )
    $process = Start-Process -FilePath $powershellPath -ArgumentList $arguments -PassThru -Wait

    if ($process.ExitCode -eq 0) { return $true }
    if ($process.ExitCode -eq 2) { return $false }
    throw "Mutex検証用子プロセスが異常終了しました。ExitCode=$($process.ExitCode)"
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$appSource = Join-Path $repoRoot 'PCRoomManager.ps1'
. (Join-Path $PSScriptRoot 'InstanceMutex.TestHelpers.ps1')

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('PCRoomManager-Mutex-' + [guid]::NewGuid().ToString('N'))
$pathA = Join-Path $testRoot 'Runtime-A\PCRoomManager.ps1'
$pathAWithDifferentCase = $pathA.ToUpperInvariant()
$pathB = Join-Path $testRoot 'Runtime-B\PCRoomManager.ps1'

$sourceMutexName = Get-PCRoomManagerInstanceMutexNameFromSource -AppScriptPath $appSource
if ($sourceMutexName -notmatch '^Local\\PCRoomManager\.Instance\.[A-F0-9]{64}$') {
    throw 'Mutex名がRuntimeパスのSHA-256形式ではありません。'
}

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($appSource,[ref]$tokens,[ref]$parseErrors)
$functionAst = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-PCRoomManagerInstanceMutexName' },$true)
. ([scriptblock]::Create($functionAst.Extent.Text))
$nameA = Get-PCRoomManagerInstanceMutexName -ScriptPath $pathA
$nameCaseVariant = Get-PCRoomManagerInstanceMutexName -ScriptPath $pathAWithDifferentCase
$nameB = Get-PCRoomManagerInstanceMutexName -ScriptPath $pathB
if ($nameA -ne $nameCaseVariant) { throw '同じRuntimeパスの大文字小文字違いでMutex名が変化しました。' }
if ($nameA -eq $nameB) { throw '異なるRuntimeパスでMutex名が分離されていません。' }

$first = $null
$firstOwned = $false
try {
    $firstCreated = $false
    $first = [System.Threading.Mutex]::new($true,$nameA,[ref]$firstCreated)
    if (-not $firstCreated) { throw 'テスト用Mutex名が予期せず既に存在します。' }
    $firstOwned = $true

    if (Test-MutexCanBeAcquiredByChildProcess -MutexName $nameA) {
        throw '同一Runtimeの別プロセスがMutexを取得できてしまいました。'
    }

    if (-not (Test-MutexCanBeAcquiredByChildProcess -MutexName $nameB)) {
        throw '異なるRuntimeのMutex取得が拒否されました。'
    }

    $first.ReleaseMutex()
    $firstOwned = $false
    if (-not (Test-MutexCanBeAcquiredByChildProcess -MutexName $nameA)) {
        throw '先行プロセス終了後にMutexを再取得できません。'
    }
} finally {
    if ($firstOwned -and $first) { try { $first.ReleaseMutex() } catch { $null = $_ } }
    if ($first) { $first.Dispose() }
}

Write-Output '[PASS] 同一Runtimeの別プロセス多重起動拒否'
Write-Output '[PASS] 異なるRuntimeの同時起動許可'
Write-Output '[PASS] Mutex解放後の再取得'
