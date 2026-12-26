#requires -Version 5.1
param(
    [Parameter(Mandatory=$true)]
    [ValidateNotNullOrEmpty()]
    [string]$MutexName
)

$ErrorActionPreference = 'Stop'
$mutex = $null
$owned = $false
try {
    $mutex = [System.Threading.Mutex]::new($false,$MutexName)
    try {
        $owned = $mutex.WaitOne(0,$false)
    } catch [System.Threading.AbandonedMutexException] {
        $owned = $true
    }

    if ($owned) { exit 0 }
    exit 2
} finally {
    if ($owned -and $mutex) {
        try { $mutex.ReleaseMutex() } catch { $null = $_ }
    }
    if ($mutex) { $mutex.Dispose() }
}
