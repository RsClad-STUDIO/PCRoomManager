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
Write-Output "===== SignOut処理の非破壊検証 ====="
$seatActionSource = Get-SourceFunction -Ast $ast -Name "Invoke-SeatAction"
$signOutChecks = @(
    @{ Name = "SignOutが正式な操作種別として定義される"; Pattern = '\[ValidateSet\([^)]*"SignOut"[^)]*\)\]' },
    @{ Name = "SignOutは共通の実行確認対象"; Pattern = 'SignOut\s*=\s*"サインアウト"' },
    @{ Name = "前回結果不明時の高リスク操作にSignOutを含む"; Pattern = '\$highRiskActions\s*=\s*@\([^)]*"SignOut"' },
    @{ Name = "先生用PC保護の対象にSignOutを含む"; Pattern = '\$protectedActions\s*=\s*@\([^)]*"SignOut"' },
    @{ Name = "SignOut専用警告で未保存作業の消失を明示"; Pattern = '保存されていない作業は失われます' },
    @{ Name = "保護確認と専用警告は処理開始前に実施"; Pattern = '(?s)\$protectedActions.*?サインアウト確認.*?\$targets\s*=' },
    @{ Name = "実行前に対象PC情報をスナップショット化"; Pattern = '\$targets\s*=\s*@\(\$Script:SelectedSeats' },
    @{ Name = "セッション照会はquery.exeを使用"; Pattern = 'query\.exe' },
    @{ Name = "初回セッション照会に30秒のタイムアウトを設定"; Pattern = 'session /server:\$\(\$pc\.IP\).*?-TimeoutMilliseconds\s+30000' },
    @{ Name = "セッションID 0をログオフ対象から除外"; Pattern = 'Where-Object \{ \$_ -and \$_ -ne ''0'' \}' },
    @{ Name = "セッションIDを重複排除して処理"; Pattern = 'Sort-Object -Unique' },
    @{ Name = "対象セッションなしをSkippedとして扱う"; Pattern = '\$result\.Skipped\s*=\s*\$true' },
    @{ Name = "ログオフはlogoff.exeを使用"; Pattern = 'logoff\.exe' },
    @{ Name = "ログオフ1件あたり最大30秒"; Pattern = '\[Math\]::Min\(30000,\s*\$remainingMilliseconds\)' },
    @{ Name = "SignOut全体に120秒の上限"; Pattern = '120000\s*-\s*\[int\]\$signOutTimer\.ElapsedMilliseconds' },
    @{ Name = "実行後確認は最大3回"; Pattern = 'for \(\$attempt = 1; \$attempt -le 3; \$attempt\+\+\)' },
    @{ Name = "実行後のセッション照会は10秒タイムアウト"; Pattern = 'session /server:\$\(\$pc\.IP\).*?-TimeoutMilliseconds\s+10000' },
    @{ Name = "再確認の間隔は2秒"; Pattern = 'Start-Sleep -Milliseconds 2000' },
    @{ Name = "対象セッション消失をConfirmedとする"; Pattern = '\$result\.ConfirmationStatus\s*=\s*''Confirmed''' },
    @{ Name = "照会失敗・残存セッションをUnconfirmedとする"; Pattern = '\$result\.ConfirmationStatus\s*=\s*''Unconfirmed''' },
    @{ Name = "タイムアウト時は結果不明として記録"; Pattern = '\$result\.Unknown\s*=\s*\$true' }
)
foreach ($check in $signOutChecks) {
    Assert-Phase3 $check.Name ([regex]::IsMatch($seatActionSource,$check.Pattern))
}

$sessionRegexMatch = [regex]::Match($seatActionSource,"(?m)-match\s+'([^']+)'")
$sessionRegexValid = $false
if ($sessionRegexMatch.Success) {
    $sessionPattern = $sessionRegexMatch.Groups[1].Value
    $sessionRegexValid = [regex]::IsMatch("console                  user                 12  Active","$sessionPattern") -and
        [regex]::IsMatch(">rdp-tcp#4           user                 23  Active","$sessionPattern")
}
Assert-Phase3 "実装のセッションID抽出パターンが通常・選択中セッション行に一致" $sessionRegexValid

Write-Output ""

Write-Output ""
Write-Output "===== WOL / Shutdown / Restart / Message非破壊検証 ====="
$otherActionChecks = @(
    @{ Name = "WOL送信前に既存Ping状態を取得"; Pattern = 'if \(\$Action -eq ''WOL''\).*?\$wolWasOnlineBeforeSend\s*=\s*Test-RemotePing' },
    @{ Name = "WOLのMAC区切り文字を正規化"; Pattern = ([regex]::Escape('$cleanMac') + '\s*=\s*' + [regex]::Escape('$pc.MAC') + '\s*-replace\s*' + [regex]::Escape("'[-:]', ''")) },
    @{ Name = "WOLのMAC形式を12桁16進数で検証"; Pattern = ([regex]::Escape('$cleanMac.Length') + '\s*-ne\s*12.*?' + [regex]::Escape('$cleanMac') + '\s*-notmatch\s*' + [regex]::Escape("'^[0-9A-Fa-f]{12}$'")) },
    @{ Name = "WOLマジックパケット先頭にFFを6バイト設定"; Pattern = '\[byte\[\]\]\$packet\s*=\s*\(1\.\.6\s*\|\s*ForEach-Object\s*\{\s*0xFF\s*\}\)' },
    @{ Name = "WOLマジックパケットにMACを16回追加"; Pattern = 'for \(\$i\s*=\s*0;\s*\$i\s*-lt\s*16;\s*\$i\+\+\)' },
    @{ Name = "WOLはUDPブロードキャストのポート9を使用"; Pattern = '\$udp\.Connect\(\[System\.Net\.IPAddress\]::Broadcast,\s*9\)' },
    @{ Name = "WOL送信後にUDPソケットをDispose"; Pattern = '\[void\]\$udp\.Send\(\$packet,\s*\$packet\.Length\).*?finally\s*\{\s*\$udp\.Dispose\(\)\s*\}' },
    @{ Name = "送信前からOnlineのWOLはAlreadyOnlineに分類"; Pattern = 'if \(\$wolWasOnlineBeforeSend\).*?\$result\.ConfirmationStatus\s*=\s*''AlreadyOnline''' },
    @{ Name = "WOL送信後のOnline確認は90秒"; Pattern = 'Wait-RemotePingState.*?-ExpectedOnline\s+\$true\s+-TimeoutMilliseconds\s+90000' },
    @{ Name = "Shutdownはshutdown.exeの電源断引数を使用"; Pattern = '\$argList\s*=\s*''/s /m .*?/f /t 0 /c "Remote shutdown"''' },
    @{ Name = "Shutdownコマンドのタイムアウトは60秒"; Pattern = 'shutdown\.exe.*?-TimeoutMilliseconds\s+60000' },
    @{ Name = "Shutdown後のOffline確認は60秒"; Pattern = 'Wait-RemotePingState.*?-ExpectedOnline\s+\$false\s+-TimeoutMilliseconds\s+60000' },
    @{ Name = "ShutdownのPing消失を電源断そのものと誤認しない"; Pattern = '電源断そのものの確認ではありません' },
    @{ Name = "Restartはshutdown.exeの再起動引数を使用"; Pattern = '\$argList\s*=\s*''/r /m .*?/f /t 0 /c "Remote restart"''' },
    @{ Name = "Restart後にOfflineを最大60秒確認"; Pattern = 'Wait-RemotePingState.*?-ExpectedOnline\s+\$false\s+-TimeoutMilliseconds\s+60000' },
    @{ Name = "Restart後にOnline復帰を最大180秒確認"; Pattern = 'Wait-RemotePingState.*?-ExpectedOnline\s+\$true\s+-TimeoutMilliseconds\s+180000' },
    @{ Name = "Message本文をWindows引数規則で引用"; Pattern = 'ConvertTo-WindowsQuotedArgument\s+-Value\s+\$MsgText' },
    @{ Name = "Messageはmsg.exeで対象サーバーへ送信"; Pattern = '\$argList\s*=\s*''/server:\{0\} \* \{1\}''.*?\$msgExe\s*=\s*Join-Path.*?System32\\msg\.exe' },
    @{ Name = "Messageコマンドのタイムアウトは60秒"; Pattern = 'msg\.exe.*?-TimeoutMilliseconds\s+60000' },
    @{ Name = "WOL以外は事前Ping失敗時にSkipped"; Pattern = 'if \(\$Action -ne "WOL"\).*?if \(-not \$pingOk\).*?\$result\.Skipped\s*=\s*\$true' },
    @{ Name = "状態確認は連続2回の応答を既定条件とする"; Pattern = 'ConsecutiveReplies\s*=\s*2' },
    @{ Name = "Shutdown/Restartは未保存作業の消失を事前警告"; Pattern = 'if \(\$Action -eq "Shutdown" -or \$Action -eq "Restart"\).*?未保存の作業は失われる可能性があります' }
)
foreach ($check in $otherActionChecks) {
    Assert-Phase3 $check.Name ([regex]::IsMatch($seatActionSource,$check.Pattern,[System.Text.RegularExpressions.RegexOptions]::Singleline))
}


Write-Output ""
Write-Output "===== 30秒応答なし・遅延完了の非破壊検証 ====="
$appSourceText = Get-Content -LiteralPath $appPath -Raw -Encoding UTF8
Assert-Phase3 "終了待機タイマーは30秒" ([regex]::IsMatch($appSourceText,'\$Script:CloseWaitTimer\.Interval\s*=\s*30000'))
Assert-Phase3 "タイムアウト時に処理コンテキストをDetached化" ([regex]::IsMatch($appSourceText,'\$timedOutContext\.Detached\s*=\s*\$true'))
Assert-Phase3 "タイムアウト時に結果不明PCを記録" ([regex]::IsMatch($appSourceText,'Add-UnknownActionRecord\s+-Context\s+\$timedOutContext'))
Assert-Phase3 "タイムアウト時に画面側の実行状態を解除" ([regex]::IsMatch($appSourceText,'\$Script:ActiveActionContext\s*=\s*\$null[\s\S]{0,120}Reset-ActionState'))
Assert-Phase3 "切り離し後の遅延完了は通常完了コールバックを呼ばない" ([regex]::IsMatch($appSourceText,'if \(\$capturedContext\.Detached\)\s*\{\s*Resolve-UnknownActionContext[\s\S]*?return\s*\}'))

$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Add-UnknownActionRecord"))
. $functionScript
$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Resolve-UnknownActionContext"))
. $functionScript
$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Reset-ActionState"))
. $functionScript
$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Start-AsyncAction"))
. $functionScript
$script:ActionRunning = $true
Reset-ActionState
Assert-Phase3 "Reset-ActionStateはActionRunningをfalseへ戻す" (-not $script:ActionRunning)
. $functionScript

$script:UnknownActionTargets = New-Object System.Collections.ArrayList
$contextA = [pscustomobject]@{
    Id = "context-a"; Action = "Shutdown"; Detached = $true
    Targets = @([pscustomobject]@{ Name = "PC-01" })
}
$contextB = [pscustomobject]@{
    Id = "context-b"; Action = "Message"; Detached = $false
    Targets = @([pscustomobject]@{ Name = "PC-02" })
}
Add-UnknownActionRecord -Context $contextA
Add-UnknownActionRecord -Context $contextA
Assert-Phase3 "同一コンテキスト・同一PCの結果不明記録を重複登録しない" ($script:UnknownActionTargets.Count -eq 1)
Add-UnknownActionRecord -Context $contextB
Assert-Phase3 "別コンテキストの結果不明記録は独立して保持" ($script:UnknownActionTargets.Count -eq 2)
Resolve-UnknownActionContext -Context $contextA -Result $null
Assert-Phase3 "遅延結果オブジェクト未取得時は結果不明記録を維持" ($script:UnknownActionTargets.Count -eq 2)
$lateResult = [pscustomobject]@{ Unknown = @("PC-01 : delayed result unavailable") }
Resolve-UnknownActionContext -Context $contextA -Result $lateResult
$contextBRecord = @($script:UnknownActionTargets | Where-Object { $_.ContextId -eq "context-b" })
$contextARecord = @($script:UnknownActionTargets | Where-Object { $_.ContextId -eq "context-a" })
Assert-Phase3 "遅延完了時に対象コンテキストの古い記録だけを置換" ($contextBRecord.Count -eq 1 -and $contextARecord.Count -eq 1)
Assert-Phase3 "遅延完了後も結果不明の対象PCを正確に保持" ($contextARecord[0].Name -eq "PC-01" -and $contextARecord[0].Reason -eq "PC-01 : delayed result unavailable")

# Start-AsyncWorkをテストダブルに置き換え、実Runspace・Timer・ネットワークは起動しない。
function Start-AsyncWork {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='実Runspaceを起動しないテスト用スタブです。')]
    param(
        [string]$TagName,
        [scriptblock]$WorkScript,
        [object]$WorkArgs,
        [scriptblock]$OnComplete,
        [scriptblock]$OnError
    )
    # 呼び出し側との引数互換性を維持するテスト用スタブのため、未使用引数を明示的に受け取る。
    $null = $TagName
    $null = $WorkScript
    $null = $WorkArgs
    $script:CapturedAsyncComplete = $OnComplete
    $script:CapturedAsyncError = $OnError
}
function Enter-ActivePingMode {}
function Set-ConnectionStatus {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='実Runspaceを起動しないテスト用スタブです。')]
    param()
}
$script:pingTimer = $null
$script:ActionRunning = $true
$script:ActiveActionContext = [pscustomobject]@{ Id = "new-context" }
$script:NormalCallbackCalled = $false
Start-AsyncAction -WorkScript {} -WorkArgs $null -OnComplete { $script:NormalCallbackCalled = $true } -Context $contextA
& $script:CapturedAsyncComplete ([pscustomobject]@{ Unknown = @() })
Assert-Phase3 "切り離し済みジョブの遅延完了で通常コールバックを実行しない" (-not $script:NormalCallbackCalled)
Assert-Phase3 "古いジョブの遅延完了で新しい操作コンテキストを解除しない" ($script:ActiveActionContext.Id -eq "new-context")
Assert-Phase3 "古いジョブの遅延完了で新しい操作の実行状態を解除しない" ($script:ActionRunning)

$normalContext = [pscustomobject]@{
    Id = "normal-context"; Action = "Message"; Detached = $false
    Targets = @([pscustomobject]@{ Name = "PC-03" })
}
$script:ActiveActionContext = $normalContext
$script:ActionRunning = $true
$script:NormalCallbackCalled = $false
Start-AsyncAction -WorkScript {} -WorkArgs $null -OnComplete { $script:NormalCallbackCalled = $true } -Context $normalContext
& $script:CapturedAsyncComplete ([pscustomobject]@{ Unknown = @() })
Assert-Phase3 "通常完了時は結果コールバックを実行" $script:NormalCallbackCalled
Assert-Phase3 "現在のジョブ完了時は操作コンテキストを解除" ($null -eq $script:ActiveActionContext)
Assert-Phase3 "現在のジョブ完了時はActionRunningを解除" (-not $script:ActionRunning)

Write-Output ("[PASS] Phase 3ロジックテスト {0} 項目" -f $script:TestCount)
Write-Output "[INFO] 実ネットワーク、実PC操作、WinForms確認ダイアログ、実アプリ再起動は行っていません。"
")) },
    @{ Name = "WOLマジックパケット先頭にFFを6バイト設定"; Pattern = '\[byte\[\]\]\$packet\s*=\s*\(1\.\.6\s*\|\s*ForEach-Object\s*\{\s*0xFF\s*\}\)' },
    @{ Name = "WOLマジックパケットにMACを16回追加"; Pattern = 'for \(\$i\s*=\s*0;\s*\$i\s*-lt\s*16;\s*\$i\+\+\)' },
    @{ Name = "WOLはUDPブロードキャストのポート9を使用"; Pattern = '\$udp\.Connect\(\[System\.Net\.IPAddress\]::Broadcast,\s*9\)' },
    @{ Name = "WOL送信後にUDPソケットをDispose"; Pattern = '\[void\]\$udp\.Send\(\$packet,\s*\$packet\.Length\).*?finally\s*\{\s*\$udp\.Dispose\(\)\s*\}' },
    @{ Name = "送信前からOnlineのWOLはAlreadyOnlineに分類"; Pattern = 'if \(\$wolWasOnlineBeforeSend\).*?\$result\.ConfirmationStatus\s*=\s*''AlreadyOnline''' },
    @{ Name = "WOL送信後のOnline確認は90秒"; Pattern = 'Wait-RemotePingState.*?-ExpectedOnline\s+\$true\s+-TimeoutMilliseconds\s+90000' },
    @{ Name = "Shutdownはshutdown.exeの電源断引数を使用"; Pattern = '\$argList\s*=\s*''/s /m .*?/f /t 0 /c "Remote shutdown"''' },
    @{ Name = "Shutdownコマンドのタイムアウトは60秒"; Pattern = 'shutdown\.exe.*?-TimeoutMilliseconds\s+60000' },
    @{ Name = "Shutdown後のOffline確認は60秒"; Pattern = 'Wait-RemotePingState.*?-ExpectedOnline\s+\$false\s+-TimeoutMilliseconds\s+60000' },
    @{ Name = "ShutdownのPing消失を電源断そのものと誤認しない"; Pattern = '電源断そのものの確認ではありません' },
    @{ Name = "Restartはshutdown.exeの再起動引数を使用"; Pattern = '\$argList\s*=\s*''/r /m .*?/f /t 0 /c "Remote restart"''' },
    @{ Name = "Restart後にOfflineを最大60秒確認"; Pattern = 'Wait-RemotePingState.*?-ExpectedOnline\s+\$false\s+-TimeoutMilliseconds\s+60000' },
    @{ Name = "Restart後にOnline復帰を最大180秒確認"; Pattern = 'Wait-RemotePingState.*?-ExpectedOnline\s+\$true\s+-TimeoutMilliseconds\s+180000' },
    @{ Name = "Message本文をWindows引数規則で引用"; Pattern = 'ConvertTo-WindowsQuotedArgument\s+-Value\s+\$MsgText' },
    @{ Name = "Messageはmsg.exeで対象サーバーへ送信"; Pattern = '\$argList\s*=\s*''/server:\{0\} \* \{1\}''.*?\$msgExe\s*=\s*Join-Path.*?System32\\msg\.exe' },
    @{ Name = "Messageコマンドのタイムアウトは60秒"; Pattern = 'msg\.exe.*?-TimeoutMilliseconds\s+60000' },
    @{ Name = "WOL以外は事前Ping失敗時にSkipped"; Pattern = 'if \(\$Action -ne "WOL"\).*?if \(-not \$pingOk\).*?\$result\.Skipped\s*=\s*\$true' },
    @{ Name = "状態確認は連続2回の応答を既定条件とする"; Pattern = 'ConsecutiveReplies\s*=\s*2' },
    @{ Name = "Shutdown/Restartは未保存作業の消失を事前警告"; Pattern = 'if \(\$Action -eq "Shutdown" -or \$Action -eq "Restart"\).*?未保存の作業は失われる可能性があります' }
)
foreach ($check in $otherActionChecks) {
    Assert-Phase3 $check.Name ([regex]::IsMatch($seatActionSource,$check.Pattern,[System.Text.RegularExpressions.RegexOptions]::Singleline))
}


Write-Output ""
Write-Output "===== 30秒応答なし・遅延完了の非破壊検証 ====="
$appSourceText = Get-Content -LiteralPath $appPath -Raw -Encoding UTF8
Assert-Phase3 "終了待機タイマーは30秒" ([regex]::IsMatch($appSourceText,'\$Script:CloseWaitTimer\.Interval\s*=\s*30000'))
Assert-Phase3 "タイムアウト時に処理コンテキストをDetached化" ([regex]::IsMatch($appSourceText,'\$timedOutContext\.Detached\s*=\s*\$true'))
Assert-Phase3 "タイムアウト時に結果不明PCを記録" ([regex]::IsMatch($appSourceText,'Add-UnknownActionRecord\s+-Context\s+\$timedOutContext'))
Assert-Phase3 "タイムアウト時に画面側の実行状態を解除" ([regex]::IsMatch($appSourceText,'\$Script:ActiveActionContext\s*=\s*\$null[\s\S]{0,120}Reset-ActionState'))
Assert-Phase3 "切り離し後の遅延完了は通常完了コールバックを呼ばない" ([regex]::IsMatch($appSourceText,'if \(\$capturedContext\.Detached\)\s*\{\s*Resolve-UnknownActionContext[\s\S]*?return\s*\}'))

$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Add-UnknownActionRecord"))
. $functionScript
$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Resolve-UnknownActionContext"))
. $functionScript
$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Reset-ActionState"))
. $functionScript
$functionScript = [scriptblock]::Create((Get-SourceFunction -Ast $ast -Name "Start-AsyncAction"))
. $functionScript
$script:ActionRunning = $true
Reset-ActionState
Assert-Phase3 "Reset-ActionStateはActionRunningをfalseへ戻す" (-not $script:ActionRunning)
. $functionScript

$script:UnknownActionTargets = New-Object System.Collections.ArrayList
$contextA = [pscustomobject]@{
    Id = "context-a"; Action = "Shutdown"; Detached = $true
    Targets = @([pscustomobject]@{ Name = "PC-01" })
}
$contextB = [pscustomobject]@{
    Id = "context-b"; Action = "Message"; Detached = $false
    Targets = @([pscustomobject]@{ Name = "PC-02" })
}
Add-UnknownActionRecord -Context $contextA
Add-UnknownActionRecord -Context $contextA
Assert-Phase3 "同一コンテキスト・同一PCの結果不明記録を重複登録しない" ($script:UnknownActionTargets.Count -eq 1)
Add-UnknownActionRecord -Context $contextB
Assert-Phase3 "別コンテキストの結果不明記録は独立して保持" ($script:UnknownActionTargets.Count -eq 2)
Resolve-UnknownActionContext -Context $contextA -Result $null
Assert-Phase3 "遅延結果オブジェクト未取得時は結果不明記録を維持" ($script:UnknownActionTargets.Count -eq 2)
$lateResult = [pscustomobject]@{ Unknown = @("PC-01 : delayed result unavailable") }
Resolve-UnknownActionContext -Context $contextA -Result $lateResult
$contextBRecord = @($script:UnknownActionTargets | Where-Object { $_.ContextId -eq "context-b" })
$contextARecord = @($script:UnknownActionTargets | Where-Object { $_.ContextId -eq "context-a" })
Assert-Phase3 "遅延完了時に対象コンテキストの古い記録だけを置換" ($contextBRecord.Count -eq 1 -and $contextARecord.Count -eq 1)
Assert-Phase3 "遅延完了後も結果不明の対象PCを正確に保持" ($contextARecord[0].Name -eq "PC-01" -and $contextARecord[0].Reason -eq "PC-01 : delayed result unavailable")

# Start-AsyncWorkをテストダブルに置き換え、実Runspace・Timer・ネットワークは起動しない。
function Start-AsyncWork {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='実Runspaceを起動しないテスト用スタブです。')]
    param(
        [string]$TagName,
        [scriptblock]$WorkScript,
        [object]$WorkArgs,
        [scriptblock]$OnComplete,
        [scriptblock]$OnError
    )
    # 呼び出し側との引数互換性を維持するテスト用スタブのため、未使用引数を明示的に受け取る。
    $null = $TagName
    $null = $WorkScript
    $null = $WorkArgs
    $script:CapturedAsyncComplete = $OnComplete
    $script:CapturedAsyncError = $OnError
}
function Enter-ActivePingMode {}
function Set-ConnectionStatus {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='実Runspaceを起動しないテスト用スタブです。')]
    param()
}
$script:pingTimer = $null
$script:ActionRunning = $true
$script:ActiveActionContext = [pscustomobject]@{ Id = "new-context" }
$script:NormalCallbackCalled = $false
Start-AsyncAction -WorkScript {} -WorkArgs $null -OnComplete { $script:NormalCallbackCalled = $true } -Context $contextA
& $script:CapturedAsyncComplete ([pscustomobject]@{ Unknown = @() })
Assert-Phase3 "切り離し済みジョブの遅延完了で通常コールバックを実行しない" (-not $script:NormalCallbackCalled)
Assert-Phase3 "古いジョブの遅延完了で新しい操作コンテキストを解除しない" ($script:ActiveActionContext.Id -eq "new-context")
Assert-Phase3 "古いジョブの遅延完了で新しい操作の実行状態を解除しない" ($script:ActionRunning)

$normalContext = [pscustomobject]@{
    Id = "normal-context"; Action = "Message"; Detached = $false
    Targets = @([pscustomobject]@{ Name = "PC-03" })
}
$script:ActiveActionContext = $normalContext
$script:ActionRunning = $true
$script:NormalCallbackCalled = $false
Start-AsyncAction -WorkScript {} -WorkArgs $null -OnComplete { $script:NormalCallbackCalled = $true } -Context $normalContext
& $script:CapturedAsyncComplete ([pscustomobject]@{ Unknown = @() })
Assert-Phase3 "通常完了時は結果コールバックを実行" $script:NormalCallbackCalled
Assert-Phase3 "現在のジョブ完了時は操作コンテキストを解除" ($null -eq $script:ActiveActionContext)
Assert-Phase3 "現在のジョブ完了時はActionRunningを解除" (-not $script:ActionRunning)

Write-Output ("[PASS] Phase 3ロジックテスト {0} 項目" -f $script:TestCount)
Write-Output "[INFO] 実ネットワーク、実PC操作、WinForms確認ダイアログ、実アプリ再起動は行っていません。"
