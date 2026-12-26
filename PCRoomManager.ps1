#Requires -Version 5.1
<#
.SYNOPSIS
    PC教室 リモート管理ツール
.DESCRIPTION
    WOL / Shutdown / Restart / Message / SignOut 対応。
    Ping + ユーザー情報の非同期監視。
    教室レイアウト表示・ドラッグ編集対応。
.NOTES
    - PowerShell 5.1 以上必須
    - pc_list.json をスクリプトと同じフォルダに配置すること
    - WOL / Ping は一般権限で動作する
    - classroom.png が存在する場合フォーム背景に使用する
#>

param(
    [string]$UpdateCompletedVersion,
    [ValidateSet("beta","stable")][string]$UpdateCompletedChannel = "stable"
)

$Script:UpdateCompletedVersion = $UpdateCompletedVersion
$Script:UpdateCompletedChannel = $UpdateCompletedChannel

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# =====================================================================
# 定数定義
# =====================================================================
$Script:CONST = @{
    # ウィンドウ
    WINDOW_TITLE          = "PC教室 リモート管理"
    WINDOW_WIDTH          = 1100
    WINDOW_HEIGHT         = 780
    APP_VERSION           = "0.0.0-dev"
    UPDATE_CHANNEL        = "stable" # Build-Release.ps1で固定
    RELEASE_API_URL       = "https://api.github.com/repos/RsClad-STUDIO/PCRoomManager/releases?per_page=20"

    # 座席ボタン(グリッド自動配置用)
    GRID_COLS             = 7
    BTN_WIDTH             = 110
    BTN_HEIGHT            = 90
    SPACE_X               = 8
    SPACE_Y               = 8
    GRID_START_X          = 20
    GRID_START_Y          = 110  # 2行コントロールバー分

    # コントロールバー
    CTRL_ROW1_Y           = 10
    CTRL_ROW2_Y           = 58
    CTRL_BTN_HEIGHT       = 38

    # Ping / 情報取得
    PING_INTERVAL_NORMAL  = 30000   # 通常: 30秒
    PING_INTERVAL_ACTIVE  = 5000    # アクション後: 5秒
    PING_ACTIVE_DURATION  = 60000   # 高頻度期間: 1分
    PING_TIMEOUT          = 1000    # Ping タイムアウト ms

    # WOL
    WOL_PORT              = 9
    WOL_SYNC_BYTES        = 6
    WOL_MAC_REPEAT        = 16

    # ファイル
    PC_LIST_FILENAME      = "pc_list.json"
    CONFIG_FILENAME        = "config.json"
    LOG_DIR               = "Logs"
    LOG_FILENAME          = "PCRoomManager.log"
    BG_IMAGE_BASENAME     = "classroom"
    BG_IMAGE_EXTENSIONS   = @(".png", ".jpg", ".jpeg")
    MAX_PARALLEL_ACTIONS  = 16   # アクション並列実行数(1～33)必要に応じて変更
}

# =====================================================================
# アセンブリ読み込み
# =====================================================================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# VBSから非表示指定で起動された場合でも、Shown後にメインフォームを明示的に復元する。
if (-not ('PCRoomManagerWindowVisibility' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class PCRoomManagerWindowVisibility {
    [DllImport("user32.dll")]
    public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
}
"@
}

# =====================================================================
# 色定数(System.Drawing.Color オブジェクト直接定義)
# PS5.1 では [Color]::$変数名 の動的参照が非対応のため
# =====================================================================
$Script:COLOR = @{
    ONLINE        = [System.Drawing.Color]::PaleGreen
    OFFLINE       = [System.Drawing.Color]::Gainsboro
    SELECTED      = [System.Drawing.Color]::Khaki
    EDIT_MODE     = [System.Drawing.Color]::FromArgb(255, 240, 200)  # 編集モード時ボタン色
    TEXT_NORMAL   = [System.Drawing.Color]::Black
    TEXT_OFFLINE  = [System.Drawing.Color]::DimGray
    FORM_BG       = [System.Drawing.Color]::FromArgb(240, 242, 245)
    CTRL_BAR      = [System.Drawing.Color]::FromArgb(50, 50, 60)
}

# =====================================================================
# スクリプトスコープ変数
# =====================================================================
$Script:AppScriptPath = $PSCommandPath
$Script:ScriptDir = Split-Path -Parent $Script:AppScriptPath
try {
    $portableModuleCandidates = @(
        (Join-Path $Script:ScriptDir 'モジュール\PortableLayout.psm1'),
        (Join-Path $Script:ScriptDir 'プログラム\モジュール\PortableLayout.psm1')
    )
    $portableModulePath = $portableModuleCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $portableModulePath) {
        throw 'ポータブル構成モジュールが見つかりません。プログラム\モジュール\PortableLayout.psm1 を確認してください。'
    }
    Import-Module -Name $portableModulePath -Force -ErrorAction Stop
    $Script:PortablePaths = Get-PCRoomManagerPortablePath -AppScriptPath $Script:AppScriptPath
    $Script:AppRoot = $Script:PortablePaths.AppRoot
    $Script:BackgroundDirectory = $Script:PortablePaths.BackgroundDirectory
    $Script:InitialBackgroundPath = $Script:PortablePaths.InitialBackgroundPath
    $Script:UpdateCheckWorker = $null
    $Script:UpdateCheckTimer = $null
    $Script:UpdateDownloadWorker = $null
    $Script:UpdateDownloadTimer = $null
    $Script:LogDir = $Script:PortablePaths.LogDirectory
    $Script:LogPath = $Script:PortablePaths.LogPath
    $Script:PcListPath = $Script:PortablePaths.PcListPath
    $Script:ConfigPath = $Script:PortablePaths.ConfigPath
    $Script:MigrationResult = Invoke-PCRoomManagerLegacyMigration -AppRoot $Script:AppRoot -LegacyDataDirectory $Script:AppRoot -LegacyLogDirectory $Script:PortablePaths.LegacyLogDirectory
} catch {
    $startupFailure = "PCRoomManagerのポータブル構成を初期化できませんでした。" + [Environment]::NewLine +
        $_.Exception.Message + [Environment]::NewLine + [Environment]::NewLine +
        "既存のデータ・ログは移行処理で削除していません。書込権限と空き容量を確認してください。"
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [System.Windows.Forms.MessageBox]::Show(
            $startupFailure,
            "PCRoomManager 起動エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } catch {
        [Console]::Error.WriteLine($startupFailure)
    }
    exit 1
}

# ドラッグ状態
$Script:DragButton     = $null
$Script:DragOffset     = [System.Drawing.Point]::Empty
$Script:DragStartX     = 0
$Script:DragStartY     = 0

# Undo履歴(編集モード内のみ有効。編集モード終了でクリア)
$Script:UndoStack        = New-Object 'System.Collections.Generic.Stack[object]'
# 右クリックメニュー用：クリックされた座席ボタンを一時保存
$Script:RightClickedBtn  = $null
$Script:SeatButtons     = @()  # 起動時は空配列。Form.Shownより前に初期化する。
$Script:SelfTeacherPCs  = @()  # 自PC保護対象。Import-Configより前に初期化する。
$Script:SelectedSeats = New-Object 'System.Collections.Generic.List[System.Windows.Forms.Button]'
$Script:UnknownActionTargets = New-Object 'System.Collections.Generic.List[object]'
$Script:AppClosingState = [PSCustomObject]@{ Allowed = $false }
$Script:ActionRunning = $false  # アクション実行中フラグ。StrictMode有効化後に参照されるため先に初期化する。
$Script:EditMode = $false  # 座席レイアウト編集モード。
$Script:AppClosing = $false  # 終了処理開始フラグ。
$Script:PingRunning = $false  # Ping非同期処理の実行状態。
$Script:PingHasCompleted = $false  # 初回Ping完了状態。
$Script:ActiveActionContext = $null  # 現在のリモート操作コンテキスト。
$Script:ToolTip = $null  # 座席ボタンのツールチップ。
$Script:CloseWaitTimer = $null  # 終了時の操作完了待機タイマー。

# ウィンドウサイズ(config.json から上書きされる。デフォルトは定数値)
$Script:WindowWidth    = $Script:CONST.WINDOW_WIDTH
$Script:WindowHeight   = $Script:CONST.WINDOW_HEIGHT

# =====================================================================
# ログローテーション
# =====================================================================
function Invoke-LogRotation {
    <#
    .SYNOPSIS
        起動時に1回のみ呼び出すログローテーション。
        PCRoomManager.log が 5MB 以上の場合にのみ実施し、最大5世代を保持する。
    #>

    # 1. Logs\ ディレクトリが存在しなければ作成
    if (-not (Test-Path $Script:LogDir)) {
        New-Item -ItemType Directory -Path $Script:LogDir -Force -ErrorAction Stop | Out-Null
    }

    # 2. 旧 log.txt の移行：Logs\PCRoomManager.log が存在しない場合のみ
    $oldLog = Join-Path $Script:AppRoot 'log.txt'
    if ((Test-Path $oldLog) -and (-not (Test-Path $Script:LogPath))) {
        Move-Item -Path $oldLog -Destination $Script:LogPath -ErrorAction SilentlyContinue
    }

    # 3. PCRoomManager.log が存在し、かつ 5MB 以上の場合のみローテーション実施
    if (-not (Test-Path $Script:LogPath)) { return }
    $size = (Get-Item -LiteralPath $Script:LogPath -ErrorAction Stop).Length
    if ($size -lt 5MB) { return }

    # _5 削除 → _4→_5 → ... → current→_1
    $base = Join-Path $Script:LogDir 'PCRoomManager'
    if (Test-Path "${base}_5.log") { Remove-Item "${base}_5.log" -Force -ErrorAction Stop }
    4..1 | ForEach-Object {
        $src = "${base}_${_}.log"
        $dst = "${base}_$(${_} + 1).log"
        if (Test-Path $src) { Move-Item -Path $src -Destination $dst -Force -ErrorAction Stop }
    }
    Move-Item -Path $Script:LogPath -Destination "${base}_1.log" -Force -ErrorAction Stop
}

# =====================================================================
# ログ関数
# =====================================================================
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO","WARN","ERROR","DEBUG")]
        [string]$Level = "INFO"
    )
    # DEBUG レベルは -Verbose 実行時のみ出力する
    if ($Level -eq "DEBUG" -and $VerbosePreference -ne "Continue") { return }
    $ts   = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "[$ts][$Level] $Message"
    $mutex = $null
    $locked = $false
    try {
        $mutex = [System.Threading.Mutex]::new($false, "Local\PCRoomManager.Log")
        try { $locked = $mutex.WaitOne(3000) }
        catch [System.Threading.AbandonedMutexException] { $locked = $true }
        if ($locked) { Add-Content -Path $Script:LogPath -Value $line -Encoding UTF8 }
    }
    catch { $null = $_ }
    finally {
        if ($locked -and $mutex) { try { $mutex.ReleaseMutex() } catch { $null = $_ } }
        if ($mutex) { $mutex.Dispose() }
    }
}

function Show-UpdateCompletionNotification {
    param(
        [AllowNull()][string]$Version,
        [ValidateSet("beta","stable")][string]$Channel = "stable"
    )

    if ([string]::IsNullOrWhiteSpace($Version)) { return }
    if ($Version -notmatch '^\d+\.\d+\.\d+$') {
        Write-Log ("更新完了通知をスキップ: バージョン形式が不正です: {0}" -f $Version) -Level ERROR
        return
    }

    $displayVersion = Format-UpdateVersionLabel -Version $Version -IsBeta ($Channel -eq "beta")
    $message = "更新が正常に完了しました。" + [Environment]::NewLine + [Environment]::NewLine +
        ("バージョン: {0}" -f $displayVersion)
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show(
            $message,
            "PCRoomManager 更新完了",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        Write-Log ("更新完了ダイアログを表示しました: {0}" -f $displayVersion)
    } catch {
        Write-Log ("更新完了ダイアログ表示に失敗: {0}" -f $_.Exception.ToString()) -Level ERROR
    }
}

# =====================================================================
# ActionRunning の状態変更を一元管理する
# =====================================================================
function Reset-ActionState {
    <#
    .SYNOPSIS
        アクション実行状態をリセットする。
        ActionRunning の状態変更処理を一元化し、保守性を向上させる。
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param()
    $Script:ActionRunning = $false
}

function Add-UnknownActionRecord {
    param([Parameter(Mandatory=$true)][object]$Context)
    foreach ($target in $Context.Targets) {
        $exists = @($Script:UnknownActionTargets | Where-Object {
            $_.ContextId -eq $Context.Id -and $_.Name -ieq $target.Name
        }).Count -gt 0
        if (-not $exists) {
            [void]$Script:UnknownActionTargets.Add([PSCustomObject]@{
                ContextId = $Context.Id
                Name      = $target.Name
                Action    = $Context.Action
                Reason    = "30秒経過時点で処理応答なし"
            })
        }
    }
}

function Resolve-UnknownActionContext {
    param(
        [Parameter(Mandatory=$true)][object]$Context,
        [AllowNull()][object]$Result
    )
    # 結果オブジェクト自体を回収できない場合は、全対象PCを結果不明のまま維持する。
    if ($null -eq $Result) { return }
    $remaining = @($Script:UnknownActionTargets | Where-Object { $_.ContextId -ne $Context.Id })
    $Script:UnknownActionTargets.Clear()
    foreach ($entry in $remaining) { [void]$Script:UnknownActionTargets.Add($entry) }
    if ($null -eq $Result.Unknown) { return }
    foreach ($target in $Context.Targets) {
        $unknownEntry = @($Result.Unknown | Where-Object {
            ([string]$_).StartsWith("$($target.Name) :", [System.StringComparison]::OrdinalIgnoreCase)
        }) | Select-Object -First 1
        if ($null -ne $unknownEntry) {
            [void]$Script:UnknownActionTargets.Add([PSCustomObject]@{
                ContextId = $Context.Id
                Name      = $target.Name
                Action    = $Context.Action
                Reason    = [string]$unknownEntry
            })
        }
    }
}

# =====================================================================
# config.json を読み込む
# =====================================================================
# =====================================================================
# PowerShell 5.1 の JSON 配列出力を正規化する
# =====================================================================
function ConvertFrom-JsonArray {
    param([Parameter(Mandatory = $true)][string]$Json)

    $parsed = ConvertFrom-Json -InputObject $Json
    if ($null -eq $parsed -and $Json.Trim() -eq '[]') {
        $items = [object[]]@()
    }
    elseif ($parsed -is [System.Array] -and $parsed.Count -eq 1 -and
        $parsed[0] -is [System.Array]) {
        # PS 5.1 でトップレベル配列が配列1要素として返るケースを平坦化する。
        $items = [object[]]@($parsed[0])
    }
    else {
        $items = [object[]]@($parsed)
    }

    # 配列を関数出力として列挙させず、Itemsプロパティ経由で返す。
    return [PSCustomObject]@{ Items = $items }
}

function Import-Config {
    # 設定全体の検証が終わるまでスクリプト状態へ反映しない。
    # 不正な設定で保護が意図せず無効化されることを防ぐ。
    $protect = $true
    $teacherPCs = @()
    $windowWidth = $Script:CONST.WINDOW_WIDTH
    $windowHeight = $Script:CONST.WINDOW_HEIGHT
    $Script:ProtectEnabled = $true
    if (-not (Test-Path -LiteralPath $Script:ConfigPath)) {
        $defaultConfig = [ordered]@{
            ProtectEnabled = $true
            TeacherPCs = @()
            WindowWidth = $Script:CONST.WINDOW_WIDTH
            WindowHeight = $Script:CONST.WINDOW_HEIGHT
        }
        $defaultTmpPath = $Script:ConfigPath + "." + [guid]::NewGuid().ToString('N') + ".tmp"
        try {
            $defaultJson = ConvertTo-Json -InputObject $defaultConfig -Depth 2
            [System.IO.File]::WriteAllText($defaultTmpPath, $defaultJson, (New-Object System.Text.UTF8Encoding($true)))
            Move-Item -LiteralPath $defaultTmpPath -Destination $Script:ConfigPath -Force -ErrorAction Stop | Out-Null
            Write-Log "config.json を自動生成しました: $Script:ConfigPath"
        }
        catch { Write-Log "config.json の自動生成に失敗しました: $_" -Level WARN }
        finally {
            if (Test-Path -LiteralPath $defaultTmpPath) { Remove-Item -LiteralPath $defaultTmpPath -Force -ErrorAction SilentlyContinue }
        }
    }
    try {
        $parsed = ConvertFrom-Json -InputObject (Get-Content -Path $Script:ConfigPath -Encoding UTF8 -Raw)
        if ($null -eq $parsed -or $parsed -isnot [System.Management.Automation.PSCustomObject]) { throw 'config.json の最上位要素はJSONオブジェクトである必要があります。' }
        $protectProperty = $parsed.PSObject.Properties['ProtectEnabled']
        if ($null -ne $protectProperty) {
            if ($protectProperty.Value -isnot [bool]) { throw "ProtectEnabled はJSON Booleanで指定してください。" }
            $protect = $protectProperty.Value
        }
        $teacherProperty = $parsed.PSObject.Properties['TeacherPCs']
        if ($null -ne $teacherProperty -and $null -ne $teacherProperty.Value) {
            if ($teacherProperty.Value -isnot [System.Array]) { throw "TeacherPCs はJSON配列で指定してください。" }
            foreach ($item in $teacherProperty.Value) {
                if ($item -isnot [string]) { throw "TeacherPCsの各要素は文字列で指定してください。" }
                $name = $item.Trim()
                if ($name -and -not ($teacherPCs -contains $name)) { $teacherPCs += $name }
            }
        }
        if (-not $protect) {
            Write-Log "config.json: ProtectEnabled=false のため設定PCの保護を無効にしました。TeacherPCsの設定値は保持します。" -Level WARN
        }
        foreach ($dimension in @(
            @{ Name = 'WindowWidth'; Min = 640; Max = 7680 },
            @{ Name = 'WindowHeight'; Min = 480; Max = 4320 }
        )) {
            $property = $parsed.PSObject.Properties[$dimension.Name]
            if ($null -eq $property) { continue }
            $value = 0
            if (($property.Value -isnot [int] -and $property.Value -isnot [long] -and $property.Value -isnot [double]) -or
                -not [int]::TryParse([string]$property.Value, [ref]$value) -or
                $value -lt $dimension.Min -or $value -gt $dimension.Max) {
                Write-Log "config.json: $($dimension.Name) の値が範囲外または不正なため既定値を使用します" -Level WARN
                continue
            }
            if ($dimension.Name -eq 'WindowWidth') { $windowWidth = $value }
            else { $windowHeight = $value }
        }
        # すべての構造検証が成功した後にまとめて反映する。
        $Script:ProtectEnabled = $protect
        $Script:TeacherPCs = @($teacherPCs)
        $Script:WindowWidth = $windowWidth
        $Script:WindowHeight = $windowHeight
    }
    catch {
        # 一部だけ読み込まれた値を残さず、安全側の既定値へ戻す。
        $Script:ProtectEnabled = $true
        $Script:TeacherPCs = @()
        $Script:WindowWidth = $Script:CONST.WINDOW_WIDTH
        $Script:WindowHeight = $Script:CONST.WINDOW_HEIGHT
        Write-Log "config.json の読み込みに失敗しました。既定値で継続します: $_" -Level WARN
    }

    # 自PC保護はProtectEnabledに関係なく常に実行する。
    try {
        if (-not (Test-Path $Script:PcListPath)) {
            Write-Log "自PC保護: pc_list.json が存在しないためスキップしました" -Level WARN
            return
        }
        $pcList = (ConvertFrom-JsonArray -Json (Get-Content -LiteralPath $Script:PcListPath -Encoding UTF8 -Raw)).Items
        $selfMatched = $false
        $myName = ([string]$env:COMPUTERNAME).Trim()
        $matched = $pcList | Where-Object { ([string]$_.Name).Trim() -ieq $myName } | Select-Object -First 1
        if ($matched) {
            $matchedName = ([string]$matched.Name).Trim()
            if ($matchedName -and -not ($Script:TeacherPCs -contains $matchedName)) { $Script:TeacherPCs += $matchedName }
            if ($matchedName -and -not ($Script:SelfTeacherPCs -contains $matchedName)) { $Script:SelfTeacherPCs += $matchedName }
            Write-Log "自PC保護: PC名一致 ($matchedName)"
            $selfMatched = $true
        }
        if (-not $selfMatched) {
            $myIPs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.PrefixOrigin -ne 'WellKnown' } |
                Select-Object -ExpandProperty IPAddress)
            $matched = $pcList | Where-Object { $myIPs -contains ([string]$_.IP).Trim() } | Select-Object -First 1
            if ($matched) {
                $matchedName = ([string]$matched.Name).Trim()
                if ($matchedName -and -not ($Script:TeacherPCs -contains $matchedName)) { $Script:TeacherPCs += $matchedName }
                if ($matchedName -and -not ($Script:SelfTeacherPCs -contains $matchedName)) { $Script:SelfTeacherPCs += $matchedName }
                Write-Log "自PC保護: IP一致 ($([string]$matched.IP) → $matchedName)"
                $selfMatched = $true
            }
        }
        if (-not $selfMatched) { Write-Log "自PC保護: pc_list.json に一致するPCが見つかりませんでした" -Level WARN }
    }
    catch { Write-Log "自PC保護の照合中にエラーが発生しました: $_" -Level WARN }
}

# =====================================================================
# JSON からPC一覧を読み込む
# =====================================================================
# JSON からPC一覧を読み込む
# =====================================================================
function Import-PcList {
    if (-not (Test-Path -LiteralPath $Script:PcListPath)) {
        $sample = @(
            @{ Name="SAMPLE-PC-01"; IP="192.0.2.10"; MAC="02-00-00-00-00-10"; X=20; Y=110 },
            @{ Name="SAMPLE-PC-02"; IP="192.0.2.11"; MAC="02-00-00-00-00-11"; X=138; Y=110 }
        ) | ConvertTo-Json -Depth 3
        $sample | Out-File -FilePath $Script:PcListPath -Encoding UTF8
        Write-Log "pc_list.json が存在しないためサンプルを生成: $Script:PcListPath" -Level WARN
        [System.Windows.Forms.MessageBox]::Show(
            "PC一覧ファイルが見つかりませんでした。" + [Environment]::NewLine +
            "サンプルを生成しました:" + [Environment]::NewLine + $Script:PcListPath +
            [Environment]::NewLine + [Environment]::NewLine + "編集後ツールを再起動してください。",
            "設定ファイル未検出", [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        exit 0
    }
    try {
        $json = Get-Content -LiteralPath $Script:PcListPath -Encoding UTF8 -Raw
        $trimmedJson = $json.Trim()
        if (-not $trimmedJson.StartsWith('[') -or -not $trimmedJson.EndsWith(']')) {
            throw "pc_list.json の最上位要素はJSON配列である必要があります。"
        }
        $raw = (ConvertFrom-JsonArray -Json $json).Items
        $list = New-Object System.Collections.ArrayList
        $usedNames = @()
        $usedIPs = @()
        $usedPositions = @()
        # 自動配置より後ろにあるPCの明示座標も先に予約し、入力順による重なりを防ぐ。
        $reservedPositions = @()
        foreach ($reservedEntry in $raw) {
            if ($null -eq $reservedEntry -or $reservedEntry -isnot [System.Management.Automation.PSCustomObject]) { continue }
            $reservedXProperty = $reservedEntry.PSObject.Properties['X']
            $reservedYProperty = $reservedEntry.PSObject.Properties['Y']
            if ($null -eq $reservedXProperty -or $null -eq $reservedYProperty) { continue }
            $reservedX = 0; $reservedY = 0
            if ([int]::TryParse([string]$reservedXProperty.Value, [ref]$reservedX) -and
                [int]::TryParse([string]$reservedYProperty.Value, [ref]$reservedY) -and
                $reservedX -ge 0 -and $reservedY -ge $Script:CONST.GRID_START_Y -and
                $reservedX -le 32767 -and $reservedY -le 32767) {
                $reservedPositions += [PSCustomObject]@{ X = $reservedX; Y = $reservedY }
            }
        }
        foreach ($entry in $raw) {
            if ($null -eq $entry -or $entry -isnot [System.Management.Automation.PSCustomObject]) {
                throw "pc_list.json にオブジェクト以外の要素があります。"
            }
            $nameProperty = $entry.PSObject.Properties['Name']
            $ipProperty = $entry.PSObject.Properties['IP']
            $macProperty = $entry.PSObject.Properties['MAC']
            if ($null -eq $nameProperty -or $null -eq $ipProperty) {
                throw "各PCには Name と IP が必要です。MAC はWOLを使わない場合は省略できます。"
            }
            $pcName = ([string]$nameProperty.Value).Trim()
            if (-not $pcName -or $pcName.Length -gt 64 -or $pcName -match '[\x00-\x1F\x7F]') {
                throw "PC名が空、64文字超過、または制御文字を含んでいます。"
            }
            if ($usedNames -contains $pcName) { throw "PC名が重複しています: $pcName" }
            $usedNames += $pcName
            $ipText = ([string]$ipProperty.Value).Trim()
            if ($ipText -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { throw "IPv4アドレスが不正です: $ipText" }
            $ipOctets = @()
            foreach ($part in $ipText.Split('.')) {
                $octet = 0
                if (-not [int]::TryParse($part, [ref]$octet) -or $octet -lt 0 -or $octet -gt 255) {
                    throw "IPv4アドレスの各値は0～255で指定してください: $ipText"
                }
                $ipOctets += $octet
            }
            $pcIP = $ipOctets -join '.'
            if ($usedIPs -contains $pcIP) { throw "IPアドレスが重複しています: $pcIP" }
            $usedIPs += $pcIP
            $pcMAC = if ($null -ne $macProperty) { ([string]$macProperty.Value).Trim() } else { '' }
            $cleanMAC = $pcMAC -replace '[-:]', ''
            if ($cleanMAC -and $cleanMAC -ne '000000000000') {
                if ($pcMAC -notmatch '^(?:[0-9A-Fa-f]{2}(-[0-9A-Fa-f]{2}){5}|[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5})$') { throw "MACアドレスが不正です: $pcName ($pcMAC)" }
                $pcMAC = ($pcMAC -replace ':', '-').ToUpperInvariant()
            } else { $pcMAC = '00-00-00-00-00-00' }

            $xProperty = $entry.PSObject.Properties['X']
            $yProperty = $entry.PSObject.Properties['Y']
            $hasCoordinates = ($null -ne $xProperty -and $null -ne $yProperty)
            $px = 0; $py = 0
            if ($hasCoordinates) {
                if (-not [int]::TryParse([string]$xProperty.Value, [ref]$px) -or
                    -not [int]::TryParse([string]$yProperty.Value, [ref]$py)) { throw "座席座標は整数で指定してください: $pcName" }
                if ($px -lt 0 -or $py -lt 0 -or $px -gt 32767 -or $py -gt 32767) { throw "座席座標が許容範囲外です: $pcName" }
                if ($py -lt $Script:CONST.GRID_START_Y) { $hasCoordinates = $false }
            }
            if (-not $hasCoordinates) {
                $found = $false
                for ($row = 0; $row -lt 1000 -and -not $found; $row++) {
                    for ($col = 0; $col -lt $Script:CONST.GRID_COLS; $col++) {
                        $candidateX = $Script:CONST.GRID_START_X + $col * ($Script:CONST.BTN_WIDTH + $Script:CONST.SPACE_X)
                        $candidateY = $Script:CONST.GRID_START_Y + $row * ($Script:CONST.BTN_HEIGHT + $Script:CONST.SPACE_Y)
                        $occupiedPositions = @($usedPositions + $reservedPositions)
                        $overlap = @($occupiedPositions | Where-Object {
                            $candidateX -lt ($_.X + $Script:CONST.BTN_WIDTH) -and
                            ($candidateX + $Script:CONST.BTN_WIDTH) -gt $_.X -and
                            $candidateY -lt ($_.Y + $Script:CONST.BTN_HEIGHT) -and
                            ($candidateY + $Script:CONST.BTN_HEIGHT) -gt $_.Y
                        })
                        if ($overlap.Count -eq 0) { $px = $candidateX; $py = $candidateY; $found = $true; break }
                    }
                }
                if (-not $found) { throw "空き座席を割り当てられませんでした: $pcName" }
            }
            $usedPositions += [PSCustomObject]@{ X = $px; Y = $py }
            [void]$list.Add(@{ Name = $pcName; IP = $pcIP; MAC = $pcMAC; X = $px; Y = $py; Online = $false; IsTeacher = (($Script:TeacherPCs -contains $pcName) -or ($Script:SelfTeacherPCs -contains $pcName)) })
        }
        Write-Log "PC一覧読み込み完了: $($list.Count) 台"
        return ,$list
    }
    catch {
        Write-Log "pc_list.json の読み込みに失敗: $_" -Level ERROR
        [System.Windows.Forms.MessageBox]::Show(
            "pc_list.json の読み込みに失敗しました。" + [Environment]::NewLine +
            "JSON形式とPC情報を確認してください。" + [Environment]::NewLine + [Environment]::NewLine + "$_",
            "設定ファイルエラー", [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        exit 1
    }
}

# =====================================================================
# JSONへ座標を保存(レイアウト編集後)
# =====================================================================
# JSONへ座標を保存(レイアウト編集後)
# =====================================================================
function Save-PcListLayout {
    <#
    .SYNOPSIS
        PC一覧と設定を保存し、保存状態を Success / Partial / Cancelled / Failed で返す。
    #>
    $pcListSaved = $false
    $configSaved = $false
    $errorMessage = $null
    try {
        if ($Script:SeatButtons.Count -eq 0) {
            $ans = [System.Windows.Forms.MessageBox]::Show(
                "PCが1台も登録されていません。このまま空のJSON配列として保存しますか？",
                "保存確認",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) {
                return [PSCustomObject]@{ Status = 'Cancelled'; PcListSaved = $false; ConfigSaved = $false; Error = $null }
            }
        }
        $overlapList = @()
        for ($i = 0; $i -lt $Script:SeatButtons.Count; $i++) {
            $a = $Script:SeatButtons[$i]
            for ($j = $i + 1; $j -lt $Script:SeatButtons.Count; $j++) {
                $b = $Script:SeatButtons[$j]
                $intersects = $a.Left -lt ($b.Left + $b.Width) -and
                    ($a.Left + $a.Width) -gt $b.Left -and
                    $a.Top -lt ($b.Top + $b.Height) -and
                    ($a.Top + $a.Height) -gt $b.Top
                if ($intersects) { $overlapList += "$($a.Tag.Name) と $($b.Tag.Name)" }
            }
        }
        if ($overlapList.Count -gt 0) {
            [System.Windows.Forms.MessageBox]::Show(
                "座席ボタンが重なっている組み合わせがあります:" + [Environment]::NewLine + ($overlapList -join [Environment]::NewLine) + [Environment]::NewLine + "保存は続行します。",
                "座席重複の警告",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        }
        $saveList = @($Script:SeatButtons | ForEach-Object {
            [ordered]@{ Name = [string]$_.Tag.Name; IP = [string]$_.Tag.IP; MAC = [string]$_.Tag.MAC; X = [int]$_.Location.X; Y = [int]$_.Location.Y }
        })
        $tmpPath = $Script:PcListPath + "." + [guid]::NewGuid().ToString('N') + ".tmp"
        try {
            $jsonText = ConvertTo-Json -InputObject $saveList -Depth 3
            [System.IO.File]::WriteAllText($tmpPath, $jsonText, (New-Object System.Text.UTF8Encoding($true)))
            Move-Item -LiteralPath $tmpPath -Destination $Script:PcListPath -Force -ErrorAction Stop | Out-Null
            $pcListSaved = $true
            Write-Log "PC一覧を保存: $Script:PcListPath"
        }
        finally {
            if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
        }
    }
    catch {
        $errorMessage = "PC一覧の保存に失敗しました: $_"
        Write-Log $errorMessage -Level ERROR
        [System.Windows.Forms.MessageBox]::Show($errorMessage, "保存エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        return [PSCustomObject]@{ Status = 'Failed'; PcListSaved = $false; ConfigSaved = $false; Error = $errorMessage }
    }

    try {
        $protectEnabled = $true
        if (Test-Path -LiteralPath $Script:ConfigPath) {
            $existing = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Script:ConfigPath -Raw -Encoding UTF8)
            if ($null -eq $existing -or $existing -isnot [System.Management.Automation.PSCustomObject]) {
                throw "既存config.jsonの最上位要素がJSONオブジェクトではありません。元ファイルを維持します。"
            }
            $existingTeacherProperty = $existing.PSObject.Properties['TeacherPCs']
            if ($null -ne $existingTeacherProperty -and $null -ne $existingTeacherProperty.Value) {
                if ($existingTeacherProperty.Value -isnot [System.Array]) {
                    throw "既存config.jsonのTeacherPCsが配列ではありません。元ファイルを維持します。"
                }
                foreach ($teacherName in $existingTeacherProperty.Value) {
                    if ($teacherName -isnot [string]) { throw "既存config.jsonのTeacherPCsに文字列以外があります。元ファイルを維持します。" }
                }
            }
            $protectProperty = $existing.PSObject.Properties['ProtectEnabled']
            if ($null -ne $protectProperty) {
                if ($protectProperty.Value -isnot [bool]) { throw "既存config.jsonのProtectEnabledがBooleanではありません。元ファイルを維持します。" }
                $protectEnabled = $protectProperty.Value
            }
        }
        $w = if ($null -ne $form -and -not $form.IsDisposed) { $form.ClientSize.Width } else { $Script:WindowWidth }
        $h = if ($null -ne $form -and -not $form.IsDisposed) { $form.ClientSize.Height } else { $Script:WindowHeight }
        $cfg = [ordered]@{ ProtectEnabled = $protectEnabled; TeacherPCs = @($Script:TeacherPCs); WindowWidth = [int]$w; WindowHeight = [int]$h }
        $configTmpPath = $Script:ConfigPath + "." + [guid]::NewGuid().ToString('N') + ".tmp"
        try {
            $configJson = ConvertTo-Json -InputObject $cfg -Depth 2
            [System.IO.File]::WriteAllText($configTmpPath, $configJson, (New-Object System.Text.UTF8Encoding($true)))
            Move-Item -LiteralPath $configTmpPath -Destination $Script:ConfigPath -Force -ErrorAction Stop | Out-Null
            $configSaved = $true
            Write-Log "設定を保存: ウィンドウ $($w)x$($h) / 先生PC: $($Script:TeacherPCs -join ', ')"
        }
        finally {
            if (Test-Path -LiteralPath $configTmpPath) { Remove-Item -LiteralPath $configTmpPath -Force -ErrorAction SilentlyContinue }
        }
    }
    catch {
        $errorMessage = "config.json の保存に失敗しました。既存ファイルは可能な限り維持します: $_"
        Write-Log $errorMessage -Level ERROR
        [System.Windows.Forms.MessageBox]::Show($errorMessage, "設定保存エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
    }
    $status = if ($pcListSaved -and $configSaved) { 'Success' } elseif ($pcListSaved) { 'Partial' } else { 'Failed' }
    return [PSCustomObject]@{ Status = $status; PcListSaved = $pcListSaved; ConfigSaved = $configSaved; Error = $errorMessage }
}

# =====================================================================
# ボタン表示テキスト生成
# =====================================================================
# ボタン表示テキスト生成
# =====================================================================
function Get-SeatButtonText {
    <#
    .SYNOPSIS
        座席ボタンの表示テキストを生成する。
        $Button.Tag (PCデータ) が何らかの理由で $null や不正な型になっていても
        例外を投げず "???" を返すことで、呼び出し元の $Button.Text 代入が
        失敗してアプリがクラッシュするのを防ぐ。
    #>
    param(
        [System.Windows.Forms.Button]$Button
    )
    $pc = $Button.Tag
    if ($null -eq $pc) {
        Write-Log "Get-SeatButtonText: Button.Tag が null です (Button.Name=$($Button.Name))" -Level ERROR
        return "???"
    }
    $name   = if ($pc.Name) { $pc.Name } else { "?" }
    $ip     = if ($pc.IP)   { $pc.IP }   else { "?" }
    $tpfx  = if ($pc.IsTeacher) { "[T]`n" } else { "" }
    return "$tpfx$name`n$ip"
}

# =====================================================================
# ToolTip テキスト生成(PC詳細情報)
# =====================================================================
function Get-SeatTooltip {
    param([System.Windows.Forms.Button]$Button)
    $pc = $Button.Tag
    $detection = ''
    if ($pc -is [System.Collections.IDictionary]) {
        if ($pc.Contains('Detection')) { $detection = [string]$pc['Detection'] }
    } else {
        $detectionProperty = $pc.PSObject.Properties['Detection']
        if ($null -ne $detectionProperty) { $detection = [string]$detectionProperty.Value }
    }
    $status = if ($detection -eq 'Timeout') {
        "未確認 (Ping timeout)"
    } elseif ($pc.Online) {
        if ($detection -eq 'ARP') { "Online (ARP)" } else { "Online (Ping)" }
    } else { "Offline" }
    return @"
$($pc.Name)
IP  : $($pc.IP)
状態: $status
"@
}

# =====================================================================
# 座席ボタン状態リセット
# =====================================================================
function Reset-SeatButton {
    <#
    .SYNOPSIS
        座席ボタンの色・テキストを「未選択」状態に戻す。
        オンライン判定は必ず Tag.Online(実データ)から取得する。
        以前はボタンの現在の BackColor から逆算していたため、
        EDIT_MODE 色などと衝突して誤判定するバグがあった。
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param([System.Windows.Forms.Button]$Button)
    if ($null -eq $Button -or $Button.IsDisposed) { return }

    try {
        $isOnline = [bool]$Button.Tag.Online
        if ($Script:EditMode) {
            $Button.BackColor = $Script:COLOR.EDIT_MODE
            $Button.ForeColor = $Script:COLOR.TEXT_NORMAL
        } elseif ($isOnline) {
            $Button.BackColor = $Script:COLOR.ONLINE
            $Button.ForeColor = $Script:COLOR.TEXT_NORMAL
        } else {
            $Button.BackColor = $Script:COLOR.OFFLINE
            $Button.ForeColor = $Script:COLOR.TEXT_OFFLINE
        }
        $Button.Text = Get-SeatButtonText -Button $Button
    }
    catch {
        Write-Log "Reset-SeatButton 更新失敗: $_" -Level ERROR
    }
}

function Clear-Selection {
    foreach ($btn in $Script:SelectedSeats) { Reset-SeatButton -Button $btn }
    $Script:SelectedSeats.Clear()
}

# =====================================================================
# Ping + PC情報取得(Runspace内から UI を更新)
# =====================================================================
function Update-PingStatus {
    <#
    .SYNOPSIS
        全PCの Ping / ユーザー情報取得を Runspace 上で非同期実行する。
        メインUIスレッドは一切ブロックしない。
        台数分の Ping を並列実行するため、到達不可なPCが多くても
        待ち時間は最大1台分のタイムアウト程度で済む(直列待ちにならない)。
    .PARAMETER OnFinished
        Ping完了後(UIスレッド上)に呼ばれる任意のコールバック。
        ステータスバー更新など、結果反映後に行いたい処理を渡す。
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param(
        [System.Windows.Forms.Button[]]$SeatButtons,
        [scriptblock]$OnFinished = $null
    )

    if ($Script:PingRunning) {
        Write-Log "Ping スキップ: 前回のPingがまだ実行中です"
        return
    }
    $Script:PingRunning = $true

    # ボタンは Runspace に渡せないため IP/Name のみのスナップショットを作る
    $targets = @($SeatButtons | ForEach-Object {
        @{ Name = $_.Tag.Name; IP = $_.Tag.IP }
    })

    $workArgs = @{
        Targets      = $targets
        PingTimeout  = $Script:CONST.PING_TIMEOUT
    }

    # ------------------------------------------------------------------
    # Runspace 内で実行するスクリプトブロック
    # 各PCへの Ping を SendPingAsync で並列発行し、Task.WhenAll で待ち合わせる。
    # 直列実行(1台ずつ Send -> 待機)と異なり、到達不可なPCが大量にあっても
    # 全体の待ち時間は「最も遅い1台分のタイムアウト」で済む。
    # ------------------------------------------------------------------
    $rsScript = {
        param($WorkArgs, $LogPath)
        $null = $LogPath # Write-RsLog のネスト関数から参照する値

        $Targets     = $WorkArgs.Targets
        $PingTimeout = $WorkArgs.PingTimeout

        # Ping/ARP結果分類を副作用のない関数へ分離する。
        function Resolve-PingDetectionResult {
            param(
                [bool]$PingSucceeded,
                [bool]$TimedOut,
                [object[]]$Neighbors = @()
            )
            if ($TimedOut) { return @{ Online = $false; Detection = 'Timeout' } }
            if ($PingSucceeded) { return @{ Online = $true; Detection = 'Ping' } }
            $reachableNeighbor = @($Neighbors | Where-Object {
                ([string]$_.State -eq 'Reachable') -and
                ([string]$_.LinkLayerAddress -notmatch '^00([-:]00){5}$')
            } | Select-Object -First 1)
            if ($reachableNeighbor.Count -gt 0) { return @{ Online = $true; Detection = 'ARP' } }
            return @{ Online = $false; Detection = 'None' }
        }

        function Write-RsLog {
            param([string]$Msg, [string]$Level = "INFO")
            $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
            $mutex = $null
            $locked = $false
            try {
                $mutex = [System.Threading.Mutex]::new($false, "Local\PCRoomManager.Log")
                try { $locked = $mutex.WaitOne(3000) }
                catch [System.Threading.AbandonedMutexException] { $locked = $true }
                if ($locked) { Add-Content -Path $LogPath -Value "[$ts][$Level] $Msg" -Encoding UTF8 }
            }
            catch { $null = $_ }
            finally {
                if ($locked -and $mutex) { try { $mutex.ReleaseMutex() } catch { $null = $_ } }
                if ($mutex) { $mutex.Dispose() }
            }
        }

        # --- Ping を並列発行 ---
        # IP をキーにした辞書で Task を管理する。
        # 配列インデックス(IndexOf)で対応付けると、Ping発行に失敗したPCがあった場合
        # $tasks と $Targets の要素数がずれて誤った結果と紐付く恐れがあるため、
        # 必ず IP キーで一意に対応付ける。
        $pingObjs  = @{}
        $taskByIp  = @{}
        foreach ($pc in $Targets) {
            try {
                $p = New-Object System.Net.NetworkInformation.Ping
                $pingObjs[$pc.IP] = $p
                $taskByIp[$pc.IP] = $p.SendPingAsync($pc.IP, $PingTimeout)
            } catch {
                Write-RsLog "Ping発行失敗 $($pc.IP): $_" "DEBUG"
            }
        }

        $timedOutIps = @{}
        try {
            $allTasks = @($taskByIp.Values)
            if ($allTasks.Count -gt 0) {
                $allCompleted = [System.Threading.Tasks.Task]::WaitAll($allTasks, $PingTimeout + 2000)
                if (-not $allCompleted) {
                    Write-RsLog "Ping待機がタイムアウトしました。未完了タスクは個別に後始末します。" "DEBUG"
                }
            }
        } catch {
            # WaitAllはタスクのFaultでも例外を送出するため、個々のTask状態を確認して後始末する。
            Write-RsLog "Ping待機中に例外: $_" "DEBUG"
        }

        # 完了済みPingだけをここで破棄する。
        # 未完了TaskのPingはDisposeせず、Task完了後のContinuationで破棄する。
        foreach ($ip in @($taskByIp.Keys)) {
            $task = $taskByIp[$ip]
            $ping = $pingObjs[$ip]
            if ($task.IsCompleted) {
                try { $ping.Dispose() } catch { $null = $_ }
                continue
            }

            $timedOutIps[$ip] = $true
            try {
                $pingToDispose = $ping
                $cleanupHandler = {
                    param($completedTask)
                    try { $pingToDispose.Dispose() } catch { $null = $_ }
                    # FaultしたTaskの例外を読み取り、未観測例外として残さない。
                    if ($completedTask.IsFaulted) { $null = $completedTask.Exception }
                }.GetNewClosure()
                [void]$task.ContinueWith([System.Action[System.Threading.Tasks.Task]]$cleanupHandler)
            } catch {
                # 実行中TaskのPingは安全に破棄できないため、ここではDisposeしない。
                Write-RsLog "Ping後始末Continuation登録失敗 $ip : $_" "WARN"
            }
        }

        # --- 結果集計 ---
        # Ping応答がない場合のみ、ARP近隣情報を補助的に確認する。
        # Get-NetNeighborが未対応・実行不可・情報なしの場合は従来どおりOfflineとし、
        # 補助判定の失敗で監視全体を停止させない。
        $results = @{}
        foreach ($pc in $Targets) {
            $online = $false
            # WaitAllの期限までに完了しなかったPingはOfflineと断定しない。
            # ARP補助判定も実行せず、前回の状態を維持して「未確認」として返す。
            if ($timedOutIps.ContainsKey($pc.IP)) {
                $results[$pc.IP] = Resolve-PingDetectionResult -PingSucceeded $false -TimedOut $true
                continue
            }

            try {
                if ($taskByIp.ContainsKey($pc.IP)) {
                    $task = $taskByIp[$pc.IP]
                    if ($task.IsCompleted -and -not $task.IsFaulted) {
                        $online = ($task.Result.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
                    }
                }
            } catch { $online = $false }

            $neighbors = @()
            if (-not $online) {
                try {
                    $neighborCommand = Get-Command Get-NetNeighbor -ErrorAction SilentlyContinue
                    if ($neighborCommand) { $neighbors = @(Get-NetNeighbor -IPAddress $pc.IP -ErrorAction Stop) }
                } catch {
                    Write-RsLog "ARP補助判定を利用できません $($pc.IP): $_" "DEBUG"
                }
            }
            $results[$pc.IP] = Resolve-PingDetectionResult -PingSucceeded $online -TimedOut $false -Neighbors $neighbors
        }

        return ,$results
    }

    # ------------------------------------------------------------------
    # Runspace 起動(既存 Start-AsyncAction と同じパターンだが
    # 完了時コールバックは PingRunning フラグの解除のみ担当する専用実装)
    # ------------------------------------------------------------------
    $rs = $null
    try {
        $rs = [runspacefactory]::CreateRunspace()
        $rs.ApartmentState = "STA"
        $rs.ThreadOptions  = "ReuseThread"
        $rs.Open()
    } catch {
        Write-Log "Update-PingStatus: Runspace初期化または起動失敗: $_" -Level ERROR
        if ($rs) { try { $rs.Close(); $rs.Dispose() } catch { $null = $_ } }
        $Script:PingRunning = $false
        if (-not $Script:PingHasCompleted) { Set-StatusMessage "接続状態を確認できませんでした。ログを確認してください。" }
        return
    }

    $ps = $null
    try {
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript($rsScript)
        [void]$ps.AddArgument($workArgs)
        [void]$ps.AddArgument($Script:LogPath)
        $handle = $ps.BeginInvoke()
    } catch {
        Write-Log "Update-PingStatus: PowerShell初期化またはBeginInvoke失敗: $_" -Level ERROR
        if ($ps) { try { $ps.Stop() } catch { $null = $_ }; try { $ps.Dispose() } catch { $null = $_ } }
        try { $rs.Close(); $rs.Dispose() } catch { $null = $_ }
        $Script:PingRunning = $false
        if (-not $Script:PingHasCompleted) { Set-StatusMessage "接続状態を確認できませんでした。ログを確認してください。" }
        return
    }

    $wt = $null
    try {
    $wt = New-Object System.Windows.Forms.Timer
    $wt.Interval = 100

    $capturedPs      = $ps
    $capturedRs      = $rs
    $capturedHandle  = $handle
    $capturedButtons = $SeatButtons
    $capturedWt      = $wt
    $capturedOnFin   = $OnFinished

    # 重要: GetNewClosure() で変数値を固定する。
    # Update-PingStatus はこのあと return して関数スコープが破棄されるため、
    # GetNewClosure() なしでは Tick イベント発火時に
    # $capturedHandle 等の変数が「設定されていない」エラーになることがある
    # (関数ローカル変数を参照するクロージャが、関数終了後も生き残るタイマーイベントから
    #  正しく解決できないケースがあるため)。
    $tickHandler = {
        if ($null -eq $capturedHandle) {
            Write-Log "Update-PingStatus: handle が null です (クロージャ問題)" -Level WARN
            if (-not $Script:PingHasCompleted) { Set-StatusMessage "接続状態を確認できませんでした。再試行します。" }
            $capturedWt.Stop()
            $capturedWt.Dispose()
            $Script:PingRunning = $false
            return
        }
        if (-not $capturedHandle.IsCompleted) { return }
        $capturedWt.Stop()
        $capturedWt.Dispose()

        try {
            $resultArr = $capturedPs.EndInvoke($capturedHandle)
            $results   = $resultArr[0]

            # 終了処理が始まっている場合、解放済みUIへの結果反映を行わない。
            if ($Script:AppClosing) { return }

            if ($null -eq $results) {
                Write-Log "Update-PingStatus: Ping結果が空でした" -Level WARN
                if (-not $Script:PingHasCompleted) { Set-StatusMessage "接続状態を確認できませんでした。再試行します。" }
                return
            }

            foreach ($btn in $capturedButtons) {
                $pc = $btn.Tag
                if (-not $results.ContainsKey($pc.IP)) { continue }
                $info = $results[$pc.IP]

                # タイムアウト時は前回のOnline状態を維持し、判定だけを未確認にする。
                if ($info.Detection -ne 'Timeout') {
                    $pc.Online = $info.Online
                }
                if ($pc -is [System.Collections.IDictionary]) {
                    $pc['Detection'] = $info.Detection
                } else {
                    $pc | Add-Member -MemberType NoteProperty -Name Detection -Value $info.Detection -Force
                }

                if ($info.Detection -ne 'Timeout' -and $btn.IsHandleCreated) {
                    Set-SeatOnlineState -Button $btn -Online $info.Online
                }
            }
        }
        catch [System.Management.Automation.PipelineStoppedException] {
            Write-Log "Update-PingStatus: PipelineStoppedException" -Level ERROR
        }
        catch {
            Write-Log "Update-PingStatus 結果回収エラー: $_" -Level ERROR
            if (-not $Script:PingHasCompleted) { Set-StatusMessage "接続状態を確認できませんでした。再試行します。" }
        }
        finally {
            try { $capturedPs.Dispose() } catch { $null = $_ }
            try { $capturedRs.Close(); $capturedRs.Dispose() } catch { $null = $_ }
            $Script:PingRunning = $false
            # Ping結果が確定した後にコールバックを実行する
            # (非同期処理のため、呼び出し直後の集計は古い値を表示してしまうバグの修正)
            if (-not $Script:AppClosing -and $capturedOnFin) {
                try { & $capturedOnFin } catch { Write-Log "OnFinished コールバックエラー: $_" -Level DEBUG }
            }
        }
    }
    # GetNewClosure() で上記スクリプトブロック内の変数値を確実に固定してから登録する
    $wt.Add_Tick($tickHandler.GetNewClosure())
    $wt.Start()
    }
    catch {
        Write-Log "Update-PingStatus: Timer初期化失敗: $_" -Level ERROR
        if ($wt) { try { $wt.Stop(); $wt.Dispose() } catch { $null = $_ } }
        if ($ps) { try { $ps.Stop() } catch { $null = $_ }; try { $ps.Dispose() } catch { $null = $_ } }
        if ($rs) { try { $rs.Close(); $rs.Dispose() } catch { $null = $_ } }
        $Script:PingRunning = $false
        if (-not $Script:PingHasCompleted) { Set-StatusMessage "接続状態を確認できませんでした。ログを確認してください。" }
        return
    }
}

function Set-SeatOnlineState {
    <#
    .SYNOPSIS
        座席ボタンのオンライン/オフライン表示を更新する。
        Ping完了は非同期コールバックから呼ばれるため、その間にフォームが
        閉じられている等で Button が Dispose 済みの可能性がある。
        IsDisposed を確認し、解放済みなら何もせず安全に抜ける。
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param(
        [System.Windows.Forms.Button]$Button,
        [bool]$Online
    )
    if ($null -eq $Button -or $Button.IsDisposed) { return }
    if ($Script:SelectedSeats.Contains($Button)) { return }

    try {
        if ($Script:EditMode) {
            $Button.BackColor = $Script:COLOR.EDIT_MODE
            $Button.ForeColor = $Script:COLOR.TEXT_NORMAL
        } elseif ($Online) {
            $Button.BackColor = $Script:COLOR.ONLINE
            $Button.ForeColor = $Script:COLOR.TEXT_NORMAL
        } else {
            $Button.BackColor = $Script:COLOR.OFFLINE
            $Button.ForeColor = $Script:COLOR.TEXT_OFFLINE
        }
        $Button.Text = Get-SeatButtonText -Button $Button
        # ToolTip 更新
        if ($Script:ToolTip) {
            $Script:ToolTip.SetToolTip($Button, (Get-SeatTooltip -Button $Button))
        }
    }
    catch {
        Write-Log "Set-SeatOnlineState 更新失敗 ($($Button.Tag.Name)): $_" -Level ERROR
    }
}

# =====================================================================
# 高頻度 Ping モード切替
# =====================================================================
function Get-PingInterval {
    param(
        [Parameter(Mandatory=$true)][datetime]$Now,
        [Parameter(Mandatory=$true)][datetime]$ActiveModeEnd,
        [Parameter(Mandatory=$true)][int]$ActiveInterval,
        [Parameter(Mandatory=$true)][int]$NormalInterval
    )

    if ($Now -lt $ActiveModeEnd) { return $ActiveInterval }
    return $NormalInterval
}

function Enter-ActivePingMode {
    $Script:ActiveModeEnd = [datetime]::Now.AddMilliseconds($Script:CONST.PING_ACTIVE_DURATION)
    Write-Log "高頻度Pingモード開始 (終了: $($Script:ActiveModeEnd.ToString('HH:mm:ss')))"
}

# =====================================================================
# WOL パケット送信(Runspace内で直接実装)
# =====================================================================
function Send-WOLPacket {
    param([string]$MacAddress)
    $cleanMac = $MacAddress -replace '[-:]', ''
    if ($cleanMac.Length -ne 12 -or $cleanMac -notmatch '^[0-9A-Fa-f]{12}$') {
        throw "不正なMACアドレス: '$MacAddress'"
    }
    [byte[]]$packet = (1..6 | ForEach-Object { 0xFF })
    for ($i = 0; $i -lt 16; $i++) {
        for ($j = 0; $j -lt 12; $j += 2) {
            $packet += [Convert]::ToByte($cleanMac.Substring($j, 2), 16)
        }
    }
    $udp = New-Object System.Net.Sockets.UdpClient
    try {
        $udp.Connect([System.Net.IPAddress]::Broadcast, 9)
        [void]$udp.Send($packet, $packet.Length)
    } finally { $udp.Dispose() }
}

# =====================================================================
# Runspace ベースの汎用非同期アクション起動
# =====================================================================
function Start-AsyncWork {
    <#
    .SYNOPSIS
        スクリプトブロックを Runspace で非同期実行する汎用ヘルパー。
        WatchTimer (WinForms Timer) で完了をポーリングし、
        完了時に UIスレッド上で OnComplete を呼び出す。
        Ping監視タイマーや座席選択状態などへの副作用は一切持たない。
        座席アクション(WOL/Shutdown等)専用の副作用は Start-AsyncAction 側で行う。
    .PARAMETER WorkScript
        Runspace で実行するスクリプトブロック。
        param($WorkArgs, $LogPath) を受け取り、結果オブジェクトを return すること。
    .PARAMETER WorkArgs
        WorkScript に渡す引数(ハッシュテーブル推奨)。
    .PARAMETER OnComplete
        正常完了時に UIスレッドで呼ぶスクリプトブロック。param($Result) を受け取る。
    .PARAMETER OnError
        例外発生時に UIスレッドで呼ぶスクリプトブロック(任意)。param($ErrorRecord) を受け取る。
        省略時は Write-Log のみ行い、MessageBox 等は表示しない。
    .PARAMETER TagName
        ログ出力時に処理を識別するための任意ラベル(例: "PCInfo", "ProcessList")。
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param(
        [scriptblock]$WorkScript,
        [object]$WorkArgs,
        [scriptblock]$OnComplete,
        [scriptblock]$OnError = $null,
        [string]$TagName = "AsyncWork"
    )

    $rs = $null
    $ps = $null
    $wt = $null
    try {
        $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = "STA"
    $rs.ThreadOptions  = "ReuseThread"
    $rs.Open()

    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($WorkScript)
    [void]$ps.AddArgument($WorkArgs)
    [void]$ps.AddArgument($Script:LogPath)

    $handle = $ps.BeginInvoke()

    $wt = New-Object System.Windows.Forms.Timer
    $wt.Interval = 100

    # GetNewClosure() で変数値を固定する(関数 return 後もタイマーから安全に参照するため)
    $capturedPs       = $ps
    $capturedRs       = $rs
    $capturedHandle   = $handle
    $capturedComplete = $OnComplete
    $capturedError    = $OnError
    $capturedWt       = $wt
    $capturedTag      = $TagName

    $tickHandler = {
        if (-not $capturedHandle.IsCompleted) { return }
        $capturedWt.Stop()
        $capturedWt.Dispose()

        try {
            $result = $capturedPs.EndInvoke($capturedHandle)
            if ($Script:AppClosing) { return }
            if ($capturedComplete) {
                try { & $capturedComplete $result[0] }
                catch { Write-Log "$capturedTag OnComplete 内エラー: $_" -Level ERROR }
            }
        }
        catch [System.Management.Automation.PipelineStoppedException] {
            Write-Log "$capturedTag : PipelineStoppedException" -Level ERROR
            if ($capturedError -and -not $Script:AppClosing) {
                try { & $capturedError $_ }
                catch { Write-Log "$capturedTag OnError 内エラー: $_" -Level ERROR }
            }
        }
        catch {
            Write-Log "$capturedTag 結果回収エラー: $_" -Level ERROR
            if ($capturedError -and -not $Script:AppClosing) {
                try { & $capturedError $_ }
                catch { Write-Log "$capturedTag OnError 内エラー: $_" -Level ERROR }
            }
        }
        finally {
            try { $capturedPs.Dispose() } catch { $null = $_ }
            try { $capturedRs.Close(); $capturedRs.Dispose() } catch { $null = $_ }
        }
    }
    $wt.Add_Tick($tickHandler.GetNewClosure())
    $wt.Start()
    }
    catch {
        if ($wt) { try { $wt.Stop(); $wt.Dispose() } catch { $null = $_ } }
        if ($ps) { try { $ps.Stop() } catch { $null = $_ }; try { $ps.Dispose() } catch { $null = $_ } }
        if ($rs) { try { $rs.Close(); $rs.Dispose() } catch { $null = $_ } }
        if ($TagName -eq "SeatAction") {
            Reset-ActionState
            if ($pingTimer -and -not $pingTimer.IsDisposed) { $pingTimer.Start() }
            Set-StatusMessage "操作を開始できませんでした。ログを確認してください。"
        }
        throw
    }
}

function Start-AsyncAction {
    <#
    .SYNOPSIS
        PC操作の非同期実行を管理する。タイムアウト後に切り離された処理は、結果回収だけを行い新しい操作の状態へ干渉させない。
    .PARAMETER Context
        操作ID・対象PC・切り離し状態を保持するジョブ単位のコンテキスト。
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param(
        [scriptblock]$WorkScript,
        [object]$WorkArgs,
        [scriptblock]$OnComplete,
        [Parameter(Mandatory=$true)][object]$Context
    )
    $capturedCallback = $OnComplete
    $capturedPingTmr = $pingTimer
    $capturedContext = $Context
    # GetNewClosure() は Script: 変数をクロージャ側のスクリプトスコープへ複製するため、
    # 元のスクリプトスコープにある変数自体への参照を保持して更新する。
    $activeActionContextVariable = Get-Variable -Name ActiveActionContext -Scope Script
    $onCompleteHandler = {
        param($Result)
        try {
            if ($capturedContext.Detached) {
                Resolve-UnknownActionContext -Context $capturedContext -Result $Result
                Write-Log "応答なしとして切り離した処理が後から完了: $($capturedContext.Action)"
                return
            }
            & $capturedCallback $Result @()
        } finally {
            $currentActionContext = $activeActionContextVariable.Value
            if ($currentActionContext -and $currentActionContext.Id -eq $capturedContext.Id) {
                $activeActionContextVariable.Value = $null
                Reset-ActionState
                Enter-ActivePingMode
                if ($capturedPingTmr -and -not $capturedPingTmr.IsDisposed) { $capturedPingTmr.Start() }
                Set-ConnectionStatus
            }
        }
    }.GetNewClosure()
    $onErrorHandler = {
        param($ErrRecord)
        if ($capturedContext.Detached) {
            Write-Log "応答なしとして切り離した処理の結果回収にも失敗。結果不明PCの警告を維持: $($capturedContext.Action) / $ErrRecord" -Level WARN
            return
        }
        [System.Windows.Forms.MessageBox]::Show(
            "処理結果の取得に失敗しました。" + [Environment]::NewLine + $ErrRecord,
            "内部エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        if ($Script:ActiveActionContext -and $Script:ActiveActionContext.Id -eq $capturedContext.Id) {
            $Script:ActiveActionContext = $null
            Reset-ActionState
            Enter-ActivePingMode
            if ($capturedPingTmr -and -not $capturedPingTmr.IsDisposed) { $capturedPingTmr.Start() }
            Set-StatusMessage "操作結果を取得できませんでした。ログを確認してください。"
        }
    }.GetNewClosure()
    Start-AsyncWork -TagName "SeatAction" -WorkScript $WorkScript -WorkArgs $WorkArgs -OnComplete $onCompleteHandler -OnError $onErrorHandler
}
# =====================================================================
# 先生用PC保護判定（副作用のない共通ロジック）
# =====================================================================
function Test-IsProtectedPc {
    param(
        [string]$PcName,
        [bool]$ProtectEnabled,
        [string[]]$TeacherPCs = @(),
        [string[]]$SelfTeacherPCs = @()
    )
    return [bool](($ProtectEnabled -and ($TeacherPCs -contains $PcName)) -or
        ($SelfTeacherPCs -contains $PcName))
}

# =====================================================================
# 座席アクション共通(WOL / Shutdown / Restart / Message / SignOut)
# =====================================================================
function Invoke-SeatAction {
    param(
        [ValidateSet("WOL","Shutdown","Restart","Message","SignOut")]
        [string]$Action,
        [string]$MessageText = ""    # Message アクション用
    )

    if ($Script:SelectedSeats.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("PCが選択されていません。","未選択",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        return
    }

    if ($Script:ActionRunning) {
        [System.Windows.Forms.MessageBox]::Show("前の処理がまだ実行中です。","処理中",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }

    # 5つのPC操作コマンドは、PCの種別に関係なく実行前に共通確認を表示する。
    $actionNames = @{
        WOL      = "電源ON (WOL)"
        Shutdown = "シャットダウン"
        Restart  = "再起動"
        Message  = "メッセージ送信"
        SignOut  = "サインアウト"
    }
    $targetNames = ($Script:SelectedSeats | ForEach-Object { $_.Tag.Name }) -join ", "
    $confirmMessage = "$($actionNames[$Action])を実行します。`n`n対象PC: $targetNames`n`n続行しますか？"
    $confirmAnswer = [System.Windows.Forms.MessageBox]::Show(
        $confirmMessage,
        "操作実行の確認",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($confirmAnswer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    # 同じPCへの再操作でも、競合リスクが高い組み合わせだけ追加確認する。
    $highRiskActions = @("Shutdown", "Restart", "SignOut")
    $selectedNames = @($Script:SelectedSeats | ForEach-Object { [string]$_.Tag.Name })
    $conflictingUnknowns = @($Script:UnknownActionTargets | Where-Object {
        ($selectedNames -contains $_.Name) -and
        (($_.Action -eq $Action) -or ($highRiskActions -contains $_.Action) -or ($highRiskActions -contains $Action))
    })
    if ($conflictingUnknowns.Count -gt 0) {
        $conflictLines = @($conflictingUnknowns | ForEach-Object {
            "$($_.Name): 前回 $($_.Action) / 今回 $Action"
        } | Select-Object -Unique)
        $warningMessage = "前回の処理結果が不明なPCが含まれています。二重実行や処理の競合が発生する可能性があります。" + [Environment]::NewLine + [Environment]::NewLine +
            ($conflictLines -join [Environment]::NewLine) + [Environment]::NewLine + [Environment]::NewLine + "続行しますか？"
        $warningAnswer = [System.Windows.Forms.MessageBox]::Show(
            $warningMessage, "前回処理の結果不明",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($warningAnswer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }

    # 先生用PCが含まれる場合は確認ダイアログを表示
    $protectedActions = @("WOL", "Shutdown", "Restart", "Message", "SignOut")
    if ($protectedActions -contains $Action) {
        $teacherSelected = @($Script:SelectedSeats | Where-Object {
            Test-IsProtectedPc -PcName ([string]$_.Tag.Name) `
                -ProtectEnabled ([bool]$Script:ProtectEnabled) `
                -TeacherPCs @($Script:TeacherPCs) `
                -SelfTeacherPCs @($Script:SelfTeacherPCs)
        })
        if ($teacherSelected.Count -gt 0) {
            $teacherNames = ($teacherSelected | ForEach-Object { $_.Tag.Name }) -join ", "
            $ans = [System.Windows.Forms.MessageBox]::Show(
                "先生用PCが選択されています。`n`n対象: $teacherNames`n`n本当に操作しますか？",
                "先生用PC保護",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }
    }

    # SignOut は確認ダイアログ
    if ($Action -eq "SignOut") {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "選択されたPCのユーザーをサインアウトします。`n`n保存されていない作業は失われます。`n`n続行しますか？",
            "サインアウト確認",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }

    if ($Action -eq "Shutdown" -or $Action -eq "Restart") {
        $targetNames = ($Script:SelectedSeats | ForEach-Object { $_.Tag.Name }) -join ", "
        $operationName = if ($Action -eq "Shutdown") { "シャットダウン" } else { "再起動" }
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "$operationName を実行します。対象PCは即時強制終了され、未保存の作業は失われる可能性があります。" +
            [Environment]::NewLine + [Environment]::NewLine + "対象: $targetNames",
            "$operationName の確認",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }

    # PCスナップショット(Runspace に渡す: ランタイム状態は除外)
    $targets = @($Script:SelectedSeats | ForEach-Object {
        @{ Name = $_.Tag.Name; IP = $_.Tag.IP; MAC = $_.Tag.MAC
           Online = $_.Tag.Online }
    })

    Clear-Selection
    $pingTimer.Stop()
    $actionContext = [PSCustomObject]@{
        Id       = [Guid]::NewGuid().ToString("N")
        Action   = $Action
        Targets  = @($targets)
        Detached = $false
    }
    $Script:ActiveActionContext = $actionContext
    $Script:ActionRunning = $true

    $actionLabel = @{
        WOL      = "電源ON (WOL)"
        Shutdown = "シャットダウン"
        Restart  = "再起動"
        Message  = "メッセージ送信"
        SignOut  = "サインアウト"
    }[$Action]
    $Script:StatusLabel.Text = "$actionLabel を実行しています（対象：$($targets.Count)台）..."

    # ------------------------------------------------------------------
    # Runspace スクリプトブロック
    # ------------------------------------------------------------------
    $rsScript = {
        param($WorkArgs, $LogPath)
        $null = $LogPath # Write-RsLog のネスト関数から参照する値

        $Targets     = $WorkArgs.Targets
        $Action      = $WorkArgs.Action
        $PingTimeout = $WorkArgs.PingTimeout
        $MsgText     = $WorkArgs.MessageText
        $MaxParallel = $WorkArgs.MaxParallel
        $VerboseLog  = $WorkArgs.VerboseLog

        # -------------------------------------------------------
        # Write-RsLog: Mutex による排他制御 + 再試行付きログ書き込み
        # -------------------------------------------------------
        function Write-RsLog {
            param([string]$Msg, [string]$Level = "INFO")
            if ($Level -eq "DEBUG" -and -not $VerboseLog) { return }
            $ts  = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
            $line = "[$ts][$Level] $Msg"

            $createdNew = $false
            $mtx = New-Object System.Threading.Mutex($false, "Local\PCRoomManager.Log", [ref]$createdNew)
            try {
                $acquired = $false
                for ($i = 0; $i -lt 3; $i++) {
                    try {
                        $acquired = $mtx.WaitOne(500)
                    } catch [System.Threading.AbandonedMutexException] {
                        # 前の保持者が異常終了した場合でも所有権は取得されている
                        $acquired = $true
                    }
                    if ($acquired) { break }
                    Start-Sleep -Milliseconds 75
                }

                if ($acquired) {
                    try {
                        Add-Content -Path $LogPath -Value $line -Encoding UTF8
                    } finally {
                        try { $mtx.ReleaseMutex() } catch { $null = $_ }
                    }
                } else {
                    # 3回すべて失敗: ログを破棄(アクションは継続)
                    if ($VerboseLog) {
                        Write-Verbose "[Write-RsLog] Mutex取得失敗によりログをスキップ: $line"
                    }
                }
            } finally {
                $mtx.Dispose()
            }
        }

        # -------------------------------------------------------
        # 1台分のアクションを実行するスクリプトブロック(各ジョブに渡す)
        # -------------------------------------------------------
        $jobScript = {
            param($pc, $Action, $PingTimeout, $MsgText, $LogPath, $VerboseLog)
            $null = $LogPath # Write-RsLog のネスト関数から参照する値
            $null = $VerboseLog # Write-RsLog のネスト関数から参照する値

            function Write-RsLog {
                param([string]$Msg, [string]$Level = "INFO")
                if ($Level -eq "DEBUG" -and -not $VerboseLog) { return }
                $ts  = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
                $line = "[$ts][$Level] $Msg"
                $createdNew = $false
                $mtx = New-Object System.Threading.Mutex($false, "Local\PCRoomManager.Log", [ref]$createdNew)
                try {
                    $acquired = $false
                    for ($i = 0; $i -lt 3; $i++) {
                        try {
                            $acquired = $mtx.WaitOne(500)
                        } catch [System.Threading.AbandonedMutexException] {
                            # 前の保持者が異常終了した場合でも所有権は取得されている
                            $acquired = $true
                        }
                        if ($acquired) { break }
                        Start-Sleep -Milliseconds 75
                    }
                    if ($acquired) {
                        try {
                            Add-Content -Path $LogPath -Value $line -Encoding UTF8
                        } finally {
                            try { $mtx.ReleaseMutex() } catch { $null = $_ }
                        }
                    } else {
                        if ($VerboseLog) {
                            Write-Verbose "[Write-RsLog] Mutex取得失敗によりログをスキップ: $line"
                        }
                    }
                } finally {
                    $mtx.Dispose()
                }
            }


            function Invoke-ExternalCommandWithTimeout {
                param([string]$FilePath, [string]$Arguments, [int]$TimeoutMilliseconds)
                $startInfo = New-Object System.Diagnostics.ProcessStartInfo
                $startInfo.FileName = $FilePath
                $startInfo.Arguments = $Arguments
                $startInfo.UseShellExecute = $false
                $startInfo.CreateNoWindow = $true
                $startInfo.RedirectStandardOutput = $true
                $startInfo.RedirectStandardError = $true
                $process = New-Object System.Diagnostics.Process
                $process.StartInfo = $startInfo
                try {
                    if (-not $process.Start()) { throw "外部コマンドを起動できませんでした: $FilePath" }
                    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
                    $stderrTask = $process.StandardError.ReadToEndAsync()
                    if (-not $process.WaitForExit($TimeoutMilliseconds)) {
                        try { $process.Kill() } catch { $null = $_ }
                        throw [System.TimeoutException]::new(
                            "$([System.IO.Path]::GetFileName($FilePath)) が $([int]($TimeoutMilliseconds / 1000)) 秒以内に終了しませんでした。管理元PC側のプロセス終了を試みましたが、対象PC側の実行結果は不明です。")
                    }
                    $process.WaitForExit()
                    return [PSCustomObject]@{
                        ExitCode = $process.ExitCode
                        StandardOutput = $stdoutTask.Result
                        StandardError = $stderrTask.Result
                    }
                }
                finally { $process.Dispose() }
            }

            # Windowsのコマンドライン規則に従い、1引数を引用符付きでエスケープする。
            # バックスラッシュは引用符の直前・引数末尾にある場合だけ追加で二重化する。
            function ConvertTo-WindowsQuotedArgument {
                param([AllowNull()][string]$Value)
                $builder = New-Object System.Text.StringBuilder
                [void]$builder.Append([char]34)
                $backslashCount = 0
                foreach ($character in ([string]$Value).ToCharArray()) {
                    if ($character -eq [char]92) {
                        $backslashCount++
                        continue
                    }
                    if ($character -eq [char]34) {
                        for ($i = 0; $i -lt ($backslashCount * 2 + 1); $i++) {
                            [void]$builder.Append([char]92)
                        }
                        [void]$builder.Append([char]34)
                        $backslashCount = 0
                        continue
                    }
                    for ($i = 0; $i -lt $backslashCount; $i++) {
                        [void]$builder.Append([char]92)
                    }
                    $backslashCount = 0
                    [void]$builder.Append($character)
                }
                for ($i = 0; $i -lt ($backslashCount * 2); $i++) {
                    [void]$builder.Append([char]92)
                }
                [void]$builder.Append([char]34)
                return $builder.ToString()
            }

            $result = @{
                Success = $false; Skipped = $false; Unknown = $false
                UnknownReason = ""; SkipReason = ""; Error = ""
                ConfirmationStatus = 'NotApplicable'; ConfirmationDetail = ''
            }

            function Test-RemotePing {
                param([string]$Address, [int]$TimeoutMilliseconds)
                $ping = New-Object System.Net.NetworkInformation.Ping
                try {
                    $reply = $ping.Send($Address, $TimeoutMilliseconds)
                    return ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
                } catch { return $false }
                finally { $ping.Dispose() }
            }

            function Wait-RemotePingState {
                param([string]$Address, [bool]$ExpectedOnline, [int]$TimeoutMilliseconds, [int]$ConsecutiveReplies = 2)
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                $consecutiveMatches = 0
                while ($watch.ElapsedMilliseconds -lt $TimeoutMilliseconds) {
                    $isOnline = Test-RemotePing -Address $Address -TimeoutMilliseconds $PingTimeout
                    if ($isOnline -eq $ExpectedOnline) {
                        $consecutiveMatches++
                        if ($consecutiveMatches -ge $ConsecutiveReplies) { return $true }
                    } else { $consecutiveMatches = 0 }
                    if ($watch.ElapsedMilliseconds -lt $TimeoutMilliseconds) { Start-Sleep -Milliseconds 3000 }
                }
                return $false
            }

            # WOL 以外: オフライン PC はスキップ
            if ($Action -ne "WOL") {
                $pingOk = $false
                try {
                    $ping  = New-Object System.Net.NetworkInformation.Ping
                    try {
                        $reply  = $ping.Send($pc.IP, $PingTimeout)
                        $pingOk = ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
                    } finally { $ping.Dispose() }
                } catch { $pingOk = $false }

                if (-not $pingOk) {
                    $result.Skipped    = $true
                    $result.SkipReason = $pc.Name
                    Write-RsLog "[$Action] $($pc.Name) ($($pc.IP)) オフラインのためスキップ" "WARN"
                    return $result
                }
            }

            $wolWasOnlineBeforeSend = $false
            if ($Action -eq 'WOL') {
                $wolWasOnlineBeforeSend = Test-RemotePing -Address $pc.IP -TimeoutMilliseconds $PingTimeout
            }

            try {
                switch ($Action) {

                    # --- WOL ---
                    "WOL" {
                        $cleanMac = $pc.MAC -replace '[-:]', ''
                        if ($cleanMac.Length -ne 12 -or $cleanMac -notmatch '^[0-9A-Fa-f]{12}$') {
                            throw "不正なMACアドレス: '$($pc.MAC)'"
                        }
                        [byte[]]$packet = (1..6 | ForEach-Object { 0xFF })
                        for ($i = 0; $i -lt 16; $i++) {
                            for ($j = 0; $j -lt 12; $j += 2) {
                                $packet += [Convert]::ToByte($cleanMac.Substring($j, 2), 16)
                            }
                        }
                        $udp = New-Object System.Net.Sockets.UdpClient
                        try {
                            $udp.Connect([System.Net.IPAddress]::Broadcast, 9)
                            [void]$udp.Send($packet, $packet.Length)
                        } finally { $udp.Dispose() }
                        Write-RsLog "[WOL] $($pc.Name) ($($pc.MAC)) マジックパケット送信"
                    }

                    # --- Shutdown ---
                    "Shutdown" {
                        $argList = '/s /m \\{0} /f /t 0 /c "Remote shutdown"' -f $pc.IP
                        $shutdownExe = Join-Path $env:SystemRoot 'System32\shutdown.exe'
                        $commandResult = Invoke-ExternalCommandWithTimeout -FilePath $shutdownExe -Arguments $argList -TimeoutMilliseconds 60000
                        if ($commandResult.ExitCode -ne 0) { throw "shutdown.exe 終了コード $($commandResult.ExitCode): $($commandResult.StandardError.Trim())" }
                        Write-RsLog "[Shutdown] $($pc.Name) ($($pc.IP)) 要求送信 (終了コード 0)"
                    }

                    # --- Restart ---
                    "Restart" {
                        $argList = '/r /m \\{0} /f /t 0 /c "Remote restart"' -f $pc.IP
                        $shutdownExe = Join-Path $env:SystemRoot 'System32\shutdown.exe'
                        $commandResult = Invoke-ExternalCommandWithTimeout -FilePath $shutdownExe -Arguments $argList -TimeoutMilliseconds 60000
                        if ($commandResult.ExitCode -ne 0) { throw "shutdown.exe 終了コード $($commandResult.ExitCode): $($commandResult.StandardError.Trim())" }
                        Write-RsLog "[Restart] $($pc.Name) ($($pc.IP)) 要求送信 (終了コード 0)"
                    }

                    # --- Message ---
                    "Message" {
                        $quotedMessage = ConvertTo-WindowsQuotedArgument -Value $MsgText
                        $argList = '/server:{0} * {1}' -f $pc.IP, $quotedMessage
                        $msgExe = Join-Path $env:SystemRoot 'System32\msg.exe'
                        $commandResult = Invoke-ExternalCommandWithTimeout -FilePath $msgExe -Arguments $argList -TimeoutMilliseconds 60000
                        if ($commandResult.ExitCode -ne 0) { throw "msg.exe 終了コード $($commandResult.ExitCode): $($commandResult.StandardError.Trim())" }
                        Write-RsLog "[Message] $($pc.Name) 送信 (本文 $($MsgText.Length) 文字)"
                    }

                    # --- SignOut ---
                    "SignOut" {
                        $signOutTimer = [System.Diagnostics.Stopwatch]::StartNew()
                        $queryExe = Join-Path $env:SystemRoot 'System32\query.exe'
                        $queryResult = Invoke-ExternalCommandWithTimeout -FilePath $queryExe -Arguments "session /server:$($pc.IP)" -TimeoutMilliseconds 30000
                        $queryExitCode = $queryResult.ExitCode
                        $qOut = @($queryResult.StandardOutput -split "\r?\n")
                        if ($queryExitCode -ne 0) { throw "query.exe 終了コード $queryExitCode : $($queryResult.StandardError.Trim())" }
                        $sessionIds = @($qOut | ForEach-Object {
                            $line = [string]$_
                            if ($line -match '^\s*>?\S+\s+.*\s+(\d+)\s+\S+\s*$') { $Matches[1] }
                        } | Where-Object { $_ -and $_ -ne '0' } | Sort-Object -Unique)
                        if (@($sessionIds).Count -eq 0) {
                            Write-RsLog "[SignOut] $($pc.Name) ログオン中のユーザーセッションなし" "WARN"
                            $result.Skipped    = $true
                            $result.SkipReason = "$($pc.Name) (セッションなし)"
                            return $result
                        }
                        $successfulSessionIds = @()
                        $failedSessionResults = @()
                        foreach ($sid in $sessionIds) {
                            $remainingMilliseconds = 120000 - [int]$signOutTimer.ElapsedMilliseconds
                            if ($remainingMilliseconds -le 0) { throw [System.TimeoutException]::new("SignOut全体の120秒上限に達しました。未処理セッション: $sid") }
                            $sessionTimeout = [Math]::Min(30000, $remainingMilliseconds)
                            try {
                                $logoffResult = Invoke-ExternalCommandWithTimeout -FilePath (Join-Path $env:SystemRoot 'System32\logoff.exe') -Arguments "$sid /server:$($pc.IP)" -TimeoutMilliseconds $sessionTimeout
                                if ($logoffResult.ExitCode -eq 0) { $successfulSessionIds += $sid }
                                else { $failedSessionResults += "$sid (終了コード $($logoffResult.ExitCode))" }
                            }
                            catch [System.TimeoutException] { throw [System.TimeoutException]::new("セッション $sid のログオフがタイムアウトしました。成功済みセッション: $($successfulSessionIds -join ', '); $($_.Exception.Message)") }
                            catch { $failedSessionResults += "$sid ($($_.Exception.Message))" }
                        }
                        $signOutTimer.Stop()
                        if ($failedSessionResults.Count -gt 0) {
                            throw "サインアウトに失敗したセッション: $($failedSessionResults -join ', '); 成功済み: $($successfulSessionIds -join ', ')"
                        }
                        $signOutSessionIds = @($successfulSessionIds)
                        Write-RsLog "[SignOut] $($pc.Name) ($($pc.IP)) セッション $($successfulSessionIds -join ',')"
                    }

                }

                try {
                    switch ($Action) {
                        "WOL" {
                            if ($wolWasOnlineBeforeSend) {
                                $result.ConfirmationStatus = 'AlreadyOnline'
                                $result.ConfirmationDetail = "$($pc.Name): WOL送信前からPing応答があり、起動による状態変化は確認対象外です。"
                            } elseif (Wait-RemotePingState -Address $pc.IP -ExpectedOnline $true -TimeoutMilliseconds 90000) {
                                $result.ConfirmationStatus = 'Confirmed'
                                $result.ConfirmationDetail = "$($pc.Name): WOL送信後のPing応答を確認しました。"
                            } else {
                                $result.ConfirmationStatus = 'Unconfirmed'
                                $result.ConfirmationDetail = "$($pc.Name): WOL送信後90秒以内にPing応答を確認できませんでした。"
                            }
                        }
                        "Shutdown" {
                            if (Wait-RemotePingState -Address $pc.IP -ExpectedOnline $false -TimeoutMilliseconds 60000) {
                                $result.ConfirmationStatus = 'Confirmed'
                                $result.ConfirmationDetail = "$($pc.Name): Ping応答の消失を確認しました（電源断そのものの確認ではありません）。"
                            } else {
                                $result.ConfirmationStatus = 'Unconfirmed'
                                $result.ConfirmationDetail = "$($pc.Name): 60秒以内にPing応答の消失を確認できませんでした。"
                            }
                        }
                        "Restart" {
                            $wentOffline = Wait-RemotePingState -Address $pc.IP -ExpectedOnline $false -TimeoutMilliseconds 60000
                            if ($wentOffline -and (Wait-RemotePingState -Address $pc.IP -ExpectedOnline $true -TimeoutMilliseconds 180000)) {
                                $result.ConfirmationStatus = 'Confirmed'
                                $result.ConfirmationDetail = "$($pc.Name): Ping応答の消失後、再応答を確認しました。"
                            } else {
                                $result.ConfirmationStatus = 'Unconfirmed'
                                if (-not $wentOffline) {
                                    $result.ConfirmationDetail = "$($pc.Name): 60秒以内にPing応答の消失を確認できませんでした。"
                                } else {
                                    $result.ConfirmationDetail = "$($pc.Name): Ping応答の消失後、180秒以内に再応答を確認できませんでした。"
                                }
                            }
                        }
                        "SignOut" {
                            $remainingSessionIds = @($signOutSessionIds)
                            $queryError = ''
                            for ($attempt = 1; $attempt -le 3; $attempt++) {
                                try {
                                    $verifyResult = Invoke-ExternalCommandWithTimeout -FilePath $queryExe -Arguments "session /server:$($pc.IP)" -TimeoutMilliseconds 10000
                                    if ($verifyResult.ExitCode -ne 0) { throw "query.exe 終了コード $($verifyResult.ExitCode): $($verifyResult.StandardError.Trim())" }
                                    $currentSessionIds = @($verifyResult.StandardOutput -split "\r?\n" | ForEach-Object {
                                        $line = [string]$_
                                        if ($line -match '^\s*>?\S+\s+.*\s+(\d+)\s+\S+\s*$') { $Matches[1] }
                                    } | Where-Object { $_ -and $_ -ne '0' } | Sort-Object -Unique)
                                    $remainingSessionIds = @($signOutSessionIds | Where-Object { $currentSessionIds -contains $_ })
                                    if ($remainingSessionIds.Count -eq 0) { break }
                                } catch { $queryError = $_.Exception.Message; break }
                                if ($attempt -lt 3) { Start-Sleep -Milliseconds 2000 }
                            }
                            if ($queryError) {
                                $result.ConfirmationStatus = 'Unconfirmed'
                                $result.ConfirmationDetail = "$($pc.Name): セッション再照会に失敗しました: $queryError"
                            } elseif ($remainingSessionIds.Count -eq 0) {
                                $result.ConfirmationStatus = 'Confirmed'
                                $result.ConfirmationDetail = "$($pc.Name): 対象セッションが一覧から消えたことを確認しました。"
                            } else {
                                $result.ConfirmationStatus = 'Unconfirmed'
                                $result.ConfirmationDetail = "$($pc.Name): セッションが残っています: $($remainingSessionIds -join ', ')"
                            }
                        }
                    }
                } catch {
                    $result.ConfirmationStatus = 'Unconfirmed'
                    $result.ConfirmationDetail = "$($pc.Name): 状態確認中にエラーが発生しました: $($_.Exception.Message)"
                }
                if ($result.ConfirmationDetail) {
                    $confirmLevel = if ($result.ConfirmationStatus -eq 'Confirmed') { 'INFO' } else { 'WARN' }
                    Write-RsLog "[$Action] $($result.ConfirmationDetail)" $confirmLevel
                }
                $result.Success = $true
            }
            catch [System.TimeoutException] {
                $result.Unknown = $true
                $result.UnknownReason = "$($pc.Name) : $($_.Exception.Message)"
                Write-RsLog "[$Action] $($pc.Name) 結果不明: $($_.Exception.Message)" "WARN"
            }
            catch [System.Management.Automation.PipelineStoppedException] {
                $result.Error = "$($pc.Name) : PipelineStoppedException"
                Write-RsLog "[$Action] $($pc.Name) PipelineStoppedException" "ERROR"
            }
            catch {
                $result.Error = "$($pc.Name) : $_"
                Write-RsLog "[$Action] $($pc.Name) 失敗: $_" "ERROR"
            }
            return $result
        }

        # -------------------------------------------------------
        # RunspacePool で全対象PCを並列実行
        # -------------------------------------------------------
        $errors       = New-Object System.Collections.ArrayList
        $skipped      = New-Object System.Collections.ArrayList
        $unknown      = New-Object System.Collections.ArrayList
        $unconfirmedConfirmations = New-Object System.Collections.ArrayList
        $successCount = 0
        $confirmedCount = 0
        $alreadyOnlineCount = 0

        # 並列数を 1以上・ターゲット数以下に丸める(誤った定数を指定しても安全)
        $parallel = [Math]::Max(1, [Math]::Min($MaxParallel, @($Targets).Count))
        $pool = [RunspaceFactory]::CreateRunspacePool(1, $parallel)
        $logMutex = New-Object System.Threading.Mutex($false, "Local\PCRoomManager.Log")
        try {
            $pool.Open()
            # 全PCのジョブを個別に投入する。
            # 途中でBeginInvoke等が失敗しても、投入済みジョブを失わず回収できるよう
            # パイプライン一括代入ではなく、成功したジョブを逐次リストへ登録する。
            $jobs = New-Object System.Collections.ArrayList
            foreach ($target in $Targets) {
                $ps = $null
                try {
                    $ps = [PowerShell]::Create()
                    $ps.RunspacePool = $pool
                    [void]$ps.AddScript($jobScript)
                    [void]$ps.AddArgument($target)          # $pc
                    [void]$ps.AddArgument($Action)
                    [void]$ps.AddArgument($PingTimeout)
                    [void]$ps.AddArgument($MsgText)
                    [void]$ps.AddArgument($LogPath)
                    [void]$ps.AddArgument($VerboseLog)
                    $handle = $ps.BeginInvoke()
                    [void]$jobs.Add(@{ PS = $ps; Handle = $handle; Target = $target })
                    $ps = $null # EndInvoke後の共通後始末へ所有権を移す
                } catch {
                    if ($ps) {
                        try { $ps.Stop() } catch { $null = $_ }
                        try { $ps.Dispose() } catch { $null = $_ }
                    }
                    [void]$errors.Add("ジョブ投入エラー: $($target.Name) ($($target.IP)): $($_.Exception.Message)")
                }
            }

            # 全ジョブ完了を待機して結果を集計
            foreach ($job in $jobs) {
                try {
                    $res = $job.PS.EndInvoke($job.Handle)
                    # EndInvoke は複数オブジ㧀クトの配列を返す場合があるため先頭要素を取り出す。
                    # 本妇理では各ジョブは 1 件の結果のみを返す設計であるため、$res[0] のみを集計対象とする。
                    # $null ・空配列・例外のいずれも $item = $null となり、集計㨂ラーとして記録する。
                    $item = if ($res -and $res.Count -gt 0) { $res[0] } else { $null }

                    if ($null -eq $item) {
                        [void]$errors.Add("集計エラー: ジョブが結果を返しませんでした")
                    } elseif ($item.Unknown) {
                        [void]$unknown.Add($item.UnknownReason)
                    } elseif ($item.Skipped) {
                        [void]$skipped.Add($item.SkipReason)
                    } elseif ($item.Success) {
                        $successCount++
                        if ($item.ConfirmationStatus -eq 'Confirmed') { $confirmedCount++ }
                        elseif ($item.ConfirmationStatus -eq 'AlreadyOnline') { $alreadyOnlineCount++ }
                        elseif ($item.ConfirmationStatus -eq 'Unconfirmed' -and $item.ConfirmationDetail) {
                            [void]$unconfirmedConfirmations.Add($item.ConfirmationDetail)
                        }
                    } elseif ($item.Error) {
                        [void]$errors.Add($item.Error)
                    } else {
                        [void]$errors.Add("結果不明: 対象PCから成功・スキップ・失敗のいずれの結果も返されませんでした")
                    }
                } catch {
                    [void]$errors.Add("集計エラー: $_")
                } finally {
                    # EndInvoke が例外・$null ・空配列のいずれでも必ず実行される
                    $job.PS.Dispose()
                }
            }
        } finally {
            $logMutex.Dispose()
            $pool.Close()
            $pool.Dispose()
        }

        return @{
            Action       = $Action
            TargetCount  = @($Targets).Count
            SuccessCount = $successCount
            ConfirmedCount = $confirmedCount
            AlreadyOnlineCount = $alreadyOnlineCount
            UnconfirmedConfirmations = @($unconfirmedConfirmations)
            Errors       = @($errors)
            Skipped      = @($skipped)
            Unknown      = @($unknown)
        }
    }

    $workArgs = @{
        Targets          = $targets
        Action           = $Action
        PingTimeout      = $Script:CONST.PING_TIMEOUT
        MessageText      = $MessageText
        MaxParallel      = $Script:CONST.MAX_PARALLEL_ACTIONS
        VerboseLog       = ($VerbosePreference -eq ‘Continue’)
    }

    try {
        Start-AsyncAction -WorkScript $rsScript -WorkArgs $workArgs -Context $actionContext -OnComplete {
            param($data)

            $label = @{
                WOL      = "電源ON (WOL)"
                Shutdown = "シャットダウン"
                Restart  = "再起動"
                Message  = "メッセージ送信"
                SignOut  = "サインアウト"
            }[$data.Action]

            $errors  = @($data.Errors)
            $skipped = @($data.Skipped)
            $unknown = @($data.Unknown)
            $unconfirmedConfirmations = @($data.UnconfirmedConfirmations)
            $completionMeaning = switch ($data.Action) {
                "WOL"      { "送信後最大90秒間Ping応答を確認します。送信前から応答しているPCは起動確認の対象外です。" }
                "Shutdown" { "成功後最大60秒間Ping応答の消失を確認します。通信断の確認であり、電源OFFを保証しません。" }
                "Restart"  { "成功後、Ping応答の消失（最大60秒）と再応答（最大180秒）を確認します。" }
                "Message"  { "msg.exe が終了コード0で終了しました。表示・閲覧は確認できないため追加待機しません。" }
                "SignOut"  { "logoff.exe 成功後、query.exe で対象セッションの消失を再確認します。" }
                default    { "コマンド処理が終了しました。" }
            }
            $msg = "$label の処理結果" + [Environment]::NewLine +
                "コマンド成功: $($data.SuccessCount) / 対象: $($data.TargetCount) 台" +
                "`n結果不明: $($unknown.Count) 台"

            if ($data.Action -eq 'WOL') {
                $msg += "`n起動確認済み: $($data.ConfirmedCount) 台"
                $msg += "`n送信前からOnline: $($data.AlreadyOnlineCount) 台"
                $msg += "`n起動未確認: $($unconfirmedConfirmations.Count) 台"
            } elseif ($data.Action -ne 'Message') {
                $msg += "`n状態変化確認済み: $($data.ConfirmedCount) 台"
                $msg += "`n状態変化未確認: $($unconfirmedConfirmations.Count) 台"
            }
            $msg += [Environment]::NewLine + $completionMeaning

            if ($data.Action -ne 'Message' -and $unconfirmedConfirmations.Count -gt 0) {
                $msg += "`n`n状態変化を確認できなかったPC:`n" + ($unconfirmedConfirmations -join "`n")
            }

            if ($skipped.Count -gt 0) {
                $msg += "`n`n以下のPCはオフライン / 対象外のためスキップしました:`n"
                $msg += ($skipped | ForEach-Object { "  $_" }) -join "`n"
            }

            [System.Windows.Forms.MessageBox]::Show($msg, "コマンド処理結果",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null

            if ($unknown.Count -gt 0) {
                $unknownText = "以下のPCは結果不明です。対象PCの状態を確認するまで同じ操作を再実行しないでください:`n`n" + ($unknown -join "`n")
                [System.Windows.Forms.MessageBox]::Show($unknownText, "結果不明",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            }

            if ($errors.Count -gt 0) {
                $errText = "以下のPCで失敗しました:`n`n" + ($errors -join "`n")
                [System.Windows.Forms.MessageBox]::Show($errText, "エラー",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
            }
        }
    } catch {
        if ($Script:ActiveActionContext -and $Script:ActiveActionContext.Id -eq $actionContext.Id) {
            $Script:ActiveActionContext = $null
            Reset-ActionState
            $pingTimer.Start()
        }
        Write-Log "起動エラー: $_" -Level ERROR
        [System.Windows.Forms.MessageBox]::Show(
            "処理の起動に失敗しました。`n$_",
            "起動エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    }
}

# =====================================================================
# メッセージ入力ダイアログ(InputBox 代替)
# =====================================================================
function Show-InputDialog {
    param([string]$Title, [string]$Prompt, [string]$Default = "")

    $dlg         = New-Object System.Windows.Forms.Form
    $dlg.Text    = $Title
    $dlg.Size    = New-Object System.Drawing.Size(420, 160)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false

    $lbl         = New-Object System.Windows.Forms.Label
    $lbl.Text    = $Prompt
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size     = New-Object System.Drawing.Size(380, 20)
    $dlg.Controls.Add($lbl)

    $txt          = New-Object System.Windows.Forms.TextBox
    $txt.Text     = $Default
    $txt.Location = New-Object System.Drawing.Point(12, 38)
    $txt.Size     = New-Object System.Drawing.Size(380, 24)
    $dlg.Controls.Add($txt)

    $ok           = New-Object System.Windows.Forms.Button
    $ok.Text      = "OK"
    $ok.Location  = New-Object System.Drawing.Point(220, 78)
    $ok.Size      = New-Object System.Drawing.Size(80, 28)
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.Controls.Add($ok)
    $dlg.AcceptButton = $ok

    $cancel          = New-Object System.Windows.Forms.Button
    $cancel.Text     = "キャンセル"
    $cancel.Location = New-Object System.Drawing.Point(312, 78)
    $cancel.Size     = New-Object System.Drawing.Size(80, 28)
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($cancel)
    $dlg.CancelButton = $cancel

    $res      = $dlg.ShowDialog($form)
    $txtValue = $txt.Text   # Dispose 後にコントロールが破棄されるため先に値を退避する
    $dlg.Dispose()
    if ($res -eq [System.Windows.Forms.DialogResult]::OK) { return $txtValue }
    return $null
}

# =====================================================================
# レイアウト編集モードの切替
# =====================================================================
function Set-EditMode {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param([bool]$Enable)
    if ($Enable) {
        $Script:EditMode = $true
        foreach ($btn in $Script:SeatButtons) {
            $btn.BackColor = $Script:COLOR.EDIT_MODE
            $btn.ForeColor = $Script:COLOR.TEXT_NORMAL
            $btn.Remove_MouseDown($Script:SeatDragStart)
            $btn.Remove_MouseMove($Script:SeatDragMove)
            $btn.Remove_MouseUp($Script:SeatDragEnd)
            $btn.Add_MouseDown($Script:SeatDragStart)
            $btn.Add_MouseMove($Script:SeatDragMove)
            $btn.Add_MouseUp($Script:SeatDragEnd)
        }
        $Script:UndoButton.Visible = $true
        $Script:AddPcButton.Visible = $true
        $Script:StatusLabel.Text = "配置編集モード：PCをドラッグして移動 | Ctrl+Z：元に戻す"
        $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::Sizable
        return $true
    }
    $outOfBounds = @($Script:SeatButtons | Where-Object {
        $_.Location.X -lt 0 -or $_.Location.Y -lt $Script:CONST.GRID_START_Y -or
        ($_.Location.X + $_.Width) -gt $form.ClientSize.Width -or
        ($_.Location.Y + $_.Height) -gt $form.ClientSize.Height
    })
    if ($outOfBounds.Count -gt 0) {
        $names = ($outOfBounds | ForEach-Object { $_.Tag.Name }) -join ", "
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "以下のPCがウィンドウ外にはみ出ています:" + [Environment]::NewLine + $names + [Environment]::NewLine + "編集モードに戻って修正しますか？",
            "はみ出し警告",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) { return $false }
    }
    $saveResult = Save-PcListLayout
    if ($saveResult.Status -ne 'Success') {
        if ($saveResult.Status -eq 'Partial') { $Script:StatusLabel.Text = "PC一覧は保存済みですが、設定は未保存です。修正して再試行してください。" }
        else { $Script:StatusLabel.Text = "保存できませんでした。編集内容は保持されています。" }
        return $false
    }
    $Script:EditMode = $false
    Clear-Selection
    foreach ($btn in $Script:SeatButtons) {
        $btn.BackColor = if ($btn.Tag.Online) { $Script:COLOR.ONLINE } else { $Script:COLOR.OFFLINE }
        $btn.ForeColor = if ($btn.Tag.Online) { $Script:COLOR.TEXT_NORMAL } else { $Script:COLOR.TEXT_OFFLINE }
        $btn.Remove_MouseDown($Script:SeatDragStart)
        $btn.Remove_MouseMove($Script:SeatDragMove)
        $btn.Remove_MouseUp($Script:SeatDragEnd)
    }
    $Script:UndoButton.Visible = $false
    $Script:AddPcButton.Visible = $false
    $Script:StatusLabel.Text = "PCの配置と設定を保存しました"
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
    while ($Script:UndoStack.Count -gt 0) {
        $entry = $Script:UndoStack.Pop()
        if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch { $null = $_ } }
    }
    $Script:UndoStack.Clear()
    return $true
}

# =====================================================================
# ドラッグ&ドロップ ハンドラー(スクリプトブロック変数)
# =====================================================================
# ドラッグ&ドロップ ハンドラー(スクリプトブロック変数)
# =====================================================================
$Script:SeatDragStart = {
    param($eventSource, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $Script:DragButton  = $eventSource
        $Script:DragOffset  = New-Object System.Drawing.Point($e.X, $e.Y)
        # 移動前座標を走年Undo用に保持
        $Script:DragStartX  = $eventSource.Tag.X
        $Script:DragStartY  = $eventSource.Tag.Y
    }
}

$Script:SeatDragMove = {
    param($eventSource, $e)
    if ($Script:DragButton -eq $eventSource -and $e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $newX = $eventSource.Location.X + $e.X - $Script:DragOffset.X
        $newY = $eventSource.Location.Y + $e.Y - $Script:DragOffset.Y
        # フォーム内に収める。Y座標の下限はコントロールバー(2行分)の高さとし、
        # 座席ボタンがコントロールバーの裏に隠れてクリックできなくなるのを防ぐ
        $minY = $Script:CONST.GRID_START_Y
        $newX = [Math]::Max(0,    [Math]::Min($newX, $form.ClientSize.Width  - $eventSource.Width))
        $newY = [Math]::Max($minY,[Math]::Min($newY, $form.ClientSize.Height - $eventSource.Height))
        $eventSource.Location = New-Object System.Drawing.Point($newX, $newY)
        # Tag の座標も更新
        $eventSource.Tag.X = $newX
        $eventSource.Tag.Y = $newY
    }
}

$Script:SeatDragEnd = {
    param($eventSource, $e)
    $null = $e
    if ($Script:DragButton -eq $eventSource) {
        # 移動が発生した場合のみ Undo スタックに移動前後を記録
        $newX = $eventSource.Tag.X
        $newY = $eventSource.Tag.Y
        if ($newX -ne $Script:DragStartX -or $newY -ne $Script:DragStartY) {
            $Script:UndoStack.Push([PSCustomObject]@{
                Action = 'Move'
                Button = $eventSource
                OldX   = $Script:DragStartX
                OldY   = $Script:DragStartY
                NewX   = $newX
                NewY   = $newY
            })
        }
        $Script:DragButton = $null
    }
}

# =====================================================================
# PC一覧読み込み
# =====================================================================
# 同一Windowsセッション内での多重起動・同時保存を防止する。
function Get-PCRoomManagerInstanceMutexName {
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [ValidateNotNullOrEmpty()]
        [string]$ScriptPath
    )

    # Windowsのパス比較に合わせ、大文字小文字を正規化してからハッシュ化する。
    $canonicalPath = [System.IO.Path]::GetFullPath($ScriptPath).ToUpperInvariant()
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $pathBytes = [System.Text.Encoding]::UTF8.GetBytes($canonicalPath)
        $pathHash = ([System.BitConverter]::ToString($sha256.ComputeHash($pathBytes))).Replace('-', '')
    } finally {
        $sha256.Dispose()
    }

    return "Local\PCRoomManager.Instance.$pathHash"
}
# 同一インストール先の多重起動・同時保存を防止する。別Runtimeは独立して起動できる。
$Script:InstanceMutexName = Get-PCRoomManagerInstanceMutexName -ScriptPath $Script:AppScriptPath
$Script:InstanceMutex = [System.Threading.Mutex]::new($false, $Script:InstanceMutexName)
$Script:InstanceMutexOwned = $false
try { $Script:InstanceMutexOwned = $Script:InstanceMutex.WaitOne(0, $false) }
catch [System.Threading.AbandonedMutexException] { $Script:InstanceMutexOwned = $true }
if (-not $Script:InstanceMutexOwned) {
    [System.Windows.Forms.MessageBox]::Show(
        "PCRoomManagerは既に起動しています。既存のウィンドウをご利用ください。",
        "多重起動",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
    $Script:InstanceMutex.Dispose()
    return
}
if ($Script:MigrationResult.Status -eq 'CompletedWithConflicts') {
    Write-Log ("旧データ移行で競合が {0} 件あります。既存ファイルは上書きしていません。" -f $Script:MigrationResult.Conflicts.Count) -Level WARN
} elseif ($Script:MigrationResult.Status -eq 'Completed') {
    Write-Log ("旧データ移行が完了しました。移行前バックアップ: {0}" -f $Script:MigrationResult.BackupPath)
}
try { Invoke-LogRotation } catch {
    Write-Log "ログローテーションに失敗しました。アプリケーションは起動を継続します: $_" -Level WARN
}
Import-Config   # config.json を読み込んで先生用PCリストを設定
$pcList = Import-PcList
Write-Log "=== ツール起動 (PC数: $($pcList.Count)) ==="

# =====================================================================
# フォーム構築
# =====================================================================
$form              = New-Object System.Windows.Forms.Form
# BackgroundImage 使用時の再描画ちらつき対策。
# PS5.1 では $form.DoubleBuffered にアクセス不可のため、リフレクション経由で SetStyle を呼び出す。
$setStyle = $form.GetType().GetMethod('SetStyle', [System.Reflection.BindingFlags]'NonPublic, Instance')
$setStyle.Invoke($form, @([System.Windows.Forms.ControlStyles]'OptimizedDoubleBuffer, AllPaintingInWmPaint', $true))
$setProp = $form.GetType().GetProperty('ResizeRedraw', [System.Reflection.BindingFlags]'NonPublic, Instance')
$setProp.SetValue($form, $true)
$form.Text         = $Script:CONST.WINDOW_TITLE
$form.ClientSize   = New-Object System.Drawing.Size($Script:WindowWidth, $Script:WindowHeight)
$form.StartPosition = "CenterScreen"
$form.BackColor    = $Script:COLOR.FORM_BG
$form.Font         = New-Object System.Drawing.Font("Segoe UI", 9)
$form.MaximizeBox  = $false
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle

# 背景画像(classroom.png / .jpg / .jpeg が存在する場合、先に見つかった1件を使用)
$bgImagePath = $null
foreach ($ext in $Script:CONST.BG_IMAGE_EXTENSIONS) {
    $path = Join-Path $Script:BackgroundDirectory ($Script:CONST.BG_IMAGE_BASENAME + $ext)
    if (Test-Path -LiteralPath $path -PathType Leaf) { $bgImagePath = $path; break }
}
if (-not $bgImagePath -and (Test-Path -LiteralPath $Script:InitialBackgroundPath -PathType Leaf)) {
    $bgImagePath = $Script:InitialBackgroundPath
}
if ($bgImagePath) {
    try {
        $bgImg = [System.Drawing.Image]::FromFile($bgImagePath)
        $form.BackgroundImage       = $bgImg
        $form.BackgroundImageLayout = [System.Windows.Forms.ImageLayout]::Stretch
    } catch {
        Write-Log "背景画像の読み込みに失敗: $_" -Level WARN
    }
}

# ToolTip
$Script:ToolTip = New-Object System.Windows.Forms.ToolTip
$Script:ToolTip.AutoPopDelay = 8000
$Script:ToolTip.InitialDelay = 600
$Script:ToolTip.ReshowDelay  = 300

# -----------------------------------------------------------------
# コントロールボタン共通ヘルパー
# -----------------------------------------------------------------
function New-CtrlButton {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param(
        [string]$Text,
        [int]$X,
        [int]$Y,
        [int]$Width,
        [System.Drawing.Color]$BackColor,
        [System.Drawing.Color]$ForeColor = [System.Drawing.Color]::White
    )
    $btn              = New-Object System.Windows.Forms.Button
    $btn.Text         = $Text
    $btn.Location     = New-Object System.Drawing.Point($X, $Y)
    $btn.Size         = New-Object System.Drawing.Size($Width, $Script:CONST.CTRL_BTN_HEIGHT)
    $btn.BackColor    = $BackColor
    $btn.ForeColor    = $ForeColor
    $btn.Font         = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    $btn.FlatStyle    = [System.Windows.Forms.FlatStyle]::Flat
    $btn.FlatAppearance.BorderSize = 0
    return $btn
}

# -----------------------------------------------------------------
# コントロールバー背景パネル(2行分)
# -----------------------------------------------------------------
$ctrlPanel            = New-Object System.Windows.Forms.Panel
$ctrlPanel.Location   = New-Object System.Drawing.Point(0, 0)
$ctrlPanel.Size       = New-Object System.Drawing.Size($Script:WindowWidth, 100)
$ctrlPanel.BackColor  = $Script:COLOR.CTRL_BAR
$ctrlPanel.Anchor     = [System.Windows.Forms.AnchorStyles]'Top, Left, Right'
$form.Controls.Add($ctrlPanel)

# 操作パネル(通常モード用・ctrlPanelと同サイズで重ねる)
$operationPanel          = New-Object System.Windows.Forms.Panel
$operationPanel.Location = New-Object System.Drawing.Point(0, 0)
$operationPanel.Size     = New-Object System.Drawing.Size($Script:WindowWidth, 100)
$operationPanel.BackColor= [System.Drawing.Color]::Transparent
$operationPanel.Anchor   = [System.Windows.Forms.AnchorStyles]'Top, Left, Right'
$ctrlPanel.Controls.Add($operationPanel)

# 構成編集パネル(編集モード用・初期非表示)
$editPanel               = New-Object System.Windows.Forms.Panel
$editPanel.Location      = New-Object System.Drawing.Point(0, 0)
$editPanel.Size          = New-Object System.Drawing.Size($Script:WindowWidth, 100)
$editPanel.BackColor     = [System.Drawing.Color]::Transparent
$editPanel.Anchor        = [System.Windows.Forms.AnchorStyles]'Top, Left, Right'
$editPanel.Visible       = $false
$ctrlPanel.Controls.Add($editPanel)

# -----------------------------------------------------------------
# 1行目: 電源系ボタン
# -----------------------------------------------------------------
$btnWOL = New-CtrlButton -Text "[WOL] 電源ON" -X 10 -Y $Script:CONST.CTRL_ROW1_Y `
    -Width 140 -BackColor ([System.Drawing.Color]::SeaGreen)
$btnWOL.Add_Click({
    try { Invoke-SeatAction -Action "WOL" }
    catch { Write-Log "WOL クリックエラー: $_" -Level ERROR
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,"WOL Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null }
})
$operationPanel.Controls.Add($btnWOL)

$btnShutdown = New-CtrlButton -Text "[OFF] シャットダウン" -X 158 -Y $Script:CONST.CTRL_ROW1_Y `
    -Width 150 -BackColor ([System.Drawing.Color]::Crimson)
$btnShutdown.Add_Click({
    try { Invoke-SeatAction -Action "Shutdown" }
    catch { Write-Log "Shutdown クリックエラー: $_" -Level ERROR
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,"Shutdown Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null }
})
$operationPanel.Controls.Add($btnShutdown)

$btnRestart = New-CtrlButton -Text "[RST] 再起動" -X 316 -Y $Script:CONST.CTRL_ROW1_Y `
    -Width 140 -BackColor ([System.Drawing.Color]::DarkOrange)
$btnRestart.Add_Click({
    try { Invoke-SeatAction -Action "Restart" }
    catch { Write-Log "Restart クリックエラー: $_" -Level ERROR
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,"Restart Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null }
})
$operationPanel.Controls.Add($btnRestart)

$btnSelectAll = New-CtrlButton -Text "[+] 全選択" -X ($Script:CONST.WINDOW_WIDTH - 10 - 110 - 8 - 110 - 8 - 110) -Y $Script:CONST.CTRL_ROW1_Y `
    -Width 110 -BackColor ([System.Drawing.Color]::SteelBlue)
$btnSelectAll.Add_Click({
    foreach ($btn in $Script:SeatButtons) {
        $pcName = [string]$btn.Tag.Name
        # 自PCは常に全選択から除外。他の先生用PCは保護有効時のみ除外する。
        if ($Script:SelfTeacherPCs -contains $pcName) { continue }
        if ($Script:ProtectEnabled -and ($Script:TeacherPCs -contains $pcName)) { continue }
        if (-not $Script:SelectedSeats.Contains($btn)) {
            $Script:SelectedSeats.Add($btn)
            $btn.BackColor = $Script:COLOR.SELECTED
            $btn.ForeColor = $Script:COLOR.TEXT_NORMAL
            $btn.Text = Get-SeatButtonText -Button $btn
        }
    }
})
$operationPanel.Controls.Add($btnSelectAll)

$btnClearAll = New-CtrlButton -Text "[-] 全解除" -X ($Script:CONST.WINDOW_WIDTH - 10 - 110 - 8 - 110) -Y $Script:CONST.CTRL_ROW1_Y `
    -Width 110 -BackColor ([System.Drawing.Color]::SlateGray)
$btnClearAll.Add_Click({ Clear-Selection })
$operationPanel.Controls.Add($btnClearAll)

$btnPing = New-CtrlButton -Text "[P] Ping更新" -X ($Script:CONST.WINDOW_WIDTH - 10 - 110) -Y $Script:CONST.CTRL_ROW1_Y `
    -Width 110 -BackColor ([System.Drawing.Color]::DimGray)
$btnPing.Add_Click({
    Write-Log "手動Ping更新"
    Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
        $Script:PingHasCompleted = $true
        $Script:PingLastCheckedAt = Get-Date
        Set-ConnectionStatus
    }
})
$operationPanel.Controls.Add($btnPing)

# -----------------------------------------------------------------
# 2行目: メッセージ / サインアウト / レイアウト編集
# -----------------------------------------------------------------
$btnMessage = New-CtrlButton -Text "[MSG] メッセージ送信" -X 10 -Y $Script:CONST.CTRL_ROW2_Y `
    -Width 210 -BackColor ([System.Drawing.Color]::MediumSlateBlue)
$btnMessage.Add_Click({
    if ($Script:SelectedSeats.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("PCが選択されていません。","未選択",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        return
    }
    $msgText = Show-InputDialog -Title "メッセージ送信" `
        -Prompt "送信するメッセージを入力してください:" `
        -Default "5分後にシャットダウンします"
    if ($null -eq $msgText -or $msgText.Trim() -eq "") { return }
    try { Invoke-SeatAction -Action "Message" -MessageText $msgText }
    catch { Write-Log "Message クリックエラー: $_" -Level ERROR
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,"Message Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null }
})
$operationPanel.Controls.Add($btnMessage)

$btnSignOut = New-CtrlButton -Text "[OUT] サインアウト" -X 228 -Y $Script:CONST.CTRL_ROW2_Y `
    -Width 228 -BackColor ([System.Drawing.Color]::DarkSlateBlue)
$btnSignOut.Add_Click({
    try { Invoke-SeatAction -Action "SignOut" }
    catch { Write-Log "SignOut クリックエラー: $_" -Level ERROR
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,"SignOut Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null }
})
$operationPanel.Controls.Add($btnSignOut)

$Script:EditModeButton = New-CtrlButton -Text "[構成編集] 終了" `
    -X 10 -Y $Script:CONST.CTRL_ROW1_Y -Width 446 `
    -BackColor ([System.Drawing.Color]::OrangeRed)
$Script:EditModeButton.Add_Click({
    if (Set-EditMode -Enable $false) {
        $editPanel.Visible = $false
        $operationPanel.Visible = $true
        $btnSelectAll.Visible = $true
        $btnClearAll.Visible = $true
        $btnPing.Visible = $true
    }
})
$editPanel.Controls.Add($Script:EditModeButton)

# 操作パネル → 構成編集パネルへの切り替えボタン
$Script:BtnToEdit = New-CtrlButton -Text "[構成編集]" `
    -X ($Script:CONST.WINDOW_WIDTH - 10 - 110 - 8 - 110 - 8 - 110) `
    -Y $Script:CONST.CTRL_ROW2_Y -Width 346 `
    -BackColor ([System.Drawing.Color]::Teal)
$Script:BtnToEdit.Anchor = [System.Windows.Forms.AnchorStyles]'Top, Left, Right'
$Script:BtnToEdit.Add_Click({
    Set-EditMode -Enable $true
    $operationPanel.Visible = $false
    $editPanel.Visible      = $true
    $btnSelectAll.Visible   = $false
    $btnClearAll.Visible    = $false
    $btnPing.Visible        = $false
})
$operationPanel.Controls.Add($Script:BtnToEdit)

# 元に戻すボタン(編集モード中のみ表示)
$Script:UndoButton = New-CtrlButton -Text "[Z] 元に戻す" `
    -X 10 -Y $Script:CONST.CTRL_ROW2_Y -Width 219 `
    -BackColor ([System.Drawing.Color]::DarkSlateGray)
$Script:UndoButton.Visible = $false
function Invoke-Undo {
    if ($Script:UndoStack.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('元に戻す操作がありません。','Undo',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        return
    }
    $entry = $Script:UndoStack.Pop()
    switch ($entry.Action) {
        'Move' {
            $entry.Button.Location = New-Object System.Drawing.Point($entry.OldX, $entry.OldY)
            $entry.Button.Tag.X   = $entry.OldX
            $entry.Button.Tag.Y   = $entry.OldY
        }
        'Delete' {
            # フォームに戻す
            $form.Controls.Add($entry.Button)
            $Script:SeatButtons += $entry.Button
            # 先生用PCだった場合は復元
            if ($entry.WasTeacher -and -not ($Script:TeacherPCs -contains $entry.Button.Tag.Name)) { $Script:TeacherPCs += $entry.Button.Tag.Name }
            if ($entry.WasSelf -and -not ($Script:SelfTeacherPCs -contains $entry.Button.Tag.Name)) { $Script:SelfTeacherPCs += $entry.Button.Tag.Name }
            $entry.Button.Tag.IsTeacher = ($Script:TeacherPCs -contains $entry.Button.Tag.Name) -or ($Script:SelfTeacherPCs -contains $entry.Button.Tag.Name)
            # 編集モード中なのでドラッグハンドラを再登録
            $entry.Button.BackColor = $Script:COLOR.EDIT_MODE
            $entry.Button.Remove_MouseDown($Script:SeatDragStart)
            $entry.Button.Remove_MouseMove($Script:SeatDragMove)
            $entry.Button.Remove_MouseUp($Script:SeatDragEnd)
            $entry.Button.Add_MouseDown($Script:SeatDragStart)
            $entry.Button.Add_MouseMove($Script:SeatDragMove)
            $entry.Button.Add_MouseUp($Script:SeatDragEnd)
            Write-Log "PC削除を取り消し: $($entry.Button.Tag.Name)"
        }
    }
}

$Script:UndoButton.Add_Click({ Invoke-Undo })
$editPanel.Controls.Add($Script:UndoButton)

# PC追加ボタン(編集モード中のみ表示・2行目SignOutの右隣)
$Script:AddPcButton = New-CtrlButton -Text "[+PC] PC追加" `
    -X 237 -Y $Script:CONST.CTRL_ROW2_Y `
    -Width 219 -BackColor ([System.Drawing.Color]::DarkSlateBlue)
$Script:AddPcButton.Visible = $false
$Script:AddPcButton.Add_Click({
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "PC追加"; $dlg.Size = New-Object System.Drawing.Size(320, 220)
    $dlg.StartPosition = "CenterParent"; $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $labels = @("PC名 (Name):", "IPアドレス:", "MACアドレス:")
    $texts = @()
    for ($i = 0; $i -lt 3; $i++) {
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = $labels[$i]; $lbl.Location = New-Object System.Drawing.Point(10, (15 + $i * 45))
        $lbl.Size = New-Object System.Drawing.Size(100, 20); $dlg.Controls.Add($lbl)
        $txt = New-Object System.Windows.Forms.TextBox
        $txt.Location = New-Object System.Drawing.Point(115, (12 + $i * 45))
        $txt.Size = New-Object System.Drawing.Size(175, 20); $dlg.Controls.Add($txt); $texts += $txt
    }
    $texts[2].Text = "00-00-00-00-00-00"
    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "追加"; $btnOk.Location = New-Object System.Drawing.Point(115, 150)
    $btnOk.Size = New-Object System.Drawing.Size(80, 28); $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.AcceptButton = $btnOk; $dlg.Controls.Add($btnOk)
    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "キャンセル"; $btnCancel.Location = New-Object System.Drawing.Point(205, 150)
    $btnCancel.Size = New-Object System.Drawing.Size(85, 28); $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.CancelButton = $btnCancel; $dlg.Controls.Add($btnCancel)
    $res = $dlg.ShowDialog($form)
    $newName = ([string]$texts[0].Text).Trim()
    $newIP = ([string]$texts[1].Text).Trim()
    $newMAC = ([string]$texts[2].Text).Trim()
    $dlg.Dispose()
    if ($res -ne [System.Windows.Forms.DialogResult]::OK) { return }

    if (-not $newName -or $newName.Length -gt 64 -or $newName -match '[\x00-\x1F\x7F]') {
        [System.Windows.Forms.MessageBox]::Show("PC名は1～64文字で、制御文字を含めないでください。", "入力エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }
    if ($newIP -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        [System.Windows.Forms.MessageBox]::Show("IPアドレスには正しいIPv4アドレスを入力してください。", "入力エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }
    $ipOctets = @()
    foreach ($part in $newIP.Split('.')) {
        $octet = 0
        if (-not [int]::TryParse($part, [ref]$octet) -or $octet -lt 0 -or $octet -gt 255) {
            [System.Windows.Forms.MessageBox]::Show("IPv4アドレスの各値は0～255で指定してください。", "入力エラー",
                [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            return
        }
        $ipOctets += $octet
    }
    $newIP = $ipOctets -join '.'
    if ($newMAC -and (($newMAC -replace '[-:]', '') -ne '000000000000')) {
        if ($newMAC -notmatch '^(?:[0-9A-Fa-f]{2}(-[0-9A-Fa-f]{2}){5}|[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5})$') {
            [System.Windows.Forms.MessageBox]::Show("MACアドレスは AA-BB-CC-DD-EE-FF または AA:BB:CC:DD:EE:FF の形式で入力してください。",
                "入力エラー", [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            return
        }
        $newMAC = ($newMAC -replace ':', '-').ToUpperInvariant()
    } else {
        $newMAC = "00-00-00-00-00-00"
        [System.Windows.Forms.MessageBox]::Show("MACアドレスが未設定です。Wake on LAN は使用できません。",
            "MACアドレス未設定", [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
    }
    $duplicateInSeats = @($Script:SeatButtons | Where-Object { $_.Tag.Name -eq $newName -or $_.Tag.IP -eq $newIP })
    $duplicateInUndo = @($Script:UndoStack.ToArray() | Where-Object {
        $_.Action -eq 'Delete' -and ($_.Button.Tag.Name -eq $newName -or $_.Button.Tag.IP -eq $newIP)
    })
    if ($duplicateInSeats.Count -gt 0 -or $duplicateInUndo.Count -gt 0) {
        [System.Windows.Forms.MessageBox]::Show("同じPC名またはIPアドレスが既に登録済み、もしくはUndoで復元可能な状態です。",
            "重複エラー", [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        return
    }
    $isSelf = ($newName -ieq ([string]$env:COMPUTERNAME))
    if (-not $isSelf) {
        $localIPs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -ExpandProperty IPAddress)
        $isSelf = ($localIPs -contains $newIP)
    }
    $isTeacher = $isSelf -or ($Script:TeacherPCs -contains $newName)
    $seatX = 0; $seatY = 0; $foundPosition = $false
    for ($row = 0; $row -lt 1000 -and -not $foundPosition; $row++) {
        for ($col = 0; $col -lt $Script:CONST.GRID_COLS; $col++) {
            $candidateX = $Script:CONST.GRID_START_X + $col * ($Script:CONST.BTN_WIDTH + $Script:CONST.SPACE_X)
            $candidateY = $Script:CONST.GRID_START_Y + $row * ($Script:CONST.BTN_HEIGHT + $Script:CONST.SPACE_Y)
            $overlap = @($Script:SeatButtons | Where-Object {
                $candidateX -lt ($_.Left + $_.Width) -and
                ($candidateX + $Script:CONST.BTN_WIDTH) -gt $_.Left -and
                $candidateY -lt ($_.Top + $_.Height) -and
                ($candidateY + $Script:CONST.BTN_HEIGHT) -gt $_.Top
            })
            if ($overlap.Count -eq 0) { $seatX = $candidateX; $seatY = $candidateY; $foundPosition = $true; break }
        }
    }
    if (-not $foundPosition) {
        [System.Windows.Forms.MessageBox]::Show("空き座席を確保できませんでした。既存の座席を整理してください。",
            "追加エラー", [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        return
    }
    $newPc = @{ Name = $newName; IP = $newIP; MAC = $newMAC; X = $seatX; Y = $seatY; Online = $false; IsTeacher = $isTeacher }
    $newSeat = New-SeatButton -Pc $newPc
    $newSeat.BackColor = $Script:COLOR.EDIT_MODE
    $newSeat.Add_MouseDown($Script:SeatDragStart); $newSeat.Add_MouseMove($Script:SeatDragMove); $newSeat.Add_MouseUp($Script:SeatDragEnd)
    $form.Controls.Add($newSeat); $Script:SeatButtons += $newSeat
    # 自PC保護情報は、座席への追加が成功してから登録する。
    if ($isSelf) {
        if (-not ($Script:TeacherPCs -contains $newName)) { $Script:TeacherPCs += $newName }
        if (-not ($Script:SelfTeacherPCs -contains $newName)) { $Script:SelfTeacherPCs += $newName }
    }
    Write-Log "PCを追加: $newName ($newIP)"
})
$editPanel.Controls.Add($Script:AddPcButton)

# -----------------------------------------------------------------
# 右グループボタンを ClientSize 基準で再配置するヘルパー
# フォーム構築直後・ウィンドウリサイズ時に呼び出す
# -----------------------------------------------------------------
function Update-RightButtonLayout {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param()
    $cw     = $form.ClientSize.Width
    $margin = 10
    $gap    = 8

    # 1行目右グループ(各幅110、間隔8、右余白10)
    $btnPing.Left      = $cw - $margin - 110
    $btnClearAll.Left  = $cw - $margin - 110 - $gap - 110
    $btnSelectAll.Left = $cw - $margin - 110 - $gap - 110 - $gap - 110

    # 2行目右グループ: [構成編集]を全選択左端に揃える(幅はAnchorで自動追従)
    $Script:BtnToEdit.Left  = $btnSelectAll.Left
}

function Format-UpdateVersionLabel {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory=$true)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
        [Parameter(Mandatory=$true)][bool]$IsBeta
    )
    if ($IsBeta) { return "$Version Beta" }
    return $Version
}

# -----------------------------------------------------------------
# ステータスバー
# -----------------------------------------------------------------
$statusStrip           = New-Object System.Windows.Forms.StatusStrip
$statusStrip.SizingGrip = $false
$Script:StatusLabel    = New-Object System.Windows.Forms.ToolStripStatusLabel
$Script:StatusLabel.Spring = $true
$Script:StatusLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$Script:StatusLabel.Text = "PCの接続状態を確認しています..."
$Script:VersionLabel = New-Object System.Windows.Forms.ToolStripStatusLabel
$Script:VersionLabel.Text = "Ver. $(Format-UpdateVersionLabel -Version ([string]$Script:CONST.APP_VERSION) -IsBeta ($Script:CONST.UPDATE_CHANNEL -eq 'beta'))"
$Script:VersionLabel.Alignment = [System.Windows.Forms.ToolStripItemAlignment]::Right
$Script:VersionLabel.BorderSides = [System.Windows.Forms.ToolStripStatusLabelBorderSides]::Left
$statusStrip.Items.Add($Script:StatusLabel) | Out-Null
$statusStrip.Items.Add($Script:VersionLabel) | Out-Null
$form.Controls.Add($statusStrip)

# -----------------------------------------------------------------
# GitHub Releases オンライン更新
# -----------------------------------------------------------------
function Start-UpdateRunspaceTask {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部専用の非同期処理ヘルパーです。呼び出し元の更新処理が実行可否を管理するため、ShouldProcessは適用しません。')]
    param(
        [Parameter(Mandatory=$true)][string]$ScriptText,
        [Parameter(Mandatory=$true)]$Argument,
        [Parameter(Mandatory=$true)][string]$TaskName
    )
    $runspace = $null
    $powerShell = $null
    try {
        $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $runspace.ApartmentState = [System.Threading.ApartmentState]::MTA
        $runspace.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
        $runspace.Open()
        $powerShell = [PowerShell]::Create()
        $powerShell.Runspace = $runspace
        [void]$powerShell.AddScript($ScriptText).AddArgument($Argument)
        $asyncResult = $powerShell.BeginInvoke()
        return @{
            Name = $TaskName
            Runspace = $runspace
            PowerShell = $powerShell
            AsyncResult = $asyncResult
        }
    } catch {
        if ($powerShell) { $powerShell.Dispose() }
        if ($runspace) { $runspace.Dispose() }
        throw
    }
}

function Stop-UpdateRunspaceTask {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部専用のリソース解放ヘルパーです。アプリ終了または処理完了時に呼び出すため、ShouldProcessは適用しません。')]
    param($Task)
    if (-not $Task) { return }
    try {
        if ($Task.PowerShell -and $Task.AsyncResult -and -not $Task.AsyncResult.IsCompleted) {
            $null = $Task.PowerShell.BeginStop($null, $null)
        }
    } catch { $null = $_ }
    try { if ($Task.PowerShell) { $Task.PowerShell.Dispose() } } catch { $null = $_ }
    try { if ($Task.Runspace) { $Task.Runspace.Dispose() } } catch { $null = $_ }
}

function Invoke-ReleaseUpdateCheckCompletion {
    param(
        [Parameter(Mandatory=$true)][hashtable]$Result,
        [bool]$ActionRunning = $false,
        [bool]$EditMode = $false,
        [Parameter(Mandatory=$true)][scriptblock]$ConfirmUpdate,
        [Parameter(Mandatory=$true)][scriptblock]$StartDownload,
        [Parameter(Mandatory=$true)][scriptblock]$WriteLog,
        [Parameter(Mandatory=$true)][scriptblock]$ShowMessage
    )

    if ($Result.ContainsKey('Error') -and $Result['Error']) {
        & $WriteLog ("オンライン更新確認に失敗 (段階: {0}, HTTP: {1}): {2}" -f $Result.Stage,$Result.HttpStatusCode,$Result['Error']) "WARN"
        return "CheckFailed"
    }
    if (-not $Result.Available) {
        & $WriteLog ("オンライン更新確認完了: 更新なし (現在: {0}, HTTP: {1})" -f $Result.Current,$Result.HttpStatusCode) "INFO"
        return "NoUpdate"
    }

    & $WriteLog ("オンライン更新確認完了: 更新あり (現在: {0}, 最新: {1}, HTTP: {2})" -f $Result.Current,$Result.Version,$Result.HttpStatusCode) "INFO"
    $approved = [bool](& $ConfirmUpdate $Result)
    if (-not $approved) {
        & $WriteLog "ユーザーが更新を拒否しました。現在のバージョンを継続します。" "INFO"
        return "Cancelled"
    }

    if ($ActionRunning -or $EditMode) {
        $message = "コマンド実行中、または構成編集モード中は更新できません。処理を終えてから再起動してください。"
        & $ShowMessage $message "更新できません" "Warning"
        return "Blocked"
    }

    & $StartDownload $Result
    return "DownloadStarted"
}

function Invoke-ReleaseUpdateDownloadCompletion {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsイベントの完了処理です。実行時のプロセス起動・終了は注入されたコールバックへ委譲します。')]
    param(
        [AllowNull()][hashtable]$Result,
        [bool]$AppClosing = $false,
        [bool]$ActionRunning = $false,
        [bool]$EditMode = $false,
        [Parameter(Mandatory=$true)][string]$PowerShellPath,
        [Parameter(Mandatory=$true)][string]$TargetScriptPath,
        [Parameter(Mandatory=$true)][int]$ParentProcessId,
        [Parameter(Mandatory=$true)][scriptblock]$StartProcess,
        [Parameter(Mandatory=$true)][scriptblock]$CloseApplication,
        [Parameter(Mandatory=$true)][scriptblock]$StopProcess,
        [Parameter(Mandatory=$true)][scriptblock]$WriteLog,
        [Parameter(Mandatory=$true)][scriptblock]$ShowMessage
    )

    if ($AppClosing) {
        if ($Result -and $Result.TempRoot -and (Test-Path -LiteralPath $Result.TempRoot -PathType Container)) {
            Remove-Item -LiteralPath $Result.TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        return "AppClosing"
    }

    if (-not $Result) {
        & $WriteLog "更新ダウンロードの結果を取得できませんでした。" "ERROR"
        & $ShowMessage "更新の準備結果を取得できませんでした。現在の版は変更されていません。" "更新エラー" "Error"
        return "NoResult"
    }

    if (-not $Result.Success) {
        if ($Result.TempRoot -and (Test-Path -LiteralPath $Result.TempRoot -PathType Container)) {
            Remove-Item -LiteralPath $Result.TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        & $WriteLog ("更新パッケージ検証に失敗: {0}" -f $Result.Error) "ERROR"
        & $ShowMessage ("更新の準備に失敗しました。現在の版は変更されていません。" + [Environment]::NewLine + [string]$Result.Error) "更新エラー" "Error"
        return "DownloadFailed"
    }

    try {
        $handoff = Invoke-UpdateHandoff -PowerShellPath $PowerShellPath -UpdaterPath $Result.UpdaterPath -TargetScriptPath $TargetScriptPath -ArchivePath $Result.ZipPath -ExpectedVersion $Result.Version -ParentProcessId $ParentProcessId -TempRoot $Result.TempRoot -ActionRunning $ActionRunning -EditMode $EditMode -StartProcess $StartProcess -CloseApplication $CloseApplication -StopProcess $StopProcess
        if ($handoff.Blocked) {
            & $WriteLog ("更新引き継ぎを中止: {0}" -f $handoff.Reason) "WARN"
            & $ShowMessage ($handoff.Reason + " 更新パッケージは削除しました。") "更新できません" "Warning"
            return "Blocked"
        }
        & $WriteLog ("更新処理を別プロセスへ引き継ぎました: {0} / Updater PID={1}" -f $Result.Version,$handoff.ProcessId) "INFO"
        return "HandoffStarted"
    } catch {
        & $WriteLog ("更新プロセスへの引き継ぎに失敗: {0}" -f $_) "ERROR"
        & $ShowMessage ("更新プログラムを起動できませんでした。現在の版は変更されていません。" + [Environment]::NewLine + $_) "更新エラー" "Error"
        return "HandoffFailed"
    }
}

function Select-UpdateRelease {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory=$true)][AllowEmptyCollection()][object[]]$Releases,
        [Parameter(Mandatory=$true)][ValidateSet("beta","stable")][string]$Channel,
        [Parameter(Mandatory=$true)][string]$CurrentVersion
    )
    if ($CurrentVersion -notmatch '^(?<Version>\d+\.\d+\.\d+)$') { throw "Current application version is invalid." }
    $current = [version]$Matches.Version
    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($release in $Releases) {
        if ($null -eq $release -or $release.draft -ne $false) { continue }
        if ($Channel -eq "stable" -and $release.prerelease -ne $false) { continue }
        if ($Channel -eq "beta" -and $release.prerelease -notin @($true,$false)) { continue }
        $tag = [string]$release.tag_name
        if ($tag -notmatch '^v(?<Version>\d+\.\d+\.\d+)$') { continue }
        $versionText = $Matches.Version
        $version = [version]$versionText
        if ($version -le $current) { continue }
        $zipName = "PCRoomManager-$tag-portable.zip"
        $assets = @($release.assets)
        $zipAssets = @($assets | Where-Object { $_.name -ceq $zipName })
        $hashAssets = @($assets | Where-Object { $_.name -ceq "$zipName.sha256" })
        if ($zipAssets.Count -ne 1 -or $hashAssets.Count -ne 1) { continue }
        if ([string]::IsNullOrWhiteSpace([string]$zipAssets[0].browser_download_url) -or [string]::IsNullOrWhiteSpace([string]$hashAssets[0].browser_download_url)) { continue }
        $null = $candidates.Add([pscustomobject]@{ Version=$version; VersionText=$versionText; Tag=$tag; Release=$release; ZipName=$zipName; ZipUrl=[string]$zipAssets[0].browser_download_url; HashUrl=[string]$hashAssets[0].browser_download_url })
    }
    $selected = @($candidates | Sort-Object -Property Version -Descending | Select-Object -First 1)
    if ($selected.Count -eq 0) { return @{ Available=$false; Current=$CurrentVersion; Channel=$Channel } }
    return @{ Available=$true; Current=$CurrentVersion; Version=$selected[0].VersionText; Tag=$selected[0].Tag; Body=[string]$selected[0].Release.body; ZipName=$selected[0].ZipName; ZipUrl=$selected[0].ZipUrl; HashUrl=$selected[0].HashUrl; Channel=$Channel; Prerelease=([bool]$selected[0].Release.prerelease) }
}

function Start-ReleaseUpdateCheck {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。更新確認は起動後の専用Runspaceで行い、ユーザーへの更新確認はUIスレッドで行うため、ShouldProcessは適用しません。')]
    param()
    if ($Script:UpdateCheckWorker -or $Script:AppClosing) { return }

    $checkScript = @'
param($inputData)
$stage = "APIへの接続"
$httpStatus = $null
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    . ([scriptblock]::Create([string]$inputData.SelectionFunctionText))
    $apiUri=$null
    if(-not [Uri]::TryCreate([string]$inputData.ReleaseApiUrl,[UriKind]::Absolute,[ref]$apiUri)){throw "Release API URL is invalid."}
    $expectedQuery = "?per_page=20"
    $expectedPath = "/repos/RsClad-STUDIO/PCRoomManager/releases"
    $expectedLocalPath = "/api/repos/RsClad-STUDIO/PCRoomManager/releases"
    $isLoopbackApi=($apiUri.Scheme -ceq "http" -and $apiUri.Host -in @("127.0.0.1","localhost") -and $apiUri.Port -eq 8080 -and $apiUri.AbsolutePath -ceq $expectedLocalPath -and $apiUri.Query -ceq $expectedQuery -and -not $apiUri.UserInfo)
    $isProductionApi=($apiUri.Scheme -ceq "https" -and $apiUri.Host -ceq "api.github.com" -and $apiUri.Port -eq 443 -and $apiUri.AbsolutePath -ceq $expectedPath -and $apiUri.Query -ceq $expectedQuery -and -not $apiUri.UserInfo)
    if(-not ($isLoopbackApi -or $isProductionApi)){throw "Release API URL is not allowlisted."}
    $request=[Net.HttpWebRequest]::Create($apiUri);$request.AllowAutoRedirect=$false;$request.Method="GET";$request.UserAgent="PCRoomManager";$request.Accept="application/vnd.github+json";$request.Timeout=7000;$request.ReadWriteTimeout=7000
    $response=$null;$reader=$null
    try {
        $response=$request.GetResponse();$httpStatus=[int]$response.StatusCode;$stage="API応答の読み取り"
        if($httpStatus -ne 200){throw "Release API returned an unexpected HTTP status."}
        if($response.ContentLength -gt 1MB){throw "Release API response exceeds 1 MiB."}
        $reader=New-Object System.IO.StreamReader($response.GetResponseStream(),[Text.Encoding]::UTF8);$builder=New-Object System.Text.StringBuilder;[char[]]$chars=New-Object char[] 8192
        while(($n=$reader.Read($chars,0,$chars.Length)) -gt 0){if($builder.Length+$n -gt 1MB){throw "Release API response exceeds 1 MiB."};[void]$builder.Append($chars,0,$n)}
        $json=$builder.ToString()
    } finally { if($reader){$reader.Dispose()};if($response){$response.Dispose()} }
    $stage="JSON解析";$releaseData=ConvertFrom-Json -InputObject $json
    if($releaseData -isnot [System.Array]){throw "Release API response must be a JSON array."}
    if($releaseData.Count -gt 20){throw "Release API response exceeds the configured page limit."}
    $stage="バージョン判定"
    $selection=Select-UpdateRelease -Releases $releaseData -Channel ([string]$inputData.Channel) -CurrentVersion ([string]$inputData.CurrentVersion)
    if(-not $selection.Available){return @{Available=$false;Current=$selection.Current;Channel=$selection.Channel;HttpStatusCode=$httpStatus}}
    $stage="更新アセットURL確認"
    foreach($asset in @(@{Url=$selection.ZipUrl;Name=$selection.ZipName},@{Url=$selection.HashUrl;Name=("$($selection.ZipName).sha256")})){
        $assetUri=$null
        if(-not [Uri]::TryCreate([string]$asset.Url,[UriKind]::Absolute,[ref]$assetUri) -or $assetUri.UserInfo -or $assetUri.Query -or $assetUri.Fragment){throw "Release asset URL is invalid."}
        $local=($isLoopbackApi -and $assetUri.Scheme -ceq "http" -and $assetUri.Host -in @("127.0.0.1","localhost") -and $assetUri.Port -eq 8080 -and $assetUri.AbsolutePath -ceq ("/assets/"+$asset.Name))
        $github=($isProductionApi -and $assetUri.Scheme -ceq "https" -and $assetUri.Host -ceq "github.com" -and $assetUri.Port -eq 443 -and $assetUri.AbsolutePath -ceq ("/RsClad-STUDIO/PCRoomManager/releases/download/$($selection.Tag)/"+$asset.Name))
        if(-not ($local -or $github)){throw "Release asset URL is outside the allowlist."}
    }
    $selection.HttpStatusCode=$httpStatus;return $selection
} catch { return @{Available=$false;Error=$_.Exception.Message;Stage=$stage;HttpStatusCode=$httpStatus} }
'@

    Write-Log "オンライン更新確認を開始: $($Script:CONST.RELEASE_API_URL)" -Level INFO
    $arguments = @{
        ReleaseApiUrl = [string]$Script:CONST.RELEASE_API_URL
        CurrentVersion = [string]$Script:CONST.APP_VERSION
        Channel = [string]$Script:CONST.UPDATE_CHANNEL
        SelectionFunctionText = ("function Select-UpdateRelease {" + [Environment]::NewLine + (Get-Command Select-UpdateRelease).ScriptBlock.ToString() + [Environment]::NewLine + "}")
    }
    try {
        $Script:UpdateCheckWorker = Start-UpdateRunspaceTask -ScriptText $checkScript -Argument $arguments -TaskName "ReleaseUpdateCheck"
        $timer = New-Object System.Windows.Forms.Timer
        $Script:UpdateCheckTimer = $timer
        $timer.Interval = 100
        $timer.Add_Tick({
            $task = $Script:UpdateCheckWorker
            if (-not $task -or -not $task.AsyncResult.IsCompleted) { return }
            $Script:UpdateCheckTimer.Stop()
            $Script:UpdateCheckTimer.Dispose()
            $Script:UpdateCheckTimer = $null
            $result = $null
            try {
                $output = $task.PowerShell.EndInvoke($task.AsyncResult)
                if ($output.Count -gt 0) { $result = $output[$output.Count - 1] }
                if ($task.PowerShell.Streams.Error.Count -gt 0) {
                    $streamError = ($task.PowerShell.Streams.Error | ForEach-Object { $_.ToString() }) -join "; "
                    if (-not $result) { $result = @{ Available=$false; Error=$streamError; Stage="Runspace実行"; HttpStatusCode=$null } }
                }
            } catch {
                $result = @{ Available=$false; Error=$_.Exception.Message; Stage="Runspace結果取得"; HttpStatusCode=$null }
            } finally {
                Stop-UpdateRunspaceTask -Task $task
                $Script:UpdateCheckWorker = $null
            }
            if ($Script:AppClosing) { return }
            $isBetaChannel = ([string]$Script:CONST.UPDATE_CHANNEL -eq "beta")
            $confirmUpdate = {
                param($release)
                $currentLabel = Format-UpdateVersionLabel -Version ([string]$release.Current) -IsBeta $isBetaChannel
                $latestLabel = Format-UpdateVersionLabel -Version ([string]$release.Version) -IsBeta ([bool]$release.Prerelease)
                $message = "新しいバージョンが公開されています。" + [Environment]::NewLine +
                    [Environment]::NewLine + "現在: $currentLabel" +
                    [Environment]::NewLine + "最新版: $latestLabel" +
                    [Environment]::NewLine + [Environment]::NewLine + "今すぐ更新しますか?"
                if ($release.Body) {
                    $notes = ([string]$release.Body).Trim()
                    if ($notes.Length -gt 400) { $notes = $notes.Substring(0, 400) + "..." }
                    if ($notes) { $message += [Environment]::NewLine + [Environment]::NewLine + "リリース内容:" + [Environment]::NewLine + $notes }
                }
                $answer = [System.Windows.Forms.MessageBox]::Show(
                    $message, "PCRoomManager 更新確認",
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Information)
                return ($answer -eq [System.Windows.Forms.DialogResult]::Yes)
            }.GetNewClosure()
            $startDownload = {
                param($release)
                Start-ReleaseUpdateDownload -Release $release
            }.GetNewClosure()
            $writeUpdateLog = {
                param($message,$level)
                Write-Log $message -Level $level
            }.GetNewClosure()
            $showUpdateMessage = {
                param($message,$title,$iconName)
                $icon = if ($iconName -eq "Warning") {
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                } else {
                    [System.Windows.Forms.MessageBoxIcon]::Error
                }
                [System.Windows.Forms.MessageBox]::Show(
                    $message,$title,[System.Windows.Forms.MessageBoxButtons]::OK,$icon) | Out-Null
            }.GetNewClosure()
            $null = Invoke-ReleaseUpdateCheckCompletion -Result $result -ActionRunning $Script:ActionRunning -EditMode $Script:EditMode -ConfirmUpdate $confirmUpdate -StartDownload $startDownload -WriteLog $writeUpdateLog -ShowMessage $showUpdateMessage
        })
        $timer.Start()
    } catch {
        if ($Script:UpdateCheckTimer) { $Script:UpdateCheckTimer.Stop(); $Script:UpdateCheckTimer.Dispose(); $Script:UpdateCheckTimer = $null }
        Stop-UpdateRunspaceTask -Task $Script:UpdateCheckWorker
        $Script:UpdateCheckWorker = $null
        Write-Log "オンライン更新確認を開始できませんでした: $($_.Exception.Message)" -Level ERROR
    }
}

function Invoke-UpdateHandoff {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部専用の更新引き継ぎ処理です。ユーザー承認とアプリ状態の判定は呼び出し元で行い、起動・終了は専用コールバック経由で実行します。')]
    param(
        [Parameter(Mandatory=$true)][string]$PowerShellPath,
        [Parameter(Mandatory=$true)][string]$UpdaterPath,
        [Parameter(Mandatory=$true)][string]$TargetScriptPath,
        [Parameter(Mandatory=$true)][string]$ArchivePath,
        [Parameter(Mandatory=$true)][string]$ExpectedVersion,
        [Parameter(Mandatory=$true)][int]$ParentProcessId,
        [Parameter(Mandatory=$true)][string]$TempRoot,
        [bool]$ActionRunning = $false,
        [bool]$EditMode = $false,
        [Parameter(Mandatory=$true)][scriptblock]$StartProcess,
        [Parameter(Mandatory=$true)][scriptblock]$CloseApplication,
        [Parameter(Mandatory=$true)][scriptblock]$StopProcess
    )

    if ($ActionRunning -or $EditMode) {
        if (Test-Path -LiteralPath $TempRoot -PathType Container) {
            Remove-Item -LiteralPath $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        return @{ Started=$false; Blocked=$true; Reason="コマンド実行中、または構成編集モード中です。" }
    }

    $updaterProcess = $null
    try {
        foreach ($requiredPath in @($PowerShellPath,$UpdaterPath,$TargetScriptPath,$ArchivePath)) {
            if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
                throw "更新引き継ぎに必要なファイルが見つかりません: $requiredPath"
            }
        }

        $argumentLine = ('-NoProfile -STA -File "{0}" -TargetScriptPath "{1}" -ArchivePath "{2}" -ExpectedVersion "{3}" -ParentProcessId {4}' -f $UpdaterPath,$TargetScriptPath,$ArchivePath,$ExpectedVersion,$ParentProcessId)
        $updaterProcess = & $StartProcess $PowerShellPath $argumentLine
        if (-not $updaterProcess) { throw "Updaterプロセスを開始できませんでした。" }

        $applicationClosed = [bool](& $CloseApplication)
        if (-not $applicationClosed) {
            throw "Updater起動後にアプリケーションを終了できませんでした。"
        }

        return @{ Started=$true; Blocked=$false; ProcessId=[int]$updaterProcess.Id; ArgumentLine=$argumentLine }
    } catch {
        if ($updaterProcess) {
            try { $null = & $StopProcess $updaterProcess } catch { $null = $_ }
        }
        if (Test-Path -LiteralPath $TempRoot -PathType Container) {
            Remove-Item -LiteralPath $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Start-ReleaseUpdateDownload {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。更新パッケージの取得・検証は専用Runspaceで行い、更新実行は別プロセスへ引き継ぐため、ShouldProcessは適用しません。')]
    param([Parameter(Mandatory=$true)][hashtable]$Release)
    if ($Script:UpdateDownloadWorker -or $Script:AppClosing) { return }

    $downloadScript = @'
param($info)
$publicKeyXml = "<RSAKeyValue><Modulus>wONZzwC/kEPqEm4ddyWsH81vIfyRx8hDdd7x17mUZownXVySCZ5uha07lIwuU7zWnVKqjRfxjtD6s+TlaHzEbBeUyri5iGVB9l/zbDQNxX4t35Nh+bx/U2kghUy0zKXZwd4mdK/zyFNudVimSP327Iu8bJZ1t9ZvdvfEng3qcmS/SvnkfedQHjl/yRjk2lawbYhAvqgUHJhPjSj6toprE7lwK1XJxeB00TJs6huVgSxiDHQ0YvkmOcXdyOat61eotNabBMg+I8KfA9S4e8fo+/vCHnAbQPQPsnKTXc2WT1zxT6T7TTaKr/IZbl1aAwm25Busw2CsT4zf4m/ioHC8BQ==</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>"
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-" + [guid]::NewGuid().ToString("N"))
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    [void](New-Item -ItemType Directory -Path $tempRoot -Force)

function Assert-AllowedUpdateDownloadUri {
 param([string]$Url,[bool]$LoopbackMode)
 $u=$null;if(-not [Uri]::TryCreate($Url,[UriKind]::Absolute,[ref]$u)){throw "更新アセットURLが絶対URLではありません。"}
 if($u.UserInfo -or $u.Fragment){throw "更新アセットURLにユーザー情報・フラグメントは許可されていません。"}
 if($u.Query -and $u.Host -notin @("release-assets.githubusercontent.com","objects.githubusercontent.com")){throw "更新アセットURLのクエリは許可されたGitHub CDN以外では使用できません。"}
 if($LoopbackMode){if($u.Scheme -cne "http" -or $u.Host -notin @("127.0.0.1","localhost") -or $u.Port -ne 8080 -or $u.AbsolutePath -notmatch '^/assets/[A-Za-z0-9._-]+$'){throw "テスト用アセットURLが許可されたローカル疑似サーバーの範囲外です。"}}
 else{if($u.Scheme -cne "https" -or $u.Port -ne 443 -or $u.Host -notin @("github.com","release-assets.githubusercontent.com","objects.githubusercontent.com")){throw "更新アセットURLが許可されたHTTPSホストではありません。"};if($u.Host -ceq "github.com" -and $u.AbsolutePath -notmatch '^/RsClad-STUDIO/PCRoomManager/releases/download/v\d+\.\d+\.\d+/PCRoomManager-v\d+\.\d+\.\d+\.zip(?:\.sha256)?$'){throw "GitHubアセットURLのパスが許可された形式ではありません。"}}
 return $u
}
function Save-RemoteUpdateFile {
 param([string]$Url,[string]$Path,[long]$MaximumBytes,[bool]$LoopbackMode)
 $now=$Url;$res=$null;$ins=$null;$outs=$null
 try{for($i=0;$i -le 5;$i++){
  $null=Assert-AllowedUpdateDownloadUri $now $LoopbackMode
  $req=[Net.HttpWebRequest]::Create($now);$req.Method="GET";$req.UserAgent="PCRoomManager";$req.Timeout=30000;$req.ReadWriteTimeout=30000;$req.AllowAutoRedirect=$false;$res=$null
  try{$res=$req.GetResponse()}catch [Net.WebException]{if($_.Exception.Response){$res=[Net.HttpWebResponse]$_.Exception.Response}else{throw}}
  $code=[int]$res.StatusCode
  if($code -in @(301,302,303,307,308)){if($i -ge 5){throw "更新アセットのリダイレクト回数が上限を超えました。"};$loc=[string]$res.Headers["Location"];if(-not $loc){throw "更新アセットのリダイレクト先がありません。"};$now=[Uri]::new([Uri]$now,[string]$loc).AbsoluteUri;$res.Dispose();$res=$null;continue}
  if($code -ne 200){throw ("更新アセットのHTTPステータスが不正です: {0}" -f $code)}
  if($res.ContentLength -gt $MaximumBytes){throw "更新アセットがダウンロードサイズ上限を超えています。"}
  $ins=$res.GetResponseStream();$outs=[IO.File]::Open($Path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None);[long]$got=0;[byte[]]$buf=New-Object byte[] 65536
  while(($n=$ins.Read($buf,0,$buf.Length)) -gt 0){$got+=$n;if($got -gt $MaximumBytes){throw "更新アセットの受信サイズが上限を超えました。"};$outs.Write($buf,0,$n)}
  if($res.ContentLength -ge 0 -and $got -ne $res.ContentLength){throw ("ダウンロード応答が途中で終了しました。受信: {0} bytes / 期待: {1} bytes" -f $got,$res.ContentLength)};return
 };throw "更新アセットのダウンロードに失敗しました。"}finally{if($outs){$outs.Dispose()};if($ins){$ins.Dispose()};if($res){$res.Dispose()}}
}

function Get-ReleaseZipEntryBytes {
 param([object]$Entry,[long]$MaximumBytes)
 if($Entry.Length -lt 0 -or $Entry.Length -gt $MaximumBytes){throw ("ZIP内ファイルのサイズ上限を超えています: {0}" -f $Entry.FullName)}
 $s=$null;$m=$null
 try{$s=$Entry.Open();$m=New-Object IO.MemoryStream;[byte[]]$b=New-Object byte[] 8192;[long]$n=0
  while(($r=$s.Read($b,0,$b.Length)) -gt 0){$n+=$r;if($n -gt $MaximumBytes){throw "ZIP内ファイルの展開サイズ上限を超えています。"};$m.Write($b,0,$r)}
  if($n -ne $Entry.Length){throw "ZIP内ファイルの実サイズがヘッダー情報と一致しません。"};return ,$m.ToArray()
 }finally{if($m){$m.Dispose()};if($s){$s.Dispose()}}
}
function Test-ExtractSignedReleaseArchive {
 param([string]$ArchivePath,[string]$DestinationPath,[string]$ExpectedVersion,[string]$PublicKeyXml,[string]$RunningUpdaterPath)
 if((Get-Item -LiteralPath $ArchivePath).Length -gt 64MB){throw "更新ZIPが最大サイズ64 MiBを超えています。"}
 Add-Type -AssemblyName System.IO.Compression
 $fs=$null;$z=$null;$rsa=$null;$sha=$null
 $expectedPaths=@("Recover-UpdateTransaction.ps1","PCRoomManager.vbs","プログラム/PCRoomManager.ps1","プログラム/Update-Application.ps1","プログラム/モジュール/PortableLayout.psm1")
 $expectedDirectories=@("プログラム/","プログラム/モジュール/")
 $limits=@{
  "Recover-UpdateTransaction.ps1"=256KB
  "PCRoomManager.vbs"=32KB
  "プログラム/PCRoomManager.ps1"=8MB
  "プログラム/Update-Application.ps1"=2MB
  "プログラム/モジュール/PortableLayout.psm1"=1MB
  "release-manifest.json"=64KB
  "release-manifest.sig"=4KB
 }
 try{
  $fs=[IO.File]::Open($ArchivePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
  $z=[System.IO.Compression.ZipArchive]::new($fs,[System.IO.Compression.ZipArchiveMode]::Read,$false)
  $seen=[System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $entries=@{};[long]$total=0
  foreach($e in $z.Entries){
   $n=([string]$e.FullName).Replace([char]92,[char]47)
   if([string]::IsNullOrWhiteSpace($n) -or $n.Contains("\") -or $n.Contains(":") -or $n.StartsWith("/") -or $n -match '(^|/)\.\.?(/|$)' -or $n -match '[\. ](/|$)'){
    throw ("ZIP内に不正な相対パスがあります: {0}" -f $n)
   }
   $normalized=$n.Normalize([Text.NormalizationForm]::FormKC)
   if(-not $seen.Add($normalized)){throw ("ZIP内に大小文字またはUnicode正規化の重複があります: {0}" -f $n)}
   $unixType=($e.ExternalAttributes -shr 16) -band 0xF000
   if($unixType -eq 0xA000 -or (($e.ExternalAttributes -band 0xFFFF) -band [int][IO.FileAttributes]::ReparsePoint) -ne 0){throw ("ZIP内にシンボリックリンクまたは再解析ポイントがあります: {0}" -f $n)}
   if($n.EndsWith("/",[StringComparison]::Ordinal)){
    if($n -cnotin $expectedDirectories){throw ("ZIP内に許可されていないディレクトリがあります: {0}" -f $n)}
    continue
   }
   if($n -cnotin (@($expectedPaths)+@("release-manifest.json","release-manifest.sig"))){
    throw ("ZIP内に許可されていないファイルがあります: {0}" -f $n)
   }
   if($e.Length -gt $limits[$n]){throw ("ZIP内ファイルのサイズ上限を超えています: {0}" -f $n)}
   $total+=$e.Length
   if($total -gt 12MB){throw "ZIPの合計展開サイズが12 MiBを超えています。"}
   $entries[$n]=$e
  }
  foreach($n in @($expectedPaths)+@("release-manifest.json","release-manifest.sig")){
   if(-not $entries.ContainsKey($n)){throw ("ZIP内に必要なファイルがありません: {0}" -f $n)}
  }
  $mb=Get-ReleaseZipEntryBytes $entries["release-manifest.json"] 64KB
  $sigText=[Text.Encoding]::UTF8.GetString((Get-ReleaseZipEntryBytes $entries["release-manifest.sig"] 4KB)).Trim()
  try{$sig=[Convert]::FromBase64String($sigText)}catch{throw "リリース署名ファイルのBase64形式が不正です。"}
  $rsa=New-Object Security.Cryptography.RSACryptoServiceProvider
  $sha=New-Object Security.Cryptography.SHA256CryptoServiceProvider
  try{$rsa.FromXmlString($PublicKeyXml);if(-not $rsa.VerifyData($mb,$sha,$sig)){throw "リリースマニフェストの電子署名が無効です。"}}
  finally{$sha.Dispose();$sha=$null;$rsa.Dispose();$rsa=$null}
  $manifest=ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($mb))
  if($manifest.schemaVersion -ne 2 -or [string]$manifest.version -ne $ExpectedVersion -or
     [string]$manifest.channel -notin @("beta","stable") -or @($manifest.files).Count -ne $expectedPaths.Count){
   throw "署名済みマニフェストのスキーマ・バージョン・ファイル一覧が不正です。"
  }
  $manifestFiles=@{}
  foreach($file in @($manifest.files)){
   $path=[string]$file.path
   if($path -cnotin $expectedPaths -or $manifestFiles.ContainsKey($path) -or
      [string]$file.sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or
      $file.size -isnot [long] -and $file.size -isnot [int] -or
      [long]$file.size -lt 0 -or [long]$file.size -gt $limits[$path]){
    throw ("署名済みマニフェストのファイル項目が不正です: {0}" -f $path)
   }
   $manifestFiles[$path]=$file
  }
  if(Test-Path -LiteralPath $DestinationPath){throw "ZIP展開先が既に存在します。既存データ保護のため展開を中止しました。"}
  [void](New-Item -ItemType Directory -Path $DestinationPath -ErrorAction Stop)
  foreach($path in $expectedPaths){
   if(-not $manifestFiles.ContainsKey($path)){throw ("マニフェストに必要なファイルがありません: {0}" -f $path)}
   $entry=$entries[$path]
   if([long]$entry.Length -ne [long]$manifestFiles[$path].size){throw ("ZIPとマニフェストのファイルサイズが一致しません: {0}" -f $path)}
   $bytes=Get-ReleaseZipEntryBytes $entry $limits[$path]
   $hasher=[Security.Cryptography.SHA256]::Create()
   try{$hash=[BitConverter]::ToString($hasher.ComputeHash($bytes)).Replace("-","")}finally{$hasher.Dispose()}
   if($hash -ine [string]$manifestFiles[$path].sha256){throw ("ファイルのSHA-256検証に失敗しました: {0}" -f $path)}
   $destinationFile=Join-Path $DestinationPath ($path.Replace("/",[IO.Path]::DirectorySeparatorChar))
   $destinationDirectory=Split-Path -Parent $destinationFile
   if(-not (Test-Path -LiteralPath $destinationDirectory -PathType Container)){[void](New-Item -ItemType Directory -Path $destinationDirectory -Force -ErrorAction Stop)}
   [IO.File]::WriteAllBytes($destinationFile,$bytes)
  }
  if($RunningUpdaterPath){
   $updaterManifest=$manifestFiles["プログラム/Update-Application.ps1"]
   $rh=(Get-FileHash -LiteralPath $RunningUpdaterPath -Algorithm SHA256).Hash
   if($rh -ine [string]$updaterManifest.sha256){throw "実行中UpdaterのSHA-256検証に失敗しました。"}
  }
  [IO.File]::WriteAllBytes((Join-Path $DestinationPath "release-manifest.json"),$mb)
  [IO.File]::WriteAllText((Join-Path $DestinationPath "release-manifest.sig"),$sigText,(New-Object Text.UTF8Encoding($false)))
  return $manifest
 }finally{if($sha){$sha.Dispose()};if($rsa){$rsa.Dispose()};if($z){$z.Dispose()};if($fs){$fs.Dispose()}}
}

    $zipPath = Join-Path $tempRoot $info.ZipName
    $hashPath = "$zipPath.sha256"
    $loopbackMode = ([Uri]$info.ZipUrl).Host -in @("127.0.0.1","localhost")
    Save-RemoteUpdateFile -Url $info.ZipUrl -Path $zipPath -MaximumBytes 64MB -LoopbackMode $loopbackMode
    Save-RemoteUpdateFile -Url $info.HashUrl -Path $hashPath -MaximumBytes 4KB -LoopbackMode $loopbackMode
    $hashText = [IO.File]::ReadAllText($hashPath).Trim()
    if ($hashText -notmatch '^(?<Hash>[A-Fa-f0-9]{64})(?:\s+.*)?$') { throw "SHA-256ファイルの形式が不正です。" }
    $expectedHash = $Matches.Hash.ToUpperInvariant()
    $actualHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($actualHash -ne $expectedHash) { throw "更新ZIPのSHA-256が一致しません。" }

    $packagePath = Join-Path $tempRoot "package"
    $manifest = Test-ExtractSignedReleaseArchive -ArchivePath $zipPath -DestinationPath $packagePath -ExpectedVersion ([string]$info.Version) -PublicKeyXml $publicKeyXml
    $updaterPath = Join-Path $packagePath "プログラム\Update-Application.ps1"
    return @{ Success=$true; TempRoot=$tempRoot; ZipPath=$zipPath; UpdaterPath=$updaterPath; Version=$info.Version }
} catch {
    return @{ Success=$false; TempRoot=$tempRoot; Error=$_.Exception.Message }
}
'@

    Set-StatusMessage "アプリケーション更新をダウンロードしています..."
    try {
        $Script:UpdateDownloadWorker = Start-UpdateRunspaceTask -ScriptText $downloadScript -Argument $Release -TaskName "ReleaseUpdateDownload"
        $timer = New-Object System.Windows.Forms.Timer
        $Script:UpdateDownloadTimer = $timer
        $timer.Interval = 100
        $timer.Add_Tick({
            $task = $Script:UpdateDownloadWorker
            if (-not $task -or -not $task.AsyncResult.IsCompleted) { return }
            $Script:UpdateDownloadTimer.Stop()
            $Script:UpdateDownloadTimer.Dispose()
            $Script:UpdateDownloadTimer = $null
            $result = $null
            try {
                $output = $task.PowerShell.EndInvoke($task.AsyncResult)
                if ($output.Count -gt 0) { $result = $output[$output.Count - 1] }
                if ($task.PowerShell.Streams.Error.Count -gt 0 -and -not $result) {
                    $result = @{ Success=$false; TempRoot=$null; Error=(($task.PowerShell.Streams.Error | ForEach-Object { $_.ToString() }) -join "; ") }
                }
            } catch {
                $result = @{ Success=$false; TempRoot=$null; Error=$_.Exception.Message }
            } finally {
                Stop-UpdateRunspaceTask -Task $task
                $Script:UpdateDownloadWorker = $null
            }
            $startUpdater = {
                param($filePath,$argumentLine)
                Start-Process -FilePath $filePath -ArgumentList $argumentLine -WindowStyle Hidden -PassThru -ErrorAction Stop
            }.GetNewClosure()
            # Scriptスコープ変数をGetNewClosure()内から直接参照すると、
            # クロージャ側の動的モジュールスコープと元のスクリプトスコープが分離する。
            # FormClosingとクロージャで同じ参照型オブジェクトを共有して終了許可を判定する。
            $appClosingState = $Script:AppClosingState
            $closeApplication = {
                $form.Close()
                # FormClosingハンドラーが終了を許可した場合のみ共有状態がtrueになる。
                return [bool]$appClosingState.Allowed
            }.GetNewClosure()
            $stopUpdater = {
                param($process)
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            }.GetNewClosure()
            $writeUpdateLog = {
                param($message,$level)
                Write-Log $message -Level $level
            }.GetNewClosure()
            $showUpdateMessage = {
                param($message,$title,$iconName)
                $icon = if ($iconName -eq "Warning") {
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                } else {
                    [System.Windows.Forms.MessageBoxIcon]::Error
                }
                [System.Windows.Forms.MessageBox]::Show(
                    $message,$title,[System.Windows.Forms.MessageBoxButtons]::OK,$icon) | Out-Null
            }.GetNewClosure()
            $powerShellExecutableName = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh.exe" } else { "powershell.exe" }
            $powerShellExecutable = Join-Path $PSHOME $powerShellExecutableName
            $null = Invoke-ReleaseUpdateDownloadCompletion -Result $result -AppClosing $Script:AppClosing -ActionRunning $Script:ActionRunning -EditMode $Script:EditMode -PowerShellPath $powerShellExecutable -TargetScriptPath $Script:AppScriptPath -ParentProcessId $PID -StartProcess $startUpdater -CloseApplication $closeApplication -StopProcess $stopUpdater -WriteLog $writeUpdateLog -ShowMessage $showUpdateMessage
        })
        $timer.Start()
    } catch {
        if ($Script:UpdateDownloadTimer) { $Script:UpdateDownloadTimer.Stop(); $Script:UpdateDownloadTimer.Dispose(); $Script:UpdateDownloadTimer = $null }
        Stop-UpdateRunspaceTask -Task $Script:UpdateDownloadWorker
        $Script:UpdateDownloadWorker = $null
        Write-Log "更新ダウンロードを開始できませんでした: $($_.Exception.Message)" -Level ERROR
        if (-not $Script:AppClosing) {
            [System.Windows.Forms.MessageBox]::Show(
                "更新の準備を開始できませんでした。現在の版は変更されていません。" + [Environment]::NewLine + $_.Exception.Message,
                "更新エラー", [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        }
    }
}

# -----------------------------------------------------------------
# ステータス表示の共通処理
# -----------------------------------------------------------------
function Set-StatusMessage {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param([string]$Message)
    if ($Script:StatusLabel -and -not $Script:StatusLabel.IsDisposed -and -not $Script:AppClosing) {
        $Script:StatusLabel.Text = $Message
    }
}

function Set-ConnectionStatus {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param()
    # 操作中・編集モード中の表示を、Ping完了通知で上書きしない。
    if ($Script:ActionRunning -or $Script:EditMode -or $Script:AppClosing) { return }
    if (-not $Script:StatusLabel -or $Script:StatusLabel.IsDisposed) { return }

    $total = @($Script:SeatButtons).Count
    if ($total -eq 0) {
        $Script:StatusLabel.Text = "登録PCはありません"
        return
    }
    if (-not $Script:PingHasCompleted) {
        $Script:StatusLabel.Text = "PCの接続状態を確認しています（登録：$($total)台）..."
        return
    }

    $unknown = @($Script:SeatButtons | Where-Object { $_.Tag.Detection -eq 'Timeout' }).Count
    $online = @($Script:SeatButtons | Where-Object {
        $_.Tag.Online -eq $true -and $_.Tag.Detection -ne 'Timeout'
    }).Count
    $unavailable = $total - $online - $unknown
    $checkedAt = if ($Script:PingLastCheckedAt) { $Script:PingLastCheckedAt.ToString("HH:mm:ss") } else { "--:--:--" }
    $Script:StatusLabel.Text = "オンライン：$($online)台 / 応答なし：$($unavailable)台 / 未確認：$($unknown)台 | 最終確認：$checkedAt"
}

function Invoke-SeatDelete {
    param(
        [System.Windows.Forms.Button]$Button,
        [System.Windows.Forms.Form]$Form,
        [scriptblock]$ConfirmAction
    )

    if ($null -eq $Button -or $null -eq $Form) { return $false }
    $name = [string]$Button.Tag.Name
    if ([string]::IsNullOrWhiteSpace($name)) { return $false }

    if ($null -eq $ConfirmAction) {
        $ConfirmAction = {
            param([string]$SeatName)
            [System.Windows.Forms.MessageBox]::Show(
                "「$SeatName」を削除しますか？`nこの操作は編集モード終了時に保存されます。",
                "PC削除の確認",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
        }
    }

    $answer = & $ConfirmAction $name
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return $false }

    if ($Script:SelectedSeats.Contains($Button)) {
        [void]$Script:SelectedSeats.Remove($Button)
    }
    # WasTeacher / WasSelfは保護リストを除去する前に評価する。
    $wasTeacher = ($Script:TeacherPCs -contains $name)
    $wasSelf = ($Script:SelfTeacherPCs -contains $name)
    $Script:TeacherPCs = @($Script:TeacherPCs | Where-Object { $_ -ne $name })
    $Script:SelfTeacherPCs = @($Script:SelfTeacherPCs | Where-Object { $_ -ne $name })
    $Script:SeatButtons = @($Script:SeatButtons | Where-Object { $_ -ne $Button })
    $Form.Controls.Remove($Button)
    # DisposeせずUndoスタックに積む(編集モード終了時にDispose)
    $Script:UndoStack.Push([PSCustomObject]@{
        Action      = 'Delete'
        Button      = $Button
        WasTeacher  = $wasTeacher
        WasSelf     = $wasSelf
    })
    $Script:RightClickedBtn = $null
    Write-Log "PCを削除: $name"
    return $true
}
# =====================================================================
# 座席ボタン生成(追加・削除でも再利用できるよう関数化)
# =====================================================================
function New-SeatButton {
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
    param([hashtable]$Pc)

    $seat           = New-Object System.Windows.Forms.Button
    $seat.Location  = New-Object System.Drawing.Point($Pc.X, $Pc.Y)
    $seat.Size      = New-Object System.Drawing.Size($Script:CONST.BTN_WIDTH, $Script:CONST.BTN_HEIGHT)
    $seat.Font      = New-Object System.Drawing.Font("Segoe UI", 8)
    $seat.BackColor = $Script:COLOR.ONLINE
    $seat.ForeColor = $Script:COLOR.TEXT_NORMAL
    $seat.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $seat.FlatAppearance.BorderSize  = 1
    $seat.FlatAppearance.BorderColor = [System.Drawing.Color]::Silver
    $seat.Tag       = $Pc
    $seat.Text      = Get-SeatButtonText -Button $seat

    # 左クリック: 選択 / 解除(編集モード中は無視)
    $seat.Add_Click({
        param($eventSource, $e)
        $null = $e
        if ($Script:EditMode) { return }
        if ($Script:SelectedSeats.Contains($eventSource)) {
            [void]$Script:SelectedSeats.Remove($eventSource)
            Reset-SeatButton -Button $eventSource
        } else {
            $Script:SelectedSeats.Add($eventSource)
            $eventSource.BackColor = $Script:COLOR.SELECTED
            $eventSource.ForeColor = $Script:COLOR.TEXT_NORMAL
            $eventSource.Text = Get-SeatButtonText -Button $eventSource
        }
    })

    # 右クリック: 編集モード中のみコンテキストメニューを表示(MouseDownで検出)
    $seat.Add_MouseDown({
        param($eventSource, $e)
        if (-not $Script:EditMode) { return }
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }

        # クリックされたボタンをスクリプトスコープに保存
        $Script:RightClickedBtn = $eventSource

        $menu = New-Object System.Windows.Forms.ContextMenuStrip
        $Script:ActiveSeatContextMenu = $menu

        # 先生用PC設定 / 解除
        $isTeacher        = ($Script:TeacherPCs -contains $eventSource.Tag.Name) -or ($Script:SelfTeacherPCs -contains $eventSource.Tag.Name)
        $teacherItem      = New-Object System.Windows.Forms.ToolStripMenuItem
        $teacherItem.Text = if ($isTeacher) { "先生用PCから解除" } else { "先生用PCに設定" }
        $teacherItem.Add_Click({
            $btn  = $Script:RightClickedBtn
            if ($null -eq $btn) { return }
            $name = [string]$btn.Tag.Name
            if ($Script:SelfTeacherPCs -contains $name) {
                [System.Windows.Forms.MessageBox]::Show("自PCの保護はこのメニューから解除できません。", "自PC保護",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
                return
            }
            if ($Script:TeacherPCs -contains $name) {
                $Script:TeacherPCs = @($Script:TeacherPCs | Where-Object { $_ -ne $name })
                $btn.Tag.IsTeacher = $false
                Write-Log "先生用PCから解除: $name"
            } else {
                $Script:TeacherPCs += $name
                $btn.Tag.IsTeacher = $true
                Write-Log "先生用PCに設定: $name"
            }
            $btn.BackColor = $Script:COLOR.EDIT_MODE
            $btn.Text      = Get-SeatButtonText -Button $btn
            $Script:ToolTip.SetToolTip($btn, (Get-SeatTooltip -Button $btn))
        })
        [void]$menu.Items.Add($teacherItem)

        # 区切り線
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        # 削除
        $deleteItem           = New-Object System.Windows.Forms.ToolStripMenuItem
        $deleteItem.Name      = "DeleteSeat"
        $deleteItem.Text      = "このPCを削除"
        $deleteItem.ForeColor = [System.Drawing.Color]::Red
        $deleteItem.Add_Click({
            $btn = $Script:RightClickedBtn
            if ($null -eq $btn) { return }
            $confirmAction = Get-Variable -Name SeatDeleteConfirmation -Scope Script -ValueOnly -ErrorAction SilentlyContinue
            [void](Invoke-SeatDelete -Button $btn -Form $form -ConfirmAction $confirmAction)
        })
        [void]$menu.Items.Add($deleteItem)

        $menu.Add_Closed({
            param($menuSender, $menuEventArgs)
            $null = $menuEventArgs
            if ($Script:ActiveSeatContextMenu -eq $menuSender) { $Script:ActiveSeatContextMenu = $null }

            # Closedイベントの処理中にDisposeすると、WinForms側が
            # イベント終了処理で破棄済みContextMenuStripへアクセスする場合がある。
            # フォームのメッセージキューへ破棄を登録し、現在のイベント処理後に実行する。
            $menuToDispose = $menuSender
            if ($null -ne $form -and -not $form.IsDisposed -and $form.IsHandleCreated) {
                $disposeMenu = {
                    if ($null -ne $menuToDispose -and -not $menuToDispose.IsDisposed) {
                        $menuToDispose.Dispose()
                    }
                }.GetNewClosure()
                try {
                    [void]$form.BeginInvoke([System.Action]$disposeMenu)
                }
                catch {
                    # フォーム終了と競合した場合はプロセス終了時の解放に任せる。
                    Write-Log "ContextMenuStripの遅延破棄をスキップしました（フォーム終了と競合）" -Level DEBUG
                }
            }
        })
        $menu.Show($eventSource, $e.Location)
    })

    $Script:ToolTip.SetToolTip($seat, (Get-SeatTooltip -Button $seat))
    return $seat
}

# =====================================================================
# 座席ボタン生成(X/Y 座標を pc_list.json から取得、未設定はグリッド自動配置)
# =====================================================================
foreach ($pc in $pcList) {
    $seat = New-SeatButton -Pc $pc
    $form.Controls.Add($seat)
    $Script:SeatButtons += $seat
}

# =====================================================================
# Ping タイマー
# =====================================================================
$pingTimer          = New-Object System.Windows.Forms.Timer
$pingTimer.Interval = $Script:CONST.PING_INTERVAL_NORMAL

$pingTimer.Add_Tick({
    try {
        $now = [datetime]::Now
        $nextInterval = Get-PingInterval -Now $now -ActiveModeEnd $Script:ActiveModeEnd -ActiveInterval $Script:CONST.PING_INTERVAL_ACTIVE -NormalInterval $Script:CONST.PING_INTERVAL_NORMAL
        if ($pingTimer.Interval -ne $nextInterval) {
            $pingTimer.Interval = $nextInterval
            if ($nextInterval -eq $Script:CONST.PING_INTERVAL_ACTIVE) {
                Write-Log "高頻度Pingモードへ切替 (更新間隔: 5秒)"
            } else {
                Write-Log "通常Pingモードへ復帰 (更新間隔: 30秒)"
            }
        }

        if ($Script:SeatButtons.Count -eq 0) {
            Write-Log "Ping スキップ: SeatButtons が空です" -Level WARN
            return
        }
        Write-Log "自動Ping実行 ($($Script:SeatButtons.Count) 台)"
        # ステータス集計は Ping 完了後(OnFinished コールバック)で行う。
        # Update-PingStatus は非同期のため、呼び出し直後に集計すると
        # まだ反映されていない古い Online 状態を表示してしまうため。
        Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
            $Script:PingHasCompleted = $true
            $Script:PingLastCheckedAt = Get-Date
            Set-ConnectionStatus
        }
    }
    catch {
        Write-Log "Ping update failed: $_" -Level ERROR
    }
})

# =====================================================================
# フォームイベント
# =====================================================================
$form.KeyPreview = $true
$form.Add_KeyDown({
    param($eventSource, $e)
    $null = $eventSource
    if ($Script:EditMode -and
        $e.Control -and
        $e.KeyCode -eq [System.Windows.Forms.Keys]::Z) {
        $e.Handled = $true
        Invoke-Undo
    }
})

$form.Add_Resize({
    Update-RightButtonLayout
})

$form.Add_Shown({
    param($eventSource, $e)
    $null = $e
    [void][PCRoomManagerWindowVisibility]::ShowWindowAsync($eventSource.Handle, 9)
    Update-RightButtonLayout
    Show-UpdateCompletionNotification -Version $Script:UpdateCompletedVersion -Channel $Script:UpdateCompletedChannel
    if ($Script:SeatButtons.Count -eq 0) {
        $Script:PingHasCompleted = $true
        Set-ConnectionStatus
    } else {
        Set-ConnectionStatus
        Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
            $Script:PingHasCompleted = $true
            $Script:PingLastCheckedAt = Get-Date
            Set-ConnectionStatus
        }
    }
    $pingTimer.Start()
    Start-ReleaseUpdateCheck
})

$form.Add_FormClosing({
    param($eventSource, $e)
    $null = $eventSource
    # 定期Pingはバックグラウンド監視であり、終了を妨げる対象にしない。
    # リモート操作は最大30秒だけ完了を待ち、応答がなければ結果不明として切り離す。
    if ($Script:ActionRunning) {
        $e.Cancel = $true
        if (-not $Script:CloseWaitTimer) {
            Write-Log "終了要求を保留: リモート操作の完了を最大30秒待機します" -Level WARN
            $Script:CloseWaitTimer = New-Object System.Windows.Forms.Timer
            $Script:CloseWaitTimer.Interval = 30000
            $Script:CloseWaitTimer.Add_Tick({
                $Script:CloseWaitTimer.Stop()
                $Script:CloseWaitTimer.Dispose()
                $Script:CloseWaitTimer = $null
                if ($Script:ActionRunning -and $Script:ActiveActionContext) {
                    $timedOutContext = $Script:ActiveActionContext
                    $timedOutContext.Detached = $true
                    Add-UnknownActionRecord -Context $timedOutContext
                    $Script:ActiveActionContext = $null
                    Reset-ActionState
                    if ($pingTimer -and -not $pingTimer.IsDisposed) { $pingTimer.Start() }
                    Set-StatusMessage "前回操作の結果不明PCがあります。再操作時は必要に応じて確認します。"
                    $targetNames = @($timedOutContext.Targets | ForEach-Object { $_.Name }) -join ", "
                    Write-Log "30秒経過しても応答なし。処理をバックグラウンド監視へ切り離し、結果不明PCを記録: $($timedOutContext.Action) / $targetNames" -Level WARN
                    [System.Windows.Forms.MessageBox]::Show(
                        "処理から応答がありませんでした。" + [Environment]::NewLine +
                        "現在の処理結果は不明です。" + [Environment]::NewLine + [Environment]::NewLine +
                        "アプリは終了せず、引き続き操作できます。" + [Environment]::NewLine +
                        "同じPCに対して競合する可能性のあるコマンドを実行する場合は、確認を表示します。",
                        "処理から応答なし",
                        [System.Windows.Forms.MessageBoxButtons]::OK,
                        [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                } else {
                    Write-Log "終了待機中に実行中処理が完了"
                }
            })
            $Script:CloseWaitTimer.Start()
            [System.Windows.Forms.MessageBox]::Show(
                "リモート操作が実行中です。最大30秒待機します。処理が完了しない場合は、応答なしとして通知します。",
                "処理中",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        } else {
            [System.Windows.Forms.MessageBox]::Show(
                "リモート操作の完了を待機中です。30秒経過後も応答がなければ、結果不明として通知します。",
                "処理中",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
        }
        return
    }
    if ($Script:CloseWaitTimer) {
        try { $Script:CloseWaitTimer.Stop(); $Script:CloseWaitTimer.Dispose() } catch { $null = $_ }
        $Script:CloseWaitTimer = $null
    }
    if ($Script:EditMode) {
        $outOfBounds = @($Script:SeatButtons | Where-Object {
            $_.Location.X -lt 0 -or $_.Location.Y -lt $Script:CONST.GRID_START_Y -or
            ($_.Location.X + $_.Width) -gt $form.ClientSize.Width -or
            ($_.Location.Y + $_.Height) -gt $form.ClientSize.Height
        })
        if ($outOfBounds.Count -gt 0) {
            $names = ($outOfBounds | ForEach-Object { $_.Tag.Name }) -join ", "
            $answer = [System.Windows.Forms.MessageBox]::Show(
                "以下のPCがウィンドウ外にはみ出しています:" + [Environment]::NewLine + $names +
                [Environment]::NewLine + "この状態で終了して保存しますか？",
                "レイアウト範囲外の警告",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
                $e.Cancel = $true
                return
            }
        }
        $saveResult = Save-PcListLayout
        if ($saveResult.Status -eq 'Cancelled' -or $saveResult.Status -eq 'Failed') {
            $e.Cancel = $true
            return
        }
        if ($saveResult.Status -eq 'Partial') {
            $answer = [System.Windows.Forms.MessageBox]::Show(
                "PC一覧は保存されましたが、設定ファイルは保存されていません。未保存の設定変更は失われます。終了しますか？",
                "一部保存エラー",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
                $e.Cancel = $true
                return
            }
        }
        # UndoStack内の削除済みボタンをDispose
        while ($Script:UndoStack.Count -gt 0) {
            $entry = $Script:UndoStack.Pop()
            if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch { $null = $_ } }
        }
    }
    # 終了確定後はPing結果をUIへ反映させない。
    $Script:AppClosing = $true
    $Script:AppClosingState.Allowed = $true
    $pingTimer.Stop()
    $pingTimer.Dispose()
    # 更新処理の専用Runspaceは終了要求を送り、UIタイマーを停止する。
    foreach ($updateTimer in @($Script:UpdateCheckTimer, $Script:UpdateDownloadTimer)) {
        if ($updateTimer) {
            try { $updateTimer.Stop(); $updateTimer.Dispose() } catch { $null = $_ }
        }
    }
    $Script:UpdateCheckTimer = $null
    $Script:UpdateDownloadTimer = $null
    foreach ($updateTask in @($Script:UpdateCheckWorker, $Script:UpdateDownloadWorker)) {
        if ($updateTask -and $updateTask.PowerShell -and $updateTask.AsyncResult -and -not $updateTask.AsyncResult.IsCompleted) {
            try { $null = $updateTask.PowerShell.BeginStop($null, $null) } catch { $null = $_ }
        }
    }
    if ($Script:ToolTip) { try { $Script:ToolTip.Dispose() } catch { $null = $_ } }
    # 背景画像のリソース解放
    if ($form.BackgroundImage) {
        try { $form.BackgroundImage.Dispose() } catch { $null = $_ }
    }
    Write-Log "=== ツール終了 ==="
})

# =====================================================================
# メインループ
# =====================================================================
$form.Add_FormClosed({
    if ($Script:InstanceMutexOwned -and $Script:InstanceMutex) {
        try { $Script:InstanceMutex.ReleaseMutex() } catch { $null = $_ }
        $Script:InstanceMutex.Dispose()
        $Script:InstanceMutexOwned = $false
    }
})

[void]$form.ShowDialog()
