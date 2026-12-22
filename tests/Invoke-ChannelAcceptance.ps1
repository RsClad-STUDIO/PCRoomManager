#requires -Version 5.1
<#
.SYNOPSIS
    PCRoomManager の Beta / Stable 更新チャネルを隔離Runtimeで連続受け入れテストします。
.DESCRIPTION
    Synthetic 0.0.4 Beta -> 0.0.5 Beta -> 0.0.6 Beta -> 0.0.7 Stable。
    0.0.4 is built from the current source; it is not the historical 0.0.4 release.
    既存Runtime、既存dist、既存Dockerコンテナ／イメージは削除しません。
.NOTES
    Windows PowerShell 5.1 / PowerShell 7で実行可能。パッケージビルドにはWindows PowerShell 5.1、Docker Desktopが必要です。
    初期Workspaceは Initialize-ChannelAcceptanceWorkspace.ps1 で新規生成します。
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Interactive acceptance-test console output intentionally uses host colors.')]
[CmdletBinding()]
param(
    [string]$WorkspacePath = (Join-Path $env:LOCALAPPDATA 'PCRoomManager-ChannelTest-Synthetic-20261222'),
    [string]$SigningKeyPath = (Join-Path $HOME 'Documents\PCRoomManagerSigning\private-key.xml'),
    [ValidateSet('0.0.4','0.0.6')][string]$ResumeFrom = '0.0.4'
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$runId = Get-Date -Format 'yyyyMMdd-HHmmss'
$sourceRoot = Join-Path $WorkspacePath 'source'
$runtimeRoot = Join-Path $WorkspacePath 'runtime\PCRoomManager-0.0.4'
$appPath = Join-Path $runtimeRoot 'PCRoomManager.ps1'
$updaterPath = Join-Path $runtimeRoot 'Update-Application.ps1'
$manifestPath = Join-Path $runtimeRoot 'release-manifest.json'
$baselineRecordPath = Join-Path $WorkspacePath 'SyntheticBaseline.json'
$initialBackup = Join-Path $WorkspacePath "PCRoomManager-0.0.4-original-$runId.ps1"
$buildRoot = Join-Path $WorkspacePath "test-build-$runId"
$distPath = Join-Path $buildRoot 'dist'
$composePath = Join-Path $sourceRoot 'tests\mock-release\compose.yaml'
$overridePath = Join-Path $WorkspacePath "compose.channel-test-$runId.override.yaml"
$project = "pcrm-channel-test-$runId"
$container = "pcrm-mock-release-$runId"
$logPath = Join-Path (Split-Path -Parent $runtimeRoot) 'Logs\PCRoomManager.log'
$ps51 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$newApi = 'http://127.0.0.1:8080/api/repos/RsClad-STUDIO/PCRoomManager/releases?per_page=20'
$composeArgs = @()
$serverStarted = $false
$oldEnv = @{}
$envNames = @('MOCK_VERSION','MOCK_RELEASE_VERSIONS','MOCK_SCENARIO','MOCK_API_DELAY_SECONDS','MOCK_ASSET_DELAY_SECONDS')
$results = [Collections.Generic.List[string]]::new()

function Get-RelativePath([string]$BasePath,[string]$TargetPath) {
    $separator = [IO.Path]::DirectorySeparatorChar
    $baseFull = [IO.Path]::GetFullPath($BasePath)
    if (-not $baseFull.EndsWith([string]$separator)) {
        $baseFull += $separator
    }

    $baseUri = New-Object -TypeName System.Uri -ArgumentList $baseFull
    $targetUri = New-Object -TypeName System.Uri -ArgumentList ([IO.Path]::GetFullPath($TargetPath))
    $relativeUri = $baseUri.MakeRelativeUri($targetUri)
    if ($relativeUri.IsAbsoluteUri) {
        throw "相対パスを計算できません: $TargetPath"
    }

    [Uri]::UnescapeDataString($relativeUri.ToString()).Replace('/',[string]$separator)
}
function Write-Phase([string]$Name) {
    Write-Host ([Environment]::NewLine + "===== $Name =====") -ForegroundColor Cyan
}
function Invoke-Docker([string[]]$ArgsList) {
    & docker @ArgsList
    if ($LASTEXITCODE -ne 0) { throw "docker command failed: $($ArgsList -join ' ')" }
}
function Get-AppVersion {
    $s = [IO.File]::ReadAllText($appPath,[Text.Encoding]::UTF8)
    $m = [regex]::Match($s,'(?m)^\s*APP_VERSION\s*=\s*"(?<v>\d+\.\d+\.\d+)"')
    if (-not $m.Success) { throw 'APP_VERSIONを取得できません。' }
    $m.Groups[1].Value
}
function Set-AppApiUrl {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([string]$Url)
    $s = [IO.File]::ReadAllText($appPath,[Text.Encoding]::UTF8)
    $p = '(?m)^(\s*RELEASE_API_URL\s*=\s*)"[^"]+"'
    if ([regex]::Matches($s,$p).Count -ne 1) { throw 'RELEASE_API_URL定義が一意ではありません。' }
    $s = [regex]::Replace($s,$p,('$1"' + $Url + '"'))
    if ($PSCmdlet.ShouldProcess($appPath, 'Update RELEASE_API_URL')) {
        [IO.File]::WriteAllText($appPath,$s,[Text.UTF8Encoding]::new($true))
    }
}
function Get-AppProcess {
    $escaped = [regex]::Escape($appPath)
    @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine -match $escaped })
}
function Read-ZipManifest([string]$Zip) {
    $z = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $e = $z.GetEntry('release-manifest.json')
        if (-not $e) { throw "manifest missing: $Zip" }
        $r = [IO.StreamReader]::new($e.Open(),[Text.Encoding]::UTF8)
        try { ConvertFrom-Json -InputObject $r.ReadToEnd() } finally { $r.Dispose() }
    } finally { $z.Dispose() }
}
function Get-ZipEntryHash([string]$Zip,[string]$EntryName) {
    $z = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $e = $z.GetEntry($EntryName)
        if (-not $e) { throw "ZIP entry missing: $EntryName ($Zip)" }
        $stream = $e.Open()
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            return ([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-','')
        } finally {
            $sha.Dispose()
            $stream.Dispose()
        }
    } finally {
        $z.Dispose()
    }
}
function Assert-RuntimeMatchesPackage([string]$Version) {
    $runtimeAppHash = (Get-FileHash -LiteralPath $appPath -Algorithm SHA256).Hash
    $runtimeUpdaterHash = (Get-FileHash -LiteralPath $updaterPath -Algorithm SHA256).Hash
    $matchingPackages = New-Object 'System.Collections.Generic.List[string]'
    $buildDirectories = @(Get-ChildItem -LiteralPath $WorkspacePath -Directory -Filter 'test-build-*' -ErrorAction Stop)

    foreach ($directory in $buildDirectories) {
        $zip = Join-Path $directory.FullName ("dist\PCRoomManager-v{0}.zip" -f $Version)
        $checksum = "$zip.sha256"
        if (-not (Test-Path -LiteralPath $zip -PathType Leaf) -or
            -not (Test-Path -LiteralPath $checksum -PathType Leaf)) { continue }

        $expectedZipHash = [regex]::Match([IO.File]::ReadAllText($checksum).Trim(),'^[A-Fa-f0-9]{64}').Value
        if (-not $expectedZipHash) { continue }
        $actualZipHash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
        if ($actualZipHash -ine $expectedZipHash) { continue }

        $packageManifest = Read-ZipManifest -Zip $zip
        if ([string]$packageManifest.version -cne $Version) { continue }

        $packageAppHash = Get-ZipEntryHash -Zip $zip -EntryName 'PCRoomManager.ps1'
        $packageUpdaterHash = Get-ZipEntryHash -Zip $zip -EntryName 'Update-Application.ps1'
        if ($packageAppHash -ine [string]$packageManifest.appSha256 -or
            $packageUpdaterHash -ine [string]$packageManifest.updaterSha256) { continue }

        if ($runtimeAppHash -ieq $packageAppHash -and
            $runtimeUpdaterHash -ieq $packageUpdaterHash) {
            $matchingPackages.Add($zip)
        }
    }

    if ($matchingPackages.Count -eq 0) {
        throw "Runtime $Version does not match any checksum-valid package and its embedded manifest."
    }
    Write-Host ("[PASS] Runtime {0} matches package manifest and payload: {1}" -f $Version,($matchingPackages -join '; '))
}
function Assert-Package([string]$Version,[string]$Channel) {
    $zip = Join-Path $distPath "PCRoomManager-v$Version.zip"
    $sum = "$zip.sha256"
    if (-not (Test-Path -LiteralPath $zip -PathType Leaf) -or -not (Test-Path -LiteralPath $sum -PathType Leaf)) {
        throw "package missing: $zip"
    }
    $expected = [regex]::Match([IO.File]::ReadAllText($sum).Trim(),'^[A-Fa-f0-9]{64}').Value
    $actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    if (-not $expected -or $actual -ine $expected) { throw "package SHA-256 mismatch: $zip" }
    $m = Read-ZipManifest $zip
    if ([string]$m.version -cne $Version -or [string]$m.channel -cne $Channel.ToLowerInvariant()) {
        throw "package manifest mismatch: $zip"
    }
    Write-Host "[PASS] $Version / $Channel / SHA-256"
}
function New-TestPackageSet {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([string]$SigningKeyPath)
    if (-not (Test-Path -LiteralPath $sourceRoot -PathType Container)) { throw "source folder missing: $sourceRoot" }
    if (-not (Test-Path -LiteralPath $SigningKeyPath -PathType Leaf)) { throw "signing key missing: $SigningKeyPath" }
    if (-not (Test-Path -LiteralPath $ps51 -PathType Leaf)) { throw 'Windows PowerShell 5.1がありません。' }
    if (Test-Path -LiteralPath $buildRoot) { throw "build folder already exists: $buildRoot" }
    if (-not $PSCmdlet.ShouldProcess($buildRoot, 'Create test build packages')) { return }
    New-Item -ItemType Directory -Path $buildRoot | Out-Null
    foreach ($n in @('PCRoomManager.ps1','Update-Application.ps1','Build-Release.ps1')) {
        $src = Join-Path $sourceRoot $n
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw "source missing: $src" }
        Copy-Item -LiteralPath $src -Destination (Join-Path $buildRoot $n)
    }
    $app = Join-Path $buildRoot 'PCRoomManager.ps1'
    $s = [IO.File]::ReadAllText($app,[Text.Encoding]::UTF8)
    $p = '(?m)^(\s*RELEASE_API_URL\s*=\s*)"[^"]+"'
    if ([regex]::Matches($s,$p).Count -ne 1) { throw 'test build API URL definition is not unique.' }
    $s = [regex]::Replace($s,$p,('$1"' + $newApi + '"'))
    [IO.File]::WriteAllText($app,$s,[Text.UTF8Encoding]::new($true))
    $builder = Join-Path $buildRoot 'Build-Release.ps1'
    foreach ($r in @(
        @{Version='0.0.5';Channel='Beta'},
        @{Version='0.0.6';Channel='Beta'},
        @{Version='0.0.7';Channel='Stable'}
    )) {
        $argumentLine = @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $builder + '"'),
            '-Version',$r.Version,'-SigningKeyPath',('"' + $SigningKeyPath + '"'),'-Channel',$r.Channel) -join ' '
        $proc = Start-Process -FilePath $ps51 -ArgumentList $argumentLine -Wait -PassThru -NoNewWindow
        if ($proc.ExitCode -ne 0) { throw "Build-Release failed: $($r.Version), exit=$($proc.ExitCode)" }
    }
    Assert-Package -Version '0.0.5' -Channel 'Beta'
    Assert-Package -Version '0.0.6' -Channel 'Beta'
    Assert-Package -Version '0.0.7' -Channel 'Stable'
}
function Start-MockServer {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([string[]]$Versions,[string]$Fallback)
    if (-not $PSCmdlet.ShouldProcess('Dedicated mock-release container', 'Start Docker Compose mock server')) { return }
    $env:MOCK_VERSION = $Fallback
    $env:MOCK_RELEASE_VERSIONS = $Versions -join ','
    $env:MOCK_SCENARIO = 'normal'
    $env:MOCK_API_DELAY_SECONDS = '0'
    $env:MOCK_ASSET_DELAY_SECONDS = '0'
    $script:serverStarted = $true
    Invoke-Docker ($script:composeArgs + @('up','-d','--build','--force-recreate'))
    for ($i=0; $i -lt 40; $i++) {
        try {
            if ((Invoke-RestMethod -Uri 'http://127.0.0.1:8080/healthz' -TimeoutSec 3).status -eq 'ok') {
                Write-Host "[PASS] mock server: $($Versions -join ', ')"
                return
            }
        } catch { Start-Sleep -Seconds 1 }
    }
    throw 'mock server health check timed out.'
}
function Get-ReleaseAsset($Release,[string]$Version) {
    $name = "PCRoomManager-v$Version.zip"
    $z = @($Release.assets | Where-Object { $_.name -ceq $name })
    $h = @($Release.assets | Where-Object { $_.name -ceq "$name.sha256" })
    if ($z.Count -ne 1 -or $h.Count -ne 1) { throw "release assets are not unique: $name" }
    $zu = "http://127.0.0.1:8080/assets/$name"
    if ($z[0].browser_download_url -cne $zu -or $h[0].browser_download_url -cne "$zu.sha256") {
        throw "asset URL is outside the local allowlist: $name"
    }
    $tmp = Join-Path $WorkspacePath ".preflight-$runId-$Version.zip"
    try {
        Invoke-WebRequest -Uri $zu -OutFile $tmp -TimeoutSec 30
        Invoke-WebRequest -Uri "$zu.sha256" -OutFile "$tmp.sha256" -TimeoutSec 15
        $e = [regex]::Match([IO.File]::ReadAllText("$tmp.sha256").Trim(),'^[A-Fa-f0-9]{64}').Value
        $a = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash
        if (-not $e -or $e -ine $a) { throw "downloaded asset hash mismatch: $name" }
        Write-Host "[PASS] asset GET + SHA-256: $name"
    } finally {
        Remove-Item -LiteralPath $tmp,"$tmp.sha256" -Force -ErrorAction SilentlyContinue
    }
}
function Assert-BetaSelection([object[]]$Releases,[string]$Current,[string]$Expected) {
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($appPath,[ref]$tokens,[ref]$errors)
    if ($errors.Count) { throw "app parser error: $($errors[0].Message)" }
    $nodes = @($ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Select-UpdateRelease'},$true))
    if ($nodes.Count -ne 1) { throw 'Select-UpdateRelease function not found uniquely.' }
    . ([scriptblock]::Create($nodes[0].Extent.Text))
    $sel = Select-UpdateRelease -Releases @($Releases) -Channel beta -CurrentVersion $Current
    $actualVersion = '<not available>'
    if ($null -ne $sel -and $sel -is [System.Collections.IDictionary] -and $sel.Contains('Version')) {
        $actualVersion = [string]$sel['Version']
    }
    if ($null -eq $sel -or -not $sel.Available -or $actualVersion -cne $Expected) {
        $releaseSummary = @($Releases | ForEach-Object {
            $assetNames = @($_.assets | ForEach-Object { [string]$_.name }) -join ','
            ('tag={0}; draft={1}; prerelease={2}; assets=[{3}]' -f $_.tag_name,$_.draft,$_.prerelease,$assetNames)
        }) -join ' | '
        $resultKeys = if ($sel -is [System.Collections.IDictionary]) { @($sel.Keys) -join ',' } else { '<null-or-non-dictionary>' }
        $availableText = if ($null -ne $sel -and $sel -is [System.Collections.IDictionary] -and $sel.Contains('Available')) { [string]$sel['Available'] } else { '<unknown>' }
        throw "Beta selection mismatch: expected $Expected, actual $actualVersion, available=$availableText, resultKeys=[$resultKeys], releases=[$releaseSummary]"
    }
    Write-Host "[PASS] Beta selection $Current -> $Expected"
}
function Invoke-Phase([string]$From,[string]$To,[string[]]$Versions) {
    Write-Phase "$From -> $To"
    Start-MockServer -Versions $Versions -Fallback $To
    $list = @(Invoke-RestMethod -Uri $newApi -TimeoutSec 10)
    $target = @($list | Where-Object { $_.tag_name -ceq "v$To" })
    if ($target.Count -ne 1) { throw "release missing from list: v$To" }
    Get-ReleaseAsset -Release $target[0] -Version $To
    Assert-BetaSelection -Releases $list -Current $From -Expected $To
    Set-AppApiUrl -Url $newApi
    if ((Get-AppVersion) -cne $From) { throw "runtime version mismatch before update: expected $From" }
    $baseline = if (Test-Path -LiteralPath $logPath) { [IO.File]::ReadAllText($logPath,[Text.Encoding]::UTF8).Length } else { 0 }
    $launchArgs = @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',('"' + $appPath + '"'))
    Write-Host '更新確認ダイアログで「はい」を選択してください。' -ForegroundColor Yellow
    Start-Process -FilePath $ps51 -ArgumentList $launchArgs | Out-Null
    [void](Read-Host "更新後アプリが再起動し、$To になったらEnter")
    if ((Get-AppVersion) -cne $To) { throw "updated app version mismatch: expected $To" }
    if (-not (Test-Path -LiteralPath $logPath -PathType Leaf)) { throw 'Updater log missing.' }
    $log = [IO.File]::ReadAllText($logPath,[Text.Encoding]::UTF8)
    $newLog = if ($log.Length -gt $baseline) { $log.Substring([int]$baseline) } else { '' }
    foreach ($s in @('Manifest signature and application/Updater SHA-256 validation passed.','Secure staging directory selected:','Update completed successfully.')) {
        if (-not $newLog.Contains($s)) { throw "Updater success log missing: $s" }
    }
    Write-Host '[PASS] replacement + signature/hash + staging + updater completion log'
    [void](Read-Host '完了通知を確認し、更新後アプリを終了してからEnter')
    while (@(Get-AppProcess).Count -gt 0) { [void](Read-Host 'アプリを終了してからEnter') }
    $prev = "$appPath.previous"
    if (-not (Test-Path -LiteralPath $prev -PathType Leaf)) { throw 'previous-version backup missing.' }
    $saved = "$prev.$From"
    if (Test-Path -LiteralPath $saved) { throw "backup destination exists: $saved" }
    Move-Item -LiteralPath $prev -Destination $saved
    $results.Add("[PASS] $From -> $To (multi-release API)")
}

try {
    Write-Phase 'Preflight'
    if (-not (Test-Path -LiteralPath $WorkspacePath -PathType Container)) { throw "workspace missing: $WorkspacePath" }
    foreach ($p in @($appPath,$updaterPath,$manifestPath,$baselineRecordPath,$composePath)) {
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "required file missing: $p" }
    }
    if ((Get-AppVersion) -cne $ResumeFrom -or (Test-Path -LiteralPath "$appPath.previous") -or @(Get-AppProcess).Count) {
        throw "Runtime is not a clean $ResumeFrom test instance, or it is currently running."
    }
    $m = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($ResumeFrom -eq '0.0.4') {
        if ([string]$m.version -cne $ResumeFrom -or
            (Get-FileHash -LiteralPath $appPath -Algorithm SHA256).Hash -ine [string]$m.appSha256 -or
            (Get-FileHash -LiteralPath $updaterPath -Algorithm SHA256).Hash -ine [string]$m.updaterSha256) {
            throw "Initial Runtime $ResumeFrom files do not match the installed baseline manifest."
        }
        $baselineRecord = Get-Content -LiteralPath $baselineRecordPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$baselineRecord.baselineType -cne 'synthetic-current-source' -or
            [string]$baselineRecord.version -cne '0.0.4' -or
            [string]$baselineRecord.channel -cne 'beta' -or
            [string]$baselineRecord.releaseApiUrl -cne $newApi -or
            [string]$m.channel -cne 'beta' -or
            [string]$baselineRecord.appSha256 -ine [string]$m.appSha256 -or
            [string]$baselineRecord.updaterSha256 -ine [string]$m.updaterSha256) {
            throw 'Initial synthetic 0.0.4 Beta files do not match their baseline record and manifest.'
        }
        if (Test-Path -LiteralPath $initialBackup) { throw "backup already exists: $initialBackup" }
        Copy-Item -LiteralPath $appPath -Destination $initialBackup
        if ((Get-FileHash -LiteralPath $initialBackup -Algorithm SHA256).Hash -ine [string]$m.appSha256) { throw 'initial app backup hash mismatch.' }
    } else {
        # The updater replaces only PCRoomManager.ps1. The installation manifest
        # intentionally remains the original 0.0.4 baseline; validate resumed
        # runtimes against their checksum-valid build package instead.
        Assert-RuntimeMatchesPackage -Version $ResumeFrom
        foreach ($priorVersion in @('0.0.4','0.0.5')) {
            if (-not (Test-Path -LiteralPath "$appPath.previous.$priorVersion" -PathType Leaf)) {
                throw "Required preserved backup is missing: $appPath.previous.$priorVersion"
            }
        }
        Write-Host "[INFO] Resuming from existing runtime $ResumeFrom; prior runtime and backups are preserved."
    }

    $pc = Join-Path $runtimeRoot 'pc_list.json'
    if (Test-Path -LiteralPath $pc) {
        $pcJson = Get-Content -LiteralPath $pc -Raw -Encoding UTF8
        if ($pcJson -notmatch '^\s*\[') {
            throw 'pc_list.json must contain a JSON array; aborting.'
        }
        # Windows PowerShell 5.1 unwraps an empty JSON array to $null through
        # ConvertFrom-Json. Recognize [] explicitly before counting entries.
        if ($pcJson -notmatch '^\s*\[\s*\]\s*
    $cfg = Join-Path $runtimeRoot 'config.json'
    if (Test-Path -LiteralPath $cfg) {
        $c = Get-Content -LiteralPath $cfg -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $c.TeacherPCs -and @($c.TeacherPCs).Count) { throw 'config.json has TeacherPCs; aborting.' }
    } else {
        [IO.File]::WriteAllText($cfg,(ConvertTo-Json ([ordered]@{ProtectEnabled=$true;TeacherPCs=@();WindowWidth=1100;WindowHeight=780}) -Depth 3),[Text.UTF8Encoding]::new($true))
    }
    foreach ($n in $envNames) { $oldEnv[$n] = [Environment]::GetEnvironmentVariable($n,'Process') }
    if (Get-NetTCPConnection -LocalPort 8080 -State Listen -ErrorAction SilentlyContinue) { throw 'TCP 8080 is already in use; existing service will not be stopped.' }

    New-TestPackageSet -SigningKeyPath $SigningKeyPath
    $relativeDist = (Get-RelativePath -BasePath (Split-Path -Parent $composePath) -TargetPath $distPath).Replace('\','/')
    $override = @"
services:
  mock-release:
    container_name: $container
    volumes:
      - "${relativeDist}:/data:ro"
"@
    [IO.File]::WriteAllText($overridePath,$override,[Text.UTF8Encoding]::new($false))
    $composeArgs = @('compose','--project-name',$project,'--file',$composePath,'--file',$overridePath)

    if ($ResumeFrom -eq '0.0.4') {
        Invoke-Phase -From '0.0.4' -To '0.0.5' -Versions @('0.0.5')
        Invoke-Phase -From '0.0.5' -To '0.0.6' -Versions @('0.0.6')
    }
    Invoke-Phase -From '0.0.6' -To '0.0.7' -Versions @('0.0.6','0.0.7')
    $results.Add('[INFO] Final 0.0.7 runtime retains its test-only loopback API URL so its signed app hash remains intact.')
    $report = @("PCRoomManager channel acceptance",$runId,$WorkspacePath,$buildRoot,'') + $results.ToArray()
    $reportPath = Join-Path $WorkspacePath "ChannelAcceptance-$runId.txt"
    [IO.File]::WriteAllText($reportPath,($report -join [Environment]::NewLine),[Text.UTF8Encoding]::new($true))
    Write-Phase 'All phases completed'
    Get-Content -LiteralPath $reportPath
    Write-Host "Report: $reportPath" -ForegroundColor Green
} catch {
    Write-Host "[FAIL] $($_.Exception.Message)" -ForegroundColor Red
    throw
} finally {
    if ($serverStarted -and $composeArgs.Count) {
        try { Invoke-Docker ($composeArgs + @('stop')); Write-Host '[INFO] Dedicated mock container stopped; container/image preserved.' }
        catch { Write-Warning "Mock server stop failed: $($_.Exception.Message)" }
    }
    foreach ($n in $envNames) {
        if ($oldEnv.ContainsKey($n)) { [Environment]::SetEnvironmentVariable($n,$oldEnv[$n],'Process') }
    }
}
) {
            $pcEntries = @(ConvertFrom-Json -InputObject $pcJson)
            if ($pcEntries.Count -gt 0) { throw 'pc_list.json has registered PCs; aborting.' }
        }
    } else { [IO.File]::WriteAllText($pc,'[]',[Text.UTF8Encoding]::new($true)) }
    $cfg = Join-Path $runtimeRoot 'config.json'
    if (Test-Path -LiteralPath $cfg) {
        $c = Get-Content -LiteralPath $cfg -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $c.TeacherPCs -and @($c.TeacherPCs).Count) { throw 'config.json has TeacherPCs; aborting.' }
    } else {
        [IO.File]::WriteAllText($cfg,(ConvertTo-Json ([ordered]@{ProtectEnabled=$true;TeacherPCs=@();WindowWidth=1100;WindowHeight=780}) -Depth 3),[Text.UTF8Encoding]::new($true))
    }
    foreach ($n in $envNames) { $oldEnv[$n] = [Environment]::GetEnvironmentVariable($n,'Process') }
    if (Get-NetTCPConnection -LocalPort 8080 -State Listen -ErrorAction SilentlyContinue) { throw 'TCP 8080 is already in use; existing service will not be stopped.' }

    New-TestPackageSet -SigningKeyPath $SigningKeyPath
    $relativeDist = (Get-RelativePath -BasePath (Split-Path -Parent $composePath) -TargetPath $distPath).Replace('\','/')
    $override = @"
services:
  mock-release:
    container_name: $container
    volumes:
      - "${relativeDist}:/data:ro"
"@
    [IO.File]::WriteAllText($overridePath,$override,[Text.UTF8Encoding]::new($false))
    $composeArgs = @('compose','--project-name',$project,'--file',$composePath,'--file',$overridePath)

    if ($ResumeFrom -eq '0.0.4') {
        Invoke-Phase -From '0.0.4' -To '0.0.5' -Versions @('0.0.5')
        Invoke-Phase -From '0.0.5' -To '0.0.6' -Versions @('0.0.6')
    }
    Invoke-Phase -From '0.0.6' -To '0.0.7' -Versions @('0.0.6','0.0.7')
    $results.Add('[INFO] Final 0.0.7 runtime retains its test-only loopback API URL so its signed app hash remains intact.')
    $report = @("PCRoomManager channel acceptance",$runId,$WorkspacePath,$buildRoot,'') + $results.ToArray()
    $reportPath = Join-Path $WorkspacePath "ChannelAcceptance-$runId.txt"
    [IO.File]::WriteAllText($reportPath,($report -join [Environment]::NewLine),[Text.UTF8Encoding]::new($true))
    Write-Phase 'All phases completed'
    Get-Content -LiteralPath $reportPath
    Write-Host "Report: $reportPath" -ForegroundColor Green
} catch {
    Write-Host "[FAIL] $($_.Exception.Message)" -ForegroundColor Red
    throw
} finally {
    if ($serverStarted -and $composeArgs.Count) {
        try { Invoke-Docker ($composeArgs + @('stop')); Write-Host '[INFO] Dedicated mock container stopped; container/image preserved.' }
        catch { Write-Warning "Mock server stop failed: $($_.Exception.Message)" }
    }
    foreach ($n in $envNames) {
        if ($oldEnv.ContainsKey($n)) { [Environment]::SetEnvironmentVariable($n,$oldEnv[$n],'Process') }
    }
}
