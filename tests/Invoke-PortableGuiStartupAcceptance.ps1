#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$ExpectedBranch = 'feature/updater-bootstrap-migration',
    [string]$ExpectedBaseCommit = 'b6a3dec6779cb59205657749eff6578f01f7384c',
    [ValidateRange(30,180)][int]$StartupTimeoutSeconds = 60
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$workspace = Join-Path $env:LOCALAPPDATA ('PCRoomManager-GuiStartup-' + [guid]::NewGuid().ToString('N'))
$runtimeRoot = Join-Path $workspace 'runtime'
$mockData = Join-Path $workspace 'mock-data'
$serverProcess = $null
$oldEnvironment = @{}
$envNames = @('MOCK_DATA_DIR','MOCK_VERSION','MOCK_SCENARIO','MOCK_PORT','MOCK_RELEASE_VERSIONS')
$passed = $false
$mainTitle = 'PC教室 リモート管理'
$apiUrl = 'http://127.0.0.1:8080/api/repos/RsClad-STUDIO/PCRoomManager/releases?per_page=20'

function Assert-That([bool]$Condition,[string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Get-AppProcessInfo([string]$AppPath) {
    $full = [IO.Path]::GetFullPath($AppPath)
    $appCommand = '-File "' + $full + '"'
    @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($appCommand,[StringComparison]::OrdinalIgnoreCase) -ge 0 })
}

if (-not ([System.Management.Automation.PSTypeName]'PcrmGuiStartupWindowEnumerator').Type) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class PcrmGuiStartupWindowEnumerator
{
    private delegate bool EnumThreadWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool EnumThreadWindows(uint threadId, EnumThreadWindowsProc callback, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int maxCount);

    public static string[] GetVisibleWindowTitles(uint threadId)
    {
        var titles = new List<string>();
        EnumThreadWindowsProc callback = delegate(IntPtr hWnd, IntPtr lParam)
        {
            if (IsWindowVisible(hWnd))
            {
                var title = new StringBuilder(512);
                GetWindowText(hWnd, title, title.Capacity);
                if (title.Length > 0) titles.Add(title.ToString());
            }
            return true;
        };
        EnumThreadWindows(threadId, callback, IntPtr.Zero);
        GC.KeepAlive(callback);
        return titles.ToArray();
    }
}
'@
}

function Get-AppVisibleWindowTitles([int]$ProcessId) {
    $target = Get-Process -Id $ProcessId -ErrorAction Stop
    $titles = New-Object 'System.Collections.Generic.List[string]'
    foreach ($thread in $target.Threads) {
        foreach ($title in [PcrmGuiStartupWindowEnumerator]::GetVisibleWindowTitles([uint32]$thread.Id)) {
            if (-not [string]::IsNullOrWhiteSpace($title)) { $titles.Add($title) }
        }
    }
    return @($titles.ToArray())
}

try {
    Assert-That ($env:OS -eq 'Windows_NT') 'Windows is required.'
    Assert-That ($PSVersionTable.PSVersion.Major -eq 5 -and $PSVersionTable.PSVersion.Minor -eq 1) 'Run in Windows PowerShell 5.1.'

    $branch = (& git -C $repoRoot branch --show-current).Trim()
    if ($LASTEXITCODE -ne 0 -or $branch -cne $ExpectedBranch) {
        throw "Wrong Git branch. Expected '$ExpectedBranch'; found '$branch'."
    }
    & git -C $repoRoot merge-base --is-ancestor $ExpectedBaseCommit HEAD
    if ($LASTEXITCODE -ne 0) { throw 'Expected base commit is not an ancestor of HEAD.' }
    $trackedStatus = @(& git -C $repoRoot status --porcelain --untracked-files=no)
    if ($LASTEXITCODE -ne 0 -or $trackedStatus.Count -gt 0) {
        throw 'Tracked working-tree changes exist; preserve them before running this acceptance test.'
    }

    $python = Get-Command python.exe -ErrorAction SilentlyContinue
    Assert-That ($null -ne $python) 'Python 3 python.exe must be available on PATH.'
    $pyVersion = (& $python.Source --version 2>&1 | Out-String).Trim()
    Assert-That ($pyVersion -match '^Python 3\.') "Python 3 required; found: $pyVersion"

    $probe = [System.Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,8080)
    try { $probe.Start() }
    catch { throw '127.0.0.1:8080 is already occupied; no existing process will be stopped.' }
    finally { try { $probe.Stop() } catch { $null = $_ } }

    $sourceFiles = @(
        'PCRoomManager.ps1',
        'Recover-UpdateTransaction.ps1',
        'Build-Release.ps1',
        'プログラム\モジュール\PortableLayout.psm1',
        'tests\mock-release\server.py'
    )
    foreach ($relative in $sourceFiles) {
        Assert-That (Test-Path -LiteralPath (Join-Path $repoRoot $relative) -PathType Leaf) "Required source file missing: $relative"
    }

    [void](New-Item -ItemType Directory -Path $workspace,$runtimeRoot,$mockData,(Join-Path $runtimeRoot 'プログラム\モジュール'),(Join-Path $runtimeRoot '利用者データ') -Force)

    $appPath = Join-Path $runtimeRoot 'プログラム\PCRoomManager.ps1'
    Copy-Item -LiteralPath (Join-Path $repoRoot 'PCRoomManager.ps1') -Destination $appPath
    Copy-Item -LiteralPath (Join-Path $repoRoot 'Recover-UpdateTransaction.ps1') -Destination (Join-Path $runtimeRoot 'Recover-UpdateTransaction.ps1')
    Copy-Item -LiteralPath (Join-Path $repoRoot 'プログラム\モジュール\PortableLayout.psm1') -Destination (Join-Path $runtimeRoot 'プログラム\モジュール\PortableLayout.psm1')

    $appText = [IO.File]::ReadAllText($appPath,[Text.Encoding]::UTF8)
    $apiPattern = '(?m)^(\s*RELEASE_API_URL\s*=\s*)"https://api\.github\.com/repos/RsClad-STUDIO/PCRoomManager/releases\?per_page=20"'
    Assert-That ([regex]::Matches($appText,$apiPattern).Count -eq 1) 'Production Release API URL was not found exactly once in the isolated app copy.'
    $appText = [regex]::Replace($appText,$apiPattern,('$1"' + $apiUrl + '"'))
    $versionPattern = '(?m)^(\s*APP_VERSION\s*=\s*)"0\.0\.0-dev"'
    Assert-That ([regex]::Matches($appText,$versionPattern).Count -eq 1) 'Development APP_VERSION was not found exactly once in the isolated app copy.'
    $appText = [regex]::Replace($appText,$versionPattern,'$1"0.0.10"')
    [IO.File]::WriteAllText($appPath,$appText,[Text.UTF8Encoding]::new($true))

    # Use the exact VBS launcher template embedded in Build-Release.ps1.
    $buildLines = [IO.File]::ReadAllLines((Join-Path $repoRoot 'Build-Release.ps1'),[Text.Encoding]::UTF8)
    $launcherStart = -1
    $launcherEnd = -1
    for ($i = 0; $i -lt $buildLines.Length; $i++) {
        if ($buildLines[$i] -ceq '$launcherText = @''') { $launcherStart = $i; break }
    }
    Assert-That ($launcherStart -ge 0) 'Build-Release VBS launcher template was not found.'
    for ($i = $launcherStart + 1; $i -lt $buildLines.Length; $i++) {
        if ($buildLines[$i] -ceq "'@") { $launcherEnd = $i; break }
    }
    Assert-That ($launcherEnd -gt $launcherStart) 'Build-Release VBS launcher template is incomplete.'
    $launcherLines = $buildLines[($launcherStart + 1)..($launcherEnd - 1)]
    $launcherText = [string]::Join([Environment]::NewLine,$launcherLines) + [Environment]::NewLine
    $launcherPath = Join-Path $runtimeRoot 'PCRoomManager.vbs'
    [IO.File]::WriteAllText($launcherPath,$launcherText,[System.Text.UnicodeEncoding]::new($false,$true))

    # Empty isolated PC data prevents the app from generating sample PCs or contacting real machines.
    [IO.File]::WriteAllText((Join-Path $runtimeRoot '利用者データ\PC一覧.json'),'[]',[Text.UTF8Encoding]::new($true))

    $serverText = [IO.File]::ReadAllText((Join-Path $repoRoot 'tests\mock-release\server.py'),[Text.Encoding]::UTF8)
    Assert-That ([regex]::Matches($serverText,'(?m)^HOST = "0\.0\.0\.0"\r?$').Count -eq 1) 'Mock server bind declaration changed; refusing to run.'
    $serverText = [regex]::Replace($serverText,'(?m)^HOST = "0\.0\.0\.0"\r?$','HOST = "127.0.0.1"')
    $serverPath = Join-Path $workspace 'server.py'
    [IO.File]::WriteAllText($serverPath,$serverText,[Text.UTF8Encoding]::new($false))

    foreach ($name in $envNames) { $oldEnvironment[$name] = [Environment]::GetEnvironmentVariable($name,'Process') }
    $env:MOCK_DATA_DIR = $mockData
    $env:MOCK_VERSION = '0.0.0'
    $env:MOCK_RELEASE_VERSIONS = '0.0.0'
    $env:MOCK_SCENARIO = 'no-update'
    $env:MOCK_PORT = '8080'

    $serverProcess = Start-Process -FilePath $python.Source -ArgumentList ('"' + $serverPath + '"') -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $workspace 'server.stdout.log') -RedirectStandardError (Join-Path $workspace 'server.stderr.log')
    $healthy = $false
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Milliseconds 500
        try {
            $health = Invoke-RestMethod -Uri 'http://127.0.0.1:8080/healthz' -TimeoutSec 2
            if ($health.status -eq 'ok' -and $health.scenario -eq 'no-update') { $healthy = $true; break }
        } catch { Write-Verbose ("Transient mock health check failed: " + $_.Exception.Message) }
        $serverProcess.Refresh()
        if ($serverProcess.HasExited) { break }
    }
    Assert-That $healthy 'Loopback no-update mock server failed to start; inspect its logs.'

    $wscriptPath = Join-Path $env:WINDIR 'System32\wscript.exe'
    Assert-That (Test-Path -LiteralPath $wscriptPath -PathType Leaf) 'Windows Script Host executable is missing.'
    Write-Output "[INFO] Isolated workspace: $workspace"
    Write-Output '[INFO] Starting the packaged VBS launcher. No real Release API or remote PC is used.'
    $launcherProcess = Start-Process -FilePath $wscriptPath -ArgumentList @('//B','//NoLogo',('"' + $launcherPath + '"')) -WorkingDirectory $runtimeRoot -PassThru -WindowStyle Hidden

    $guiReady = $false
    $appProcessInfo = $null
    $appProcess = $null
    $deadline = (Get-Date).AddSeconds($StartupTimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $appProcessInfo = Get-AppProcessInfo $appPath | Select-Object -First 1
        if ($null -ne $appProcessInfo) {
            try {
                $appProcess = Get-Process -Id ([int]$appProcessInfo.ProcessId) -ErrorAction Stop
                $appProcess.Refresh()
                if ($appProcess.MainWindowHandle -ne [IntPtr]::Zero -and $appProcess.MainWindowTitle -ceq $mainTitle) {
                    $visibleTitles = @(Get-AppVisibleWindowTitles -ProcessId $appProcess.Id)
                    if ($visibleTitles.Count -eq 1 -and $visibleTitles[0] -ceq $mainTitle) {
                        $guiReady = $true
                        break
                    }
                }
            } catch { Write-Verbose ("Waiting for GUI window: " + $_.Exception.Message) }
        }
        Start-Sleep -Milliseconds 500
    }
    Assert-That $guiReady ("Expected exactly one visible main window '$mainTitle'. Current title: " + [string]$appProcess.MainWindowTitle)

    # Allow the asynchronous no-update check to complete, then re-check visible windows.
    Start-Sleep -Seconds 5
    $appProcess.Refresh()
    $visibleTitles = @(Get-AppVisibleWindowTitles -ProcessId $appProcess.Id)
    Assert-That ($visibleTitles.Count -eq 1 -and $visibleTitles[0] -ceq $mainTitle) ("Unexpected visible windows after startup: " + ($visibleTitles -join ' | '))

    Write-Output '[PASS] VBS launcher started the application without a visible PowerShell console.'
    Write-Output ('[PASS] Exactly one visible top-level window: ' + $mainTitle)
    Write-Output '[INFO] Empty PC list and loopback no-update API are active; no remote PC actions or real update checks are possible.'
    [void](Read-Host 'メインウィンドウだけが表示されていることを目視確認し、アプリを通常の×で閉じてからEnterを押してください')

    $closeDeadline = (Get-Date).AddSeconds(30)
    $closed = $false
    while ((Get-Date) -lt $closeDeadline) {
        $remaining = @(Get-AppProcessInfo $appPath)
        if ($remaining.Count -eq 0) { $closed = $true; break }
        Start-Sleep -Milliseconds 500
    }
    Assert-That $closed 'The isolated GUI process did not exit after the window was closed.'

    $reportPath = Join-Path $workspace 'gui-startup-acceptance.txt'
    $report = @(
        'PCRoomManager isolated GUI startup acceptance: PASS',
        ('Branch: ' + $branch),
        ('Base commit: ' + $ExpectedBaseCommit),
        'Launcher: Build-Release.ps1 generated VBS template',
        'PowerShell console: hidden by VBS launcher',
        ('Visible top-level windows: 1 (' + $mainTitle + ')'),
        'Release API: loopback no-update mock only',
        'PC list: empty isolated fixture',
        'Remote PC operations: not performed'
    )
    [IO.File]::WriteAllLines($reportPath,$report,[Text.UTF8Encoding]::new($true))
    Get-Content -LiteralPath $reportPath
    $passed = $true
}
catch {
    Write-Output ("[FAIL] " + $_.Exception.Message)
    Write-Output ("Workspace retained: " + $workspace)
    throw
}
finally {
    if ($appProcess) {
        try {
            $appProcess.Refresh()
            if (-not $appProcess.HasExited) {
                $null = $appProcess.CloseMainWindow()
                if (-not $appProcess.WaitForExit(5000)) {
                    Stop-Process -Id $appProcess.Id -ErrorAction Stop
                }
            }
        } catch { Write-Warning ("Could not close the isolated GUI process: " + $_.Exception.Message) }
    }
    if ($serverProcess) {
        try { $serverProcess.Refresh(); if (-not $serverProcess.HasExited) { Stop-Process -Id $serverProcess.Id -ErrorAction Stop } }
        catch { Write-Warning ("Could not stop the test-owned mock server: " + $_.Exception.Message) }
    }
    foreach ($name in $envNames) {
        if ($oldEnvironment.ContainsKey($name)) { [Environment]::SetEnvironmentVariable($name,$oldEnvironment[$name],'Process') }
    }
    if (-not $passed) { Write-Warning 'Isolated workspace and logs were retained for diagnosis.' }
}
