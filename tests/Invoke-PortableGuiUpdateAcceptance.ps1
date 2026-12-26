#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$SigningKeyPath = (Join-Path $HOME 'Documents\PCRoomManagerSigning\private-key.xml'),
    [string]$ExpectedBaseCommit = '25e94f1b875e678eb25806884ebd6e854ccd0124',
    [ValidateRange(60,600)][int]$UpdateTimeoutSeconds = 240
)
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$ps51 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$mockPort = 18080
$apiUrl = 'http://127.0.0.1:' + $mockPort + '/api/repos/RsClad-STUDIO/PCRoomManager/releases?per_page=20'
$workspace = Join-Path $env:LOCALAPPDATA ('PCRoomManager-GuiAcceptance-' + [guid]::NewGuid().ToString('N'))
$mockData = Join-Path $workspace 'mock-data'
$runtimeRoot = Join-Path $workspace 'runtime'
$serverProcess = $null
$oldEnvironment = @{}
$envNames = @('MOCK_DATA_DIR','MOCK_VERSION','MOCK_SCENARIO','MOCK_PORT','MOCK_RELEASE_VERSIONS')
$passed = $false

function Assert-That([bool]$Condition,[string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Get-Sha256([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
}
function Get-ManifestEntry([object]$Manifest,[string]$RelativePath) {
    $found = @($Manifest.files | Where-Object { [string]$_.path -ceq $RelativePath })
    if ($found.Count -ne 1) { throw "Manifest entry is not unique: $RelativePath" }
    return $found[0]
}
function Get-AppProcessInfo([string]$AppPath) {
    $full = [IO.Path]::GetFullPath($AppPath)
    $appCommand = '-File "' + $full + '"'
    @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($appCommand,[StringComparison]::OrdinalIgnoreCase) -ge 0 })
}
function New-IsolatedBuild {
    [CmdletBinding(SupportsShouldProcess=$true)]
    param([string]$Version,[string]$BuildRoot)
    if (-not $PSCmdlet.ShouldProcess($BuildRoot, "Create isolated signed build $Version")) { throw "Isolated build was not approved: $Version" }
    [void](New-Item -ItemType Directory -Path (Join-Path $BuildRoot 'プログラム\モジュール') -Force)
    foreach ($file in @('PCRoomManager.ps1','Update-Application.ps1','Build-Release.ps1','Bootstrap-Update.ps1','Recover-UpdateTransaction.ps1')) {
        Copy-Item -LiteralPath (Join-Path $repoRoot $file) -Destination (Join-Path $BuildRoot $file)
    }
    Copy-Item -LiteralPath (Join-Path $repoRoot 'プログラム\モジュール\PortableLayout.psm1') -Destination (Join-Path $BuildRoot 'プログラム\モジュール\PortableLayout.psm1')
    $app = Join-Path $BuildRoot 'PCRoomManager.ps1'
    $text = [IO.File]::ReadAllText($app,[Text.Encoding]::UTF8)
    $pattern = '(?m)^(\s*RELEASE_API_URL\s*=\s*)"https://api\.github\.com/repos/RsClad-STUDIO/PCRoomManager/releases\?per_page=20"'
    if ([regex]::Matches($text,$pattern).Count -ne 1) { throw 'Production update URL was not found exactly once in isolated source.' }
    $text = [regex]::Replace($text,$pattern,('$1"' + $apiUrl + '"'))
    $portPattern = '(?m)(\$apiUri\.Port\s+-eq\s+)8080(\s+-and)'
    if ([regex]::Matches($text,$portPattern).Count -ne 1) { throw 'Loopback API port guard was not found exactly once.' }
    $text = [regex]::Replace($text,$portPattern,('$1' + $mockPort + '$2'))
    [IO.File]::WriteAllText($app,$text,[Text.UTF8Encoding]::new($true))

    $builder = Join-Path $BuildRoot 'Build-Release.ps1'
    $bootstrapSource = Join-Path $BuildRoot 'Bootstrap-Update.ps1'
    $legacyUpdater = Join-Path $repoRoot 'tests\fixtures\v0.0.9\Update-Application.ps1'
    & $ps51 -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $builder -Version $Version -SigningKeyPath $SigningKeyPath -Channel Beta -BootstrapSourcePath $bootstrapSource -LegacyUpdaterSourcePath $legacyUpdater | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Build-Release failed for $Version (exit $LASTEXITCODE)." }
    $zip = Join-Path $BuildRoot ("dist\PCRoomManager-v{0}-portable.zip" -f $Version)
    $sum = "$zip.sha256"
    Assert-That (Test-Path -LiteralPath $zip -PathType Leaf) "ZIP missing: $zip"
    $expected = [regex]::Match([IO.File]::ReadAllText($sum).Trim(),'^[A-Fa-f0-9]{64}').Value
    Assert-That ($expected -and $expected -ieq (Get-Sha256 $zip)) "ZIP hash mismatch: $Version"
    $inspect = Join-Path $BuildRoot 'inspect'
    Expand-Archive -LiteralPath $zip -DestinationPath $inspect
    $manifest = Get-Content -LiteralPath (Join-Path $inspect 'release-manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-That ([int]$manifest.schemaVersion -eq 2 -and [string]$manifest.version -ceq $Version -and [string]$manifest.channel -ceq 'beta') "Manifest metadata mismatch: $Version"
    foreach ($relative in @('Recover-UpdateTransaction.ps1','PCRoomManager.vbs','プログラム/PCRoomManager.ps1','プログラム/Update-Application.ps1','プログラム/モジュール/PortableLayout.psm1')) {
        $entry = Get-ManifestEntry $manifest $relative
        $filePath = Join-Path $inspect ($relative.Replace('/','\'))
        Assert-That (Test-Path -LiteralPath $filePath -PathType Leaf) "Package entry missing: $relative"
        Assert-That ((Get-Sha256 $filePath) -ceq ([string]$entry.sha256).ToLowerInvariant()) "Manifest SHA-256 mismatch: $relative"
    }
    Write-Information -MessageData ("[PASS] Signed Manifest v2 package $Version") -InformationAction Continue
    return [PSCustomObject]@{ Zip=$zip; Manifest=$manifest }
}

try {
    Assert-That ($env:OS -eq 'Windows_NT') 'Windows is required.'
    Assert-That ($PSVersionTable.PSVersion.Major -eq 5 -and $PSVersionTable.PSVersion.Minor -eq 1) 'Run in Windows PowerShell 5.1.'
    Assert-That (Test-Path -LiteralPath $ps51 -PathType Leaf) 'Windows PowerShell 5.1 executable missing.'
    Assert-That (Test-Path -LiteralPath $SigningKeyPath -PathType Leaf) "Signing key missing: $SigningKeyPath"
    $branch = (& git -C $repoRoot branch --show-current).Trim()
    if ($LASTEXITCODE -ne 0 -or $branch -cne 'feature/updater-bootstrap-migration') { throw 'Wrong Git branch.' }
    & git -C $repoRoot merge-base --is-ancestor $ExpectedBaseCommit HEAD
    if ($LASTEXITCODE -ne 0) { throw 'Expected base commit is not an ancestor of HEAD.' }
    $trackedStatus = @(& git -C $repoRoot status --porcelain --untracked-files=no)
    $unexpectedTracked = @($trackedStatus | Where-Object { $_ -ne ' M tests/Invoke-PortableGuiStartupAcceptance.ps1' })
    if ($LASTEXITCODE -ne 0 -or $unexpectedTracked.Count -gt 0) { throw ('Unexpected tracked working-tree changes exist: ' + ($unexpectedTracked -join ', ')) }
    $allowedUntrackedDirectories = @('バックアップ/','ログ/','利用者データ/','状態/','プログラム/リソース/','更新データ/','説明書/')
    $gitInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $gitInfo.FileName = (Get-Command git.exe -ErrorAction Stop).Source
    $gitInfo.Arguments = '-C "' + $repoRoot.Replace('"','\\"') + '" -c core.quotepath=false ls-files --others --exclude-standard --directory'
    $gitInfo.UseShellExecute = $false
    $gitInfo.RedirectStandardOutput = $true
    $gitInfo.RedirectStandardError = $true
    $gitInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $gitInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $gitProcess = [System.Diagnostics.Process]::Start($gitInfo)
    $untrackedOutput = $gitProcess.StandardOutput.ReadToEnd()
    $gitError = $gitProcess.StandardError.ReadToEnd()
    $gitProcess.WaitForExit()
    if ($gitProcess.ExitCode -ne 0) { throw ('Could not inspect untracked files: ' + $gitError) }
    $untracked = @($untrackedOutput -split '\r?\n' | Where-Object { $_.Length -gt 0 })
    $unexpectedUntracked = @($untracked | Where-Object { $_ -notin $allowedUntrackedDirectories })
    if ($unexpectedUntracked.Count -gt 0) {
        throw ('Unexpected untracked files exist: ' + ($unexpectedUntracked -join ', '))
    }

    $python = Get-Command python.exe -ErrorAction SilentlyContinue
    Assert-That ($null -ne $python) 'Python 3 python.exe must be available on PATH.'
    $pyVersion = (& $python.Source --version 2>&1 | Out-String).Trim()
    Assert-That ($pyVersion -match '^Python 3\.') "Python 3 required; found: $pyVersion"

    $probe = [System.Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,$mockPort)
    try { $probe.Start() } catch { throw ('127.0.0.1:' + $mockPort + ' is already occupied; no existing process will be stopped.') } finally { try { $probe.Stop() } catch { Write-Verbose ("Port probe cleanup failed: " + $_.Exception.Message) } }

    [void](New-Item -ItemType Directory -Path $workspace,$mockData,$runtimeRoot -Force)
    Write-Information -MessageData ("[INFO] Isolated workspace: $workspace") -InformationAction Continue
    $base = New-IsolatedBuild '0.0.10' (Join-Path $workspace 'build-0.0.10')
    $update = New-IsolatedBuild '0.0.11' (Join-Path $workspace 'build-0.0.11')
    $updateZipName = Split-Path -Leaf $update.Zip
    Copy-Item -LiteralPath $update.Zip -Destination (Join-Path $mockData $updateZipName)
    Copy-Item -LiteralPath ($update.Zip + '.sha256') -Destination (Join-Path $mockData ($updateZipName + '.sha256'))
    Copy-Item -LiteralPath $base.Zip -Destination (Join-Path $runtimeRoot 'initial-package.zip')
    Expand-Archive -LiteralPath (Join-Path $runtimeRoot 'initial-package.zip') -DestinationPath $runtimeRoot

    $userData = Join-Path $runtimeRoot '利用者データ'
    $logs = Join-Path $runtimeRoot 'ログ'
    [void](New-Item -ItemType Directory -Path $userData,$logs -Force)
    [IO.File]::WriteAllText((Join-Path $userData 'PC一覧.json'),'[]',[Text.UTF8Encoding]::new($true))
    [IO.File]::WriteAllText((Join-Path $userData '受け入れ試験センチネル.txt'),'USER-DATA-PRESERVATION-CHECK',[Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $logs '受け入れ試験センチネル.txt'),'LOG-PRESERVATION-CHECK',[Text.UTF8Encoding]::new($false))
    $userHash = Get-Sha256 (Join-Path $userData '受け入れ試験センチネル.txt')
    $logHash = Get-Sha256 (Join-Path $logs '受け入れ試験センチネル.txt')

    $serverText = [IO.File]::ReadAllText((Join-Path $repoRoot 'tests\mock-release\server.py'),[Text.Encoding]::UTF8)
    if ([regex]::Matches($serverText,'(?m)^HOST = "0\.0\.0\.0"\r?$').Count -ne 1) { throw 'Mock server bind declaration changed; refusing to run.' }
    $serverText = [regex]::Replace($serverText,'(?m)^HOST = "0\.0\.0\.0"\r?$','HOST = "127.0.0.1"')
    $serverPath = Join-Path $workspace 'server.py'
    [IO.File]::WriteAllText($serverPath,$serverText,[Text.UTF8Encoding]::new($false))

    foreach ($name in $envNames) { $oldEnvironment[$name] = [Environment]::GetEnvironmentVariable($name,'Process') }
    $env:MOCK_DATA_DIR = $mockData
    $env:MOCK_VERSION = '0.0.11'
    $env:MOCK_RELEASE_VERSIONS = '0.0.11'
    $env:MOCK_SCENARIO = 'normal'
    $env:MOCK_PORT = [string]$mockPort
    $serverProcess = Start-Process -FilePath $python.Source -ArgumentList ('"' + $serverPath + '"') -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $workspace 'server.stdout.log') -RedirectStandardError (Join-Path $workspace 'server.stderr.log')
    $healthy = $false
    for ($i=0; $i -lt 30; $i++) {
        Start-Sleep -Milliseconds 500
        try {
            $health = Invoke-RestMethod -Uri ('http://127.0.0.1:' + $mockPort + '/healthz') -TimeoutSec 2
            if ($health.status -eq 'ok' -and $health.scenario -eq 'normal' -and @($health.release_versions) -contains '0.0.11') { $healthy = $true; break }
        } catch { Write-Verbose ("Transient check failed: " + $_.Exception.Message) }
        $serverProcess.Refresh()
        if ($serverProcess.HasExited) { break }
    }
    Assert-That $healthy 'Loopback mock server failed to start; inspect server.stdout.log and server.stderr.log.'
    $releases = Invoke-RestMethod -Uri $apiUrl -TimeoutSec 5
    Assert-That (@($releases | Where-Object { $_.tag_name -ceq 'v0.0.11' }).Count -eq 1) 'Mock Releases API did not return v0.0.11.'

    $appPath = Join-Path $runtimeRoot 'プログラム\PCRoomManager.ps1'
    $initialManifest = Get-Content -LiteralPath (Join-Path $runtimeRoot 'release-manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $initialEntry = Get-ManifestEntry $initialManifest 'プログラム/PCRoomManager.ps1'
    Assert-That ((Get-Sha256 $appPath) -ceq ([string]$initialEntry.sha256).ToLowerInvariant()) 'Initial app hash does not match its signed manifest.'

    Write-Information -MessageData ('更新確認ダイアログで「はい」を選択してください。更新後アプリの完了通知を閉じ、アプリを通常終了してください。') -InformationAction Continue
    Write-Information -MessageData ('PC一覧は空のテストデータです。リモートPC操作は実行されません。') -InformationAction Continue
    $appProcess = Start-Process -FilePath $ps51 -ArgumentList @('-NoLogo','-NoProfile','-STA','-ExecutionPolicy','Bypass','-File',('"' + $appPath + '"')) -WorkingDirectory $runtimeRoot -PassThru
    $initialId = [int]$appProcess.Id
    $started = $false
    $startupLimit = (Get-Date).AddSeconds(45)
    while ((Get-Date) -lt $startupLimit) {
        if (@(Get-AppProcessInfo $appPath | Where-Object { [int]$_.ProcessId -eq $initialId }).Count -gt 0) { $started = $true; break }
        $appProcess.Refresh()
        if ($appProcess.HasExited) { break }
        Start-Sleep -Milliseconds 500
    }
    Assert-That $started 'Initial GUI process failed to stay open.'

    $exitLimit = (Get-Date).AddSeconds($UpdateTimeoutSeconds)
    $exited = $false
    while ((Get-Date) -lt $exitLimit) {
        $appProcess.Refresh()
        if ($appProcess.HasExited) { $exited = $true; break }
        Start-Sleep -Milliseconds 500
    }
    Assert-That $exited 'Initial app did not exit. Confirm the update in the GUI; declining it will time out.'

    $restartLimit = (Get-Date).AddSeconds(90)
    $newProcess = $null
    while ((Get-Date) -lt $restartLimit) {
        $newProcess = Get-AppProcessInfo $appPath | Where-Object { [int]$_.ProcessId -ne $initialId } | Select-Object -First 1
        if ($newProcess) { break }
        Start-Sleep -Milliseconds 500
    }
    Assert-That ($null -ne $newProcess) 'Updated app restart was not detected.'
    $updatedHash = $null
    foreach ($relative in @('Recover-UpdateTransaction.ps1','PCRoomManager.vbs','プログラム/PCRoomManager.ps1','プログラム/Update-Application.ps1','プログラム/モジュール/PortableLayout.psm1')) {
        $entry = Get-ManifestEntry $update.Manifest $relative
        $installedPath = Join-Path $runtimeRoot ($relative.Replace('/','\'))
        Assert-That (Test-Path -LiteralPath $installedPath -PathType Leaf) "Updated managed file missing: $relative"
        $installedHash = Get-Sha256 $installedPath
        Assert-That ($installedHash -ceq ([string]$entry.sha256).ToLowerInvariant()) "Installed file hash mismatch: $relative"
        if ($relative -ceq 'プログラム/PCRoomManager.ps1') { $updatedHash = $installedHash }
    }
    Write-Information -MessageData ('[PASS] All managed files replaced from signed package; app restarted.') -InformationAction Continue

    [void](Read-Host '更新完了通知を閉じ、更新後アプリを通常終了したらEnter')
    Assert-That (@(Get-AppProcessInfo $appPath).Count -eq 0) 'The isolated test app is still running.'
    Assert-That ((Get-Sha256 (Join-Path $userData '受け入れ試験センチネル.txt')) -ceq $userHash) 'User-data sentinel changed.'
    Assert-That ((Get-Sha256 (Join-Path $logs '受け入れ試験センチネル.txt')) -ceq $logHash) 'Log sentinel changed.'
    $appLog = Join-Path $logs 'PCRoomManager.log'
    Assert-That (Test-Path -LiteralPath $appLog -PathType Leaf) 'Updater/application log was not created.'
    Assert-That ([IO.File]::ReadAllText($appLog,[Text.Encoding]::UTF8).Contains('Portable update completed')) 'Updater completion record missing.'
    $backupRoot = Join-Path $runtimeRoot 'バックアップ\更新前'
    $backups = @()
    if (Test-Path -LiteralPath $backupRoot -PathType Container) { $backups = @(Get-ChildItem -LiteralPath $backupRoot -Directory) }
    Assert-That ($backups.Count -gt 0) 'Update backup directory was not created.'

    $reportPath = Join-Path $workspace 'acceptance-result.txt'
    $report = @(
        'PCRoomManager portable GUI update acceptance: PASS',
        ('Workspace: ' + $workspace),
        ('Base commit: ' + $ExpectedBaseCommit),
        'Initial version: 0.0.10',
        'Updated version: 0.0.11',
        ('Updated app SHA-256: ' + $updatedHash),
        'Signed Manifest v2 replacement: verified',
        'New app process after updater handoff: detected',
        'Updater completion log: verified',
        'Update backup generation: verified',
        'User-data and log sentinels: preserved',
        'Remote PC operations: not performed'
    )
    [IO.File]::WriteAllLines($reportPath,$report,[Text.UTF8Encoding]::new($true))
    Get-Content -LiteralPath $reportPath
    $passed = $true
}
catch {
    Write-Information -MessageData (("[FAIL] " + $_.Exception.Message)) -InformationAction Continue
    Write-Information -MessageData (("Workspace retained: " + $workspace)) -InformationAction Continue
    throw
}
finally {
    if ($serverProcess) {
        try { $serverProcess.Refresh(); if (-not $serverProcess.HasExited) { Stop-Process -Id $serverProcess.Id -ErrorAction Stop } }
        catch { Write-Warning ("Could not stop the test-owned mock server: " + $_.Exception.Message) }
    }
    foreach ($name in $envNames) {
        if ($oldEnvironment.ContainsKey($name)) { [Environment]::SetEnvironmentVariable($name,$oldEnvironment[$name],'Process') }
    }
    if (-not $passed) { Write-Warning 'Isolated workspace and logs were retained for diagnosis.' }
}