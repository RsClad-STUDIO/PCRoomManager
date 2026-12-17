[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$appPath = Join-Path $repoRoot "PCRoomManager.ps1"
if (-not (Test-Path -LiteralPath $appPath -PathType Leaf)) {
    throw "PCRoomManager.ps1 が見つかりません: $appPath"
}

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($appPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    throw "PCRoomManager.ps1 のParserエラー: $($parseErrors[0].Message)"
}

$functionNodes = @($ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -eq "Invoke-UpdateHandoff"
}, $true))
if ($functionNodes.Count -ne 1) {
    throw "Invoke-UpdateHandoffを一意に取得できません: $($functionNodes.Count) 件"
}
. ([scriptblock]::Create($functionNodes[0].Extent.Text))

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Handoff-Test-" + [guid]::NewGuid().ToString("N"))
$passed = 0
$failed = 0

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

function New-HandoffFixture {
    [OutputType([System.Collections.Hashtable])]
    [CmdletBinding(SupportsShouldProcess=$true)]
    param([string]$Name)
    $root = Join-Path $testRoot $Name
    if (-not $PSCmdlet.ShouldProcess($root, 'Create isolated test fixture')) {
        throw "テストfixtureの作成がキャンセルされました: $root"
    }
    [void](New-Item -ItemType Directory -Path $root -Force)
    $paths = @{
        TempRoot = $root
        PowerShellPath = (Join-Path $root "powershell.exe")
        UpdaterPath = (Join-Path $root "Update-Application.ps1")
        TargetScriptPath = (Join-Path $root "PCRoomManager.ps1")
        ArchivePath = (Join-Path $root "package.zip")
    }
    foreach ($path in @($paths.PowerShellPath,$paths.UpdaterPath,$paths.TargetScriptPath,$paths.ArchivePath)) {
        [IO.File]::WriteAllText($path,"test")
    }
    return $paths
}

function Get-HandoffState {
    return @{
        StartCount = 0
        CloseCount = 0
        StopCount = 0
        CloseAllowed = $true
        FailStart = $false
        StartedPath = $null
        ArgumentLine = $null
        StoppedProcessId = 0
    }
}

function Get-HandoffParameterSet {
    param([hashtable]$Fixture,[hashtable]$State)
    $stateForCallbacks = $State
    if ($null -eq $stateForCallbacks) { throw 'Stateが指定されていません。' }
    return @{
        PowerShellPath = $Fixture.PowerShellPath
        UpdaterPath = $Fixture.UpdaterPath
        TargetScriptPath = $Fixture.TargetScriptPath
        ArchivePath = $Fixture.ArchivePath
        ExpectedVersion = "1.2.3"
        ParentProcessId = 1234
        TempRoot = $Fixture.TempRoot
        StartProcess = {
            param($filePath,$argumentLine)
            $stateForCallbacks.StartCount++
            $stateForCallbacks.StartedPath = $filePath
            $stateForCallbacks.ArgumentLine = $argumentLine
            if ($stateForCallbacks.FailStart) { throw "simulated start failure" }
            return [pscustomobject]@{ Id = 4321 }
        }.GetNewClosure()
        CloseApplication = {
            $stateForCallbacks.CloseCount++
            return [bool]$State.CloseAllowed
        }.GetNewClosure()
        StopProcess = {
            param($process)
            $stateForCallbacks.StopCount++
            $stateForCallbacks.StoppedProcessId = $process.Id
        }.GetNewClosure()
    }
}

try {
    [void](New-Item -ItemType Directory -Path $testRoot -Force)

    # 実アプリと同じ共有参照型状態をFormClosingとGetNewClosure()で共有し、
    # Timer Tickから終了コールバックを実行してShowDialogの終了まで検証する。
    Add-Type -AssemblyName System.Windows.Forms
    $modalState = @{ Allowed=$false; CallbackResult=$false; VisibleAfterDialog=$true; IsDisposedAfterDialog=$false }
    $appClosingState = $modalState
    $modalForm = New-Object System.Windows.Forms.Form
    $modalForm.Add_FormClosing({
        param($formSender,$formEventArgs)
        $null = $formSender
        if (-not $formEventArgs.Cancel) { $appClosingState.Allowed = $true }
    }.GetNewClosure())
    $closeApplication = {
        $modalForm.Close()
        return [bool]$appClosingState.Allowed
    }.GetNewClosure()
    $modalTimer = New-Object System.Windows.Forms.Timer
    $modalTimer.Interval = 100
    $modalTimer.Add_Tick({
        $modalTimer.Stop()
        $modalState.CallbackResult = [bool](& $closeApplication)
    }.GetNewClosure())
    $modalForm.Add_Shown({ $modalTimer.Start() })
    [void]$modalForm.ShowDialog()
    $modalState.VisibleAfterDialog = [bool]$modalForm.Visible
    $modalState.IsDisposedAfterDialog = [bool]$modalForm.IsDisposed
    $modalTimer.Dispose()
    $appSource = Get-Content -LiteralPath $appPath -Raw
    $productionWiringPresent = (
        $appSource.Contains('$appClosingState = $Script:AppClosingState') -and
        $appSource.Contains('return [bool]$appClosingState.Allowed') -and
        $appSource.Contains('$Script:AppClosingState.Allowed = $true')
    )
    $modalCloseAccepted = ($modalState.CallbackResult -and -not $modalState.VisibleAfterDialog -and $productionWiringPresent)
    Write-TestResult -Name "modal-form-close" -Success $modalCloseAccepted -Detail ("終了コールバック={0}, FormClosing許可={1}, ShowDialog終了後Visible={2}, IsDisposed={3}, 本体配線={4}" -f $modalState.CallbackResult,$modalState.Allowed,$modalState.VisibleAfterDialog,$modalState.IsDisposedAfterDialog,$productionWiringPresent)
    if (-not $modalCloseAccepted) { throw "共有状態を使った終了コールバックまたはShowDialog終了を確認できません。" }

    # 操作中はUpdaterを起動せず、検証済みパッケージを破棄する。
    $fixture = New-HandoffFixture -Name "action-running"
    $state = Get-HandoffState
    $parameters = Get-HandoffParameterSet -Fixture $fixture -State $state
    $parameters.ActionRunning = $true
    $result = Invoke-UpdateHandoff @parameters
    $ok = ($result.Blocked -and -not $result.Started -and $State.StartCount -eq 0 -and $State.CloseCount -eq 0 -and -not (Test-Path -LiteralPath $fixture.TempRoot))
    Write-TestResult -Name "action-running" -Success $ok -Detail "Updater起動なし、アプリ終了なし、一時フォルダー削除"

    # 編集モード中も同様に起動を抑止する。
    $fixture = New-HandoffFixture -Name "edit-mode"
    $state = Get-HandoffState
    $parameters = Get-HandoffParameterSet -Fixture $fixture -State $state
    $parameters.EditMode = $true
    $result = Invoke-UpdateHandoff @parameters
    $ok = ($result.Blocked -and -not $result.Started -and $State.StartCount -eq 0 -and $State.CloseCount -eq 0 -and -not (Test-Path -LiteralPath $fixture.TempRoot))
    Write-TestResult -Name "edit-mode" -Success $ok -Detail "Updater起動なし、アプリ終了なし、一時フォルダー削除"

    # 承認済み経路は、検証済みファイルのパスと引数を渡してからアプリを閉じる。
    $fixture = New-HandoffFixture -Name "success"
    $state = Get-HandoffState
    $parameters = Get-HandoffParameterSet -Fixture $fixture -State $state
    $result = Invoke-UpdateHandoff @parameters
    $expectedArgs = @(
        '-STA',
        ('-File "{0}"' -f $fixture.UpdaterPath),
        ('-TargetScriptPath "{0}"' -f $fixture.TargetScriptPath),
        ('-ArchivePath "{0}"' -f $fixture.ArchivePath),
        '-ExpectedVersion "1.2.3"',
        '-ParentProcessId 1234'
    )
    $argsMatch = $true
    foreach ($expectedArg in $expectedArgs) {
        if (-not $State.ArgumentLine.Contains($expectedArg)) { $argsMatch = $false }
    }
    $ok = ($result.Started -and -not $result.Blocked -and $result.ProcessId -eq 4321 -and
        $State.StartCount -eq 1 -and $State.StartedPath -eq $fixture.PowerShellPath -and
        $State.CloseCount -eq 1 -and $State.StopCount -eq 0 -and $argsMatch -and
        (Test-Path -LiteralPath $fixture.TempRoot -PathType Container))
    Write-TestResult -Name "approved-handoff" -Success $ok -Detail "Updater引数・検証済みパッケージパス・起動後のアプリ終了を確認"

    # プロセス起動に失敗した場合、アプリは閉じず一時フォルダーを削除する。
    $fixture = New-HandoffFixture -Name "start-failure"
    $state = Get-HandoffState
    $State.FailStart = $true
    $parameters = Get-HandoffParameterSet -Fixture $fixture -State $state
    $threw = $false
    try { $null = Invoke-UpdateHandoff @parameters } catch { $threw = $true }
    $ok = ($threw -and $State.StartCount -eq 1 -and $State.CloseCount -eq 0 -and $State.StopCount -eq 0 -and -not (Test-Path -LiteralPath $fixture.TempRoot))
    Write-TestResult -Name "start-failure" -Success $ok -Detail "アプリを閉じず、Updater起動失敗時の一時フォルダー削除"

    # FormClosing等でアプリ終了がキャンセルされた場合、Updaterを停止して一時ファイルを破棄する。
    $fixture = New-HandoffFixture -Name "close-cancelled"
    $state = Get-HandoffState
    $State.CloseAllowed = $false
    $parameters = Get-HandoffParameterSet -Fixture $fixture -State $state
    $threw = $false
    try { $null = Invoke-UpdateHandoff @parameters } catch { $threw = $true }
    $ok = ($threw -and $State.StartCount -eq 1 -and $State.CloseCount -eq 1 -and
        $State.StopCount -eq 1 -and $State.StoppedProcessId -eq 4321 -and
        -not (Test-Path -LiteralPath $fixture.TempRoot))
    Write-TestResult -Name "close-cancelled" -Success $ok -Detail "起動済みUpdater停止、アプリ終了失敗時の一時フォルダー削除"

    # 必須ファイルが欠けている場合は起動せず、安全に後始末する。
    $fixture = New-HandoffFixture -Name "missing-archive"
    Remove-Item -LiteralPath $fixture.ArchivePath -Force
    $state = Get-HandoffState
    $parameters = Get-HandoffParameterSet -Fixture $fixture -State $state
    $threw = $false
    try { $null = Invoke-UpdateHandoff @parameters } catch { $threw = $true }
    $ok = ($threw -and $State.StartCount -eq 0 -and $State.CloseCount -eq 0 -and -not (Test-Path -LiteralPath $fixture.TempRoot))
    Write-TestResult -Name "missing-archive" -Success $ok -Detail "必須ファイル欠落時は起動せず、一時フォルダー削除"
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
Write-Output ("===== UI→Updater引き継ぎ隔離テスト結果: {0} PASS / {1} FAIL =====" -f $passed,$failed)
if ($failed -gt 0) { throw "UI→Updater引き継ぎ隔離テストに失敗しました。" }
Write-Output "[INFO] Start-Processはテスト用コールバックで置き換えました。実Updater・実アプリは起動していません。"
