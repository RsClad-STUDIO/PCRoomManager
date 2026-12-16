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

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $null = $Message
    $null = $Level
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

# Extract the actual event handlers and Undo function from the application source.
$dragStartText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragStart"
$dragMoveText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragMove"
$dragEndText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragEnd"
. ([scriptblock]::Create('$Script:SeatDragStart = ' + $dragStartText))
. ([scriptblock]::Create('$Script:SeatDragMove = ' + $dragMoveText))
. ([scriptblock]::Create('$Script:SeatDragEnd = ' + $dragEndText))
$undoText = (Get-AstFunction -Ast $ast -Name "Invoke-Undo").Extent.Text
. ([scriptblock]::Create($undoText))

# Initialize only the constants and state required by Invoke-Undo.
$Script:CONST = @{ GRID_START_Y = 80 }
$Script:COLOR = @{ EDIT_MODE = [System.Drawing.Color]::LightGray }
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
$Script:SeatDragStart = [scriptblock]::Create($dragStartText)
$Script:SeatDragMove = [scriptblock]::Create($dragMoveText)
$Script:SeatDragEnd = [scriptblock]::Create($dragEndText)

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
    & $Script:SeatDragStart $button $startArgs
    Assert-SeatEdit "Drag start captures the selected button" ($null -ne $Script:DragButton -and $Script:DragButton -eq $button)
    Assert-SeatEdit "Drag start captures the pointer offset" ($Script:DragOffset.X -eq 5 -and $Script:DragOffset.Y -eq 5)

    & $Script:SeatDragMove $button $moveArgs
    $dragDiagnostic = "button=({0},{1}); tag=({2},{3}); dragButtonMatches={4}; formSize=({5},{6})" -f $button.Left, $button.Top, $button.Tag.X, $button.Tag.Y, ($Script:DragButton -eq $button), $form.ClientSize.Width, $form.ClientSize.Height
    Write-Output ("[INFO] Drag move result: " + $dragDiagnostic)
    Assert-SeatEdit "Drag updates the button coordinates ($dragDiagnostic)" ($button.Left -eq 50 -and $button.Top -eq 130)
    Assert-SeatEdit "Drag synchronizes Tag coordinates" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)

    & $Script:SeatDragEnd $button $endArgs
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
    $newSeatFunction = (Get-AstFunction -Ast $ast -Name "New-SeatButton").Extent.Text
    Assert-SeatEdit "Delete asks for Yes/No confirmation" ($newSeatFunction -match 'MessageBoxButtons\]::YesNo')
    Assert-SeatEdit "Delete is cancelled unless Yes is selected" ($newSeatFunction -match 'DialogResult\]::Yes')
    Assert-SeatEdit "Teacher and self-teacher flags are captured before deletion" ($newSeatFunction -match '(?s)\$wasTeacher\s*=.*TeacherPCs' -and $newSeatFunction -match '(?s)\$wasSelf\s*=.*SelfTeacherPCs')
    Assert-SeatEdit "Deletion removes the seat from the collection and form" ($newSeatFunction -match '(?s)\$Script:SeatButtons\s*=.*Where-Object' -and $newSeatFunction -match '\$form\.Controls\.Remove\(\$btn\)')
    Assert-SeatEdit "Deletion stores its state in the undo stack" ($newSeatFunction -match 'Action\s*=\s*["'']Delete["'']' -and $newSeatFunction -match 'WasTeacher\s*=\s*\$wasTeacher' -and $newSeatFunction -match 'WasSelf\s*=\s*\$wasSelf')

    Write-Output ""
    Write-Output ("[PASS] Seat edit regression checks: {0}" -f $script:TestCount)
    Write-Output "[INFO] Uses temporary WinForms controls only. No application launch, settings writes, network requests, or remote PC operations."
}
finally {
    if ($null -ne $form -and -not $form.IsDisposed) { $form.Dispose() }
    $Script:UndoStack.Clear()
}
