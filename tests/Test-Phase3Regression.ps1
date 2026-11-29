#requires -Version 5.1
[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"
if ($PSVersionTable.PSVersion.Major -ne 5) { throw "Windows PowerShell 5.1で実行してください。" }
$repoRoot = Split-Path -Parent $PSScriptRoot
$appPath = Join-Path $repoRoot "PCRoomManager.ps1"
if (-not (Test-Path -LiteralPath $appPath -PathType Leaf)) { throw "PCRoomManager.ps1が見つかりません: $appPath" }
function Get-SourceFunction {
    param([System.Management.Automation.Language.Ast]$Ast,[string]$Name)
    $functionMatches = @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] },$true) | Where-Object { $_.Name -eq $Name })
    if ($functionMatches.Count -ne 1) { throw "関数 $Name の定義数が不正です: $($functionMatches.Count)" }
    return $functionMatches[0].Extent.Text
}
function Assert-Phase3 {
    param([string]$Name,[bool]$Condition)
    if (-not $Condition) { throw "[FAIL] $Name" }
    $script:TestCount++
    Write-Output "[PASS] $Name"
}
function Write-Log {
    param([string]$Message,[string]$Level = "INFO")
    $null = $Message
    $null = $Level
}
$script:TestCount = 0
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($appPath,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "アプリ本体のAST解析に失敗: $($parseErrors[0].Message)" }
$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Test-IsProtectedPc"))
. $functionScript
$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Save-PcListLayout"))
. $functionScript
$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Resolve-PingDetectionResult"))
. $functionScript

Write-Output "===== 先生用PC保護判定 ====="
Assert-Phase3 "ProtectEnabled=true + TeacherPCs対象は保護" (Test-IsProtectedPc -PcName "TEACHER-01" -ProtectEnabled $true -TeacherPCs @("TEACHER-01"))
Assert-Phase3 "ProtectEnabled=false + TeacherPCs対象は保護対象外" (-not (Test-IsProtectedPc -PcName "TEACHER-01" -ProtectEnabled $false -TeacherPCs @("TEACHER-01")))
Assert-Phase3 "自PC保護はProtectEnabled=falseでも有効" (Test-IsProtectedPc -PcName "SELF-01" -ProtectEnabled $false -SelfTeacherPCs @("SELF-01"))
Assert-Phase3 "通常PCは保護対象外" (-not (Test-IsProtectedPc -PcName "NORMAL-01" -ProtectEnabled $true -TeacherPCs @("TEACHER-01") -SelfTeacherPCs @("SELF-01")))
Assert-Phase3 "自PC保護はProtectEnabled=trueでも独立して有効" (Test-IsProtectedPc -PcName "SELF-01" -ProtectEnabled $true -SelfTeacherPCs @("SELF-01"))

Write-Output ""
Write-Output "===== Ping / ARP結果分類 ====="
$reachable = [pscustomobject]@{ State = "Reachable"; LinkLayerAddress = "AA-BB-CC-DD-EE-FF" }
$stale = [pscustomobject]@{ State = "Stale"; LinkLayerAddress = "AA-BB-CC-DD-EE-FF" }
$zeroMac = [pscustomobject]@{ State = "Reachable"; LinkLayerAddress = "00-00-00-00-00-00" }
$pingResult = Resolve-PingDetectionResult -PingSucceeded $true -TimedOut $false
Assert-Phase3 "Ping成功はOnline/Ping" ($pingResult.Online -and $pingResult.Detection -eq "Ping")
$arpResult = Resolve-PingDetectionResult -PingSucceeded $false -TimedOut $false -Neighbors @($reachable)
Assert-Phase3 "Ping失敗 + Reachable有効MACはOnline/ARP" ($arpResult.Online -and $arpResult.Detection -eq "ARP")
$staleResult = Resolve-PingDetectionResult -PingSucceeded $false -TimedOut $false -Neighbors @($stale)
Assert-Phase3 "Stale近隣情報はOffline" ((-not $staleResult.Online) -and $staleResult.Detection -eq "None")
$zeroResult = Resolve-PingDetectionResult -PingSucceeded $false -TimedOut $false -Neighbors @($zeroMac)
Assert-Phase3 "ゼロMACはARP到達判定に使用しない" ((-not $zeroResult.Online) -and $zeroResult.Detection -eq "None")
$timeoutResult = Resolve-PingDetectionResult -PingSucceeded $false -TimedOut $true -Neighbors @($reachable)
Assert-Phase3 "Ping timeout時はARP情報より未確認を優先" ((-not $timeoutResult.Online) -and $timeoutResult.Detection -eq "Timeout")

Write-Output ""
Write-Output "===== 座席レイアウト保存・再読込 ====="
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Phase3Logic-" + [guid]::NewGuid().ToString("N"))
try {
    [void](New-Item -ItemType Directory -Path $testRoot -Force)
    $script:PcListPath = Join-Path $testRoot "pc_list.json"
    $script:ConfigPath = Join-Path $testRoot "config.json"
    $script:TeacherPCs = @("TEACHER-01")
    $script:WindowWidth = 1100
    $script:WindowHeight = 780
    $script:form = $null
    Assert-Phase3 "保存テストは一時データとフォーム非依存の状態で開始" ($null -eq $script:form -and $script:TeacherPCs -contains "TEACHER-01")
    $script:SeatButtons = New-Object System.Collections.ArrayList
    [ordered]@{ ProtectEnabled = $false; TeacherPCs = @($script:TeacherPCs); WindowWidth = $script:WindowWidth; WindowHeight = $script:WindowHeight } |
        ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
    # Save-PcListLayoutが参照する座席プロパティだけを持つ軽量テストダブル。
    $buttonA = [pscustomobject]@{
        Left = 20; Top = 110; Width = 100; Height = 60
        Tag = [pscustomobject]@{ Name = "NORMAL-01"; IP = "192.0.2.10"; MAC = "02-00-00-00-00-10" }
        Location = [pscustomobject]@{ X = 20; Y = 110 }
    }
    $buttonB = [pscustomobject]@{
        Left = 150; Top = 110; Width = 100; Height = 60
        Tag = [pscustomobject]@{ Name = "TEACHER-01"; IP = "192.0.2.11"; MAC = "02-00-00-00-00-11" }
        Location = [pscustomobject]@{ X = 150; Y = 110 }
    }
    [void]$script:SeatButtons.Add($buttonA)
    [void]$script:SeatButtons.Add($buttonB)
    $firstSave = Save-PcListLayout
    Assert-Phase3 "座席レイアウト保存がSuccess" ($firstSave.Status -eq "Success")
    $saved = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $script:PcListPath -Raw -Encoding UTF8)
    if ($saved -isnot [System.Array]) { $saved = @($saved) }
    $savedA = @($saved | Where-Object { $_.Name -eq "NORMAL-01" }) | Select-Object -First 1
    $savedB = @($saved | Where-Object { $_.Name -eq "TEACHER-01" }) | Select-Object -First 1
    Assert-Phase3 "2台分のPC情報がJSONへ保存される" ($saved.Count -eq 2)
    Assert-Phase3 "初期座標がJSONへ保存される" ($savedA.X -eq 20 -and $savedA.Y -eq 110 -and $savedB.X -eq 150 -and $savedB.Y -eq 110)
    $savedConfig = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-Phase3 "ProtectEnabled=falseを維持する" ($savedConfig.ProtectEnabled -eq $false)
    Assert-Phase3 "TeacherPCsを維持する" (@($savedConfig.TeacherPCs) -contains "TEACHER-01")
    $buttonA.Left = 44
    $buttonA.Top = 166
    $buttonA.Location = [pscustomobject]@{ X = 44; Y = 166 }
    $secondSave = Save-PcListLayout
    $reloaded = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $script:PcListPath -Raw -Encoding UTF8)
    if ($reloaded -isnot [System.Array]) { $reloaded = @($reloaded) }
    $reloadedA = @($reloaded | Where-Object { $_.Name -eq "NORMAL-01" }) | Select-Object -First 1
    Assert-Phase3 "座席移動後の再保存がSuccess" ($secondSave.Status -eq "Success")
    Assert-Phase3 "再読込後に変更座標が維持される" ($reloadedA.X -eq 44 -and $reloadedA.Y -eq 166)
    Assert-Phase3 "一時JSONファイルが残らない" (@(Get-ChildItem -LiteralPath $testRoot -Filter "*.tmp" -ErrorAction SilentlyContinue).Count -eq 0)
}
finally {
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue }
}
Write-Output ""
Write-Output ("[PASS] Phase 3ロジックテスト {0} 項目" -f $script:TestCount)
Write-Output "[INFO] 実ネットワーク、実PC操作、WinForms確認ダイアログ、実アプリ再起動は行っていません。"
