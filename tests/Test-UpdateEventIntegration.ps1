#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$appPath = Join-Path (Split-Path -Parent $PSScriptRoot) "PCRoomManager.ps1"
if (-not (Test-Path -LiteralPath $appPath -PathType Leaf)) {
    throw "PCRoomManager.ps1 が見つかりません: $appPath"
}

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($appPath,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    throw "PCRoomManager.ps1 のParserエラー: $($parseErrors[0].Message)"
}

foreach ($functionName in @(
    "Invoke-ReleaseUpdateCheckCompletion",
    "Invoke-ReleaseUpdateDownloadCompletion",
    "Invoke-UpdateHandoff"
)) {
    $nodes = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq $functionName
    },$true))
    if ($nodes.Count -ne 1) {
        throw "$functionName を一意に取得できません: $($nodes.Count) 件"
    }
    . ([scriptblock]::Create($nodes[0].Extent.Text))
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-Event-Test-" + [guid]::NewGuid().ToString("N"))
[void][IO.Directory]::CreateDirectory($testRoot)
$script:passed = 0
$script:failed = 0

function Write-TestResult {
    param([string]$Name,[bool]$Success,[string]$Detail)
    if ($Success) {
        $script:passed++
        Write-Output ("[PASS] {0}: {1}" -f $Name,$Detail)
    } else {
        $script:failed++
        Write-Output ("[FAIL] {0}: {1}" -f $Name,$Detail)
    }
}

[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='テスト専用の一時ディレクトリとfixtureファイルを生成します。')]
function New-UpdateFixture {
    param([string]$Name)
    $root = Join-Path $testRoot $Name
    [void][IO.Directory]::CreateDirectory($root)
    $paths = @{
        TempRoot = $root
        PowerShellPath = Join-Path $root "powershell.exe"
        UpdaterPath = Join-Path $root "Update-Application.ps1"
        TargetScriptPath = Join-Path $root "PCRoomManager.ps1"
        ArchivePath = Join-Path $root "package.zip"
    }
    foreach ($path in @($paths.PowerShellPath,$paths.UpdaterPath,$paths.TargetScriptPath,$paths.ArchivePath)) {
        [IO.File]::WriteAllText($path,"isolated test fixture")
    }
    return $paths
}

[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='テスト専用のコールバック状態オブジェクトを初期化します。')]
function New-CallbackState {
    return @{
        Approve = $true
        ConfirmCount = 0
        DownloadCount = 0
        StartCount = 0
        CloseCount = 0
        StopCount = 0
        CloseAllowed = $true
        FailStart = $false
        StartedPath = $null
        ArgumentLine = $null
        StoppedProcessId = 0
        Messages = New-Object System.Collections.ArrayList
        Logs = New-Object System.Collections.ArrayList
        LastRelease = $null
    }
}

[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='実処理を行わないテスト用コールバックを生成します。')]
function New-CheckCallback {
    param([hashtable]$State)
    $captured = $State
    $confirm = {
        param($release)
        $captured.ConfirmCount++
        $captured.LastRelease = $release
        return [bool]$captured.Approve
    }.GetNewClosure()
    $download = {
        param($release)
        $captured.DownloadCount++
        $captured.LastRelease = $release
    }.GetNewClosure()
    $log = {
        param($message,$level)
        [void]$captured.Logs.Add(("{0}:{1}" -f $level,$message))
    }.GetNewClosure()
    $show = {
        param($message,$title,$icon)
        [void]$captured.Messages.Add(("{0}:{1}:{2}" -f $title,$icon,$message))
    }.GetNewClosure()
    return @{
        ConfirmUpdate = $confirm
        StartDownload = $download
        WriteLog = $log
        ShowMessage = $show
    }
}

[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='実Updaterを起動せず、更新開始・終了処理を模擬するテスト用コールバックを生成します。')]
function New-DownloadCallback {
    param([hashtable]$State,[bool]$FailStart = $false,[bool]$CloseAllowed = $true)
    $captured = $State
    $captured.FailStart = $FailStart
    $captured.CloseAllowed = $CloseAllowed
    $start = {
        param($filePath,$argumentLine)
        $captured.StartCount++
        $captured.StartedPath = $filePath
        $captured.ArgumentLine = $argumentLine
        if ($captured.FailStart) { throw "simulated updater start failure" }
        return [pscustomobject]@{ Id = 4321 }
    }.GetNewClosure()
    $close = {
        $captured.CloseCount++
        return [bool]$captured.CloseAllowed
    }.GetNewClosure()
    $stop = {
        param($process)
        $captured.StopCount++
        $captured.StoppedProcessId = $process.Id
    }.GetNewClosure()
    $log = {
        param($message,$level)
        [void]$captured.Logs.Add(("{0}:{1}" -f $level,$message))
    }.GetNewClosure()
    $show = {
        param($message,$title,$icon)
        [void]$captured.Messages.Add(("{0}:{1}:{2}" -f $title,$icon,$message))
    }.GetNewClosure()
    return @{
        StartProcess = $start
        CloseApplication = $close
        StopProcess = $stop
        WriteLog = $log
        ShowMessage = $show
    }
}

try {
    # 更新あり -> 承認 -> ダウンロード完了 -> Updater起動要求までを連続して検証する。
    $fixture = New-UpdateFixture -Name "success"
    $state = New-CallbackState
    $checkCallbacks = New-CheckCallback -State $state
    $release = @{
        Available = $true
        Current = "1.0.0"
        Version = "1.1.0"
        Body = "isolated integration test"
        HttpStatusCode = 200
    }
    $checkStatus = Invoke-ReleaseUpdateCheckCompletion -Result $release -ConfirmUpdate $checkCallbacks.ConfirmUpdate -StartDownload $checkCallbacks.StartDownload -WriteLog $checkCallbacks.WriteLog -ShowMessage $checkCallbacks.ShowMessage
    $downloadResult = @{
        Success = $true
        TempRoot = $fixture.TempRoot
        ZipPath = $fixture.ArchivePath
        UpdaterPath = $fixture.UpdaterPath
        Version = "1.1.0"
    }
    $downloadCallbacks = New-DownloadCallback -State $state
    $downloadStatus = Invoke-ReleaseUpdateDownloadCompletion -Result $downloadResult -PowerShellPath $fixture.PowerShellPath -TargetScriptPath $fixture.TargetScriptPath -ParentProcessId 1234 -StartProcess $downloadCallbacks.StartProcess -CloseApplication $downloadCallbacks.CloseApplication -StopProcess $downloadCallbacks.StopProcess -WriteLog $downloadCallbacks.WriteLog -ShowMessage $downloadCallbacks.ShowMessage
    $success = ($checkStatus -eq "DownloadStarted" -and $downloadStatus -eq "HandoffStarted" -and
        $state.ConfirmCount -eq 1 -and $state.DownloadCount -eq 1 -and
        $state.StartCount -eq 1 -and $state.CloseCount -eq 1 -and $state.StopCount -eq 0 -and
        $state.StartedPath -eq $fixture.PowerShellPath -and
        $state.ArgumentLine.Contains($fixture.ArchivePath) -and
        (Test-Path -LiteralPath $fixture.TempRoot -PathType Container))
    Write-TestResult -Name "approved-full-flow" -Success $success -Detail "更新承認・ダウンロード結果・Updater起動要求・フォーム終了要求を連続確認（実Updater起動なし）"

    # ユーザーが更新確認をキャンセルした場合、ダウンロードを開始しない。
    $state = New-CallbackState
    $state.Approve = $false
    $callbacks = New-CheckCallback -State $state
    $status = Invoke-ReleaseUpdateCheckCompletion -Result $release -ConfirmUpdate $callbacks.ConfirmUpdate -StartDownload $callbacks.StartDownload -WriteLog $callbacks.WriteLog -ShowMessage $callbacks.ShowMessage
    $cancelLogged = @($state.Logs | Where-Object { $_ -match "ユーザーが更新を拒否しました" }).Count -eq 1
    Write-TestResult -Name "user-cancel" -Success ($status -eq "Cancelled" -and $state.ConfirmCount -eq 1 -and $state.DownloadCount -eq 0 -and $cancelLogged) -Detail "キャンセルをログ記録し、ダウンロードを開始しない"

    # 更新なし・更新確認エラーでは承認やダウンロードを開始しない。
    foreach ($mode in @("no-update","check-failed")) {
        $state = New-CallbackState
        $callbacks = New-CheckCallback -State $state
        $result = if ($mode -eq "no-update") {
            @{ Available=$false; Version="1.0.0"; HttpStatusCode=200 }
        } else {
            @{ Available=$false; Error="simulated API failure"; Stage="APIへの接続"; HttpStatusCode=500 }
        }
        $status = Invoke-ReleaseUpdateCheckCompletion -Result $result -ConfirmUpdate $callbacks.ConfirmUpdate -StartDownload $callbacks.StartDownload -WriteLog $callbacks.WriteLog -ShowMessage $callbacks.ShowMessage
        $expectedStatus = if ($mode -eq "no-update") { "NoUpdate" } else { "CheckFailed" }
        $ok = ($status -eq $expectedStatus -and $state.ConfirmCount -eq 0 -and $state.DownloadCount -eq 0)
        Write-TestResult -Name $mode -Success $ok -Detail "承認・ダウンロードを開始せず安全に終了"
    }

    # 更新承認後に操作中／編集モードを検出した場合、ダウンロードを開始しない。
    foreach ($mode in @("action-running","edit-mode")) {
        $state = New-CallbackState
        $callbacks = New-CheckCallback -State $state
        $parameters = @{
            Result = $release
            ConfirmUpdate = $callbacks.ConfirmUpdate
            StartDownload = $callbacks.StartDownload
            WriteLog = $callbacks.WriteLog
            ShowMessage = $callbacks.ShowMessage
        }
        if ($mode -eq "action-running") { $parameters.ActionRunning = $true }
        else { $parameters.EditMode = $true }
        $status = Invoke-ReleaseUpdateCheckCompletion @parameters
        $ok = ($status -eq "Blocked" -and $state.DownloadCount -eq 0 -and $state.Messages.Count -eq 1)
        Write-TestResult -Name $mode -Success $ok -Detail "承認後の状態確認でダウンロードを抑止"
    }

    # ダウンロード失敗・終了中は一時フォルダーを削除し、Updaterを起動しない。
    foreach ($mode in @("download-failed","app-closing")) {
        $fixture = New-UpdateFixture -Name $mode
        $state = New-CallbackState
        $callbacks = New-DownloadCallback -State $state
        $result = if ($mode -eq "download-failed") {
            @{ Success=$false; TempRoot=$fixture.TempRoot; Error="simulated download failure" }
        } else {
            @{ Success=$true; TempRoot=$fixture.TempRoot; ZipPath=$fixture.ArchivePath; UpdaterPath=$fixture.UpdaterPath; Version="1.1.0" }
        }
        $status = Invoke-ReleaseUpdateDownloadCompletion -Result $result -AppClosing ($mode -eq "app-closing") -PowerShellPath $fixture.PowerShellPath -TargetScriptPath $fixture.TargetScriptPath -ParentProcessId 1234 -StartProcess $callbacks.StartProcess -CloseApplication $callbacks.CloseApplication -StopProcess $callbacks.StopProcess -WriteLog $callbacks.WriteLog -ShowMessage $callbacks.ShowMessage
        $ok = ($status -eq $(if ($mode -eq "app-closing") {"AppClosing"} else {"DownloadFailed"}) -and
            $state.StartCount -eq 0 -and $state.CloseCount -eq 0 -and
            -not (Test-Path -LiteralPath $fixture.TempRoot))
        Write-TestResult -Name $mode -Success $ok -Detail "Updater起動なし、一時フォルダー削除"
    }

    # ダウンロード中に操作状態へ変化した場合も、Updaterを起動しない。
    foreach ($mode in @("late-action-running","late-edit-mode")) {
        $fixture = New-UpdateFixture -Name $mode
        $state = New-CallbackState
        $callbacks = New-DownloadCallback -State $state
        $result = @{ Success=$true; TempRoot=$fixture.TempRoot; ZipPath=$fixture.ArchivePath; UpdaterPath=$fixture.UpdaterPath; Version="1.1.0" }
        $parameters = @{
            Result = $result
            PowerShellPath = $fixture.PowerShellPath
            TargetScriptPath = $fixture.TargetScriptPath
            ParentProcessId = 1234
            StartProcess = $callbacks.StartProcess
            CloseApplication = $callbacks.CloseApplication
            StopProcess = $callbacks.StopProcess
            WriteLog = $callbacks.WriteLog
            ShowMessage = $callbacks.ShowMessage
        }
        if ($mode -eq "late-action-running") { $parameters.ActionRunning = $true }
        else { $parameters.EditMode = $true }
        $status = Invoke-ReleaseUpdateDownloadCompletion @parameters
        $ok = ($status -eq "Blocked" -and $state.StartCount -eq 0 -and $state.CloseCount -eq 0 -and
            -not (Test-Path -LiteralPath $fixture.TempRoot))
        Write-TestResult -Name $mode -Success $ok -Detail "ダウンロード後の状態再確認で引き継ぎを抑止"
    }

    # Updater起動失敗時はアプリを閉じず、一時フォルダーを削除する。
    $fixture = New-UpdateFixture -Name "updater-start-failure"
    $state = New-CallbackState
    $callbacks = New-DownloadCallback -State $state -FailStart $true
    $result = @{ Success=$true; TempRoot=$fixture.TempRoot; ZipPath=$fixture.ArchivePath; UpdaterPath=$fixture.UpdaterPath; Version="1.1.0" }
    $status = Invoke-ReleaseUpdateDownloadCompletion -Result $result -PowerShellPath $fixture.PowerShellPath -TargetScriptPath $fixture.TargetScriptPath -ParentProcessId 1234 -StartProcess $callbacks.StartProcess -CloseApplication $callbacks.CloseApplication -StopProcess $callbacks.StopProcess -WriteLog $callbacks.WriteLog -ShowMessage $callbacks.ShowMessage
    $ok = ($status -eq "HandoffFailed" -and $state.StartCount -eq 1 -and $state.CloseCount -eq 0 -and $state.StopCount -eq 0 -and -not (Test-Path -LiteralPath $fixture.TempRoot))
    Write-TestResult -Name "updater-start-failure" -Success $ok -Detail "起動失敗時にアプリを閉じず一時フォルダー削除"

    # フォーム終了がキャンセルされた場合、起動済みUpdaterを停止する。
    $fixture = New-UpdateFixture -Name "close-cancelled"
    $state = New-CallbackState
    $callbacks = New-DownloadCallback -State $state -CloseAllowed $false
    $result = @{ Success=$true; TempRoot=$fixture.TempRoot; ZipPath=$fixture.ArchivePath; UpdaterPath=$fixture.UpdaterPath; Version="1.1.0" }
    $status = Invoke-ReleaseUpdateDownloadCompletion -Result $result -PowerShellPath $fixture.PowerShellPath -TargetScriptPath $fixture.TargetScriptPath -ParentProcessId 1234 -StartProcess $callbacks.StartProcess -CloseApplication $callbacks.CloseApplication -StopProcess $callbacks.StopProcess -WriteLog $callbacks.WriteLog -ShowMessage $callbacks.ShowMessage
    $ok = ($status -eq "HandoffFailed" -and $state.StartCount -eq 1 -and $state.CloseCount -eq 1 -and $state.StopCount -eq 1 -and $state.StoppedProcessId -eq 4321 -and -not (Test-Path -LiteralPath $fixture.TempRoot))
    Write-TestResult -Name "close-cancelled" -Success $ok -Detail "フォーム終了失敗時にUpdater停止・一時フォルダー削除"
}
catch {
    Write-TestResult -Name "harness" -Success $false -Detail $_.Exception.Message
}
finally {
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Output ""
Write-Output ("===== 更新イベント結合テスト結果: {0} PASS / {1} FAIL =====" -f $script:passed,$script:failed)
if ($script:failed -gt 0) { throw "更新イベント結合テストに失敗しました。" }
Write-Output "[INFO] 実Updater・実アプリ置換・実アプリ終了は行っていません。"
