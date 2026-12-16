#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
if ($PSVersionTable.PSVersion.Major -ne 5) {
    throw "Windows PowerShell 5.1で実行してください。"
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$repoRoot = Split-Path -Parent $PSScriptRoot
$appPath = Join-Path $repoRoot "PCRoomManager.ps1"
if (-not (Test-Path -LiteralPath $appPath -PathType Leaf)) {
    throw "PCRoomManager.ps1が見つかりません: $appPath"
}

function Assert-SeatEdit {
    param([string]$Name, [bool]$Condition)
    if (-not $Condition) { throw "[FAIL] $Name" }
    $script:TestCount++
    Write-Output "[PASS] $Name"
}

function Write-Log { param([string]$Message, [string]$Level = "INFO") $null = $Message; $null = $Level }

function Get-AstFunction {
    param([System.Management.Automation.Language.Ast]$Ast, [string]$Name)
    $matches = @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
    }, $true))
    if ($matches.Count -ne 1) { throw "関数 $Name の定義数が不正です: $($matches.Count)" }
    return $matches[0]
}

function Get-AstAssignmentScriptBlock {
    param([System.Management.Automation.Language.Ast]$Ast, [string]$VariableName)
    $matches = @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left.Extent.Text -match ("(?i)(?:\$Script:)?{0}$" -f [regex]::Escape($VariableName)) -and
            $node.Right -is [System.Management.Automation.Language.ScriptBlockExpressionAst]
    }, $true))
    if ($matches.Count -ne 1) { throw "スクリプトブロック $VariableName の定義数が不正です: $($matches.Count)" }
    return $matches[0].Right.ScriptBlock.Extent.Text
}

$script:TestCount = 0
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($appPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "アプリ本体のAST解析に失敗: $($parseErrors[0].Message)" }

# 実装中のイベントハンドラーとUndo関数を抽出し、WinFormsの実コントロールで実行する。
$dragStartText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragStart"
$dragMoveText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragMove"
$dragEndText = Get-AstAssignmentScriptBlock -Ast $ast -VariableName "SeatDragEnd"
. ([scriptblock]::Create('$Script:SeatDragStart = ' + $dragStartText))
. ([scriptblock]::Create('$Script:SeatDragMove = ' + $dragMoveText))
. ([scriptblock]::Create('$Script:SeatDragEnd = ' + $dragEndText))
$undoText = (Get-AstFunction -Ast $ast -Name "Invoke-Undo").Extent.Text
. ([scriptblock]::Create($undoText))

# Undoが使用するアプリ定数・色だけをテスト用に初期化する。
$Script:CONST = @{ GRID_START_Y = 80 }
$Script:COLOR = @{
    EDIT_MODE = [System.Drawing.Color]::LightGray
}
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
$form.Controls.Clear()

try {
    Write-Output "===== 座席ドラッグ移動・Undo ====="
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
    & $Script:SeatDragMove $button $moveArgs
    & $Script:SeatDragEnd $button $endArgs

    Assert-SeatEdit "ドラッグでボタン座標が更新される" ($button.Left -eq 50 -and $button.Top -eq 130)
    Assert-SeatEdit "ドラッグでTag座標が同期される" ($button.Tag.X -eq 50 -and $button.Tag.Y -eq 130)
    Assert-SeatEdit "移動Undo履歴に移動前後の座標が記録される" ($Script:UndoStack.Count -eq 1)

    Invoke-Undo
    Assert-SeatEdit "移動Undoでボタン座標が元に戻る" ($button.Left -eq 20 -and $button.Top -eq 110)
    Assert-SeatEdit "移動UndoでTag座標も元に戻る" ($button.Tag.X -eq 20 -and $button.Tag.Y -eq 110)
    Assert-SeatEdit "Undo後に履歴が消費される" ($Script:UndoStack.Count -eq 0)

    Write-Output ""
    Write-Output "===== 削除Undo・保護情報復元 ====="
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
    Assert-SeatEdit "削除Undoで座席ボタンがフォームへ復元される" ($form.Controls.Contains($deletedButton))
    Assert-SeatEdit "削除UndoでSeatButtonsへ復元される" ($Script:SeatButtons.Count -eq 1 -and $Script:SeatButtons[0] -eq $deletedButton)
    Assert-SeatEdit "削除Undoで先生用PC登録が復元される" ($Script:TeacherPCs -contains "TEACHER-01")
    Assert-SeatEdit "削除UndoでIsTeacher表示状態が復元される" ($deletedButton.Tag.IsTeacher -eq $true)
    Assert-SeatEdit "削除Undoでドラッグイベント登録処理が含まれる" ($undoText -match "Add_MouseDown" -and $undoText -match "Add_MouseMove" -and $undoText -match "Add_MouseUp")

    Write-Output ""
    Write-Output "===== 削除操作の安全条件（AST確認） ====="
    $newSeatFunction = (Get-AstFunction -Ast $ast -Name "New-SeatButton").Extent.Text
    Assert-SeatEdit "削除前にYes/No確認を表示する" ($newSeatFunction -match 'MessageBoxButtons\]::YesNo')
    Assert-SeatEdit "Yes以外では削除を中止する" ($newSeatFunction -match 'DialogResult\]::Yes')
    Assert-SeatEdit "削除前に先生用PC・自PC状態を退避する" ($newSeatFunction -match '\$wasTeacher\s*=.*TeacherPCs' -and $newSeatFunction -match '\$wasSelf\s*=.*SelfTeacherPCs')
    Assert-SeatEdit "削除時に座席一覧とフォームから除去する" ($newSeatFunction -match '\$Script:SeatButtons\s*=.*Where-Object' -and $newSeatFunction -match '\$form\.Controls\.Remove\(\$btn\)')
    Assert-SeatEdit "削除情報をUndoスタックへ保存する" ($newSeatFunction -match 'Action\s*=\s*''Delete''' -and $newSeatFunction -match 'WasTeacher\s*=\s*\$wasTeacher' -and $newSeatFunction -match 'WasSelf\s*=\s*\$wasSelf')

    Write-Output ""
    Write-Output ("[PASS] 座席編集回帰テスト {0} 項目" -f $script:TestCount)
    Write-Output "[INFO] WinForms実コントロールを使ったローカル検証です。実アプリ起動、ファイル保存、実PC操作は行っていません。"
}
finally {
    if ($null -ne $form -and -not $form.IsDisposed) { $form.Dispose() }
    $Script:UndoStack.Clear()
}
