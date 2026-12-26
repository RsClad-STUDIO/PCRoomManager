#requires -Version 5.1
$ErrorActionPreference = 'Stop'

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
$second = $null
$other = $null
$firstOwned = $false
$secondOwned = $false
$otherOwned = $false
try {
    $firstCreated = $false
    $first = [System.Threading.Mutex]::new($true,$nameA,[ref]$firstCreated)
    if (-not $firstCreated) { throw 'テスト用Mutex名が予期せず既に存在します。' }
    $firstOwned = $true

    $secondCreated = $false
    $second = [System.Threading.Mutex]::new($false,$nameA,[ref]$secondCreated)
    if ($second.WaitOne(0,$false)) {
        $secondOwned = $true
        throw '同一Runtimeの2つ目のインスタンスがMutexを取得できてしまいました。'
    }

    $otherCreated = $false
    $other = [System.Threading.Mutex]::new($false,$nameB,[ref]$otherCreated)
    if (-not $other.WaitOne(0,$false)) { throw '異なるRuntimeのMutex取得が拒否されました。' }
    $otherOwned = $true
    $other.ReleaseMutex()
    $otherOwned = $false

    $first.ReleaseMutex()
    $firstOwned = $false
    if (-not $second.WaitOne(0,$false)) { throw '先行インスタンス終了後にMutexを再取得できません。' }
    $secondOwned = $true
    $second.ReleaseMutex()
    $secondOwned = $false
} finally {
    if ($otherOwned -and $other) { try { $other.ReleaseMutex() } catch { $null = $_ } }
    if ($secondOwned -and $second) { try { $second.ReleaseMutex() } catch { $null = $_ } }
    if ($firstOwned -and $first) { try { $first.ReleaseMutex() } catch { $null = $_ } }
    if ($other) { $other.Dispose() }
    if ($second) { $second.Dispose() }
    if ($first) { $first.Dispose() }
}

Write-Output '[PASS] 同一Runtimeの多重起動拒否'
Write-Output '[PASS] 異なるRuntimeの同時起動許可'
Write-Output '[PASS] Mutex解放後の再取得'
