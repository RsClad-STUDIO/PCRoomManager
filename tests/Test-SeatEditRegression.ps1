#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
if ($PSVersionTable.PSVersion.Major -ne 5) {
    throw "Run this test with Windows PowerShell 5.1."
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$repoRoot = Split-Path -Parent $PSScriptRoot
$appPath = Join-Path $repoRoot "PCRoomManager.ps1"
if (-not (Test-Path -LiteralPath $appPath -PathType Leaf)) {
    throw "Application script not found: $appPath"
}

function Assert-SeatEdit {
    param([string]$Name, [bool]$Condition)
    if (-not $Condition) { throw "[FAIL] $Name" }
    $script:TestCount++
    Write-Output "[PASS] $Name"
}

function Get-NetIPAddress { return @() }

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $null = $Message
    $null = $Level
}

function Get-SeatButtonText {
    param([System.Windows.Forms.Button]$Button)
    return [string]$Button.Tag.Name
}

function Get-SeatTooltip {
    param([System.Windows.Forms.Button]$Button)
    return [string]$Button.Tag.Name
}

function Get-AstFunction {
    param([System.Management.Automation.Language.Ast]$Ast, [string]$Name)
    $found = @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
    }, $true))
    if ($found.Count -ne 1) { throw "Function '$Name' definition count is $($found.Count)." }
    return $found[0]
}

function Get-AstAssignmentScriptBlock {
    param([System.Management.Automation.Language.Ast]$Ast, [string]$VariableName)
    $found = @($Ast.FindAll({
        param($node)
        if ($node -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) {
            return $false
        }

        # The script-block expression may be nested inside PipelineAst and
        # CommandExpressionAst nodes, so inspect its ancestors for the assignment.
        $assignment = $node.Parent
        while ($null -ne $assignment -and
            $assignment -isnot [System.Management.Automation.Language.AssignmentStatementAst]) {
            $assignment = $assignment.Parent
        }

        if ($null -eq $assignment) { return $false }
        return $assignment.Left.Extent.Text -match ('(?i)(?:\$Script:)?{0}$' -f [regex]::Escape($VariableName))
    }, $true))
    if ($found.Count -ne 1) { throw "Script block '$VariableName' definition count is $($found.Count)." }
    return $found[0].ScriptBlock.Extent.Text
}

$script:TestCount = 0
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($appPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "Application AST parse failed: $($parseErrors[0].Message)" }
$appSource = Get-Content -LiteralPath $appPath -Raw -Encoding UTF8
$seatButtonsInitialization = [regex]::Matches($appSource, '(?m)^\$Script:SeatButtons\s*=\s*@\(\)\s*(?:#.*)?$')
$shownRegistration = [regex]::Match($appSource, '(?m)^\$form\.Add_Shown\(')
Assert-SeatEdit "SeatButtons is initialized exactly once before Form.Shown" (
    $seatButtonsInitialization.Count -eq 1 -and
    $shownRegistration.Success -and
    $seatButtonsInitialization[0].Index -lt $shownRegistration.Index
)
$selfTeacherInitialization = [regex]::Matches($appSource, '(?m)^\$Script:SelfTeacherPCs\s*=\s*@\(\)')
$importConfigCall = [regex]::Match($appSource, '(?m)^Import-Config\s+#')
Assert-SeatEdit "SelfTeacherPCs is initialized exactly once before Import-Config" (
    $selfTeacherInitialization.Count -eq 1 -and
    $importConfigCall.Success -and
    $selfTeacherInitialization[0].Index -lt $importConfigCall.Index
)
$selectedSeatsInitialization = [regex]::Matches($appSource, '(?m)^\$Script:SelectedSeats\s*=')
$unknownTargetsInitialization = [regex]::Matches($appSource, '(?m)^\$Script:UnknownActionTargets\s*=')
$appClosingInitialization = [regex]::Matches($appSource, '(?m)^\$Script:AppClosingState\s*=')
$actionRunningInitialization = [regex]::Matches($appSource, '(?m)^\$Script:ActionRunning\s*=\s*\$false\s*(?:#.*)?$')
$resetActionStateFunction = [regex]::Match($appSource, '(?m)^function Reset-ActionState\s*\{')
Assert-SeatEdit "ActionRunning is initialized exactly once before Reset-ActionState" (
    $actionRunningInitialization.Count -eq 1 -and
    $resetActionStateFunction.Success -and
    $actionRunningInitialization[0].Index -lt $resetActionStateFunction.Index
)
Assert-SeatEdit "Selection, unknown-action, and close state are initialized exactly once" (
    $selectedSeatsInitialization.Count -eq 1 -and
    $unknownTargetsInitialization.Count -eq 1 -and
    $appClosingInitialization.Count -eq 1
)

$startupStateVariables = @(
    @{ Name = "EditMode"; Pattern = '(?m)^\$Script:EditMode\s*=\s*\$false\s*(?:#.*)?

# Extract the actual event handlers and Undo function from the application source.
$dragStartText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragStart"
$dragMoveText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragMove"
$dragEndText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragEnd"
. ([scriptblock]::Create('$Script:SeatDragStart = ' + $dragStartText))
. ([scriptblock]::Create('$Script:SeatDragMove = ' + $dragMoveText))
. ([scriptblock]::Create('$Script:SeatDragEnd = ' + $dragEndText))
$undoText = (Get-AstFunction -Ast $ast -Name "Invoke-Undo").Extent.Text
. ([scriptblock]::Create($undoText))
$deleteText = (Get-AstFunction -Ast $ast -Name "Invoke-SeatDelete").Extent.Text
. ([scriptblock]::Create($deleteText))
$saveLayoutText = (Get-AstFunction -Ast $ast -Name "Save-PcListLayout").Extent.Text
. ([scriptblock]::Create($saveLayoutText))
$importPcListText = (Get-AstFunction -Ast $ast -Name "Import-PcList").Extent.Text
. ([scriptblock]::Create($importPcListText))
$importConfigText = (Get-AstFunction -Ast $ast -Name "Import-Config").Extent.Text
. ([scriptblock]::Create($importConfigText))
$convertJsonArrayText = (Get-AstFunction -Ast $ast -Name "ConvertFrom-JsonArray").Extent.Text
. ([scriptblock]::Create($convertJsonArrayText))
$newSeatText = (Get-AstFunction -Ast $ast -Name "New-SeatButton").Extent.Text
. ([scriptblock]::Create($newSeatText))

# Initialize only the constants and state required by Invoke-Undo.
$Script:CONST = @{ GRID_START_Y = 80; GRID_START_X = 20; GRID_COLS = 8; BTN_WIDTH = 100; BTN_HEIGHT = 60; SPACE_X = 18; SPACE_Y = 18; WINDOW_WIDTH = 1024; WINDOW_HEIGHT = 768 }
$Script:COLOR = @{ ONLINE = [System.Drawing.Color]::LightGreen; TEXT_NORMAL = [System.Drawing.Color]::Black; SELECTED = [System.Drawing.Color]::LightBlue; EDIT_MODE = [System.Drawing.Color]::LightGray }
$Script:UndoStack = New-Object System.Collections.Stack
$Script:SeatButtons = @()
$Script:TeacherPCs = @()
$Script:SelfTeacherPCs = @()
$Script:DragButton = $null
$Script:DragOffset = [System.Drawing.Point]::Empty
$Script:DragStartX = 0
$Script:DragStartY = 0
$Script:RightClickedBtn = $null
$Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]

$form = New-Object System.Windows.Forms.Form
$form.ClientSize = New-Object System.Drawing.Size(800, 600)

try {
    Write-Output "===== Seat drag and undo ====="
    $button = New-Object System.Windows.Forms.Button
    $button.Location = New-Object System.Drawing.Point(20, 110)
    $button.Size = New-Object System.Drawing.Size(100, 60)
    $button.Tag = @{ Name = "NORMAL-01"; X = 20; Y = 110 }
    $form.Controls.Add($button)
    $Script:SeatButtons = @($button)

    $startArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 5, 5, 0
    )
    $moveArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    $endArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    . $Script:SeatDragStart $button $startArgs
    Assert-SeatEdit "Drag start captures the selected button" ($null -ne $Script:DragButton -and $Script:DragButton -eq $button)
    Assert-SeatEdit "Drag start captures the pointer offset" ($Script:DragOffset.X -eq 5 -and $Script:DragOffset.Y -eq 5)

    . $Script:SeatDragMove $button $moveArgs
    $dragDiagnostic = "button=({0},{1}); tag=({2},{3}); dragButtonMatches={4}; formSize=({5},{6})" -f $button.Left, $button.Top, $button.Tag.X, $button.Tag.Y, ($Script:DragButton -eq $button), $form.ClientSize.Width, $form.ClientSize.Height
    Write-Output ("[INFO] Drag move result: " + $dragDiagnostic)
    Assert-SeatEdit "Drag updates the button coordinates ($dragDiagnostic)" ($button.Left -eq 50 -and $button.Top -eq 130)
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)

    . $Script:SeatDragEnd $button $endArgs
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)
    Assert-SeatEdit "Drag records one undo entry" ($Script:UndoStack.Count -eq 1)

    Invoke-Undo
    Assert-SeatEdit "Move undo restores button coordinates" ($button.Left -eq 20 -and $button.Top -eq 110)
    Assert-SeatEdit "Move undo restores Tag coordinates" ($button.Tag.X -eq 20 -and $button.Tag.Y -eq 110)
    Assert-SeatEdit "Undo entry is consumed" ($Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Delete undo and protected-seat restoration ====="
    $deletedButton = New-Object System.Windows.Forms.Button
    $deletedButton.Location = New-Object System.Drawing.Point(150, 110)
    $deletedButton.Size = New-Object System.Drawing.Size(100, 60)
    $deletedButton.Tag = @{ Name = "TEACHER-01"; X = 150; Y = 110; IsTeacher = $false }
    $Script:SeatButtons = @()
    $Script:TeacherPCs = @()
    $Script:SelfTeacherPCs = @()
    $form.Controls.Remove($deletedButton)
    $Script:UndoStack.Push([pscustomobject]@{
        Action = "Delete"
        Button = $deletedButton
        WasTeacher = $true
        WasSelf = $false
    })

    Invoke-Undo
    Assert-SeatEdit "Delete undo restores the button to the form" ($form.Controls.Contains($deletedButton))
    Assert-SeatEdit "Delete undo restores SeatButtons membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $deletedButton)
    Assert-SeatEdit "Delete undo restores teacher PC registration" ($Script:TeacherPCs -contains "TEACHER-01")
    Assert-SeatEdit "Delete undo restores the IsTeacher flag" ($deletedButton.Tag.IsTeacher -eq $true)
    Assert-SeatEdit "Delete undo reattaches drag event handlers" ($undoText -match "Add_MouseDown" -and $undoText -match "Add_MouseMove" -and $undoText -match "Add_MouseUp")

    Write-Output ""
    Write-Output "===== Delete operation safety checks (AST) ====="
    Assert-SeatEdit "Delete asks for Yes/No confirmation" ($deleteText -match 'MessageBoxButtons\]::YesNo')
    Assert-SeatEdit "Delete is cancelled unless Yes is selected" ($deleteText -match 'DialogResult\]::Yes')
    Assert-SeatEdit "Teacher and self-teacher flags are captured before deletion" ($deleteText -match '(?s)\$wasTeacher\s*=.*TeacherPCs' -and $deleteText -match '(?s)\$wasSelf\s*=.*SelfTeacherPCs')
    Assert-SeatEdit "Deletion removes the seat from the collection and form" ($deleteText -match '(?s)\$Script:SeatButtons\s*=.*Where-Object' -and $deleteText -match '\$Form\.Controls\.Remove\(\$Button\)')
    Assert-SeatEdit "Deletion stores its state in the undo stack" ($deleteText -match 'Action\s*=\s*["'']Delete["'']' -and $deleteText -match 'WasTeacher\s*=\s*\$wasTeacher' -and $deleteText -match 'WasSelf\s*=\s*\$wasSelf')
    Assert-SeatEdit "Right-click handler invokes the shared deletion routine" ($newSeatText -match 'Invoke-SeatDelete' -and $newSeatText -match 'ContextMenuStrip')

    Write-Output ""
    Write-Output "===== Right-click menu and delete confirmation (automated UI) ====="
    $Script:EditMode = $true
    $Script:TeacherPCs = @("DELETE-TEST-01")
    $Script:SelfTeacherPCs = @("DELETE-TEST-01")
    $Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
    $Script:UndoStack.Clear()
    $Script:SeatButtons = @()
    $Script:RightClickedBtn = $null
    $Script:ActiveSeatContextMenu = $null
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::No
    $Script:LastConfirmedSeatName = $null
    $Script:SeatDeleteConfirmation = {
        param([string]$SeatName)
        $script:LastConfirmedSeatName = $SeatName
        return $script:NextDeleteConfirmation
    }
    $Script:ToolTip = New-Object System.Windows.Forms.ToolTip
    $form.StartPosition = "Manual"
    $form.Location = New-Object System.Drawing.Point(-32000, -32000)
    $form.ShowInTaskbar = $false
    $form.Opacity = 0
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()

    $testSeat = New-SeatButton -Pc @{ Name = "DELETE-TEST-01"; X = 10; Y = 10; IsTeacher = $true }
    $form.Controls.Add($testSeat)
    $Script:SeatButtons = @($testSeat)
    $Script:SelectedSeats.Add($testSeat)
    $mouseDownMethod = [System.Windows.Forms.Control].GetMethod(
        "OnMouseDown",
        [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
    )
    if ($null -eq $mouseDownMethod) { throw "Could not locate Control.OnMouseDown for the UI regression test." }
    $rightClickArgs = [System.Windows.Forms.MouseEventArgs]::new(
        [System.Windows.Forms.MouseButtons]::Right, 1, 5, 5, 0
    )
    $mouseDownParameters = [object[]]::new(1)
    $mouseDownParameters[0] = $rightClickArgs

    # A right-click outside edit mode must not open a menu.
    $Script:EditMode = $false
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    Assert-SeatEdit "Right-click is ignored outside edit mode" ($null -eq $Script:ActiveSeatContextMenu)
    $Script:EditMode = $true

    # Trigger the real MouseDown handler and inspect the ContextMenuStrip it creates.
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click opens the seat context menu" ($null -ne $menu)
    $deleteMenuItem = $null
    foreach ($menuItem in $menu.Items) {
        if ($menuItem -is [System.Windows.Forms.ToolStripMenuItem] -and $menuItem.Name -eq "DeleteSeat") {
            $deleteMenuItem = $menuItem
            break
        }
    }
    if ($null -eq $deleteMenuItem) {
        $menuSummary = @($menu.Items | ForEach-Object { "{0}:{1}" -f $_.GetType().Name, $_.Text }) -join "; "
        Write-Output ("[INFO] Context menu items: {0}" -f $menuSummary)
    }
    Assert-SeatEdit "Context menu contains the delete command" ($null -ne $deleteMenuItem)

    # No: keep every collection, protection flag, selection and Undo state unchanged.
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Delete confirmation receives the target PC name" ($Script:LastConfirmedSeatName -eq "DELETE-TEST-01")
    Assert-SeatEdit "Choosing No keeps the button on the form" ($form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing No keeps seat and selection membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat -and $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing No preserves teacher protection and Undo state" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01") -and $Script:UndoStack.Count -eq 0)

    # Yes: use the same real menu click handler, then run the actual Undo function.
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::Yes
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    [System.Windows.Forms.Application]::DoEvents()
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click menu can be reopened after cancellation" ($null -ne $menu)
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Choosing Yes removes the button from the form" (-not $form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes seat and selection membership" ($Script:SeatButtons.Count -eq 0 -and -not $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes both protection registrations" (-not ($Script:TeacherPCs -contains "DELETE-TEST-01") -and -not ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Choosing Yes creates one Delete undo entry" ($Script:UndoStack.Count -eq 1 -and $Script:RightClickedBtn -eq $null)

    Invoke-Undo
    Assert-SeatEdit "Undo restores the deleted button and collection membership" ($form.Controls.Contains($testSeat) -and $Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat)
    Assert-SeatEdit "Undo restores teacher and self-teacher protection" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Undo restores IsTeacher and consumes the undo entry" ($testSeat.Tag.IsTeacher -eq $true -and $Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Seat layout persistence (isolated files) ====="
    $layoutTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("PCRoomManager-SeatLayout-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $layoutTestRoot)
    try {
        $Script:PcListPath = Join-Path $layoutTestRoot "pc_list.json"
        $Script:ConfigPath = Join-Path $layoutTestRoot "config.json"
        $Script:WindowWidth = 800
        $Script:WindowHeight = 600
        $Script:TeacherPCs = @("LAYOUT-TEACHER")
        $Script:SeatButtons = @()
        $layoutSeat = New-SeatButton -Pc @{
            Name = "LAYOUT-TEST-01"
            IP = "192.0.2.10"
            MAC = "00-11-22-33-44-55"
            X = 235
            Y = 175
            IsTeacher = $false
        }
        $layoutSeat.Location = New-Object System.Drawing.Point(235, 175)
        $form.Controls.Add($layoutSeat)
        $Script:SeatButtons = @($layoutSeat)
        [System.IO.File]::WriteAllText(
            $Script:ConfigPath,
            '{"ProtectEnabled":false,"TeacherPCs":["OLD-TEACHER"],"WindowWidth":640,"WindowHeight":480}',
            (New-Object System.Text.UTF8Encoding($true))
        )

        $layoutSaveResult = Save-PcListLayout
        Assert-SeatEdit "Layout save reports complete success" ($layoutSaveResult.Status -eq "Success" -and $layoutSaveResult.PcListSaved -and $layoutSaveResult.ConfigSaved)

        $savedPcList = @(ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:PcListPath -Raw -Encoding UTF8))
        Assert-SeatEdit "Saved layout preserves PC identity and network fields" ($savedPcList.Count -eq 1 -and $savedPcList[0].Name -eq "LAYOUT-TEST-01" -and $savedPcList[0].IP -eq "192.0.2.10" -and $savedPcList[0].MAC -eq "00-11-22-33-44-55")
        Assert-SeatEdit "Saved layout persists current X/Y coordinates" ($savedPcList[0].X -eq 235 -and $savedPcList[0].Y -eq 175)

        $savedConfig = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:ConfigPath -Raw -Encoding UTF8)
        Assert-SeatEdit "Layout save preserves existing ProtectEnabled setting" ($savedConfig.ProtectEnabled -eq $false)
        Assert-SeatEdit "Layout save updates teacher registrations and form size" (@($savedConfig.TeacherPCs).Count -eq 1 -and $savedConfig.TeacherPCs[0] -eq "LAYOUT-TEACHER" -and $savedConfig.WindowWidth -eq 800 -and $savedConfig.WindowHeight -eq 600)
        Assert-SeatEdit "Layout save leaves no temporary files behind" (@(Get-ChildItem -LiteralPath $layoutTestRoot -Filter "*.tmp" -File).Count -eq 0)

        # Reload both files through the same import functions used at application startup.
        $originalComputerName = $env:COMPUTERNAME
        try {
            $env:COMPUTERNAME = "PCRoomManager-ISOLATED-TEST"
            $Script:SelfTeacherPCs = @()
            $Script:TeacherPCs = @()
            $Script:ProtectEnabled = $true
            $Script:WindowWidth = $Script:CONST.WINDOW_WIDTH
            $Script:WindowHeight = $Script:CONST.WINDOW_HEIGHT
            Import-Config
            $reloadedSeats = Import-PcList
            Assert-SeatEdit "Reload restores the saved PC identity and network fields" ($reloadedSeats.Count -eq 1 -and $reloadedSeats[0].Name -eq "LAYOUT-TEST-01" -and $reloadedSeats[0].IP -eq "192.0.2.10" -and $reloadedSeats[0].MAC -eq "00-11-22-33-44-55")
            Assert-SeatEdit "Reload restores the saved seat coordinates" ($reloadedSeats[0].X -eq 235 -and $reloadedSeats[0].Y -eq 175)
            Assert-SeatEdit "Reload restores protection and teacher registration" ($Script:ProtectEnabled -eq $false -and $Script:TeacherPCs.Count -eq 1 -and $Script:TeacherPCs[0] -eq "LAYOUT-TEACHER")
            Assert-SeatEdit "Reload restores the saved window dimensions" ($Script:WindowWidth -eq 800 -and $Script:WindowHeight -eq 600)
        }
        finally {
            $env:COMPUTERNAME = $originalComputerName
        }
    }
    finally {
        if ($null -ne $layoutSeat -and -not $layoutSeat.IsDisposed) {
            $form.Controls.Remove($layoutSeat)
            $layoutSeat.Dispose()
        }
        if (Test-Path -LiteralPath $layoutTestRoot) {
            Remove-Item -LiteralPath $layoutTestRoot -Recurse -Force
        }
    }

    $Script:SeatDeleteConfirmation = $null
    $Script:EditMode = $false
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    Write-Output ""
    Write-Output ("[PASS] Seat edit regression checks: {0}" -f $script:TestCount)
    Write-Output "[INFO] Uses temporary WinForms controls and isolated temporary files only. No application data, network requests, or remote PC operations."
}
finally {
    if ($null -ne $Script:ActiveSeatContextMenu -and -not $Script:ActiveSeatContextMenu.IsDisposed) { $Script:ActiveSeatContextMenu.Dispose() }
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    if ($null -ne $form -and -not $form.IsDisposed) { $form.Dispose() }
    $Script:UndoStack.Clear()
}
 },
    @{ Name = "AppClosing"; Pattern = '(?m)^\$Script:AppClosing\s*=\s*\$false\s*(?:#.*)?

# Extract the actual event handlers and Undo function from the application source.
$dragStartText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragStart"
$dragMoveText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragMove"
$dragEndText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragEnd"
. ([scriptblock]::Create('$Script:SeatDragStart = ' + $dragStartText))
. ([scriptblock]::Create('$Script:SeatDragMove = ' + $dragMoveText))
. ([scriptblock]::Create('$Script:SeatDragEnd = ' + $dragEndText))
$undoText = (Get-AstFunction -Ast $ast -Name "Invoke-Undo").Extent.Text
. ([scriptblock]::Create($undoText))
$deleteText = (Get-AstFunction -Ast $ast -Name "Invoke-SeatDelete").Extent.Text
. ([scriptblock]::Create($deleteText))
$saveLayoutText = (Get-AstFunction -Ast $ast -Name "Save-PcListLayout").Extent.Text
. ([scriptblock]::Create($saveLayoutText))
$importPcListText = (Get-AstFunction -Ast $ast -Name "Import-PcList").Extent.Text
. ([scriptblock]::Create($importPcListText))
$importConfigText = (Get-AstFunction -Ast $ast -Name "Import-Config").Extent.Text
. ([scriptblock]::Create($importConfigText))
$convertJsonArrayText = (Get-AstFunction -Ast $ast -Name "ConvertFrom-JsonArray").Extent.Text
. ([scriptblock]::Create($convertJsonArrayText))
$newSeatText = (Get-AstFunction -Ast $ast -Name "New-SeatButton").Extent.Text
. ([scriptblock]::Create($newSeatText))

# Initialize only the constants and state required by Invoke-Undo.
$Script:CONST = @{ GRID_START_Y = 80; GRID_START_X = 20; GRID_COLS = 8; BTN_WIDTH = 100; BTN_HEIGHT = 60; SPACE_X = 18; SPACE_Y = 18; WINDOW_WIDTH = 1024; WINDOW_HEIGHT = 768 }
$Script:COLOR = @{ ONLINE = [System.Drawing.Color]::LightGreen; TEXT_NORMAL = [System.Drawing.Color]::Black; SELECTED = [System.Drawing.Color]::LightBlue; EDIT_MODE = [System.Drawing.Color]::LightGray }
$Script:UndoStack = New-Object System.Collections.Stack
$Script:SeatButtons = @()
$Script:TeacherPCs = @()
$Script:SelfTeacherPCs = @()
$Script:DragButton = $null
$Script:DragOffset = [System.Drawing.Point]::Empty
$Script:DragStartX = 0
$Script:DragStartY = 0
$Script:RightClickedBtn = $null
$Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]

$form = New-Object System.Windows.Forms.Form
$form.ClientSize = New-Object System.Drawing.Size(800, 600)

try {
    Write-Output "===== Seat drag and undo ====="
    $button = New-Object System.Windows.Forms.Button
    $button.Location = New-Object System.Drawing.Point(20, 110)
    $button.Size = New-Object System.Drawing.Size(100, 60)
    $button.Tag = @{ Name = "NORMAL-01"; X = 20; Y = 110 }
    $form.Controls.Add($button)
    $Script:SeatButtons = @($button)

    $startArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 5, 5, 0
    )
    $moveArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    $endArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    . $Script:SeatDragStart $button $startArgs
    Assert-SeatEdit "Drag start captures the selected button" ($null -ne $Script:DragButton -and $Script:DragButton -eq $button)
    Assert-SeatEdit "Drag start captures the pointer offset" ($Script:DragOffset.X -eq 5 -and $Script:DragOffset.Y -eq 5)

    . $Script:SeatDragMove $button $moveArgs
    $dragDiagnostic = "button=({0},{1}); tag=({2},{3}); dragButtonMatches={4}; formSize=({5},{6})" -f $button.Left, $button.Top, $button.Tag.X, $button.Tag.Y, ($Script:DragButton -eq $button), $form.ClientSize.Width, $form.ClientSize.Height
    Write-Output ("[INFO] Drag move result: " + $dragDiagnostic)
    Assert-SeatEdit "Drag updates the button coordinates ($dragDiagnostic)" ($button.Left -eq 50 -and $button.Top -eq 130)
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)

    . $Script:SeatDragEnd $button $endArgs
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)
    Assert-SeatEdit "Drag records one undo entry" ($Script:UndoStack.Count -eq 1)

    Invoke-Undo
    Assert-SeatEdit "Move undo restores button coordinates" ($button.Left -eq 20 -and $button.Top -eq 110)
    Assert-SeatEdit "Move undo restores Tag coordinates" ($button.Tag.X -eq 20 -and $button.Tag.Y -eq 110)
    Assert-SeatEdit "Undo entry is consumed" ($Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Delete undo and protected-seat restoration ====="
    $deletedButton = New-Object System.Windows.Forms.Button
    $deletedButton.Location = New-Object System.Drawing.Point(150, 110)
    $deletedButton.Size = New-Object System.Drawing.Size(100, 60)
    $deletedButton.Tag = @{ Name = "TEACHER-01"; X = 150; Y = 110; IsTeacher = $false }
    $Script:SeatButtons = @()
    $Script:TeacherPCs = @()
    $Script:SelfTeacherPCs = @()
    $form.Controls.Remove($deletedButton)
    $Script:UndoStack.Push([pscustomobject]@{
        Action = "Delete"
        Button = $deletedButton
        WasTeacher = $true
        WasSelf = $false
    })

    Invoke-Undo
    Assert-SeatEdit "Delete undo restores the button to the form" ($form.Controls.Contains($deletedButton))
    Assert-SeatEdit "Delete undo restores SeatButtons membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $deletedButton)
    Assert-SeatEdit "Delete undo restores teacher PC registration" ($Script:TeacherPCs -contains "TEACHER-01")
    Assert-SeatEdit "Delete undo restores the IsTeacher flag" ($deletedButton.Tag.IsTeacher -eq $true)
    Assert-SeatEdit "Delete undo reattaches drag event handlers" ($undoText -match "Add_MouseDown" -and $undoText -match "Add_MouseMove" -and $undoText -match "Add_MouseUp")

    Write-Output ""
    Write-Output "===== Delete operation safety checks (AST) ====="
    Assert-SeatEdit "Delete asks for Yes/No confirmation" ($deleteText -match 'MessageBoxButtons\]::YesNo')
    Assert-SeatEdit "Delete is cancelled unless Yes is selected" ($deleteText -match 'DialogResult\]::Yes')
    Assert-SeatEdit "Teacher and self-teacher flags are captured before deletion" ($deleteText -match '(?s)\$wasTeacher\s*=.*TeacherPCs' -and $deleteText -match '(?s)\$wasSelf\s*=.*SelfTeacherPCs')
    Assert-SeatEdit "Deletion removes the seat from the collection and form" ($deleteText -match '(?s)\$Script:SeatButtons\s*=.*Where-Object' -and $deleteText -match '\$Form\.Controls\.Remove\(\$Button\)')
    Assert-SeatEdit "Deletion stores its state in the undo stack" ($deleteText -match 'Action\s*=\s*["'']Delete["'']' -and $deleteText -match 'WasTeacher\s*=\s*\$wasTeacher' -and $deleteText -match 'WasSelf\s*=\s*\$wasSelf')
    Assert-SeatEdit "Right-click handler invokes the shared deletion routine" ($newSeatText -match 'Invoke-SeatDelete' -and $newSeatText -match 'ContextMenuStrip')

    Write-Output ""
    Write-Output "===== Right-click menu and delete confirmation (automated UI) ====="
    $Script:EditMode = $true
    $Script:TeacherPCs = @("DELETE-TEST-01")
    $Script:SelfTeacherPCs = @("DELETE-TEST-01")
    $Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
    $Script:UndoStack.Clear()
    $Script:SeatButtons = @()
    $Script:RightClickedBtn = $null
    $Script:ActiveSeatContextMenu = $null
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::No
    $Script:LastConfirmedSeatName = $null
    $Script:SeatDeleteConfirmation = {
        param([string]$SeatName)
        $script:LastConfirmedSeatName = $SeatName
        return $script:NextDeleteConfirmation
    }
    $Script:ToolTip = New-Object System.Windows.Forms.ToolTip
    $form.StartPosition = "Manual"
    $form.Location = New-Object System.Drawing.Point(-32000, -32000)
    $form.ShowInTaskbar = $false
    $form.Opacity = 0
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()

    $testSeat = New-SeatButton -Pc @{ Name = "DELETE-TEST-01"; X = 10; Y = 10; IsTeacher = $true }
    $form.Controls.Add($testSeat)
    $Script:SeatButtons = @($testSeat)
    $Script:SelectedSeats.Add($testSeat)
    $mouseDownMethod = [System.Windows.Forms.Control].GetMethod(
        "OnMouseDown",
        [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
    )
    if ($null -eq $mouseDownMethod) { throw "Could not locate Control.OnMouseDown for the UI regression test." }
    $rightClickArgs = [System.Windows.Forms.MouseEventArgs]::new(
        [System.Windows.Forms.MouseButtons]::Right, 1, 5, 5, 0
    )
    $mouseDownParameters = [object[]]::new(1)
    $mouseDownParameters[0] = $rightClickArgs

    # A right-click outside edit mode must not open a menu.
    $Script:EditMode = $false
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    Assert-SeatEdit "Right-click is ignored outside edit mode" ($null -eq $Script:ActiveSeatContextMenu)
    $Script:EditMode = $true

    # Trigger the real MouseDown handler and inspect the ContextMenuStrip it creates.
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click opens the seat context menu" ($null -ne $menu)
    $deleteMenuItem = $null
    foreach ($menuItem in $menu.Items) {
        if ($menuItem -is [System.Windows.Forms.ToolStripMenuItem] -and $menuItem.Name -eq "DeleteSeat") {
            $deleteMenuItem = $menuItem
            break
        }
    }
    if ($null -eq $deleteMenuItem) {
        $menuSummary = @($menu.Items | ForEach-Object { "{0}:{1}" -f $_.GetType().Name, $_.Text }) -join "; "
        Write-Output ("[INFO] Context menu items: {0}" -f $menuSummary)
    }
    Assert-SeatEdit "Context menu contains the delete command" ($null -ne $deleteMenuItem)

    # No: keep every collection, protection flag, selection and Undo state unchanged.
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Delete confirmation receives the target PC name" ($Script:LastConfirmedSeatName -eq "DELETE-TEST-01")
    Assert-SeatEdit "Choosing No keeps the button on the form" ($form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing No keeps seat and selection membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat -and $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing No preserves teacher protection and Undo state" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01") -and $Script:UndoStack.Count -eq 0)

    # Yes: use the same real menu click handler, then run the actual Undo function.
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::Yes
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    [System.Windows.Forms.Application]::DoEvents()
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click menu can be reopened after cancellation" ($null -ne $menu)
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Choosing Yes removes the button from the form" (-not $form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes seat and selection membership" ($Script:SeatButtons.Count -eq 0 -and -not $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes both protection registrations" (-not ($Script:TeacherPCs -contains "DELETE-TEST-01") -and -not ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Choosing Yes creates one Delete undo entry" ($Script:UndoStack.Count -eq 1 -and $Script:RightClickedBtn -eq $null)

    Invoke-Undo
    Assert-SeatEdit "Undo restores the deleted button and collection membership" ($form.Controls.Contains($testSeat) -and $Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat)
    Assert-SeatEdit "Undo restores teacher and self-teacher protection" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Undo restores IsTeacher and consumes the undo entry" ($testSeat.Tag.IsTeacher -eq $true -and $Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Seat layout persistence (isolated files) ====="
    $layoutTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("PCRoomManager-SeatLayout-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $layoutTestRoot)
    try {
        $Script:PcListPath = Join-Path $layoutTestRoot "pc_list.json"
        $Script:ConfigPath = Join-Path $layoutTestRoot "config.json"
        $Script:WindowWidth = 800
        $Script:WindowHeight = 600
        $Script:TeacherPCs = @("LAYOUT-TEACHER")
        $Script:SeatButtons = @()
        $layoutSeat = New-SeatButton -Pc @{
            Name = "LAYOUT-TEST-01"
            IP = "192.0.2.10"
            MAC = "00-11-22-33-44-55"
            X = 235
            Y = 175
            IsTeacher = $false
        }
        $layoutSeat.Location = New-Object System.Drawing.Point(235, 175)
        $form.Controls.Add($layoutSeat)
        $Script:SeatButtons = @($layoutSeat)
        [System.IO.File]::WriteAllText(
            $Script:ConfigPath,
            '{"ProtectEnabled":false,"TeacherPCs":["OLD-TEACHER"],"WindowWidth":640,"WindowHeight":480}',
            (New-Object System.Text.UTF8Encoding($true))
        )

        $layoutSaveResult = Save-PcListLayout
        Assert-SeatEdit "Layout save reports complete success" ($layoutSaveResult.Status -eq "Success" -and $layoutSaveResult.PcListSaved -and $layoutSaveResult.ConfigSaved)

        $savedPcList = @(ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:PcListPath -Raw -Encoding UTF8))
        Assert-SeatEdit "Saved layout preserves PC identity and network fields" ($savedPcList.Count -eq 1 -and $savedPcList[0].Name -eq "LAYOUT-TEST-01" -and $savedPcList[0].IP -eq "192.0.2.10" -and $savedPcList[0].MAC -eq "00-11-22-33-44-55")
        Assert-SeatEdit "Saved layout persists current X/Y coordinates" ($savedPcList[0].X -eq 235 -and $savedPcList[0].Y -eq 175)

        $savedConfig = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:ConfigPath -Raw -Encoding UTF8)
        Assert-SeatEdit "Layout save preserves existing ProtectEnabled setting" ($savedConfig.ProtectEnabled -eq $false)
        Assert-SeatEdit "Layout save updates teacher registrations and form size" (@($savedConfig.TeacherPCs).Count -eq 1 -and $savedConfig.TeacherPCs[0] -eq "LAYOUT-TEACHER" -and $savedConfig.WindowWidth -eq 800 -and $savedConfig.WindowHeight -eq 600)
        Assert-SeatEdit "Layout save leaves no temporary files behind" (@(Get-ChildItem -LiteralPath $layoutTestRoot -Filter "*.tmp" -File).Count -eq 0)

        # Reload both files through the same import functions used at application startup.
        $originalComputerName = $env:COMPUTERNAME
        try {
            $env:COMPUTERNAME = "PCRoomManager-ISOLATED-TEST"
            $Script:SelfTeacherPCs = @()
            $Script:TeacherPCs = @()
            $Script:ProtectEnabled = $true
            $Script:WindowWidth = $Script:CONST.WINDOW_WIDTH
            $Script:WindowHeight = $Script:CONST.WINDOW_HEIGHT
            Import-Config
            $reloadedSeats = Import-PcList
            Assert-SeatEdit "Reload restores the saved PC identity and network fields" ($reloadedSeats.Count -eq 1 -and $reloadedSeats[0].Name -eq "LAYOUT-TEST-01" -and $reloadedSeats[0].IP -eq "192.0.2.10" -and $reloadedSeats[0].MAC -eq "00-11-22-33-44-55")
            Assert-SeatEdit "Reload restores the saved seat coordinates" ($reloadedSeats[0].X -eq 235 -and $reloadedSeats[0].Y -eq 175)
            Assert-SeatEdit "Reload restores protection and teacher registration" ($Script:ProtectEnabled -eq $false -and $Script:TeacherPCs.Count -eq 1 -and $Script:TeacherPCs[0] -eq "LAYOUT-TEACHER")
            Assert-SeatEdit "Reload restores the saved window dimensions" ($Script:WindowWidth -eq 800 -and $Script:WindowHeight -eq 600)
        }
        finally {
            $env:COMPUTERNAME = $originalComputerName
        }
    }
    finally {
        if ($null -ne $layoutSeat -and -not $layoutSeat.IsDisposed) {
            $form.Controls.Remove($layoutSeat)
            $layoutSeat.Dispose()
        }
        if (Test-Path -LiteralPath $layoutTestRoot) {
            Remove-Item -LiteralPath $layoutTestRoot -Recurse -Force
        }
    }

    $Script:SeatDeleteConfirmation = $null
    $Script:EditMode = $false
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    Write-Output ""
    Write-Output ("[PASS] Seat edit regression checks: {0}" -f $script:TestCount)
    Write-Output "[INFO] Uses temporary WinForms controls and isolated temporary files only. No application data, network requests, or remote PC operations."
}
finally {
    if ($null -ne $Script:ActiveSeatContextMenu -and -not $Script:ActiveSeatContextMenu.IsDisposed) { $Script:ActiveSeatContextMenu.Dispose() }
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    if ($null -ne $form -and -not $form.IsDisposed) { $form.Dispose() }
    $Script:UndoStack.Clear()
}
 },
    @{ Name = "PingRunning"; Pattern = '(?m)^\$Script:PingRunning\s*=\s*\$false\s*(?:#.*)?

# Extract the actual event handlers and Undo function from the application source.
$dragStartText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragStart"
$dragMoveText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragMove"
$dragEndText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragEnd"
. ([scriptblock]::Create('$Script:SeatDragStart = ' + $dragStartText))
. ([scriptblock]::Create('$Script:SeatDragMove = ' + $dragMoveText))
. ([scriptblock]::Create('$Script:SeatDragEnd = ' + $dragEndText))
$undoText = (Get-AstFunction -Ast $ast -Name "Invoke-Undo").Extent.Text
. ([scriptblock]::Create($undoText))
$deleteText = (Get-AstFunction -Ast $ast -Name "Invoke-SeatDelete").Extent.Text
. ([scriptblock]::Create($deleteText))
$saveLayoutText = (Get-AstFunction -Ast $ast -Name "Save-PcListLayout").Extent.Text
. ([scriptblock]::Create($saveLayoutText))
$importPcListText = (Get-AstFunction -Ast $ast -Name "Import-PcList").Extent.Text
. ([scriptblock]::Create($importPcListText))
$importConfigText = (Get-AstFunction -Ast $ast -Name "Import-Config").Extent.Text
. ([scriptblock]::Create($importConfigText))
$convertJsonArrayText = (Get-AstFunction -Ast $ast -Name "ConvertFrom-JsonArray").Extent.Text
. ([scriptblock]::Create($convertJsonArrayText))
$newSeatText = (Get-AstFunction -Ast $ast -Name "New-SeatButton").Extent.Text
. ([scriptblock]::Create($newSeatText))

# Initialize only the constants and state required by Invoke-Undo.
$Script:CONST = @{ GRID_START_Y = 80; GRID_START_X = 20; GRID_COLS = 8; BTN_WIDTH = 100; BTN_HEIGHT = 60; SPACE_X = 18; SPACE_Y = 18; WINDOW_WIDTH = 1024; WINDOW_HEIGHT = 768 }
$Script:COLOR = @{ ONLINE = [System.Drawing.Color]::LightGreen; TEXT_NORMAL = [System.Drawing.Color]::Black; SELECTED = [System.Drawing.Color]::LightBlue; EDIT_MODE = [System.Drawing.Color]::LightGray }
$Script:UndoStack = New-Object System.Collections.Stack
$Script:SeatButtons = @()
$Script:TeacherPCs = @()
$Script:SelfTeacherPCs = @()
$Script:DragButton = $null
$Script:DragOffset = [System.Drawing.Point]::Empty
$Script:DragStartX = 0
$Script:DragStartY = 0
$Script:RightClickedBtn = $null
$Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]

$form = New-Object System.Windows.Forms.Form
$form.ClientSize = New-Object System.Drawing.Size(800, 600)

try {
    Write-Output "===== Seat drag and undo ====="
    $button = New-Object System.Windows.Forms.Button
    $button.Location = New-Object System.Drawing.Point(20, 110)
    $button.Size = New-Object System.Drawing.Size(100, 60)
    $button.Tag = @{ Name = "NORMAL-01"; X = 20; Y = 110 }
    $form.Controls.Add($button)
    $Script:SeatButtons = @($button)

    $startArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 5, 5, 0
    )
    $moveArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    $endArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    . $Script:SeatDragStart $button $startArgs
    Assert-SeatEdit "Drag start captures the selected button" ($null -ne $Script:DragButton -and $Script:DragButton -eq $button)
    Assert-SeatEdit "Drag start captures the pointer offset" ($Script:DragOffset.X -eq 5 -and $Script:DragOffset.Y -eq 5)

    . $Script:SeatDragMove $button $moveArgs
    $dragDiagnostic = "button=({0},{1}); tag=({2},{3}); dragButtonMatches={4}; formSize=({5},{6})" -f $button.Left, $button.Top, $button.Tag.X, $button.Tag.Y, ($Script:DragButton -eq $button), $form.ClientSize.Width, $form.ClientSize.Height
    Write-Output ("[INFO] Drag move result: " + $dragDiagnostic)
    Assert-SeatEdit "Drag updates the button coordinates ($dragDiagnostic)" ($button.Left -eq 50 -and $button.Top -eq 130)
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)

    . $Script:SeatDragEnd $button $endArgs
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)
    Assert-SeatEdit "Drag records one undo entry" ($Script:UndoStack.Count -eq 1)

    Invoke-Undo
    Assert-SeatEdit "Move undo restores button coordinates" ($button.Left -eq 20 -and $button.Top -eq 110)
    Assert-SeatEdit "Move undo restores Tag coordinates" ($button.Tag.X -eq 20 -and $button.Tag.Y -eq 110)
    Assert-SeatEdit "Undo entry is consumed" ($Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Delete undo and protected-seat restoration ====="
    $deletedButton = New-Object System.Windows.Forms.Button
    $deletedButton.Location = New-Object System.Drawing.Point(150, 110)
    $deletedButton.Size = New-Object System.Drawing.Size(100, 60)
    $deletedButton.Tag = @{ Name = "TEACHER-01"; X = 150; Y = 110; IsTeacher = $false }
    $Script:SeatButtons = @()
    $Script:TeacherPCs = @()
    $Script:SelfTeacherPCs = @()
    $form.Controls.Remove($deletedButton)
    $Script:UndoStack.Push([pscustomobject]@{
        Action = "Delete"
        Button = $deletedButton
        WasTeacher = $true
        WasSelf = $false
    })

    Invoke-Undo
    Assert-SeatEdit "Delete undo restores the button to the form" ($form.Controls.Contains($deletedButton))
    Assert-SeatEdit "Delete undo restores SeatButtons membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $deletedButton)
    Assert-SeatEdit "Delete undo restores teacher PC registration" ($Script:TeacherPCs -contains "TEACHER-01")
    Assert-SeatEdit "Delete undo restores the IsTeacher flag" ($deletedButton.Tag.IsTeacher -eq $true)
    Assert-SeatEdit "Delete undo reattaches drag event handlers" ($undoText -match "Add_MouseDown" -and $undoText -match "Add_MouseMove" -and $undoText -match "Add_MouseUp")

    Write-Output ""
    Write-Output "===== Delete operation safety checks (AST) ====="
    Assert-SeatEdit "Delete asks for Yes/No confirmation" ($deleteText -match 'MessageBoxButtons\]::YesNo')
    Assert-SeatEdit "Delete is cancelled unless Yes is selected" ($deleteText -match 'DialogResult\]::Yes')
    Assert-SeatEdit "Teacher and self-teacher flags are captured before deletion" ($deleteText -match '(?s)\$wasTeacher\s*=.*TeacherPCs' -and $deleteText -match '(?s)\$wasSelf\s*=.*SelfTeacherPCs')
    Assert-SeatEdit "Deletion removes the seat from the collection and form" ($deleteText -match '(?s)\$Script:SeatButtons\s*=.*Where-Object' -and $deleteText -match '\$Form\.Controls\.Remove\(\$Button\)')
    Assert-SeatEdit "Deletion stores its state in the undo stack" ($deleteText -match 'Action\s*=\s*["'']Delete["'']' -and $deleteText -match 'WasTeacher\s*=\s*\$wasTeacher' -and $deleteText -match 'WasSelf\s*=\s*\$wasSelf')
    Assert-SeatEdit "Right-click handler invokes the shared deletion routine" ($newSeatText -match 'Invoke-SeatDelete' -and $newSeatText -match 'ContextMenuStrip')

    Write-Output ""
    Write-Output "===== Right-click menu and delete confirmation (automated UI) ====="
    $Script:EditMode = $true
    $Script:TeacherPCs = @("DELETE-TEST-01")
    $Script:SelfTeacherPCs = @("DELETE-TEST-01")
    $Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
    $Script:UndoStack.Clear()
    $Script:SeatButtons = @()
    $Script:RightClickedBtn = $null
    $Script:ActiveSeatContextMenu = $null
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::No
    $Script:LastConfirmedSeatName = $null
    $Script:SeatDeleteConfirmation = {
        param([string]$SeatName)
        $script:LastConfirmedSeatName = $SeatName
        return $script:NextDeleteConfirmation
    }
    $Script:ToolTip = New-Object System.Windows.Forms.ToolTip
    $form.StartPosition = "Manual"
    $form.Location = New-Object System.Drawing.Point(-32000, -32000)
    $form.ShowInTaskbar = $false
    $form.Opacity = 0
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()

    $testSeat = New-SeatButton -Pc @{ Name = "DELETE-TEST-01"; X = 10; Y = 10; IsTeacher = $true }
    $form.Controls.Add($testSeat)
    $Script:SeatButtons = @($testSeat)
    $Script:SelectedSeats.Add($testSeat)
    $mouseDownMethod = [System.Windows.Forms.Control].GetMethod(
        "OnMouseDown",
        [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
    )
    if ($null -eq $mouseDownMethod) { throw "Could not locate Control.OnMouseDown for the UI regression test." }
    $rightClickArgs = [System.Windows.Forms.MouseEventArgs]::new(
        [System.Windows.Forms.MouseButtons]::Right, 1, 5, 5, 0
    )
    $mouseDownParameters = [object[]]::new(1)
    $mouseDownParameters[0] = $rightClickArgs

    # A right-click outside edit mode must not open a menu.
    $Script:EditMode = $false
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    Assert-SeatEdit "Right-click is ignored outside edit mode" ($null -eq $Script:ActiveSeatContextMenu)
    $Script:EditMode = $true

    # Trigger the real MouseDown handler and inspect the ContextMenuStrip it creates.
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click opens the seat context menu" ($null -ne $menu)
    $deleteMenuItem = $null
    foreach ($menuItem in $menu.Items) {
        if ($menuItem -is [System.Windows.Forms.ToolStripMenuItem] -and $menuItem.Name -eq "DeleteSeat") {
            $deleteMenuItem = $menuItem
            break
        }
    }
    if ($null -eq $deleteMenuItem) {
        $menuSummary = @($menu.Items | ForEach-Object { "{0}:{1}" -f $_.GetType().Name, $_.Text }) -join "; "
        Write-Output ("[INFO] Context menu items: {0}" -f $menuSummary)
    }
    Assert-SeatEdit "Context menu contains the delete command" ($null -ne $deleteMenuItem)

    # No: keep every collection, protection flag, selection and Undo state unchanged.
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Delete confirmation receives the target PC name" ($Script:LastConfirmedSeatName -eq "DELETE-TEST-01")
    Assert-SeatEdit "Choosing No keeps the button on the form" ($form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing No keeps seat and selection membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat -and $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing No preserves teacher protection and Undo state" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01") -and $Script:UndoStack.Count -eq 0)

    # Yes: use the same real menu click handler, then run the actual Undo function.
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::Yes
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    [System.Windows.Forms.Application]::DoEvents()
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click menu can be reopened after cancellation" ($null -ne $menu)
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Choosing Yes removes the button from the form" (-not $form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes seat and selection membership" ($Script:SeatButtons.Count -eq 0 -and -not $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes both protection registrations" (-not ($Script:TeacherPCs -contains "DELETE-TEST-01") -and -not ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Choosing Yes creates one Delete undo entry" ($Script:UndoStack.Count -eq 1 -and $Script:RightClickedBtn -eq $null)

    Invoke-Undo
    Assert-SeatEdit "Undo restores the deleted button and collection membership" ($form.Controls.Contains($testSeat) -and $Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat)
    Assert-SeatEdit "Undo restores teacher and self-teacher protection" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Undo restores IsTeacher and consumes the undo entry" ($testSeat.Tag.IsTeacher -eq $true -and $Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Seat layout persistence (isolated files) ====="
    $layoutTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("PCRoomManager-SeatLayout-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $layoutTestRoot)
    try {
        $Script:PcListPath = Join-Path $layoutTestRoot "pc_list.json"
        $Script:ConfigPath = Join-Path $layoutTestRoot "config.json"
        $Script:WindowWidth = 800
        $Script:WindowHeight = 600
        $Script:TeacherPCs = @("LAYOUT-TEACHER")
        $Script:SeatButtons = @()
        $layoutSeat = New-SeatButton -Pc @{
            Name = "LAYOUT-TEST-01"
            IP = "192.0.2.10"
            MAC = "00-11-22-33-44-55"
            X = 235
            Y = 175
            IsTeacher = $false
        }
        $layoutSeat.Location = New-Object System.Drawing.Point(235, 175)
        $form.Controls.Add($layoutSeat)
        $Script:SeatButtons = @($layoutSeat)
        [System.IO.File]::WriteAllText(
            $Script:ConfigPath,
            '{"ProtectEnabled":false,"TeacherPCs":["OLD-TEACHER"],"WindowWidth":640,"WindowHeight":480}',
            (New-Object System.Text.UTF8Encoding($true))
        )

        $layoutSaveResult = Save-PcListLayout
        Assert-SeatEdit "Layout save reports complete success" ($layoutSaveResult.Status -eq "Success" -and $layoutSaveResult.PcListSaved -and $layoutSaveResult.ConfigSaved)

        $savedPcList = @(ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:PcListPath -Raw -Encoding UTF8))
        Assert-SeatEdit "Saved layout preserves PC identity and network fields" ($savedPcList.Count -eq 1 -and $savedPcList[0].Name -eq "LAYOUT-TEST-01" -and $savedPcList[0].IP -eq "192.0.2.10" -and $savedPcList[0].MAC -eq "00-11-22-33-44-55")
        Assert-SeatEdit "Saved layout persists current X/Y coordinates" ($savedPcList[0].X -eq 235 -and $savedPcList[0].Y -eq 175)

        $savedConfig = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:ConfigPath -Raw -Encoding UTF8)
        Assert-SeatEdit "Layout save preserves existing ProtectEnabled setting" ($savedConfig.ProtectEnabled -eq $false)
        Assert-SeatEdit "Layout save updates teacher registrations and form size" (@($savedConfig.TeacherPCs).Count -eq 1 -and $savedConfig.TeacherPCs[0] -eq "LAYOUT-TEACHER" -and $savedConfig.WindowWidth -eq 800 -and $savedConfig.WindowHeight -eq 600)
        Assert-SeatEdit "Layout save leaves no temporary files behind" (@(Get-ChildItem -LiteralPath $layoutTestRoot -Filter "*.tmp" -File).Count -eq 0)

        # Reload both files through the same import functions used at application startup.
        $originalComputerName = $env:COMPUTERNAME
        try {
            $env:COMPUTERNAME = "PCRoomManager-ISOLATED-TEST"
            $Script:SelfTeacherPCs = @()
            $Script:TeacherPCs = @()
            $Script:ProtectEnabled = $true
            $Script:WindowWidth = $Script:CONST.WINDOW_WIDTH
            $Script:WindowHeight = $Script:CONST.WINDOW_HEIGHT
            Import-Config
            $reloadedSeats = Import-PcList
            Assert-SeatEdit "Reload restores the saved PC identity and network fields" ($reloadedSeats.Count -eq 1 -and $reloadedSeats[0].Name -eq "LAYOUT-TEST-01" -and $reloadedSeats[0].IP -eq "192.0.2.10" -and $reloadedSeats[0].MAC -eq "00-11-22-33-44-55")
            Assert-SeatEdit "Reload restores the saved seat coordinates" ($reloadedSeats[0].X -eq 235 -and $reloadedSeats[0].Y -eq 175)
            Assert-SeatEdit "Reload restores protection and teacher registration" ($Script:ProtectEnabled -eq $false -and $Script:TeacherPCs.Count -eq 1 -and $Script:TeacherPCs[0] -eq "LAYOUT-TEACHER")
            Assert-SeatEdit "Reload restores the saved window dimensions" ($Script:WindowWidth -eq 800 -and $Script:WindowHeight -eq 600)
        }
        finally {
            $env:COMPUTERNAME = $originalComputerName
        }
    }
    finally {
        if ($null -ne $layoutSeat -and -not $layoutSeat.IsDisposed) {
            $form.Controls.Remove($layoutSeat)
            $layoutSeat.Dispose()
        }
        if (Test-Path -LiteralPath $layoutTestRoot) {
            Remove-Item -LiteralPath $layoutTestRoot -Recurse -Force
        }
    }

    $Script:SeatDeleteConfirmation = $null
    $Script:EditMode = $false
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    Write-Output ""
    Write-Output ("[PASS] Seat edit regression checks: {0}" -f $script:TestCount)
    Write-Output "[INFO] Uses temporary WinForms controls and isolated temporary files only. No application data, network requests, or remote PC operations."
}
finally {
    if ($null -ne $Script:ActiveSeatContextMenu -and -not $Script:ActiveSeatContextMenu.IsDisposed) { $Script:ActiveSeatContextMenu.Dispose() }
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    if ($null -ne $form -and -not $form.IsDisposed) { $form.Dispose() }
    $Script:UndoStack.Clear()
}
 },
    @{ Name = "PingHasCompleted"; Pattern = '(?m)^\$Script:PingHasCompleted\s*=\s*\$false\s*(?:#.*)?

# Extract the actual event handlers and Undo function from the application source.
$dragStartText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragStart"
$dragMoveText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragMove"
$dragEndText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragEnd"
. ([scriptblock]::Create('$Script:SeatDragStart = ' + $dragStartText))
. ([scriptblock]::Create('$Script:SeatDragMove = ' + $dragMoveText))
. ([scriptblock]::Create('$Script:SeatDragEnd = ' + $dragEndText))
$undoText = (Get-AstFunction -Ast $ast -Name "Invoke-Undo").Extent.Text
. ([scriptblock]::Create($undoText))
$deleteText = (Get-AstFunction -Ast $ast -Name "Invoke-SeatDelete").Extent.Text
. ([scriptblock]::Create($deleteText))
$saveLayoutText = (Get-AstFunction -Ast $ast -Name "Save-PcListLayout").Extent.Text
. ([scriptblock]::Create($saveLayoutText))
$importPcListText = (Get-AstFunction -Ast $ast -Name "Import-PcList").Extent.Text
. ([scriptblock]::Create($importPcListText))
$importConfigText = (Get-AstFunction -Ast $ast -Name "Import-Config").Extent.Text
. ([scriptblock]::Create($importConfigText))
$convertJsonArrayText = (Get-AstFunction -Ast $ast -Name "ConvertFrom-JsonArray").Extent.Text
. ([scriptblock]::Create($convertJsonArrayText))
$newSeatText = (Get-AstFunction -Ast $ast -Name "New-SeatButton").Extent.Text
. ([scriptblock]::Create($newSeatText))

# Initialize only the constants and state required by Invoke-Undo.
$Script:CONST = @{ GRID_START_Y = 80; GRID_START_X = 20; GRID_COLS = 8; BTN_WIDTH = 100; BTN_HEIGHT = 60; SPACE_X = 18; SPACE_Y = 18; WINDOW_WIDTH = 1024; WINDOW_HEIGHT = 768 }
$Script:COLOR = @{ ONLINE = [System.Drawing.Color]::LightGreen; TEXT_NORMAL = [System.Drawing.Color]::Black; SELECTED = [System.Drawing.Color]::LightBlue; EDIT_MODE = [System.Drawing.Color]::LightGray }
$Script:UndoStack = New-Object System.Collections.Stack
$Script:SeatButtons = @()
$Script:TeacherPCs = @()
$Script:SelfTeacherPCs = @()
$Script:DragButton = $null
$Script:DragOffset = [System.Drawing.Point]::Empty
$Script:DragStartX = 0
$Script:DragStartY = 0
$Script:RightClickedBtn = $null
$Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]

$form = New-Object System.Windows.Forms.Form
$form.ClientSize = New-Object System.Drawing.Size(800, 600)

try {
    Write-Output "===== Seat drag and undo ====="
    $button = New-Object System.Windows.Forms.Button
    $button.Location = New-Object System.Drawing.Point(20, 110)
    $button.Size = New-Object System.Drawing.Size(100, 60)
    $button.Tag = @{ Name = "NORMAL-01"; X = 20; Y = 110 }
    $form.Controls.Add($button)
    $Script:SeatButtons = @($button)

    $startArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 5, 5, 0
    )
    $moveArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    $endArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    . $Script:SeatDragStart $button $startArgs
    Assert-SeatEdit "Drag start captures the selected button" ($null -ne $Script:DragButton -and $Script:DragButton -eq $button)
    Assert-SeatEdit "Drag start captures the pointer offset" ($Script:DragOffset.X -eq 5 -and $Script:DragOffset.Y -eq 5)

    . $Script:SeatDragMove $button $moveArgs
    $dragDiagnostic = "button=({0},{1}); tag=({2},{3}); dragButtonMatches={4}; formSize=({5},{6})" -f $button.Left, $button.Top, $button.Tag.X, $button.Tag.Y, ($Script:DragButton -eq $button), $form.ClientSize.Width, $form.ClientSize.Height
    Write-Output ("[INFO] Drag move result: " + $dragDiagnostic)
    Assert-SeatEdit "Drag updates the button coordinates ($dragDiagnostic)" ($button.Left -eq 50 -and $button.Top -eq 130)
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)

    . $Script:SeatDragEnd $button $endArgs
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)
    Assert-SeatEdit "Drag records one undo entry" ($Script:UndoStack.Count -eq 1)

    Invoke-Undo
    Assert-SeatEdit "Move undo restores button coordinates" ($button.Left -eq 20 -and $button.Top -eq 110)
    Assert-SeatEdit "Move undo restores Tag coordinates" ($button.Tag.X -eq 20 -and $button.Tag.Y -eq 110)
    Assert-SeatEdit "Undo entry is consumed" ($Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Delete undo and protected-seat restoration ====="
    $deletedButton = New-Object System.Windows.Forms.Button
    $deletedButton.Location = New-Object System.Drawing.Point(150, 110)
    $deletedButton.Size = New-Object System.Drawing.Size(100, 60)
    $deletedButton.Tag = @{ Name = "TEACHER-01"; X = 150; Y = 110; IsTeacher = $false }
    $Script:SeatButtons = @()
    $Script:TeacherPCs = @()
    $Script:SelfTeacherPCs = @()
    $form.Controls.Remove($deletedButton)
    $Script:UndoStack.Push([pscustomobject]@{
        Action = "Delete"
        Button = $deletedButton
        WasTeacher = $true
        WasSelf = $false
    })

    Invoke-Undo
    Assert-SeatEdit "Delete undo restores the button to the form" ($form.Controls.Contains($deletedButton))
    Assert-SeatEdit "Delete undo restores SeatButtons membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $deletedButton)
    Assert-SeatEdit "Delete undo restores teacher PC registration" ($Script:TeacherPCs -contains "TEACHER-01")
    Assert-SeatEdit "Delete undo restores the IsTeacher flag" ($deletedButton.Tag.IsTeacher -eq $true)
    Assert-SeatEdit "Delete undo reattaches drag event handlers" ($undoText -match "Add_MouseDown" -and $undoText -match "Add_MouseMove" -and $undoText -match "Add_MouseUp")

    Write-Output ""
    Write-Output "===== Delete operation safety checks (AST) ====="
    Assert-SeatEdit "Delete asks for Yes/No confirmation" ($deleteText -match 'MessageBoxButtons\]::YesNo')
    Assert-SeatEdit "Delete is cancelled unless Yes is selected" ($deleteText -match 'DialogResult\]::Yes')
    Assert-SeatEdit "Teacher and self-teacher flags are captured before deletion" ($deleteText -match '(?s)\$wasTeacher\s*=.*TeacherPCs' -and $deleteText -match '(?s)\$wasSelf\s*=.*SelfTeacherPCs')
    Assert-SeatEdit "Deletion removes the seat from the collection and form" ($deleteText -match '(?s)\$Script:SeatButtons\s*=.*Where-Object' -and $deleteText -match '\$Form\.Controls\.Remove\(\$Button\)')
    Assert-SeatEdit "Deletion stores its state in the undo stack" ($deleteText -match 'Action\s*=\s*["'']Delete["'']' -and $deleteText -match 'WasTeacher\s*=\s*\$wasTeacher' -and $deleteText -match 'WasSelf\s*=\s*\$wasSelf')
    Assert-SeatEdit "Right-click handler invokes the shared deletion routine" ($newSeatText -match 'Invoke-SeatDelete' -and $newSeatText -match 'ContextMenuStrip')

    Write-Output ""
    Write-Output "===== Right-click menu and delete confirmation (automated UI) ====="
    $Script:EditMode = $true
    $Script:TeacherPCs = @("DELETE-TEST-01")
    $Script:SelfTeacherPCs = @("DELETE-TEST-01")
    $Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
    $Script:UndoStack.Clear()
    $Script:SeatButtons = @()
    $Script:RightClickedBtn = $null
    $Script:ActiveSeatContextMenu = $null
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::No
    $Script:LastConfirmedSeatName = $null
    $Script:SeatDeleteConfirmation = {
        param([string]$SeatName)
        $script:LastConfirmedSeatName = $SeatName
        return $script:NextDeleteConfirmation
    }
    $Script:ToolTip = New-Object System.Windows.Forms.ToolTip
    $form.StartPosition = "Manual"
    $form.Location = New-Object System.Drawing.Point(-32000, -32000)
    $form.ShowInTaskbar = $false
    $form.Opacity = 0
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()

    $testSeat = New-SeatButton -Pc @{ Name = "DELETE-TEST-01"; X = 10; Y = 10; IsTeacher = $true }
    $form.Controls.Add($testSeat)
    $Script:SeatButtons = @($testSeat)
    $Script:SelectedSeats.Add($testSeat)
    $mouseDownMethod = [System.Windows.Forms.Control].GetMethod(
        "OnMouseDown",
        [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
    )
    if ($null -eq $mouseDownMethod) { throw "Could not locate Control.OnMouseDown for the UI regression test." }
    $rightClickArgs = [System.Windows.Forms.MouseEventArgs]::new(
        [System.Windows.Forms.MouseButtons]::Right, 1, 5, 5, 0
    )
    $mouseDownParameters = [object[]]::new(1)
    $mouseDownParameters[0] = $rightClickArgs

    # A right-click outside edit mode must not open a menu.
    $Script:EditMode = $false
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    Assert-SeatEdit "Right-click is ignored outside edit mode" ($null -eq $Script:ActiveSeatContextMenu)
    $Script:EditMode = $true

    # Trigger the real MouseDown handler and inspect the ContextMenuStrip it creates.
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click opens the seat context menu" ($null -ne $menu)
    $deleteMenuItem = $null
    foreach ($menuItem in $menu.Items) {
        if ($menuItem -is [System.Windows.Forms.ToolStripMenuItem] -and $menuItem.Name -eq "DeleteSeat") {
            $deleteMenuItem = $menuItem
            break
        }
    }
    if ($null -eq $deleteMenuItem) {
        $menuSummary = @($menu.Items | ForEach-Object { "{0}:{1}" -f $_.GetType().Name, $_.Text }) -join "; "
        Write-Output ("[INFO] Context menu items: {0}" -f $menuSummary)
    }
    Assert-SeatEdit "Context menu contains the delete command" ($null -ne $deleteMenuItem)

    # No: keep every collection, protection flag, selection and Undo state unchanged.
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Delete confirmation receives the target PC name" ($Script:LastConfirmedSeatName -eq "DELETE-TEST-01")
    Assert-SeatEdit "Choosing No keeps the button on the form" ($form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing No keeps seat and selection membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat -and $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing No preserves teacher protection and Undo state" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01") -and $Script:UndoStack.Count -eq 0)

    # Yes: use the same real menu click handler, then run the actual Undo function.
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::Yes
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    [System.Windows.Forms.Application]::DoEvents()
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click menu can be reopened after cancellation" ($null -ne $menu)
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Choosing Yes removes the button from the form" (-not $form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes seat and selection membership" ($Script:SeatButtons.Count -eq 0 -and -not $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes both protection registrations" (-not ($Script:TeacherPCs -contains "DELETE-TEST-01") -and -not ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Choosing Yes creates one Delete undo entry" ($Script:UndoStack.Count -eq 1 -and $Script:RightClickedBtn -eq $null)

    Invoke-Undo
    Assert-SeatEdit "Undo restores the deleted button and collection membership" ($form.Controls.Contains($testSeat) -and $Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat)
    Assert-SeatEdit "Undo restores teacher and self-teacher protection" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Undo restores IsTeacher and consumes the undo entry" ($testSeat.Tag.IsTeacher -eq $true -and $Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Seat layout persistence (isolated files) ====="
    $layoutTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("PCRoomManager-SeatLayout-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $layoutTestRoot)
    try {
        $Script:PcListPath = Join-Path $layoutTestRoot "pc_list.json"
        $Script:ConfigPath = Join-Path $layoutTestRoot "config.json"
        $Script:WindowWidth = 800
        $Script:WindowHeight = 600
        $Script:TeacherPCs = @("LAYOUT-TEACHER")
        $Script:SeatButtons = @()
        $layoutSeat = New-SeatButton -Pc @{
            Name = "LAYOUT-TEST-01"
            IP = "192.0.2.10"
            MAC = "00-11-22-33-44-55"
            X = 235
            Y = 175
            IsTeacher = $false
        }
        $layoutSeat.Location = New-Object System.Drawing.Point(235, 175)
        $form.Controls.Add($layoutSeat)
        $Script:SeatButtons = @($layoutSeat)
        [System.IO.File]::WriteAllText(
            $Script:ConfigPath,
            '{"ProtectEnabled":false,"TeacherPCs":["OLD-TEACHER"],"WindowWidth":640,"WindowHeight":480}',
            (New-Object System.Text.UTF8Encoding($true))
        )

        $layoutSaveResult = Save-PcListLayout
        Assert-SeatEdit "Layout save reports complete success" ($layoutSaveResult.Status -eq "Success" -and $layoutSaveResult.PcListSaved -and $layoutSaveResult.ConfigSaved)

        $savedPcList = @(ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:PcListPath -Raw -Encoding UTF8))
        Assert-SeatEdit "Saved layout preserves PC identity and network fields" ($savedPcList.Count -eq 1 -and $savedPcList[0].Name -eq "LAYOUT-TEST-01" -and $savedPcList[0].IP -eq "192.0.2.10" -and $savedPcList[0].MAC -eq "00-11-22-33-44-55")
        Assert-SeatEdit "Saved layout persists current X/Y coordinates" ($savedPcList[0].X -eq 235 -and $savedPcList[0].Y -eq 175)

        $savedConfig = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:ConfigPath -Raw -Encoding UTF8)
        Assert-SeatEdit "Layout save preserves existing ProtectEnabled setting" ($savedConfig.ProtectEnabled -eq $false)
        Assert-SeatEdit "Layout save updates teacher registrations and form size" (@($savedConfig.TeacherPCs).Count -eq 1 -and $savedConfig.TeacherPCs[0] -eq "LAYOUT-TEACHER" -and $savedConfig.WindowWidth -eq 800 -and $savedConfig.WindowHeight -eq 600)
        Assert-SeatEdit "Layout save leaves no temporary files behind" (@(Get-ChildItem -LiteralPath $layoutTestRoot -Filter "*.tmp" -File).Count -eq 0)

        # Reload both files through the same import functions used at application startup.
        $originalComputerName = $env:COMPUTERNAME
        try {
            $env:COMPUTERNAME = "PCRoomManager-ISOLATED-TEST"
            $Script:SelfTeacherPCs = @()
            $Script:TeacherPCs = @()
            $Script:ProtectEnabled = $true
            $Script:WindowWidth = $Script:CONST.WINDOW_WIDTH
            $Script:WindowHeight = $Script:CONST.WINDOW_HEIGHT
            Import-Config
            $reloadedSeats = Import-PcList
            Assert-SeatEdit "Reload restores the saved PC identity and network fields" ($reloadedSeats.Count -eq 1 -and $reloadedSeats[0].Name -eq "LAYOUT-TEST-01" -and $reloadedSeats[0].IP -eq "192.0.2.10" -and $reloadedSeats[0].MAC -eq "00-11-22-33-44-55")
            Assert-SeatEdit "Reload restores the saved seat coordinates" ($reloadedSeats[0].X -eq 235 -and $reloadedSeats[0].Y -eq 175)
            Assert-SeatEdit "Reload restores protection and teacher registration" ($Script:ProtectEnabled -eq $false -and $Script:TeacherPCs.Count -eq 1 -and $Script:TeacherPCs[0] -eq "LAYOUT-TEACHER")
            Assert-SeatEdit "Reload restores the saved window dimensions" ($Script:WindowWidth -eq 800 -and $Script:WindowHeight -eq 600)
        }
        finally {
            $env:COMPUTERNAME = $originalComputerName
        }
    }
    finally {
        if ($null -ne $layoutSeat -and -not $layoutSeat.IsDisposed) {
            $form.Controls.Remove($layoutSeat)
            $layoutSeat.Dispose()
        }
        if (Test-Path -LiteralPath $layoutTestRoot) {
            Remove-Item -LiteralPath $layoutTestRoot -Recurse -Force
        }
    }

    $Script:SeatDeleteConfirmation = $null
    $Script:EditMode = $false
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    Write-Output ""
    Write-Output ("[PASS] Seat edit regression checks: {0}" -f $script:TestCount)
    Write-Output "[INFO] Uses temporary WinForms controls and isolated temporary files only. No application data, network requests, or remote PC operations."
}
finally {
    if ($null -ne $Script:ActiveSeatContextMenu -and -not $Script:ActiveSeatContextMenu.IsDisposed) { $Script:ActiveSeatContextMenu.Dispose() }
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    if ($null -ne $form -and -not $form.IsDisposed) { $form.Dispose() }
    $Script:UndoStack.Clear()
}
 },
    @{ Name = "ActiveActionContext"; Pattern = '(?m)^\$Script:ActiveActionContext\s*=\s*\$null\s*(?:#.*)?

# Extract the actual event handlers and Undo function from the application source.
$dragStartText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragStart"
$dragMoveText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragMove"
$dragEndText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragEnd"
. ([scriptblock]::Create('$Script:SeatDragStart = ' + $dragStartText))
. ([scriptblock]::Create('$Script:SeatDragMove = ' + $dragMoveText))
. ([scriptblock]::Create('$Script:SeatDragEnd = ' + $dragEndText))
$undoText = (Get-AstFunction -Ast $ast -Name "Invoke-Undo").Extent.Text
. ([scriptblock]::Create($undoText))
$deleteText = (Get-AstFunction -Ast $ast -Name "Invoke-SeatDelete").Extent.Text
. ([scriptblock]::Create($deleteText))
$saveLayoutText = (Get-AstFunction -Ast $ast -Name "Save-PcListLayout").Extent.Text
. ([scriptblock]::Create($saveLayoutText))
$importPcListText = (Get-AstFunction -Ast $ast -Name "Import-PcList").Extent.Text
. ([scriptblock]::Create($importPcListText))
$importConfigText = (Get-AstFunction -Ast $ast -Name "Import-Config").Extent.Text
. ([scriptblock]::Create($importConfigText))
$convertJsonArrayText = (Get-AstFunction -Ast $ast -Name "ConvertFrom-JsonArray").Extent.Text
. ([scriptblock]::Create($convertJsonArrayText))
$newSeatText = (Get-AstFunction -Ast $ast -Name "New-SeatButton").Extent.Text
. ([scriptblock]::Create($newSeatText))

# Initialize only the constants and state required by Invoke-Undo.
$Script:CONST = @{ GRID_START_Y = 80; GRID_START_X = 20; GRID_COLS = 8; BTN_WIDTH = 100; BTN_HEIGHT = 60; SPACE_X = 18; SPACE_Y = 18; WINDOW_WIDTH = 1024; WINDOW_HEIGHT = 768 }
$Script:COLOR = @{ ONLINE = [System.Drawing.Color]::LightGreen; TEXT_NORMAL = [System.Drawing.Color]::Black; SELECTED = [System.Drawing.Color]::LightBlue; EDIT_MODE = [System.Drawing.Color]::LightGray }
$Script:UndoStack = New-Object System.Collections.Stack
$Script:SeatButtons = @()
$Script:TeacherPCs = @()
$Script:SelfTeacherPCs = @()
$Script:DragButton = $null
$Script:DragOffset = [System.Drawing.Point]::Empty
$Script:DragStartX = 0
$Script:DragStartY = 0
$Script:RightClickedBtn = $null
$Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]

$form = New-Object System.Windows.Forms.Form
$form.ClientSize = New-Object System.Drawing.Size(800, 600)

try {
    Write-Output "===== Seat drag and undo ====="
    $button = New-Object System.Windows.Forms.Button
    $button.Location = New-Object System.Drawing.Point(20, 110)
    $button.Size = New-Object System.Drawing.Size(100, 60)
    $button.Tag = @{ Name = "NORMAL-01"; X = 20; Y = 110 }
    $form.Controls.Add($button)
    $Script:SeatButtons = @($button)

    $startArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 5, 5, 0
    )
    $moveArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    $endArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    . $Script:SeatDragStart $button $startArgs
    Assert-SeatEdit "Drag start captures the selected button" ($null -ne $Script:DragButton -and $Script:DragButton -eq $button)
    Assert-SeatEdit "Drag start captures the pointer offset" ($Script:DragOffset.X -eq 5 -and $Script:DragOffset.Y -eq 5)

    . $Script:SeatDragMove $button $moveArgs
    $dragDiagnostic = "button=({0},{1}); tag=({2},{3}); dragButtonMatches={4}; formSize=({5},{6})" -f $button.Left, $button.Top, $button.Tag.X, $button.Tag.Y, ($Script:DragButton -eq $button), $form.ClientSize.Width, $form.ClientSize.Height
    Write-Output ("[INFO] Drag move result: " + $dragDiagnostic)
    Assert-SeatEdit "Drag updates the button coordinates ($dragDiagnostic)" ($button.Left -eq 50 -and $button.Top -eq 130)
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)

    . $Script:SeatDragEnd $button $endArgs
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)
    Assert-SeatEdit "Drag records one undo entry" ($Script:UndoStack.Count -eq 1)

    Invoke-Undo
    Assert-SeatEdit "Move undo restores button coordinates" ($button.Left -eq 20 -and $button.Top -eq 110)
    Assert-SeatEdit "Move undo restores Tag coordinates" ($button.Tag.X -eq 20 -and $button.Tag.Y -eq 110)
    Assert-SeatEdit "Undo entry is consumed" ($Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Delete undo and protected-seat restoration ====="
    $deletedButton = New-Object System.Windows.Forms.Button
    $deletedButton.Location = New-Object System.Drawing.Point(150, 110)
    $deletedButton.Size = New-Object System.Drawing.Size(100, 60)
    $deletedButton.Tag = @{ Name = "TEACHER-01"; X = 150; Y = 110; IsTeacher = $false }
    $Script:SeatButtons = @()
    $Script:TeacherPCs = @()
    $Script:SelfTeacherPCs = @()
    $form.Controls.Remove($deletedButton)
    $Script:UndoStack.Push([pscustomobject]@{
        Action = "Delete"
        Button = $deletedButton
        WasTeacher = $true
        WasSelf = $false
    })

    Invoke-Undo
    Assert-SeatEdit "Delete undo restores the button to the form" ($form.Controls.Contains($deletedButton))
    Assert-SeatEdit "Delete undo restores SeatButtons membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $deletedButton)
    Assert-SeatEdit "Delete undo restores teacher PC registration" ($Script:TeacherPCs -contains "TEACHER-01")
    Assert-SeatEdit "Delete undo restores the IsTeacher flag" ($deletedButton.Tag.IsTeacher -eq $true)
    Assert-SeatEdit "Delete undo reattaches drag event handlers" ($undoText -match "Add_MouseDown" -and $undoText -match "Add_MouseMove" -and $undoText -match "Add_MouseUp")

    Write-Output ""
    Write-Output "===== Delete operation safety checks (AST) ====="
    Assert-SeatEdit "Delete asks for Yes/No confirmation" ($deleteText -match 'MessageBoxButtons\]::YesNo')
    Assert-SeatEdit "Delete is cancelled unless Yes is selected" ($deleteText -match 'DialogResult\]::Yes')
    Assert-SeatEdit "Teacher and self-teacher flags are captured before deletion" ($deleteText -match '(?s)\$wasTeacher\s*=.*TeacherPCs' -and $deleteText -match '(?s)\$wasSelf\s*=.*SelfTeacherPCs')
    Assert-SeatEdit "Deletion removes the seat from the collection and form" ($deleteText -match '(?s)\$Script:SeatButtons\s*=.*Where-Object' -and $deleteText -match '\$Form\.Controls\.Remove\(\$Button\)')
    Assert-SeatEdit "Deletion stores its state in the undo stack" ($deleteText -match 'Action\s*=\s*["'']Delete["'']' -and $deleteText -match 'WasTeacher\s*=\s*\$wasTeacher' -and $deleteText -match 'WasSelf\s*=\s*\$wasSelf')
    Assert-SeatEdit "Right-click handler invokes the shared deletion routine" ($newSeatText -match 'Invoke-SeatDelete' -and $newSeatText -match 'ContextMenuStrip')

    Write-Output ""
    Write-Output "===== Right-click menu and delete confirmation (automated UI) ====="
    $Script:EditMode = $true
    $Script:TeacherPCs = @("DELETE-TEST-01")
    $Script:SelfTeacherPCs = @("DELETE-TEST-01")
    $Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
    $Script:UndoStack.Clear()
    $Script:SeatButtons = @()
    $Script:RightClickedBtn = $null
    $Script:ActiveSeatContextMenu = $null
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::No
    $Script:LastConfirmedSeatName = $null
    $Script:SeatDeleteConfirmation = {
        param([string]$SeatName)
        $script:LastConfirmedSeatName = $SeatName
        return $script:NextDeleteConfirmation
    }
    $Script:ToolTip = New-Object System.Windows.Forms.ToolTip
    $form.StartPosition = "Manual"
    $form.Location = New-Object System.Drawing.Point(-32000, -32000)
    $form.ShowInTaskbar = $false
    $form.Opacity = 0
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()

    $testSeat = New-SeatButton -Pc @{ Name = "DELETE-TEST-01"; X = 10; Y = 10; IsTeacher = $true }
    $form.Controls.Add($testSeat)
    $Script:SeatButtons = @($testSeat)
    $Script:SelectedSeats.Add($testSeat)
    $mouseDownMethod = [System.Windows.Forms.Control].GetMethod(
        "OnMouseDown",
        [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
    )
    if ($null -eq $mouseDownMethod) { throw "Could not locate Control.OnMouseDown for the UI regression test." }
    $rightClickArgs = [System.Windows.Forms.MouseEventArgs]::new(
        [System.Windows.Forms.MouseButtons]::Right, 1, 5, 5, 0
    )
    $mouseDownParameters = [object[]]::new(1)
    $mouseDownParameters[0] = $rightClickArgs

    # A right-click outside edit mode must not open a menu.
    $Script:EditMode = $false
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    Assert-SeatEdit "Right-click is ignored outside edit mode" ($null -eq $Script:ActiveSeatContextMenu)
    $Script:EditMode = $true

    # Trigger the real MouseDown handler and inspect the ContextMenuStrip it creates.
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click opens the seat context menu" ($null -ne $menu)
    $deleteMenuItem = $null
    foreach ($menuItem in $menu.Items) {
        if ($menuItem -is [System.Windows.Forms.ToolStripMenuItem] -and $menuItem.Name -eq "DeleteSeat") {
            $deleteMenuItem = $menuItem
            break
        }
    }
    if ($null -eq $deleteMenuItem) {
        $menuSummary = @($menu.Items | ForEach-Object { "{0}:{1}" -f $_.GetType().Name, $_.Text }) -join "; "
        Write-Output ("[INFO] Context menu items: {0}" -f $menuSummary)
    }
    Assert-SeatEdit "Context menu contains the delete command" ($null -ne $deleteMenuItem)

    # No: keep every collection, protection flag, selection and Undo state unchanged.
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Delete confirmation receives the target PC name" ($Script:LastConfirmedSeatName -eq "DELETE-TEST-01")
    Assert-SeatEdit "Choosing No keeps the button on the form" ($form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing No keeps seat and selection membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat -and $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing No preserves teacher protection and Undo state" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01") -and $Script:UndoStack.Count -eq 0)

    # Yes: use the same real menu click handler, then run the actual Undo function.
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::Yes
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    [System.Windows.Forms.Application]::DoEvents()
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click menu can be reopened after cancellation" ($null -ne $menu)
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Choosing Yes removes the button from the form" (-not $form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes seat and selection membership" ($Script:SeatButtons.Count -eq 0 -and -not $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes both protection registrations" (-not ($Script:TeacherPCs -contains "DELETE-TEST-01") -and -not ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Choosing Yes creates one Delete undo entry" ($Script:UndoStack.Count -eq 1 -and $Script:RightClickedBtn -eq $null)

    Invoke-Undo
    Assert-SeatEdit "Undo restores the deleted button and collection membership" ($form.Controls.Contains($testSeat) -and $Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat)
    Assert-SeatEdit "Undo restores teacher and self-teacher protection" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Undo restores IsTeacher and consumes the undo entry" ($testSeat.Tag.IsTeacher -eq $true -and $Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Seat layout persistence (isolated files) ====="
    $layoutTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("PCRoomManager-SeatLayout-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $layoutTestRoot)
    try {
        $Script:PcListPath = Join-Path $layoutTestRoot "pc_list.json"
        $Script:ConfigPath = Join-Path $layoutTestRoot "config.json"
        $Script:WindowWidth = 800
        $Script:WindowHeight = 600
        $Script:TeacherPCs = @("LAYOUT-TEACHER")
        $Script:SeatButtons = @()
        $layoutSeat = New-SeatButton -Pc @{
            Name = "LAYOUT-TEST-01"
            IP = "192.0.2.10"
            MAC = "00-11-22-33-44-55"
            X = 235
            Y = 175
            IsTeacher = $false
        }
        $layoutSeat.Location = New-Object System.Drawing.Point(235, 175)
        $form.Controls.Add($layoutSeat)
        $Script:SeatButtons = @($layoutSeat)
        [System.IO.File]::WriteAllText(
            $Script:ConfigPath,
            '{"ProtectEnabled":false,"TeacherPCs":["OLD-TEACHER"],"WindowWidth":640,"WindowHeight":480}',
            (New-Object System.Text.UTF8Encoding($true))
        )

        $layoutSaveResult = Save-PcListLayout
        Assert-SeatEdit "Layout save reports complete success" ($layoutSaveResult.Status -eq "Success" -and $layoutSaveResult.PcListSaved -and $layoutSaveResult.ConfigSaved)

        $savedPcList = @(ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:PcListPath -Raw -Encoding UTF8))
        Assert-SeatEdit "Saved layout preserves PC identity and network fields" ($savedPcList.Count -eq 1 -and $savedPcList[0].Name -eq "LAYOUT-TEST-01" -and $savedPcList[0].IP -eq "192.0.2.10" -and $savedPcList[0].MAC -eq "00-11-22-33-44-55")
        Assert-SeatEdit "Saved layout persists current X/Y coordinates" ($savedPcList[0].X -eq 235 -and $savedPcList[0].Y -eq 175)

        $savedConfig = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:ConfigPath -Raw -Encoding UTF8)
        Assert-SeatEdit "Layout save preserves existing ProtectEnabled setting" ($savedConfig.ProtectEnabled -eq $false)
        Assert-SeatEdit "Layout save updates teacher registrations and form size" (@($savedConfig.TeacherPCs).Count -eq 1 -and $savedConfig.TeacherPCs[0] -eq "LAYOUT-TEACHER" -and $savedConfig.WindowWidth -eq 800 -and $savedConfig.WindowHeight -eq 600)
        Assert-SeatEdit "Layout save leaves no temporary files behind" (@(Get-ChildItem -LiteralPath $layoutTestRoot -Filter "*.tmp" -File).Count -eq 0)

        # Reload both files through the same import functions used at application startup.
        $originalComputerName = $env:COMPUTERNAME
        try {
            $env:COMPUTERNAME = "PCRoomManager-ISOLATED-TEST"
            $Script:SelfTeacherPCs = @()
            $Script:TeacherPCs = @()
            $Script:ProtectEnabled = $true
            $Script:WindowWidth = $Script:CONST.WINDOW_WIDTH
            $Script:WindowHeight = $Script:CONST.WINDOW_HEIGHT
            Import-Config
            $reloadedSeats = Import-PcList
            Assert-SeatEdit "Reload restores the saved PC identity and network fields" ($reloadedSeats.Count -eq 1 -and $reloadedSeats[0].Name -eq "LAYOUT-TEST-01" -and $reloadedSeats[0].IP -eq "192.0.2.10" -and $reloadedSeats[0].MAC -eq "00-11-22-33-44-55")
            Assert-SeatEdit "Reload restores the saved seat coordinates" ($reloadedSeats[0].X -eq 235 -and $reloadedSeats[0].Y -eq 175)
            Assert-SeatEdit "Reload restores protection and teacher registration" ($Script:ProtectEnabled -eq $false -and $Script:TeacherPCs.Count -eq 1 -and $Script:TeacherPCs[0] -eq "LAYOUT-TEACHER")
            Assert-SeatEdit "Reload restores the saved window dimensions" ($Script:WindowWidth -eq 800 -and $Script:WindowHeight -eq 600)
        }
        finally {
            $env:COMPUTERNAME = $originalComputerName
        }
    }
    finally {
        if ($null -ne $layoutSeat -and -not $layoutSeat.IsDisposed) {
            $form.Controls.Remove($layoutSeat)
            $layoutSeat.Dispose()
        }
        if (Test-Path -LiteralPath $layoutTestRoot) {
            Remove-Item -LiteralPath $layoutTestRoot -Recurse -Force
        }
    }

    $Script:SeatDeleteConfirmation = $null
    $Script:EditMode = $false
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    Write-Output ""
    Write-Output ("[PASS] Seat edit regression checks: {0}" -f $script:TestCount)
    Write-Output "[INFO] Uses temporary WinForms controls and isolated temporary files only. No application data, network requests, or remote PC operations."
}
finally {
    if ($null -ne $Script:ActiveSeatContextMenu -and -not $Script:ActiveSeatContextMenu.IsDisposed) { $Script:ActiveSeatContextMenu.Dispose() }
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    if ($null -ne $form -and -not $form.IsDisposed) { $form.Dispose() }
    $Script:UndoStack.Clear()
}
 },
    @{ Name = "ToolTip"; Pattern = '(?m)^\$Script:ToolTip\s*=\s*\$null\s*(?:#.*)?

# Extract the actual event handlers and Undo function from the application source.
$dragStartText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragStart"
$dragMoveText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragMove"
$dragEndText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragEnd"
. ([scriptblock]::Create('$Script:SeatDragStart = ' + $dragStartText))
. ([scriptblock]::Create('$Script:SeatDragMove = ' + $dragMoveText))
. ([scriptblock]::Create('$Script:SeatDragEnd = ' + $dragEndText))
$undoText = (Get-AstFunction -Ast $ast -Name "Invoke-Undo").Extent.Text
. ([scriptblock]::Create($undoText))
$deleteText = (Get-AstFunction -Ast $ast -Name "Invoke-SeatDelete").Extent.Text
. ([scriptblock]::Create($deleteText))
$saveLayoutText = (Get-AstFunction -Ast $ast -Name "Save-PcListLayout").Extent.Text
. ([scriptblock]::Create($saveLayoutText))
$importPcListText = (Get-AstFunction -Ast $ast -Name "Import-PcList").Extent.Text
. ([scriptblock]::Create($importPcListText))
$importConfigText = (Get-AstFunction -Ast $ast -Name "Import-Config").Extent.Text
. ([scriptblock]::Create($importConfigText))
$convertJsonArrayText = (Get-AstFunction -Ast $ast -Name "ConvertFrom-JsonArray").Extent.Text
. ([scriptblock]::Create($convertJsonArrayText))
$newSeatText = (Get-AstFunction -Ast $ast -Name "New-SeatButton").Extent.Text
. ([scriptblock]::Create($newSeatText))

# Initialize only the constants and state required by Invoke-Undo.
$Script:CONST = @{ GRID_START_Y = 80; GRID_START_X = 20; GRID_COLS = 8; BTN_WIDTH = 100; BTN_HEIGHT = 60; SPACE_X = 18; SPACE_Y = 18; WINDOW_WIDTH = 1024; WINDOW_HEIGHT = 768 }
$Script:COLOR = @{ ONLINE = [System.Drawing.Color]::LightGreen; TEXT_NORMAL = [System.Drawing.Color]::Black; SELECTED = [System.Drawing.Color]::LightBlue; EDIT_MODE = [System.Drawing.Color]::LightGray }
$Script:UndoStack = New-Object System.Collections.Stack
$Script:SeatButtons = @()
$Script:TeacherPCs = @()
$Script:SelfTeacherPCs = @()
$Script:DragButton = $null
$Script:DragOffset = [System.Drawing.Point]::Empty
$Script:DragStartX = 0
$Script:DragStartY = 0
$Script:RightClickedBtn = $null
$Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]

$form = New-Object System.Windows.Forms.Form
$form.ClientSize = New-Object System.Drawing.Size(800, 600)

try {
    Write-Output "===== Seat drag and undo ====="
    $button = New-Object System.Windows.Forms.Button
    $button.Location = New-Object System.Drawing.Point(20, 110)
    $button.Size = New-Object System.Drawing.Size(100, 60)
    $button.Tag = @{ Name = "NORMAL-01"; X = 20; Y = 110 }
    $form.Controls.Add($button)
    $Script:SeatButtons = @($button)

    $startArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 5, 5, 0
    )
    $moveArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    $endArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    . $Script:SeatDragStart $button $startArgs
    Assert-SeatEdit "Drag start captures the selected button" ($null -ne $Script:DragButton -and $Script:DragButton -eq $button)
    Assert-SeatEdit "Drag start captures the pointer offset" ($Script:DragOffset.X -eq 5 -and $Script:DragOffset.Y -eq 5)

    . $Script:SeatDragMove $button $moveArgs
    $dragDiagnostic = "button=({0},{1}); tag=({2},{3}); dragButtonMatches={4}; formSize=({5},{6})" -f $button.Left, $button.Top, $button.Tag.X, $button.Tag.Y, ($Script:DragButton -eq $button), $form.ClientSize.Width, $form.ClientSize.Height
    Write-Output ("[INFO] Drag move result: " + $dragDiagnostic)
    Assert-SeatEdit "Drag updates the button coordinates ($dragDiagnostic)" ($button.Left -eq 50 -and $button.Top -eq 130)
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)

    . $Script:SeatDragEnd $button $endArgs
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)
    Assert-SeatEdit "Drag records one undo entry" ($Script:UndoStack.Count -eq 1)

    Invoke-Undo
    Assert-SeatEdit "Move undo restores button coordinates" ($button.Left -eq 20 -and $button.Top -eq 110)
    Assert-SeatEdit "Move undo restores Tag coordinates" ($button.Tag.X -eq 20 -and $button.Tag.Y -eq 110)
    Assert-SeatEdit "Undo entry is consumed" ($Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Delete undo and protected-seat restoration ====="
    $deletedButton = New-Object System.Windows.Forms.Button
    $deletedButton.Location = New-Object System.Drawing.Point(150, 110)
    $deletedButton.Size = New-Object System.Drawing.Size(100, 60)
    $deletedButton.Tag = @{ Name = "TEACHER-01"; X = 150; Y = 110; IsTeacher = $false }
    $Script:SeatButtons = @()
    $Script:TeacherPCs = @()
    $Script:SelfTeacherPCs = @()
    $form.Controls.Remove($deletedButton)
    $Script:UndoStack.Push([pscustomobject]@{
        Action = "Delete"
        Button = $deletedButton
        WasTeacher = $true
        WasSelf = $false
    })

    Invoke-Undo
    Assert-SeatEdit "Delete undo restores the button to the form" ($form.Controls.Contains($deletedButton))
    Assert-SeatEdit "Delete undo restores SeatButtons membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $deletedButton)
    Assert-SeatEdit "Delete undo restores teacher PC registration" ($Script:TeacherPCs -contains "TEACHER-01")
    Assert-SeatEdit "Delete undo restores the IsTeacher flag" ($deletedButton.Tag.IsTeacher -eq $true)
    Assert-SeatEdit "Delete undo reattaches drag event handlers" ($undoText -match "Add_MouseDown" -and $undoText -match "Add_MouseMove" -and $undoText -match "Add_MouseUp")

    Write-Output ""
    Write-Output "===== Delete operation safety checks (AST) ====="
    Assert-SeatEdit "Delete asks for Yes/No confirmation" ($deleteText -match 'MessageBoxButtons\]::YesNo')
    Assert-SeatEdit "Delete is cancelled unless Yes is selected" ($deleteText -match 'DialogResult\]::Yes')
    Assert-SeatEdit "Teacher and self-teacher flags are captured before deletion" ($deleteText -match '(?s)\$wasTeacher\s*=.*TeacherPCs' -and $deleteText -match '(?s)\$wasSelf\s*=.*SelfTeacherPCs')
    Assert-SeatEdit "Deletion removes the seat from the collection and form" ($deleteText -match '(?s)\$Script:SeatButtons\s*=.*Where-Object' -and $deleteText -match '\$Form\.Controls\.Remove\(\$Button\)')
    Assert-SeatEdit "Deletion stores its state in the undo stack" ($deleteText -match 'Action\s*=\s*["'']Delete["'']' -and $deleteText -match 'WasTeacher\s*=\s*\$wasTeacher' -and $deleteText -match 'WasSelf\s*=\s*\$wasSelf')
    Assert-SeatEdit "Right-click handler invokes the shared deletion routine" ($newSeatText -match 'Invoke-SeatDelete' -and $newSeatText -match 'ContextMenuStrip')

    Write-Output ""
    Write-Output "===== Right-click menu and delete confirmation (automated UI) ====="
    $Script:EditMode = $true
    $Script:TeacherPCs = @("DELETE-TEST-01")
    $Script:SelfTeacherPCs = @("DELETE-TEST-01")
    $Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
    $Script:UndoStack.Clear()
    $Script:SeatButtons = @()
    $Script:RightClickedBtn = $null
    $Script:ActiveSeatContextMenu = $null
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::No
    $Script:LastConfirmedSeatName = $null
    $Script:SeatDeleteConfirmation = {
        param([string]$SeatName)
        $script:LastConfirmedSeatName = $SeatName
        return $script:NextDeleteConfirmation
    }
    $Script:ToolTip = New-Object System.Windows.Forms.ToolTip
    $form.StartPosition = "Manual"
    $form.Location = New-Object System.Drawing.Point(-32000, -32000)
    $form.ShowInTaskbar = $false
    $form.Opacity = 0
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()

    $testSeat = New-SeatButton -Pc @{ Name = "DELETE-TEST-01"; X = 10; Y = 10; IsTeacher = $true }
    $form.Controls.Add($testSeat)
    $Script:SeatButtons = @($testSeat)
    $Script:SelectedSeats.Add($testSeat)
    $mouseDownMethod = [System.Windows.Forms.Control].GetMethod(
        "OnMouseDown",
        [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
    )
    if ($null -eq $mouseDownMethod) { throw "Could not locate Control.OnMouseDown for the UI regression test." }
    $rightClickArgs = [System.Windows.Forms.MouseEventArgs]::new(
        [System.Windows.Forms.MouseButtons]::Right, 1, 5, 5, 0
    )
    $mouseDownParameters = [object[]]::new(1)
    $mouseDownParameters[0] = $rightClickArgs

    # A right-click outside edit mode must not open a menu.
    $Script:EditMode = $false
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    Assert-SeatEdit "Right-click is ignored outside edit mode" ($null -eq $Script:ActiveSeatContextMenu)
    $Script:EditMode = $true

    # Trigger the real MouseDown handler and inspect the ContextMenuStrip it creates.
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click opens the seat context menu" ($null -ne $menu)
    $deleteMenuItem = $null
    foreach ($menuItem in $menu.Items) {
        if ($menuItem -is [System.Windows.Forms.ToolStripMenuItem] -and $menuItem.Name -eq "DeleteSeat") {
            $deleteMenuItem = $menuItem
            break
        }
    }
    if ($null -eq $deleteMenuItem) {
        $menuSummary = @($menu.Items | ForEach-Object { "{0}:{1}" -f $_.GetType().Name, $_.Text }) -join "; "
        Write-Output ("[INFO] Context menu items: {0}" -f $menuSummary)
    }
    Assert-SeatEdit "Context menu contains the delete command" ($null -ne $deleteMenuItem)

    # No: keep every collection, protection flag, selection and Undo state unchanged.
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Delete confirmation receives the target PC name" ($Script:LastConfirmedSeatName -eq "DELETE-TEST-01")
    Assert-SeatEdit "Choosing No keeps the button on the form" ($form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing No keeps seat and selection membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat -and $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing No preserves teacher protection and Undo state" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01") -and $Script:UndoStack.Count -eq 0)

    # Yes: use the same real menu click handler, then run the actual Undo function.
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::Yes
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    [System.Windows.Forms.Application]::DoEvents()
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click menu can be reopened after cancellation" ($null -ne $menu)
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Choosing Yes removes the button from the form" (-not $form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes seat and selection membership" ($Script:SeatButtons.Count -eq 0 -and -not $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes both protection registrations" (-not ($Script:TeacherPCs -contains "DELETE-TEST-01") -and -not ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Choosing Yes creates one Delete undo entry" ($Script:UndoStack.Count -eq 1 -and $Script:RightClickedBtn -eq $null)

    Invoke-Undo
    Assert-SeatEdit "Undo restores the deleted button and collection membership" ($form.Controls.Contains($testSeat) -and $Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat)
    Assert-SeatEdit "Undo restores teacher and self-teacher protection" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Undo restores IsTeacher and consumes the undo entry" ($testSeat.Tag.IsTeacher -eq $true -and $Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Seat layout persistence (isolated files) ====="
    $layoutTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("PCRoomManager-SeatLayout-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $layoutTestRoot)
    try {
        $Script:PcListPath = Join-Path $layoutTestRoot "pc_list.json"
        $Script:ConfigPath = Join-Path $layoutTestRoot "config.json"
        $Script:WindowWidth = 800
        $Script:WindowHeight = 600
        $Script:TeacherPCs = @("LAYOUT-TEACHER")
        $Script:SeatButtons = @()
        $layoutSeat = New-SeatButton -Pc @{
            Name = "LAYOUT-TEST-01"
            IP = "192.0.2.10"
            MAC = "00-11-22-33-44-55"
            X = 235
            Y = 175
            IsTeacher = $false
        }
        $layoutSeat.Location = New-Object System.Drawing.Point(235, 175)
        $form.Controls.Add($layoutSeat)
        $Script:SeatButtons = @($layoutSeat)
        [System.IO.File]::WriteAllText(
            $Script:ConfigPath,
            '{"ProtectEnabled":false,"TeacherPCs":["OLD-TEACHER"],"WindowWidth":640,"WindowHeight":480}',
            (New-Object System.Text.UTF8Encoding($true))
        )

        $layoutSaveResult = Save-PcListLayout
        Assert-SeatEdit "Layout save reports complete success" ($layoutSaveResult.Status -eq "Success" -and $layoutSaveResult.PcListSaved -and $layoutSaveResult.ConfigSaved)

        $savedPcList = @(ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:PcListPath -Raw -Encoding UTF8))
        Assert-SeatEdit "Saved layout preserves PC identity and network fields" ($savedPcList.Count -eq 1 -and $savedPcList[0].Name -eq "LAYOUT-TEST-01" -and $savedPcList[0].IP -eq "192.0.2.10" -and $savedPcList[0].MAC -eq "00-11-22-33-44-55")
        Assert-SeatEdit "Saved layout persists current X/Y coordinates" ($savedPcList[0].X -eq 235 -and $savedPcList[0].Y -eq 175)

        $savedConfig = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:ConfigPath -Raw -Encoding UTF8)
        Assert-SeatEdit "Layout save preserves existing ProtectEnabled setting" ($savedConfig.ProtectEnabled -eq $false)
        Assert-SeatEdit "Layout save updates teacher registrations and form size" (@($savedConfig.TeacherPCs).Count -eq 1 -and $savedConfig.TeacherPCs[0] -eq "LAYOUT-TEACHER" -and $savedConfig.WindowWidth -eq 800 -and $savedConfig.WindowHeight -eq 600)
        Assert-SeatEdit "Layout save leaves no temporary files behind" (@(Get-ChildItem -LiteralPath $layoutTestRoot -Filter "*.tmp" -File).Count -eq 0)

        # Reload both files through the same import functions used at application startup.
        $originalComputerName = $env:COMPUTERNAME
        try {
            $env:COMPUTERNAME = "PCRoomManager-ISOLATED-TEST"
            $Script:SelfTeacherPCs = @()
            $Script:TeacherPCs = @()
            $Script:ProtectEnabled = $true
            $Script:WindowWidth = $Script:CONST.WINDOW_WIDTH
            $Script:WindowHeight = $Script:CONST.WINDOW_HEIGHT
            Import-Config
            $reloadedSeats = Import-PcList
            Assert-SeatEdit "Reload restores the saved PC identity and network fields" ($reloadedSeats.Count -eq 1 -and $reloadedSeats[0].Name -eq "LAYOUT-TEST-01" -and $reloadedSeats[0].IP -eq "192.0.2.10" -and $reloadedSeats[0].MAC -eq "00-11-22-33-44-55")
            Assert-SeatEdit "Reload restores the saved seat coordinates" ($reloadedSeats[0].X -eq 235 -and $reloadedSeats[0].Y -eq 175)
            Assert-SeatEdit "Reload restores protection and teacher registration" ($Script:ProtectEnabled -eq $false -and $Script:TeacherPCs.Count -eq 1 -and $Script:TeacherPCs[0] -eq "LAYOUT-TEACHER")
            Assert-SeatEdit "Reload restores the saved window dimensions" ($Script:WindowWidth -eq 800 -and $Script:WindowHeight -eq 600)
        }
        finally {
            $env:COMPUTERNAME = $originalComputerName
        }
    }
    finally {
        if ($null -ne $layoutSeat -and -not $layoutSeat.IsDisposed) {
            $form.Controls.Remove($layoutSeat)
            $layoutSeat.Dispose()
        }
        if (Test-Path -LiteralPath $layoutTestRoot) {
            Remove-Item -LiteralPath $layoutTestRoot -Recurse -Force
        }
    }

    $Script:SeatDeleteConfirmation = $null
    $Script:EditMode = $false
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    Write-Output ""
    Write-Output ("[PASS] Seat edit regression checks: {0}" -f $script:TestCount)
    Write-Output "[INFO] Uses temporary WinForms controls and isolated temporary files only. No application data, network requests, or remote PC operations."
}
finally {
    if ($null -ne $Script:ActiveSeatContextMenu -and -not $Script:ActiveSeatContextMenu.IsDisposed) { $Script:ActiveSeatContextMenu.Dispose() }
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    if ($null -ne $form -and -not $form.IsDisposed) { $form.Dispose() }
    $Script:UndoStack.Clear()
}
 },
    @{ Name = "CloseWaitTimer"; Pattern = '(?m)^\$Script:CloseWaitTimer\s*=\s*\$null\s*(?:#.*)?

# Extract the actual event handlers and Undo function from the application source.
$dragStartText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragStart"
$dragMoveText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragMove"
$dragEndText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragEnd"
. ([scriptblock]::Create('$Script:SeatDragStart = ' + $dragStartText))
. ([scriptblock]::Create('$Script:SeatDragMove = ' + $dragMoveText))
. ([scriptblock]::Create('$Script:SeatDragEnd = ' + $dragEndText))
$undoText = (Get-AstFunction -Ast $ast -Name "Invoke-Undo").Extent.Text
. ([scriptblock]::Create($undoText))
$deleteText = (Get-AstFunction -Ast $ast -Name "Invoke-SeatDelete").Extent.Text
. ([scriptblock]::Create($deleteText))
$saveLayoutText = (Get-AstFunction -Ast $ast -Name "Save-PcListLayout").Extent.Text
. ([scriptblock]::Create($saveLayoutText))
$importPcListText = (Get-AstFunction -Ast $ast -Name "Import-PcList").Extent.Text
. ([scriptblock]::Create($importPcListText))
$importConfigText = (Get-AstFunction -Ast $ast -Name "Import-Config").Extent.Text
. ([scriptblock]::Create($importConfigText))
$convertJsonArrayText = (Get-AstFunction -Ast $ast -Name "ConvertFrom-JsonArray").Extent.Text
. ([scriptblock]::Create($convertJsonArrayText))
$newSeatText = (Get-AstFunction -Ast $ast -Name "New-SeatButton").Extent.Text
. ([scriptblock]::Create($newSeatText))

# Initialize only the constants and state required by Invoke-Undo.
$Script:CONST = @{ GRID_START_Y = 80; GRID_START_X = 20; GRID_COLS = 8; BTN_WIDTH = 100; BTN_HEIGHT = 60; SPACE_X = 18; SPACE_Y = 18; WINDOW_WIDTH = 1024; WINDOW_HEIGHT = 768 }
$Script:COLOR = @{ ONLINE = [System.Drawing.Color]::LightGreen; TEXT_NORMAL = [System.Drawing.Color]::Black; SELECTED = [System.Drawing.Color]::LightBlue; EDIT_MODE = [System.Drawing.Color]::LightGray }
$Script:UndoStack = New-Object System.Collections.Stack
$Script:SeatButtons = @()
$Script:TeacherPCs = @()
$Script:SelfTeacherPCs = @()
$Script:DragButton = $null
$Script:DragOffset = [System.Drawing.Point]::Empty
$Script:DragStartX = 0
$Script:DragStartY = 0
$Script:RightClickedBtn = $null
$Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]

$form = New-Object System.Windows.Forms.Form
$form.ClientSize = New-Object System.Drawing.Size(800, 600)

try {
    Write-Output "===== Seat drag and undo ====="
    $button = New-Object System.Windows.Forms.Button
    $button.Location = New-Object System.Drawing.Point(20, 110)
    $button.Size = New-Object System.Drawing.Size(100, 60)
    $button.Tag = @{ Name = "NORMAL-01"; X = 20; Y = 110 }
    $form.Controls.Add($button)
    $Script:SeatButtons = @($button)

    $startArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 5, 5, 0
    )
    $moveArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    $endArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    . $Script:SeatDragStart $button $startArgs
    Assert-SeatEdit "Drag start captures the selected button" ($null -ne $Script:DragButton -and $Script:DragButton -eq $button)
    Assert-SeatEdit "Drag start captures the pointer offset" ($Script:DragOffset.X -eq 5 -and $Script:DragOffset.Y -eq 5)

    . $Script:SeatDragMove $button $moveArgs
    $dragDiagnostic = "button=({0},{1}); tag=({2},{3}); dragButtonMatches={4}; formSize=({5},{6})" -f $button.Left, $button.Top, $button.Tag.X, $button.Tag.Y, ($Script:DragButton -eq $button), $form.ClientSize.Width, $form.ClientSize.Height
    Write-Output ("[INFO] Drag move result: " + $dragDiagnostic)
    Assert-SeatEdit "Drag updates the button coordinates ($dragDiagnostic)" ($button.Left -eq 50 -and $button.Top -eq 130)
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)

    . $Script:SeatDragEnd $button $endArgs
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)
    Assert-SeatEdit "Drag records one undo entry" ($Script:UndoStack.Count -eq 1)

    Invoke-Undo
    Assert-SeatEdit "Move undo restores button coordinates" ($button.Left -eq 20 -and $button.Top -eq 110)
    Assert-SeatEdit "Move undo restores Tag coordinates" ($button.Tag.X -eq 20 -and $button.Tag.Y -eq 110)
    Assert-SeatEdit "Undo entry is consumed" ($Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Delete undo and protected-seat restoration ====="
    $deletedButton = New-Object System.Windows.Forms.Button
    $deletedButton.Location = New-Object System.Drawing.Point(150, 110)
    $deletedButton.Size = New-Object System.Drawing.Size(100, 60)
    $deletedButton.Tag = @{ Name = "TEACHER-01"; X = 150; Y = 110; IsTeacher = $false }
    $Script:SeatButtons = @()
    $Script:TeacherPCs = @()
    $Script:SelfTeacherPCs = @()
    $form.Controls.Remove($deletedButton)
    $Script:UndoStack.Push([pscustomobject]@{
        Action = "Delete"
        Button = $deletedButton
        WasTeacher = $true
        WasSelf = $false
    })

    Invoke-Undo
    Assert-SeatEdit "Delete undo restores the button to the form" ($form.Controls.Contains($deletedButton))
    Assert-SeatEdit "Delete undo restores SeatButtons membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $deletedButton)
    Assert-SeatEdit "Delete undo restores teacher PC registration" ($Script:TeacherPCs -contains "TEACHER-01")
    Assert-SeatEdit "Delete undo restores the IsTeacher flag" ($deletedButton.Tag.IsTeacher -eq $true)
    Assert-SeatEdit "Delete undo reattaches drag event handlers" ($undoText -match "Add_MouseDown" -and $undoText -match "Add_MouseMove" -and $undoText -match "Add_MouseUp")

    Write-Output ""
    Write-Output "===== Delete operation safety checks (AST) ====="
    Assert-SeatEdit "Delete asks for Yes/No confirmation" ($deleteText -match 'MessageBoxButtons\]::YesNo')
    Assert-SeatEdit "Delete is cancelled unless Yes is selected" ($deleteText -match 'DialogResult\]::Yes')
    Assert-SeatEdit "Teacher and self-teacher flags are captured before deletion" ($deleteText -match '(?s)\$wasTeacher\s*=.*TeacherPCs' -and $deleteText -match '(?s)\$wasSelf\s*=.*SelfTeacherPCs')
    Assert-SeatEdit "Deletion removes the seat from the collection and form" ($deleteText -match '(?s)\$Script:SeatButtons\s*=.*Where-Object' -and $deleteText -match '\$Form\.Controls\.Remove\(\$Button\)')
    Assert-SeatEdit "Deletion stores its state in the undo stack" ($deleteText -match 'Action\s*=\s*["'']Delete["'']' -and $deleteText -match 'WasTeacher\s*=\s*\$wasTeacher' -and $deleteText -match 'WasSelf\s*=\s*\$wasSelf')
    Assert-SeatEdit "Right-click handler invokes the shared deletion routine" ($newSeatText -match 'Invoke-SeatDelete' -and $newSeatText -match 'ContextMenuStrip')

    Write-Output ""
    Write-Output "===== Right-click menu and delete confirmation (automated UI) ====="
    $Script:EditMode = $true
    $Script:TeacherPCs = @("DELETE-TEST-01")
    $Script:SelfTeacherPCs = @("DELETE-TEST-01")
    $Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
    $Script:UndoStack.Clear()
    $Script:SeatButtons = @()
    $Script:RightClickedBtn = $null
    $Script:ActiveSeatContextMenu = $null
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::No
    $Script:LastConfirmedSeatName = $null
    $Script:SeatDeleteConfirmation = {
        param([string]$SeatName)
        $script:LastConfirmedSeatName = $SeatName
        return $script:NextDeleteConfirmation
    }
    $Script:ToolTip = New-Object System.Windows.Forms.ToolTip
    $form.StartPosition = "Manual"
    $form.Location = New-Object System.Drawing.Point(-32000, -32000)
    $form.ShowInTaskbar = $false
    $form.Opacity = 0
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()

    $testSeat = New-SeatButton -Pc @{ Name = "DELETE-TEST-01"; X = 10; Y = 10; IsTeacher = $true }
    $form.Controls.Add($testSeat)
    $Script:SeatButtons = @($testSeat)
    $Script:SelectedSeats.Add($testSeat)
    $mouseDownMethod = [System.Windows.Forms.Control].GetMethod(
        "OnMouseDown",
        [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
    )
    if ($null -eq $mouseDownMethod) { throw "Could not locate Control.OnMouseDown for the UI regression test." }
    $rightClickArgs = [System.Windows.Forms.MouseEventArgs]::new(
        [System.Windows.Forms.MouseButtons]::Right, 1, 5, 5, 0
    )
    $mouseDownParameters = [object[]]::new(1)
    $mouseDownParameters[0] = $rightClickArgs

    # A right-click outside edit mode must not open a menu.
    $Script:EditMode = $false
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    Assert-SeatEdit "Right-click is ignored outside edit mode" ($null -eq $Script:ActiveSeatContextMenu)
    $Script:EditMode = $true

    # Trigger the real MouseDown handler and inspect the ContextMenuStrip it creates.
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click opens the seat context menu" ($null -ne $menu)
    $deleteMenuItem = $null
    foreach ($menuItem in $menu.Items) {
        if ($menuItem -is [System.Windows.Forms.ToolStripMenuItem] -and $menuItem.Name -eq "DeleteSeat") {
            $deleteMenuItem = $menuItem
            break
        }
    }
    if ($null -eq $deleteMenuItem) {
        $menuSummary = @($menu.Items | ForEach-Object { "{0}:{1}" -f $_.GetType().Name, $_.Text }) -join "; "
        Write-Output ("[INFO] Context menu items: {0}" -f $menuSummary)
    }
    Assert-SeatEdit "Context menu contains the delete command" ($null -ne $deleteMenuItem)

    # No: keep every collection, protection flag, selection and Undo state unchanged.
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Delete confirmation receives the target PC name" ($Script:LastConfirmedSeatName -eq "DELETE-TEST-01")
    Assert-SeatEdit "Choosing No keeps the button on the form" ($form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing No keeps seat and selection membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat -and $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing No preserves teacher protection and Undo state" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01") -and $Script:UndoStack.Count -eq 0)

    # Yes: use the same real menu click handler, then run the actual Undo function.
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::Yes
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    [System.Windows.Forms.Application]::DoEvents()
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click menu can be reopened after cancellation" ($null -ne $menu)
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Choosing Yes removes the button from the form" (-not $form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes seat and selection membership" ($Script:SeatButtons.Count -eq 0 -and -not $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes both protection registrations" (-not ($Script:TeacherPCs -contains "DELETE-TEST-01") -and -not ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Choosing Yes creates one Delete undo entry" ($Script:UndoStack.Count -eq 1 -and $Script:RightClickedBtn -eq $null)

    Invoke-Undo
    Assert-SeatEdit "Undo restores the deleted button and collection membership" ($form.Controls.Contains($testSeat) -and $Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat)
    Assert-SeatEdit "Undo restores teacher and self-teacher protection" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Undo restores IsTeacher and consumes the undo entry" ($testSeat.Tag.IsTeacher -eq $true -and $Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Seat layout persistence (isolated files) ====="
    $layoutTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("PCRoomManager-SeatLayout-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $layoutTestRoot)
    try {
        $Script:PcListPath = Join-Path $layoutTestRoot "pc_list.json"
        $Script:ConfigPath = Join-Path $layoutTestRoot "config.json"
        $Script:WindowWidth = 800
        $Script:WindowHeight = 600
        $Script:TeacherPCs = @("LAYOUT-TEACHER")
        $Script:SeatButtons = @()
        $layoutSeat = New-SeatButton -Pc @{
            Name = "LAYOUT-TEST-01"
            IP = "192.0.2.10"
            MAC = "00-11-22-33-44-55"
            X = 235
            Y = 175
            IsTeacher = $false
        }
        $layoutSeat.Location = New-Object System.Drawing.Point(235, 175)
        $form.Controls.Add($layoutSeat)
        $Script:SeatButtons = @($layoutSeat)
        [System.IO.File]::WriteAllText(
            $Script:ConfigPath,
            '{"ProtectEnabled":false,"TeacherPCs":["OLD-TEACHER"],"WindowWidth":640,"WindowHeight":480}',
            (New-Object System.Text.UTF8Encoding($true))
        )

        $layoutSaveResult = Save-PcListLayout
        Assert-SeatEdit "Layout save reports complete success" ($layoutSaveResult.Status -eq "Success" -and $layoutSaveResult.PcListSaved -and $layoutSaveResult.ConfigSaved)

        $savedPcList = @(ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:PcListPath -Raw -Encoding UTF8))
        Assert-SeatEdit "Saved layout preserves PC identity and network fields" ($savedPcList.Count -eq 1 -and $savedPcList[0].Name -eq "LAYOUT-TEST-01" -and $savedPcList[0].IP -eq "192.0.2.10" -and $savedPcList[0].MAC -eq "00-11-22-33-44-55")
        Assert-SeatEdit "Saved layout persists current X/Y coordinates" ($savedPcList[0].X -eq 235 -and $savedPcList[0].Y -eq 175)

        $savedConfig = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:ConfigPath -Raw -Encoding UTF8)
        Assert-SeatEdit "Layout save preserves existing ProtectEnabled setting" ($savedConfig.ProtectEnabled -eq $false)
        Assert-SeatEdit "Layout save updates teacher registrations and form size" (@($savedConfig.TeacherPCs).Count -eq 1 -and $savedConfig.TeacherPCs[0] -eq "LAYOUT-TEACHER" -and $savedConfig.WindowWidth -eq 800 -and $savedConfig.WindowHeight -eq 600)
        Assert-SeatEdit "Layout save leaves no temporary files behind" (@(Get-ChildItem -LiteralPath $layoutTestRoot -Filter "*.tmp" -File).Count -eq 0)

        # Reload both files through the same import functions used at application startup.
        $originalComputerName = $env:COMPUTERNAME
        try {
            $env:COMPUTERNAME = "PCRoomManager-ISOLATED-TEST"
            $Script:SelfTeacherPCs = @()
            $Script:TeacherPCs = @()
            $Script:ProtectEnabled = $true
            $Script:WindowWidth = $Script:CONST.WINDOW_WIDTH
            $Script:WindowHeight = $Script:CONST.WINDOW_HEIGHT
            Import-Config
            $reloadedSeats = Import-PcList
            Assert-SeatEdit "Reload restores the saved PC identity and network fields" ($reloadedSeats.Count -eq 1 -and $reloadedSeats[0].Name -eq "LAYOUT-TEST-01" -and $reloadedSeats[0].IP -eq "192.0.2.10" -and $reloadedSeats[0].MAC -eq "00-11-22-33-44-55")
            Assert-SeatEdit "Reload restores the saved seat coordinates" ($reloadedSeats[0].X -eq 235 -and $reloadedSeats[0].Y -eq 175)
            Assert-SeatEdit "Reload restores protection and teacher registration" ($Script:ProtectEnabled -eq $false -and $Script:TeacherPCs.Count -eq 1 -and $Script:TeacherPCs[0] -eq "LAYOUT-TEACHER")
            Assert-SeatEdit "Reload restores the saved window dimensions" ($Script:WindowWidth -eq 800 -and $Script:WindowHeight -eq 600)
        }
        finally {
            $env:COMPUTERNAME = $originalComputerName
        }
    }
    finally {
        if ($null -ne $layoutSeat -and -not $layoutSeat.IsDisposed) {
            $form.Controls.Remove($layoutSeat)
            $layoutSeat.Dispose()
        }
        if (Test-Path -LiteralPath $layoutTestRoot) {
            Remove-Item -LiteralPath $layoutTestRoot -Recurse -Force
        }
    }

    $Script:SeatDeleteConfirmation = $null
    $Script:EditMode = $false
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    Write-Output ""
    Write-Output ("[PASS] Seat edit regression checks: {0}" -f $script:TestCount)
    Write-Output "[INFO] Uses temporary WinForms controls and isolated temporary files only. No application data, network requests, or remote PC operations."
}
finally {
    if ($null -ne $Script:ActiveSeatContextMenu -and -not $Script:ActiveSeatContextMenu.IsDisposed) { $Script:ActiveSeatContextMenu.Dispose() }
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    if ($null -ne $form -and -not $form.IsDisposed) { $form.Dispose() }
    $Script:UndoStack.Clear()
}
 }
)
foreach ($stateVariable in $startupStateVariables) {
    $initialization = [regex]::Matches($appSource, $stateVariable.Pattern)
    Assert-SeatEdit ("{0} is initialized exactly once before Form.Shown" -f $stateVariable.Name) (
        $initialization.Count -eq 1 -and
        $shownRegistration.Success -and
        $initialization[0].Index -lt $shownRegistration.Index
    )
}


# Extract the actual event handlers and Undo function from the application source.
$dragStartText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragStart"
$dragMoveText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragMove"
$dragEndText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragEnd"
. ([scriptblock]::Create('$Script:SeatDragStart = ' + $dragStartText))
. ([scriptblock]::Create('$Script:SeatDragMove = ' + $dragMoveText))
. ([scriptblock]::Create('$Script:SeatDragEnd = ' + $dragEndText))
$undoText = (Get-AstFunction -Ast $ast -Name "Invoke-Undo").Extent.Text
. ([scriptblock]::Create($undoText))
$deleteText = (Get-AstFunction -Ast $ast -Name "Invoke-SeatDelete").Extent.Text
. ([scriptblock]::Create($deleteText))
$saveLayoutText = (Get-AstFunction -Ast $ast -Name "Save-PcListLayout").Extent.Text
. ([scriptblock]::Create($saveLayoutText))
$importPcListText = (Get-AstFunction -Ast $ast -Name "Import-PcList").Extent.Text
. ([scriptblock]::Create($importPcListText))
$importConfigText = (Get-AstFunction -Ast $ast -Name "Import-Config").Extent.Text
. ([scriptblock]::Create($importConfigText))
$convertJsonArrayText = (Get-AstFunction -Ast $ast -Name "ConvertFrom-JsonArray").Extent.Text
. ([scriptblock]::Create($convertJsonArrayText))
$newSeatText = (Get-AstFunction -Ast $ast -Name "New-SeatButton").Extent.Text
. ([scriptblock]::Create($newSeatText))

# Initialize only the constants and state required by Invoke-Undo.
$Script:CONST = @{ GRID_START_Y = 80; GRID_START_X = 20; GRID_COLS = 8; BTN_WIDTH = 100; BTN_HEIGHT = 60; SPACE_X = 18; SPACE_Y = 18; WINDOW_WIDTH = 1024; WINDOW_HEIGHT = 768 }
$Script:COLOR = @{ ONLINE = [System.Drawing.Color]::LightGreen; TEXT_NORMAL = [System.Drawing.Color]::Black; SELECTED = [System.Drawing.Color]::LightBlue; EDIT_MODE = [System.Drawing.Color]::LightGray }
$Script:UndoStack = New-Object System.Collections.Stack
$Script:SeatButtons = @()
$Script:TeacherPCs = @()
$Script:SelfTeacherPCs = @()
$Script:DragButton = $null
$Script:DragOffset = [System.Drawing.Point]::Empty
$Script:DragStartX = 0
$Script:DragStartY = 0
$Script:RightClickedBtn = $null
$Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]

$form = New-Object System.Windows.Forms.Form
$form.ClientSize = New-Object System.Drawing.Size(800, 600)

try {
    Write-Output "===== Seat drag and undo ====="
    $button = New-Object System.Windows.Forms.Button
    $button.Location = New-Object System.Drawing.Point(20, 110)
    $button.Size = New-Object System.Drawing.Size(100, 60)
    $button.Tag = @{ Name = "NORMAL-01"; X = 20; Y = 110 }
    $form.Controls.Add($button)
    $Script:SeatButtons = @($button)

    $startArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 5, 5, 0
    )
    $moveArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    $endArgs = New-Object System.Windows.Forms.MouseEventArgs(
        [System.Windows.Forms.MouseButtons]::Left, 1, 35, 25, 0
    )
    . $Script:SeatDragStart $button $startArgs
    Assert-SeatEdit "Drag start captures the selected button" ($null -ne $Script:DragButton -and $Script:DragButton -eq $button)
    Assert-SeatEdit "Drag start captures the pointer offset" ($Script:DragOffset.X -eq 5 -and $Script:DragOffset.Y -eq 5)

    . $Script:SeatDragMove $button $moveArgs
    $dragDiagnostic = "button=({0},{1}); tag=({2},{3}); dragButtonMatches={4}; formSize=({5},{6})" -f $button.Left, $button.Top, $button.Tag.X, $button.Tag.Y, ($Script:DragButton -eq $button), $form.ClientSize.Width, $form.ClientSize.Height
    Write-Output ("[INFO] Drag move result: " + $dragDiagnostic)
    Assert-SeatEdit "Drag updates the button coordinates ($dragDiagnostic)" ($button.Left -eq 50 -and $button.Top -eq 130)
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)

    . $Script:SeatDragEnd $button $endArgs
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)
    Assert-SeatEdit "Drag records one undo entry" ($Script:UndoStack.Count -eq 1)

    Invoke-Undo
    Assert-SeatEdit "Move undo restores button coordinates" ($button.Left -eq 20 -and $button.Top -eq 110)
    Assert-SeatEdit "Move undo restores Tag coordinates" ($button.Tag.X -eq 20 -and $button.Tag.Y -eq 110)
    Assert-SeatEdit "Undo entry is consumed" ($Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Delete undo and protected-seat restoration ====="
    $deletedButton = New-Object System.Windows.Forms.Button
    $deletedButton.Location = New-Object System.Drawing.Point(150, 110)
    $deletedButton.Size = New-Object System.Drawing.Size(100, 60)
    $deletedButton.Tag = @{ Name = "TEACHER-01"; X = 150; Y = 110; IsTeacher = $false }
    $Script:SeatButtons = @()
    $Script:TeacherPCs = @()
    $Script:SelfTeacherPCs = @()
    $form.Controls.Remove($deletedButton)
    $Script:UndoStack.Push([pscustomobject]@{
        Action = "Delete"
        Button = $deletedButton
        WasTeacher = $true
        WasSelf = $false
    })

    Invoke-Undo
    Assert-SeatEdit "Delete undo restores the button to the form" ($form.Controls.Contains($deletedButton))
    Assert-SeatEdit "Delete undo restores SeatButtons membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $deletedButton)
    Assert-SeatEdit "Delete undo restores teacher PC registration" ($Script:TeacherPCs -contains "TEACHER-01")
    Assert-SeatEdit "Delete undo restores the IsTeacher flag" ($deletedButton.Tag.IsTeacher -eq $true)
    Assert-SeatEdit "Delete undo reattaches drag event handlers" ($undoText -match "Add_MouseDown" -and $undoText -match "Add_MouseMove" -and $undoText -match "Add_MouseUp")

    Write-Output ""
    Write-Output "===== Delete operation safety checks (AST) ====="
    Assert-SeatEdit "Delete asks for Yes/No confirmation" ($deleteText -match 'MessageBoxButtons\]::YesNo')
    Assert-SeatEdit "Delete is cancelled unless Yes is selected" ($deleteText -match 'DialogResult\]::Yes')
    Assert-SeatEdit "Teacher and self-teacher flags are captured before deletion" ($deleteText -match '(?s)\$wasTeacher\s*=.*TeacherPCs' -and $deleteText -match '(?s)\$wasSelf\s*=.*SelfTeacherPCs')
    Assert-SeatEdit "Deletion removes the seat from the collection and form" ($deleteText -match '(?s)\$Script:SeatButtons\s*=.*Where-Object' -and $deleteText -match '\$Form\.Controls\.Remove\(\$Button\)')
    Assert-SeatEdit "Deletion stores its state in the undo stack" ($deleteText -match 'Action\s*=\s*["'']Delete["'']' -and $deleteText -match 'WasTeacher\s*=\s*\$wasTeacher' -and $deleteText -match 'WasSelf\s*=\s*\$wasSelf')
    Assert-SeatEdit "Right-click handler invokes the shared deletion routine" ($newSeatText -match 'Invoke-SeatDelete' -and $newSeatText -match 'ContextMenuStrip')

    Write-Output ""
    Write-Output "===== Right-click menu and delete confirmation (automated UI) ====="
    $Script:EditMode = $true
    $Script:TeacherPCs = @("DELETE-TEST-01")
    $Script:SelfTeacherPCs = @("DELETE-TEST-01")
    $Script:SelectedSeats = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
    $Script:UndoStack.Clear()
    $Script:SeatButtons = @()
    $Script:RightClickedBtn = $null
    $Script:ActiveSeatContextMenu = $null
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::No
    $Script:LastConfirmedSeatName = $null
    $Script:SeatDeleteConfirmation = {
        param([string]$SeatName)
        $script:LastConfirmedSeatName = $SeatName
        return $script:NextDeleteConfirmation
    }
    $Script:ToolTip = New-Object System.Windows.Forms.ToolTip
    $form.StartPosition = "Manual"
    $form.Location = New-Object System.Drawing.Point(-32000, -32000)
    $form.ShowInTaskbar = $false
    $form.Opacity = 0
    $form.Show()
    [System.Windows.Forms.Application]::DoEvents()

    $testSeat = New-SeatButton -Pc @{ Name = "DELETE-TEST-01"; X = 10; Y = 10; IsTeacher = $true }
    $form.Controls.Add($testSeat)
    $Script:SeatButtons = @($testSeat)
    $Script:SelectedSeats.Add($testSeat)
    $mouseDownMethod = [System.Windows.Forms.Control].GetMethod(
        "OnMouseDown",
        [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic
    )
    if ($null -eq $mouseDownMethod) { throw "Could not locate Control.OnMouseDown for the UI regression test." }
    $rightClickArgs = [System.Windows.Forms.MouseEventArgs]::new(
        [System.Windows.Forms.MouseButtons]::Right, 1, 5, 5, 0
    )
    $mouseDownParameters = [object[]]::new(1)
    $mouseDownParameters[0] = $rightClickArgs

    # A right-click outside edit mode must not open a menu.
    $Script:EditMode = $false
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    Assert-SeatEdit "Right-click is ignored outside edit mode" ($null -eq $Script:ActiveSeatContextMenu)
    $Script:EditMode = $true

    # Trigger the real MouseDown handler and inspect the ContextMenuStrip it creates.
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click opens the seat context menu" ($null -ne $menu)
    $deleteMenuItem = $null
    foreach ($menuItem in $menu.Items) {
        if ($menuItem -is [System.Windows.Forms.ToolStripMenuItem] -and $menuItem.Name -eq "DeleteSeat") {
            $deleteMenuItem = $menuItem
            break
        }
    }
    if ($null -eq $deleteMenuItem) {
        $menuSummary = @($menu.Items | ForEach-Object { "{0}:{1}" -f $_.GetType().Name, $_.Text }) -join "; "
        Write-Output ("[INFO] Context menu items: {0}" -f $menuSummary)
    }
    Assert-SeatEdit "Context menu contains the delete command" ($null -ne $deleteMenuItem)

    # No: keep every collection, protection flag, selection and Undo state unchanged.
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Delete confirmation receives the target PC name" ($Script:LastConfirmedSeatName -eq "DELETE-TEST-01")
    Assert-SeatEdit "Choosing No keeps the button on the form" ($form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing No keeps seat and selection membership" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat -and $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing No preserves teacher protection and Undo state" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01") -and $Script:UndoStack.Count -eq 0)

    # Yes: use the same real menu click handler, then run the actual Undo function.
    $Script:NextDeleteConfirmation = [System.Windows.Forms.DialogResult]::Yes
    [void]$mouseDownMethod.Invoke($testSeat, $mouseDownParameters)
    [System.Windows.Forms.Application]::DoEvents()
    $menu = $Script:ActiveSeatContextMenu
    Assert-SeatEdit "Right-click menu can be reopened after cancellation" ($null -ne $menu)
    $deleteMenuItem.PerformClick()
    [System.Windows.Forms.Application]::DoEvents()
    Assert-SeatEdit "Choosing Yes removes the button from the form" (-not $form.Controls.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes seat and selection membership" ($Script:SeatButtons.Count -eq 0 -and -not $Script:SelectedSeats.Contains($testSeat))
    Assert-SeatEdit "Choosing Yes removes both protection registrations" (-not ($Script:TeacherPCs -contains "DELETE-TEST-01") -and -not ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Choosing Yes creates one Delete undo entry" ($Script:UndoStack.Count -eq 1 -and $Script:RightClickedBtn -eq $null)

    Invoke-Undo
    Assert-SeatEdit "Undo restores the deleted button and collection membership" ($form.Controls.Contains($testSeat) -and $Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $testSeat)
    Assert-SeatEdit "Undo restores teacher and self-teacher protection" (($Script:TeacherPCs -contains "DELETE-TEST-01") -and ($Script:SelfTeacherPCs -contains "DELETE-TEST-01"))
    Assert-SeatEdit "Undo restores IsTeacher and consumes the undo entry" ($testSeat.Tag.IsTeacher -eq $true -and $Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== Seat layout persistence (isolated files) ====="
    $layoutTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("PCRoomManager-SeatLayout-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $layoutTestRoot)
    try {
        $Script:PcListPath = Join-Path $layoutTestRoot "pc_list.json"
        $Script:ConfigPath = Join-Path $layoutTestRoot "config.json"
        $Script:WindowWidth = 800
        $Script:WindowHeight = 600
        $Script:TeacherPCs = @("LAYOUT-TEACHER")
        $Script:SeatButtons = @()
        $layoutSeat = New-SeatButton -Pc @{
            Name = "LAYOUT-TEST-01"
            IP = "192.0.2.10"
            MAC = "00-11-22-33-44-55"
            X = 235
            Y = 175
            IsTeacher = $false
        }
        $layoutSeat.Location = New-Object System.Drawing.Point(235, 175)
        $form.Controls.Add($layoutSeat)
        $Script:SeatButtons = @($layoutSeat)
        [System.IO.File]::WriteAllText(
            $Script:ConfigPath,
            '{"ProtectEnabled":false,"TeacherPCs":["OLD-TEACHER"],"WindowWidth":640,"WindowHeight":480}',
            (New-Object System.Text.UTF8Encoding($true))
        )

        $layoutSaveResult = Save-PcListLayout
        Assert-SeatEdit "Layout save reports complete success" ($layoutSaveResult.Status -eq "Success" -and $layoutSaveResult.PcListSaved -and $layoutSaveResult.ConfigSaved)

        $savedPcList = @(ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:PcListPath -Raw -Encoding UTF8))
        Assert-SeatEdit "Saved layout preserves PC identity and network fields" ($savedPcList.Count -eq 1 -and $savedPcList[0].Name -eq "LAYOUT-TEST-01" -and $savedPcList[0].IP -eq "192.0.2.10" -and $savedPcList[0].MAC -eq "00-11-22-33-44-55")
        Assert-SeatEdit "Saved layout persists current X/Y coordinates" ($savedPcList[0].X -eq 235 -and $savedPcList[0].Y -eq 175)

        $savedConfig = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:ConfigPath -Raw -Encoding UTF8)
        Assert-SeatEdit "Layout save preserves existing ProtectEnabled setting" ($savedConfig.ProtectEnabled -eq $false)
        Assert-SeatEdit "Layout save updates teacher registrations and form size" (@($savedConfig.TeacherPCs).Count -eq 1 -and $savedConfig.TeacherPCs[0] -eq "LAYOUT-TEACHER" -and $savedConfig.WindowWidth -eq 800 -and $savedConfig.WindowHeight -eq 600)
        Assert-SeatEdit "Layout save leaves no temporary files behind" (@(Get-ChildItem -LiteralPath $layoutTestRoot -Filter "*.tmp" -File).Count -eq 0)

        # Reload both files through the same import functions used at application startup.
        $originalComputerName = $env:COMPUTERNAME
        try {
            $env:COMPUTERNAME = "PCRoomManager-ISOLATED-TEST"
            $Script:SelfTeacherPCs = @()
            $Script:TeacherPCs = @()
            $Script:ProtectEnabled = $true
            $Script:WindowWidth = $Script:CONST.WINDOW_WIDTH
            $Script:WindowHeight = $Script:CONST.WINDOW_HEIGHT
            Import-Config
            $reloadedSeats = Import-PcList
            Assert-SeatEdit "Reload restores the saved PC identity and network fields" ($reloadedSeats.Count -eq 1 -and $reloadedSeats[0].Name -eq "LAYOUT-TEST-01" -and $reloadedSeats[0].IP -eq "192.0.2.10" -and $reloadedSeats[0].MAC -eq "00-11-22-33-44-55")
            Assert-SeatEdit "Reload restores the saved seat coordinates" ($reloadedSeats[0].X -eq 235 -and $reloadedSeats[0].Y -eq 175)
            Assert-SeatEdit "Reload restores protection and teacher registration" ($Script:ProtectEnabled -eq $false -and $Script:TeacherPCs.Count -eq 1 -and $Script:TeacherPCs[0] -eq "LAYOUT-TEACHER")
            Assert-SeatEdit "Reload restores the saved window dimensions" ($Script:WindowWidth -eq 800 -and $Script:WindowHeight -eq 600)
        }
        finally {
            $env:COMPUTERNAME = $originalComputerName
        }
    }
    finally {
        if ($null -ne $layoutSeat -and -not $layoutSeat.IsDisposed) {
            $form.Controls.Remove($layoutSeat)
            $layoutSeat.Dispose()
        }
        if (Test-Path -LiteralPath $layoutTestRoot) {
            Remove-Item -LiteralPath $layoutTestRoot -Recurse -Force
        }
    }

    $Script:SeatDeleteConfirmation = $null
    $Script:EditMode = $false
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    Write-Output ""
    Write-Output ("[PASS] Seat edit regression checks: {0}" -f $script:TestCount)
    Write-Output "[INFO] Uses temporary WinForms controls and isolated temporary files only. No application data, network requests, or remote PC operations."
}
finally {
    if ($null -ne $Script:ActiveSeatContextMenu -and -not $Script:ActiveSeatContextMenu.IsDisposed) { $Script:ActiveSeatContextMenu.Dispose() }
    if ($null -ne $Script:ToolTip -and -not $Script:ToolTip.IsDisposed) { $Script:ToolTip.Dispose() }
    if ($null -ne $form -and -not $form.IsDisposed) { $form.Dispose() }
    $Script:UndoStack.Clear()
}
