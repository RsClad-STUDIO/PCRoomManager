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
$Script:ScriptDir      = Split-Path -Parent $MyInvocation.MyCommand.Path
$Script:LogDir         = Join-Path (Split-Path -Parent $Script:ScriptDir) $Script:CONST.LOG_DIR
$Script:LogPath        = Join-Path $Script:LogDir    $Script:CONST.LOG_FILENAME
$Script:PcListPath     = Join-Path $Script:ScriptDir $Script:CONST.PC_LIST_FILENAME
$Script:ConfigPath     = Join-Path $Script:ScriptDir $Script:CONST.CONFIG_FILENAME
$Script:SelectedSeats  = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
$Script:SeatButtons    = @()
$Script:PingRunning    = $false
$Script:ActiveModeEnd  = [datetime]::MinValue
$Script:ActionRunning  = $false
$Script:TeacherPCs     = @()   # TeacherPC name list (set by Import-Config)
$Script:EditMode       = $false   # レイアウト編集モード

# ドラッグ状態
$Script:DragButton     = $null
$Script:DragOffset     = [System.Drawing.Point]::Empty
$Script:DragStartX     = 0
$Script:DragStartY     = 0

# Undo履歴(編集モード内のみ有効。編集モード終了でクリア)
$Script:UndoStack        = New-Object 'System.Collections.Generic.Stack[object]'
# 右クリックメニュー用：クリックされた座席ボタンを一時保存
$Script:RightClickedBtn  = $null

# ウィンドウサイズ(config.json から上書きされる。デフォルトは定数値)
$Script:WindowWidth    = $Script:CONST.WINDOW_WIDTH
$Script:WindowHeight   = $Script:CONST.WINDOW_HEIGHT

# =====================================================================
# ログローテーション
# =====================================================================
function Rotate-Logs {
    <#
    .SYNOPSIS
        起動時に1回のみ呼び出すログローテーション。
        PCRoomManager.log が 5MB 以上の場合にのみ実施し、最大5世代を保持する。
    #>

    # 1. Logs\ ディレクトリが存在しなければ作成
    if (-not (Test-Path $Script:LogDir)) {
        New-Item -ItemType Directory -Path $Script:LogDir -Force | Out-Null
    }

    # 2. 旧 log.txt の移行：Logs\PCRoomManager.log が存在しない場合のみ
    $oldLog = Join-Path $Script:ScriptDir 'log.txt'
    if ((Test-Path $oldLog) -and (-not (Test-Path $Script:LogPath))) {
        Move-Item -Path $oldLog -Destination $Script:LogPath -ErrorAction SilentlyContinue
    }

    # 3. PCRoomManager.log が存在し、かつ 5MB 以上の場合のみローテーション実施
    if (-not (Test-Path $Script:LogPath)) { return }
    $size = (Get-Item $Script:LogPath).Length
    if ($size -lt 5MB) { return }

    # _5 削除 → _4→_5 → ... → current→_1
    $base = Join-Path $Script:LogDir 'PCRoomManager'
    if (Test-Path "${base}_5.log") { Remove-Item "${base}_5.log" -Force }
    4..1 | ForEach-Object {
        $src = "${base}_${_}.log"
        $dst = "${base}_$(${_} + 1).log"
        if (Test-Path $src) { Move-Item -Path $src -Destination $dst -Force }
    }
    Move-Item -Path $Script:LogPath -Destination "${base}_1.log" -Force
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
    try { Add-Content -Path $Script:LogPath -Value $line -Encoding UTF8 } catch {}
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
    $Script:ActionRunning = $false
}

# =====================================================================
# config.json を読み込む
# =====================================================================
function Import-Config {
    $protect = $true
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
            Move-Item -LiteralPath $defaultTmpPath -Destination $Script:ConfigPath -Force
            Write-Log "config.json を自動生成しました: $Script:ConfigPath"
        }
        catch { Write-Log "config.json の自動生成に失敗しました: $_" -Level WARN }
        finally {
            if (Test-Path -LiteralPath $defaultTmpPath) { Remove-Item -LiteralPath $defaultTmpPath -Force -ErrorAction SilentlyContinue }
        }
    }
    try {
        $parsed = ConvertFrom-Json -InputObject (Get-Content -Path $Script:ConfigPath -Encoding UTF8 -Raw)
        $protectProperty = $parsed.PSObject.Properties['ProtectEnabled']
        if ($null -ne $protectProperty) {
            if ($protectProperty.Value -isnot [bool]) { throw "ProtectEnabled はJSON Booleanで指定してください。" }
            $protect = $protectProperty.Value
        }
        if ($protect) {
            $teacherProperty = $parsed.PSObject.Properties['TeacherPCs']
            if ($null -ne $teacherProperty -and $null -ne $teacherProperty.Value) {
                if ($teacherProperty.Value -isnot [System.Array]) { throw "TeacherPCs はJSON配列で指定してください。" }
                foreach ($item in $teacherProperty.Value) {
                    $name = ([string]$item).Trim()
                    if ($name -and -not ($Script:TeacherPCs -contains $name)) { $Script:TeacherPCs += $name }
                }
            }
        } else {
            Write-Log "config.json: ProtectEnabled=false のため設定PCの保護を無効にしました" -Level WARN
        }
        foreach ($dimension in @(
            @{ Name = 'WindowWidth'; Min = 640; Max = 7680 },
            @{ Name = 'WindowHeight'; Min = 480; Max = 4320 }
        )) {
            $property = $parsed.PSObject.Properties[$dimension.Name]
            if ($null -eq $property) { continue }
            $value = 0
            if (-not [int]::TryParse([string]$property.Value, [ref]$value) -or
                $value -lt $dimension.Min -or $value -gt $dimension.Max) {
                Write-Log "config.json: $($dimension.Name) の値が範囲外または不正なため既定値を使用します" -Level WARN
                continue
            }
            if ($dimension.Name -eq 'WindowWidth') { $Script:WindowWidth = $value }
            else { $Script:WindowHeight = $value }
        }
    }
    catch { Write-Log "config.json の読み込みに失敗しました。既定値で継続します: $_" -Level WARN }

    # 自PC保護はProtectEnabledに関係なく常に実行する。
    try {
        if (-not (Test-Path $Script:PcListPath)) {
            Write-Log "自PC保護: pc_list.json が存在しないためスキップしました" -Level WARN
            return
        }
        $pcList = @(ConvertFrom-Json -InputObject (Get-Content -Path $Script:PcListPath -Encoding UTF8 -Raw))
        $selfMatched = $false
        $myName = ([string]$env:COMPUTERNAME).Trim()
        $matched = $pcList | Where-Object { ([string]$_.Name).Trim() -ieq $myName } | Select-Object -First 1
        if ($matched) {
            $matchedName = ([string]$matched.Name).Trim()
            if ($matchedName -and -not ($Script:TeacherPCs -contains $matchedName)) { $Script:TeacherPCs += $matchedName }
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
    <#
    .SYNOPSIS
        pc_list.json を検証して読み込み、座席位置が未指定のPCは空きグリッドへ配置する。
    #>
    if (-not (Test-Path -LiteralPath $Script:PcListPath)) {
        $sample = @(
            @{ Name="[REDACTED-PC]"; IP="[REDACTED-IP]"; MAC="[REDACTED-MAC]"; X=20; Y=110 },
            @{ Name="[REDACTED-PC]"; IP="[REDACTED-IP]"; MAC="[REDACTED-MAC]"; X=138; Y=110 }
        ) | ConvertTo-Json -Depth 3
        $sample | Out-File -FilePath $Script:PcListPath -Encoding UTF8
        Write-Log "pc_list.json が存在しないためサンプルを生成: $Script:PcListPath" -Level WARN
        [System.Windows.Forms.MessageBox]::Show(
            "PC一覧ファイルが見つかりませんでした。" + [Environment]::NewLine +
            "サンプルを生成しました:" + [Environment]::NewLine + $Script:PcListPath +
            [Environment]::NewLine + [Environment]::NewLine + "編集後ツールを再起動してください。",
            "設定ファイル未検出",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        exit 0
    }

    try {
        $json = Get-Content -LiteralPath $Script:PcListPath -Encoding UTF8 -Raw
        $trimmedJson = $json.Trim()
        if (-not $trimmedJson.StartsWith('[') -or -not $trimmedJson.EndsWith(']')) {
            throw "pc_list.json の最上位要素はJSON配列である必要があります。"
        }

        $parsed = ConvertFrom-Json -InputObject $json
        $raw = @($parsed)
        $list = New-Object System.Collections.ArrayList
        $usedNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $usedIPs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $usedPositions = @()

        foreach ($entry in $raw) {
            if ($null -eq $entry -or $entry -isnot [System.Management.Automation.PSCustomObject]) {
                throw "pc_list.json にオブジェクト以外の要素があります。"
            }
            $nameProperty = $entry.PSObject.Properties['Name']
            $ipProperty = $entry.PSObject.Properties['IP']
            $macProperty = $entry.PSObject.Properties['MAC']
            if ($null -eq $nameProperty -or $null -eq $ipProperty -or $null -eq $macProperty) {
                throw "各PCには Name / IP / MAC の3項目が必要です。"
            }

            $pcName = ([string]$nameProperty.Value).Trim()
            if (-not $pcName -or $pcName.Length -gt 64 -or $pcName -match '[\x00-\x1F\x7F]') {
                throw "PC名が空、64文字超過、または制御文字を含んでいます。"
            }
            if (-not $usedNames.Add($pcName)) { throw "PC名が重複しています: $pcName" }

            $ipText = ([string]$ipProperty.Value).Trim()
            $parsedIP = $null
            if (-not [System.Net.IPAddress]::TryParse($ipText, [ref]$parsedIP) -or
                $parsedIP.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
                throw "IPv4アドレスが不正です: $ipText"
            }
            $pcIP = $parsedIP.ToString()
            if (-not $usedIPs.Add($pcIP)) { throw "IPアドレスが重複しています: $pcIP" }

            $pcMAC = ([string]$macProperty.Value).Trim()
            if ($pcMAC -and $pcMAC -ne '00-00-00-00-00-00') {
                if ($pcMAC -notmatch '^(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}# =====================================================================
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
        $posMap = @{}
        $dupList = @()
        foreach ($btn in $Script:SeatButtons) {
            $key = "$($btn.Location.X),$($btn.Location.Y)"
            if ($posMap.ContainsKey($key)) { $dupList += "$($btn.Tag.Name) と $($posMap[$key])" }
            else { $posMap[$key] = $btn.Tag.Name }
        }
        if ($dupList.Count -gt 0) {
            [System.Windows.Forms.MessageBox]::Show(
                "座標が重複しているPCがあります:" + [Environment]::NewLine + ($dupList -join [Environment]::NewLine) + [Environment]::NewLine + "保存は続行します。",
                "座標重複の警告",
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
            Move-Item -LiteralPath $tmpPath -Destination $Script:PcListPath -Force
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
            Move-Item -LiteralPath $configTmpPath -Destination $Script:ConfigPath -Force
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
        [System.Windows.Forms.Button]$Button,
        [bool]$Selected,
        [bool]$Online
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
    $pc     = $Button.Tag
    $status = if ($pc.Online) { "Online" } else { "Offline" }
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
        $Button.Text = Get-SeatButtonText -Button $Button -Selected $false -Online $isOnline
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

        $Targets     = $WorkArgs.Targets
        $PingTimeout = $WorkArgs.PingTimeout

        function Write-RsLog {
            param([string]$Msg, [string]$Level = "INFO")
            $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
            try { Add-Content -Path $LogPath -Value "[$ts][$Level] $Msg" -Encoding UTF8 } catch {}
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

        try {
            $allTasks = @($taskByIp.Values)
            if ($allTasks.Count -gt 0) {
                [System.Threading.Tasks.Task]::WaitAll($allTasks, $PingTimeout + 2000) | Out-Null
            }
        } catch {
            Write-RsLog "Ping待機中に例外: $_" "DEBUG"
        } finally {
            # WaitAllタイムアウト後に残タスクがある場合もDisposeして強制完了させる
            foreach ($p in $pingObjs.Values) { try { $p.Dispose() } catch {} }
        }

        # --- 結果集計 ---
        $results = @{}
        foreach ($pc in $Targets) {
            $online = $false
            try {
                if ($taskByIp.ContainsKey($pc.IP)) {
                    $task = $taskByIp[$pc.IP]
                    if ($task.IsCompleted -and -not $task.IsFaulted) {
                        $online = ($task.Result.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
                    }
                }
            } catch { $online = $false }

            $results[$pc.IP] = @{
                Online = $online
            }
        }

        return ,$results
    }

    # ------------------------------------------------------------------
    # Runspace 起動(既存 Start-AsyncAction と同じパターンだが
    # 完了時コールバックは PingRunning フラグの解除のみ担当する専用実装)
    # ------------------------------------------------------------------
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = "STA"
    $rs.ThreadOptions  = "ReuseThread"

    try {
        $rs.Open()
    } catch {
        Write-Log "Update-PingStatus: Runspace起動失敗: $_" -Level ERROR
        try { $rs.Dispose() } catch {}
        $Script:PingRunning = $false
        return
    }

    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($rsScript)
    [void]$ps.AddArgument($workArgs)
    [void]$ps.AddArgument($Script:LogPath)

    try {
        $handle = $ps.BeginInvoke()
    } catch {
        Write-Log "Update-PingStatus: BeginInvoke失敗: $_" -Level ERROR
        try { $ps.Dispose() } catch {}
        try { $rs.Close(); $rs.Dispose() } catch {}
        $Script:PingRunning = $false
        return
    }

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

            if ($null -eq $results) {
                Write-Log "Update-PingStatus: Ping結果が空でした" -Level WARN
                return
            }

            foreach ($btn in $capturedButtons) {
                $pc = $btn.Tag
                if (-not $results.ContainsKey($pc.IP)) { continue }
                $info = $results[$pc.IP]

                $pc.Online       = $info.Online

                if ($btn.IsHandleCreated) {
                    Set-SeatOnlineState -Button $btn -Online $info.Online
                }
            }
        }
        catch [System.Management.Automation.PipelineStoppedException] {
            Write-Log "Update-PingStatus: PipelineStoppedException" -Level ERROR
        }
        catch {
            Write-Log "Update-PingStatus 結果回収エラー: $_" -Level ERROR
        }
        finally {
            try { $capturedPs.Dispose() } catch {}
            try { $capturedRs.Close(); $capturedRs.Dispose() } catch {}
            $Script:PingRunning = $false
            # Ping結果が確定した後にコールバックを実行する
            # (非同期処理のため、呼び出し直後の集計は古い値を表示してしまうバグの修正)
            if ($capturedOnFin) {
                try { & $capturedOnFin } catch { Write-Log "OnFinished コールバックエラー: $_" -Level DEBUG }
            }
        }
    }
    # GetNewClosure() で上記スクリプトブロック内の変数値を確実に固定してから登録する
    $wt.Add_Tick($tickHandler.GetNewClosure())
    $wt.Start()
}

function Set-SeatOnlineState {
    <#
    .SYNOPSIS
        座席ボタンのオンライン/オフライン表示を更新する。
        Ping完了は非同期コールバックから呼ばれるため、その間にフォームが
        閉じられている等で Button が Dispose 済みの可能性がある。
        IsDisposed を確認し、解放済みなら何もせず安全に抜ける。
    #>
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
        $Button.Text = Get-SeatButtonText -Button $Button -Selected $false -Online $Online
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
    param(
        [scriptblock]$WorkScript,
        [object]$WorkArgs,
        [scriptblock]$OnComplete,
        [scriptblock]$OnError = $null,
        [string]$TagName = "AsyncWork"
    )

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
            if ($capturedComplete) {
                try { & $capturedComplete $result[0] }
                catch { Write-Log "$capturedTag OnComplete 内エラー: $_" -Level ERROR }
            }
        }
        catch [System.Management.Automation.PipelineStoppedException] {
            Write-Log "$capturedTag : PipelineStoppedException" -Level ERROR
            if ($capturedError) {
                try { & $capturedError $_ }
                catch { Write-Log "$capturedTag OnError 内エラー: $_" -Level ERROR }
            }
        }
        catch {
            Write-Log "$capturedTag 結果回収エラー: $_" -Level ERROR
            if ($capturedError) {
                try { & $capturedError $_ }
                catch { Write-Log "$capturedTag OnError 内エラー: $_" -Level ERROR }
            }
        }
        finally {
            try { $capturedPs.Dispose() } catch {}
            try { $capturedRs.Close(); $capturedRs.Dispose() } catch {}
        }
    }
    $wt.Add_Tick($tickHandler.GetNewClosure())
    $wt.Start()
}

function Start-AsyncAction {
    <#
    .SYNOPSIS
        座席アクション(WOL/Shutdown/Restart/Message/SignOut)専用の非同期実行。
        Start-AsyncWork を内部利用し、完了時に座席アクション特有の副作用
        (ActionRunning解除・PingTimer再開・高頻度Pingモード突入・ステータス表示リセット)
        をあわせて行う。
    .PARAMETER WorkScript
        Runspace で実行するスクリプトブロック。
        param($Args, $LogPath) を受け取り @{...} を返すこと。
    .PARAMETER WorkArgs
        WorkScript に渡す引数(ハッシュテーブル推奨)
    .PARAMETER OnComplete
        完了時に UIスレッドで呼ぶスクリプトブロック。
        param($Result, $Errors) を受け取る。
    #>
    param(
        [scriptblock]$WorkScript,
        [object]$WorkArgs,
        [scriptblock]$OnComplete
    )

    $capturedCallback = $OnComplete
    $capturedPingTmr  = $pingTimer
    $capturedStatusLabel = $Script:StatusLabel

    Start-AsyncWork -TagName "SeatAction" -WorkScript $WorkScript -WorkArgs $WorkArgs `
        -OnComplete {
            param($Result)
            try {
                & $capturedCallback $Result @()
            } finally {
                Reset-ActionState
                Enter-ActivePingMode
                # $null / Disposed の場合に NullReferenceException を防止する
                if ($capturedPingTmr -and -not $capturedPingTmr.IsDisposed) {
                    $capturedPingTmr.Start()
                }
                if ($capturedStatusLabel -and -not $capturedStatusLabel.IsDisposed) {
                    try { $capturedStatusLabel.Text = "準備完了" } catch {}
                }
            }
        }.GetNewClosure() `
        -OnError {
            param($ErrRecord)
            [System.Windows.Forms.MessageBox]::Show(
                "処理結果の取得に失敗しました。`n$ErrRecord",
                "内部エラー",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
            Reset-ActionState
            Enter-ActivePingMode
            # $null / Disposed の場合に NullReferenceException を防止する
            if ($capturedPingTmr -and -not $capturedPingTmr.IsDisposed) {
                $capturedPingTmr.Start()
            }
            if ($capturedStatusLabel -and -not $capturedStatusLabel.IsDisposed) {
                try { $capturedStatusLabel.Text = "準備完了" } catch {}
            }
        }.GetNewClosure()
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

    # 先生用PCが含まれる場合は確認ダイアログを表示
    $protectedActions = @("WOL", "Shutdown", "Restart", "SignOut")
    if ($protectedActions -contains $Action) {
        $teacherSelected = @($Script:SelectedSeats | Where-Object { $_.Tag.IsTeacher })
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

    # PCスナップショット(Runspace に渡す: ランタイム状態は除外)
    $targets = @($Script:SelectedSeats | ForEach-Object {
        @{ Name = $_.Tag.Name; IP = $_.Tag.IP; MAC = $_.Tag.MAC
           Online = $_.Tag.Online }
    })

    Clear-Selection
    $pingTimer.Stop()
    $Script:ActionRunning = $true

    $actionLabel = @{
        WOL      = "電源ON (WOL)"
        Shutdown = "シャットダウン"
        Restart  = "再起動"
        Message  = "メッセージ送信"
        SignOut  = "サインアウト"
    }[$Action]
    $Script:StatusLabel.Text = "$actionLabel 実行中..."

    # ------------------------------------------------------------------
    # Runspace スクリプトブロック
    # ------------------------------------------------------------------
    $rsScript = {
        param($WorkArgs, $LogPath)

        $Targets     = $WorkArgs.Targets
        $Action      = $WorkArgs.Action
        $PingTimeout = $WorkArgs.PingTimeout
        $MsgText     = $WorkArgs.MessageText
        $PsExecPath  = $WorkArgs.PsExecPath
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
            $mtx = New-Object System.Threading.Mutex($false, "PCRoomManagerLog", [ref]$createdNew)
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
                        try { $mtx.ReleaseMutex() } catch {}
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
            param($pc, $Action, $PingTimeout, $MsgText, $PsExecPath, $LogPath, $VerboseLog)

            function Write-RsLog {
                param([string]$Msg, [string]$Level = "INFO")
                if ($Level -eq "DEBUG" -and -not $VerboseLog) { return }
                $ts  = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
                $line = "[$ts][$Level] $Msg"
                $createdNew = $false
                $mtx = New-Object System.Threading.Mutex($false, "PCRoomManagerLog", [ref]$createdNew)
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
                            try { $mtx.ReleaseMutex() } catch {}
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

            $result = @{ Success = $false; Skipped = $false; SkipReason = ""; Error = "" }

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
                        $argList = "/s /m \\$($pc.IP) /f /t 0 /c `"Remote shutdown ($($pc.Name))`""
                        Start-Process "shutdown.exe" -ArgumentList $argList -WindowStyle Hidden
                        Write-RsLog "[Shutdown] $($pc.Name) ($($pc.IP)) 送信"
                    }

                    # --- Restart ---
                    "Restart" {
                        $argList = "/r /m \\$($pc.IP) /f /t 0 /c `"Remote restart ($($pc.Name))`""
                        Start-Process "shutdown.exe" -ArgumentList $argList -WindowStyle Hidden
                        Write-RsLog "[Restart] $($pc.Name) ($($pc.IP)) 送信"
                    }

                    # --- Message ---
                    "Message" {
                        $argList = "/server:$($pc.IP) * `"$MsgText`""
                        $proc = Start-Process "msg.exe" -ArgumentList $argList `
                                    -WindowStyle Hidden -PassThru -Wait
                        if ($proc.ExitCode -ne 0) {
                            throw "msg.exe 終了コード $($proc.ExitCode)"
                        }
                        Write-RsLog "[Message] $($pc.Name) 送信: $MsgText"
                    }

                    # --- SignOut ---
                    "SignOut" {
                        $qOut = & query.exe session /server:$($pc.IP) 2>&1
                        $sessionIds = @($qOut | Where-Object {
                            $_ -notmatch 'SESSIONNAME' -and
                            $_ -match '^\s*>?\S+\s+(\S+)\s+(\d+)\s+'
                        } | ForEach-Object {
                            if ($_ -match '^\s*>?\S+\s+\S+\s+(\d+)\s+') { $Matches[1] }
                        } | Where-Object { $_ })
                        if (@($sessionIds).Count -eq 0) {
                            Write-RsLog "[SignOut] $($pc.Name) ログオン中のユーザーセッションなし" "WARN"
                            $result.Skipped    = $true
                            $result.SkipReason = "$($pc.Name) (セッションなし)"
                            return $result
                        }
                        foreach ($sid in $sessionIds) {
                            $proc = Start-Process "logoff.exe" `
                                        -ArgumentList "$sid /server:$($pc.IP)" `
                                        -WindowStyle Hidden -PassThru -Wait
                            if ($proc.ExitCode -ne 0) {
                                throw "logoff.exe セッション $sid 終了コード $($proc.ExitCode)"
                            }
                        }
                        Write-RsLog "[SignOut] $($pc.Name) ($($pc.IP)) セッション $($sessionIds -join ',')"
                    }

                }
                $result.Success = $true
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
        $successCount = 0

        # 並列数を 1以上・ターゲット数以下に丸める(誤った定数を指定しても安全)
        $parallel = [Math]::Max(1, [Math]::Min($MaxParallel, @($Targets).Count))
        $pool = [RunspaceFactory]::CreateRunspacePool(1, $parallel)
        $logMutex = New-Object System.Threading.Mutex($false, "PCRoomManagerLog")
        try {
            $pool.Open()
            # 全PCのジョブを投入
            $jobs = @($Targets | ForEach-Object {
                $ps = [PowerShell]::Create()
                $ps.RunspacePool = $pool
                [void]$ps.AddScript($jobScript)
                [void]$ps.AddArgument($_)          # $pc
                [void]$ps.AddArgument($Action)
                [void]$ps.AddArgument($PingTimeout)
                [void]$ps.AddArgument($MsgText)
                [void]$ps.AddArgument($PsExecPath)
                [void]$ps.AddArgument($LogPath)
                [void]$ps.AddArgument($VerboseLog)
                @{ PS = $ps; Handle = $ps.BeginInvoke() }
            })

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
                    } elseif ($item.Skipped) {
                        [void]$skipped.Add($item.SkipReason)
                    } elseif ($item.Success) {
                        $successCount++
                    } elseif ($item.Error) {
                        [void]$errors.Add($item.Error)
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
            SuccessCount = $successCount
            Errors       = @($errors)
            Skipped      = @($skipped)
        }
    }

    # PsExec パスを探す(PATH + スクリプトフォルダ)
    $psExecPath = ""
    foreach ($candidate in @("psexec.exe","PsExec64.exe","PsExec.exe")) {
        $found = Get-Command $candidate -ErrorAction SilentlyContinue
        if ($found) { $psExecPath = $found.Source; break }
        $local = Join-Path $Script:ScriptDir $candidate
        if (Test-Path $local) { $psExecPath = $local; break }
    }

    $workArgs = @{
        Targets          = $targets
        Action           = $Action
        PingTimeout      = $Script:CONST.PING_TIMEOUT
        MessageText      = $MessageText
        PsExecPath       = $psExecPath
        MaxParallel      = $Script:CONST.MAX_PARALLEL_ACTIONS
        VerboseLog       = ($VerbosePreference -eq ‘Continue’)
    }

    try {
        Start-AsyncAction -WorkScript $rsScript -WorkArgs $workArgs -OnComplete {
            param($data, $ignored)

            $label = @{
                WOL      = "電源ON (WOL)"
                Shutdown = "シャットダウン"
                Restart  = "再起動"
                Message  = "メッセージ送信"
                SignOut  = "サインアウト"
            }[$data.Action]

            $errors  = @($data.Errors)
            $skipped = @($data.Skipped)
            $msg = "$label コマンドを $($data.SuccessCount) 台に送信しました。"

            if ($skipped.Count -gt 0) {
                $msg += "`n`n以下のPCはオフライン / 対象外のためスキップしました:`n"
                $msg += ($skipped | ForEach-Object { "  $_" }) -join "`n"
            }

            [System.Windows.Forms.MessageBox]::Show($msg, "実行完了",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null

            if ($errors.Count -gt 0) {
                $errText = "以下のPCで失敗しました:`n`n" + ($errors -join "`n")
                [System.Windows.Forms.MessageBox]::Show($errText, "エラー",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
            }
        }
    } catch {
        Reset-ActionState
        $pingTimer.Start()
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
        $Script:StatusLabel.Text = "構成編集モード: ボタンをドラッグして移動 | Ctrl+Z で元に戻す | 終了ボタンで自動保存"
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
    if ($saveResult.Status -eq 'Cancelled' -or $saveResult.Status -eq 'Failed') {
        $Script:StatusLabel.Text = "保存されていません。編集を継続できます。"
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
    if ($saveResult.Status -eq 'Partial') { $Script:StatusLabel.Text = "PC一覧は保存しましたが、設定ファイルの保存に失敗しました。" }
    else { $Script:StatusLabel.Text = "レイアウトと設定を保存しました" }
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
    while ($Script:UndoStack.Count -gt 0) {
        $entry = $Script:UndoStack.Pop()
        if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch {} }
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
    param($sender, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $Script:DragButton  = $sender
        $Script:DragOffset  = New-Object System.Drawing.Point($e.X, $e.Y)
        # 移動前座標を走年Undo用に保持
        $Script:DragStartX  = $sender.Tag.X
        $Script:DragStartY  = $sender.Tag.Y
    }
}

$Script:SeatDragMove = {
    param($sender, $e)
    if ($Script:DragButton -eq $sender -and $e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $newX = $sender.Location.X + $e.X - $Script:DragOffset.X
        $newY = $sender.Location.Y + $e.Y - $Script:DragOffset.Y
        # フォーム内に収める。Y座標の下限はコントロールバー(2行分)の高さとし、
        # 座席ボタンがコントロールバーの裏に隠れてクリックできなくなるのを防ぐ
        $minY = $Script:CONST.GRID_START_Y
        $newX = [Math]::Max(0,    [Math]::Min($newX, $form.ClientSize.Width  - $sender.Width))
        $newY = [Math]::Max($minY,[Math]::Min($newY, $form.ClientSize.Height - $sender.Height))
        $sender.Location = New-Object System.Drawing.Point($newX, $newY)
        # Tag の座標も更新
        $sender.Tag.X = $newX
        $sender.Tag.Y = $newY
    }
}

$Script:SeatDragEnd = {
    param($sender, $e)
    if ($Script:DragButton -eq $sender) {
        # 移動が発生した場合のみ Undo スタックに移動前後を記録
        $newX = $sender.Tag.X
        $newY = $sender.Tag.Y
        if ($newX -ne $Script:DragStartX -or $newY -ne $Script:DragStartY) {
            $Script:UndoStack.Push([PSCustomObject]@{
                Action = 'Move'
                Button = $sender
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
Rotate-Logs     # 起動時に1回のみログローテーションを実施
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
    $path = Join-Path $Script:ScriptDir ($Script:CONST.BG_IMAGE_BASENAME + $ext)
    if (Test-Path $path) { $bgImagePath = $path; break }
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
        if ($btn.Tag.IsTeacher) { continue }   # 先生用PCは全選択から除外
        if (-not $Script:SelectedSeats.Contains($btn)) {
            $Script:SelectedSeats.Add($btn)
            $btn.BackColor = $Script:COLOR.SELECTED
            $btn.ForeColor = $Script:COLOR.TEXT_NORMAL
            $btn.Text = Get-SeatButtonText -Button $btn -Selected $true -Online $btn.Tag.Online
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
        $allBtns    = @($Script:SeatButtons)
        $onlineBtns = @($allBtns | Where-Object { $_.Tag.Online -eq $true })
        $online     = $onlineBtns.Count
        $offline    = $allBtns.Count - $online
        $Script:StatusLabel.Text = "Online: $online / Offline: $offline | 最終確認: $(Get-Date -Format 'HH:mm:ss')"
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
            if ($entry.WasTeacher -and -not ($Script:TeacherPCs -contains $entry.Button.Tag.Name)) {
                $Script:TeacherPCs += $entry.Button.Tag.Name
                $entry.Button.Tag.IsTeacher = $true
            }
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
    $dlg.Text = "PC追加"
    $dlg.Size = New-Object System.Drawing.Size(320, 220)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false

    $labels = @("PC名 (Name):", "IPアドレス:", "MACアドレス:")
    $texts = @()
    for ($i = 0; $i -lt 3; $i++) {
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = $labels[$i]
        $lbl.Location = New-Object System.Drawing.Point(10, (15 + $i * 45))
        $lbl.Size = New-Object System.Drawing.Size(100, 20)
        $dlg.Controls.Add($lbl)
        $txt = New-Object System.Windows.Forms.TextBox
        $txt.Location = New-Object System.Drawing.Point(115, (12 + $i * 45))
        $txt.Size = New-Object System.Drawing.Size(175, 20)
        $dlg.Controls.Add($txt)
        $texts += $txt
    }
    $texts[2].Text = "00-00-00-00-00-00"

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "追加"
    $btnOk.Location = New-Object System.Drawing.Point(115, 150)
    $btnOk.Size = New-Object System.Drawing.Size(80, 28)
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.AcceptButton = $btnOk
    $dlg.Controls.Add($btnOk)
    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "キャンセル"
    $btnCancel.Location = New-Object System.Drawing.Point(205, 150)
    $btnCancel.Size = New-Object System.Drawing.Size(85, 28)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.CancelButton = $btnCancel
    $dlg.Controls.Add($btnCancel)

    $res = $dlg.ShowDialog($form)
    $newName = ([string]$texts[0].Text).Trim()
    $newIP = ([string]$texts[1].Text).Trim()
    $newMAC = ([string]$texts[2].Text).Trim()
    $dlg.Dispose()
    if ($res -ne [System.Windows.Forms.DialogResult]::OK) { return }

    if (-not $newName -or $newName.Length -gt 64 -or $newName -match '[\x00-\x1F\x7F]') {
        [System.Windows.Forms.MessageBox]::Show(
            "PC名は1～64文字で、制御文字を含めないでください。",
            "入力エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }

    $parsedIP = $null
    if (-not [System.Net.IPAddress]::TryParse($newIP, [ref]$parsedIP) -or
        $parsedIP.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        [System.Windows.Forms.MessageBox]::Show(
            "IPアドレスには正しいIPv4アドレスを入力してください。",
            "入力エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }
    $newIP = $parsedIP.ToString()

    $emptyMac = (-not $newMAC -or $newMAC -eq '00-00-00-00-00-00')
    if (-not $emptyMac) {
        if ($newMAC -notmatch '^(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}

# -----------------------------------------------------------------
# 右グループボタンを ClientSize 基準で再配置するヘルパー
# フォーム構築直後・ウィンドウリサイズ時に呼び出す
# -----------------------------------------------------------------
function Update-RightButtons {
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

# -----------------------------------------------------------------
# ステータスバー
# -----------------------------------------------------------------
$statusStrip           = New-Object System.Windows.Forms.StatusStrip
$statusStrip.SizingGrip = $false
$Script:StatusLabel    = New-Object System.Windows.Forms.ToolStripStatusLabel
$Script:StatusLabel.Text = "準備完了"
$statusStrip.Items.Add($Script:StatusLabel) | Out-Null
$form.Controls.Add($statusStrip)

# =====================================================================
# 座席ボタン生成(追加・削除でも再利用できるよう関数化)
# =====================================================================
function New-SeatButton {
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
    $seat.Text      = Get-SeatButtonText -Button $seat -Selected $false -Online $false

    # 左クリック: 選択 / 解除(編集モード中は無視)
    $seat.Add_Click({
        param($sender, $e)
        if ($Script:EditMode) { return }
        if ($Script:SelectedSeats.Contains($sender)) {
            [void]$Script:SelectedSeats.Remove($sender)
            Reset-SeatButton -Button $sender
        } else {
            $Script:SelectedSeats.Add($sender)
            $sender.BackColor = $Script:COLOR.SELECTED
            $sender.ForeColor = $Script:COLOR.TEXT_NORMAL
            $sender.Text = Get-SeatButtonText -Button $sender -Selected $true -Online $sender.Tag.Online
        }
    })

    # 右クリック: 編集モード中のみコンテキストメニューを表示(MouseDownで検出)
    $seat.Add_MouseDown({
        param($sender, $e)
        if (-not $Script:EditMode) { return }
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }

        # クリックされたボタンをスクリプトスコープに保存
        $Script:RightClickedBtn = $sender

        $menu = New-Object System.Windows.Forms.ContextMenuStrip

        # 先生用PC設定 / 解除
        $isTeacher        = $Script:TeacherPCs -contains $sender.Tag.Name
        $teacherItem      = New-Object System.Windows.Forms.ToolStripMenuItem
        $teacherItem.Text = if ($isTeacher) { "先生用PCから解除" } else { "先生用PCに設定" }
        $teacherItem.Add_Click({
            $btn  = $Script:RightClickedBtn
            if ($null -eq $btn) { return }
            $name = [string]$btn.Tag.Name
            if ($Script:TeacherPCs -contains $name) {
                $Script:TeacherPCs     = @($Script:TeacherPCs | Where-Object { $_ -ne $name })
                $btn.Tag.IsTeacher     = $false
                Write-Log "先生用PCから解除: $name"
            } else {
                $Script:TeacherPCs    += $name
                $btn.Tag.IsTeacher     = $true
                Write-Log "先生用PCに設定: $name"
            }
            $btn.BackColor = $Script:COLOR.EDIT_MODE
            $btn.Text      = Get-SeatButtonText -Button $btn -Selected $false -Online $btn.Tag.Online
            $Script:ToolTip.SetToolTip($btn, (Get-SeatTooltip -Button $btn))
        })
        [void]$menu.Items.Add($teacherItem)

        # 区切り線
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        # 削除
        $deleteItem           = New-Object System.Windows.Forms.ToolStripMenuItem
        $deleteItem.Text      = "このPCを削除"
        $deleteItem.ForeColor = [System.Drawing.Color]::Red
        $deleteItem.Add_Click({
            $btn  = $Script:RightClickedBtn
            if ($null -eq $btn) { return }
            $name = [string]$btn.Tag.Name
            $ans  = [System.Windows.Forms.MessageBox]::Show(
                "「$name」を削除しますか？`nこの操作は編集モード終了時に保存されます。",
                "PC削除の確認",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }

            if ($Script:SelectedSeats.Contains($btn)) {
                [void]$Script:SelectedSeats.Remove($btn)
            }
            # WasTeacherはTeacherPCs除去前に評価する
            $wasTeacher = ($Script:TeacherPCs -contains $name)
            $Script:TeacherPCs  = @($Script:TeacherPCs  | Where-Object { $_ -ne $name })
            $Script:SeatButtons = @($Script:SeatButtons | Where-Object { $_ -ne $btn })
            $form.Controls.Remove($btn)
            # Dispose せずUndoスタックに積む(編集モード終了時にDispose)
            $Script:UndoStack.Push([PSCustomObject]@{
                Action      = 'Delete'
                Button      = $btn
                WasTeacher  = $wasTeacher
            })
            $Script:RightClickedBtn = $null
            Write-Log "PCを削除: $name"
        })
        [void]$menu.Items.Add($deleteItem)

        $menu.Show($sender, $e.Location)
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
        if ($now -lt $Script:ActiveModeEnd) {
            if ($pingTimer.Interval -ne $Script:CONST.PING_INTERVAL_ACTIVE) {
                $pingTimer.Interval = $Script:CONST.PING_INTERVAL_ACTIVE
                Write-Log "高頻度Pingモードへ切替 (更新間隔: 5秒)"
            }
        } else {
            if ($pingTimer.Interval -ne $Script:CONST.PING_INTERVAL_NORMAL) {
                $pingTimer.Interval = $Script:CONST.PING_INTERVAL_NORMAL
                Write-Log "通常Pingモードへ復帰 (更新間隔: 30秒)"
            }
        }

        $Script:StatusLabel.Text = "Ping確認中... $(Get-Date -Format 'HH:mm:ss')"
        if ($Script:SeatButtons.Count -eq 0) {
            Write-Log "Ping スキップ: SeatButtons が空です" -Level WARN
            return
        }
        Write-Log "自動Ping実行 ($($Script:SeatButtons.Count) 台)"
        # ステータス集計は Ping 完了後(OnFinished コールバック)で行う。
        # Update-PingStatus は非同期のため、呼び出し直後に集計すると
        # まだ反映されていない古い Online 状態を表示してしまうため。
        Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
            $allBtns    = @($Script:SeatButtons)
            $onlineBtns = @($allBtns | Where-Object { $_.Tag.Online -eq $true })
            $online     = $onlineBtns.Count
            $offline    = $allBtns.Count - $online
            $Script:StatusLabel.Text = "Online: $online / Offline: $offline | 最終確認: $(Get-Date -Format 'HH:mm:ss')"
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
    param($sender, $e)
    if ($Script:EditMode -and
        $e.Control -and
        $e.KeyCode -eq [System.Windows.Forms.Keys]::Z) {
        $e.Handled = $true
        Invoke-Undo
    }
})

$form.Add_Resize({
    Update-RightButtons
})

$form.Add_Shown({
    Update-RightButtons
    Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
        $allBtns    = @($Script:SeatButtons)
        $onlineBtns = @($allBtns | Where-Object { $_.Tag.Online -eq $true })
        $online     = $onlineBtns.Count
        $offline    = $allBtns.Count - $online
        $Script:StatusLabel.Text = "Online: $online / Offline: $offline | 最終確認: $(Get-Date -Format 'HH:mm:ss')"
    }
    $pingTimer.Start()
})

$form.Add_FormClosing({
    param($sender, $e)
    if ($Script:EditMode) {
        $saveResult = Save-PcListLayout
        if ($saveResult.Status -eq 'Cancelled' -or $saveResult.Status -eq 'Failed') {
            $e.Cancel = $true
            return
        }
        # UndoStack内の削除済みボタンをDispose
        while ($Script:UndoStack.Count -gt 0) {
            $entry = $Script:UndoStack.Pop()
            if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch {} }
        }
    }
    $pingTimer.Stop()
    $pingTimer.Dispose()
    # 背景画像のリソース解放
    if ($form.BackgroundImage) {
        try { $form.BackgroundImage.Dispose() } catch {}
    }
    Write-Log "=== ツール終了 ==="
})

# =====================================================================
# メインループ
# =====================================================================
[void]$form.ShowDialog()
) {
            [System.Windows.Forms.MessageBox]::Show(
                "MACアドレスは AA-BB-CC-DD-EE-FF または AA:BB:CC:DD:EE:FF の形式で入力してください。",
                "入力エラー",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            return
        }
        $newMAC = ($newMAC -replace ':', '-').ToUpperInvariant()
    } else {
        $newMAC = "00-00-00-00-00-00"
        [System.Windows.Forms.MessageBox]::Show(
            "MACアドレスが未設定です。Wake on LAN は使用できません。",
            "MACアドレス未設定",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
    }

    $duplicateInSeats = @($Script:SeatButtons | Where-Object {
        $_.Tag.Name -eq $newName -or $_.Tag.IP -eq $newIP
    })
    $duplicateInUndo = @($Script:UndoStack.ToArray() | Where-Object {
        $_.Action -eq 'Delete' -and ($_.Button.Tag.Name -eq $newName -or $_.Button.Tag.IP -eq $newIP)
    })
    if ($duplicateInSeats.Count -gt 0 -or $duplicateInUndo.Count -gt 0) {
        [System.Windows.Forms.MessageBox]::Show(
            "同じPC名またはIPアドレスが既に登録済み、もしくはUndoで復元可能な状態です。",
            "重複エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        return
    }

    $isSelf = ($newName -ieq ([string]$env:COMPUTERNAME))
    if (-not $isSelf) {
        $localIPs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty IPAddress)
        $isSelf = ($localIPs -contains $newIP)
    }
    $isTeacher = $isSelf -or ($Script:TeacherPCs -contains $newName)
    if ($isSelf -and -not ($Script:TeacherPCs -contains $newName)) {
        $Script:TeacherPCs += $newName
    }

    # 既存座席と矩形が重ならない最初のグリッド位置を探す。
    $seatX = $Script:CONST.GRID_START_X
    $seatY = $Script:CONST.GRID_START_Y
    $foundPosition = $false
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
            if ($overlap.Count -eq 0) {
                $seatX = $candidateX
                $seatY = $candidateY
                $foundPosition = $true
                break
            }
        }
    }
    if (-not $foundPosition) {
        [System.Windows.Forms.MessageBox]::Show("空き座席を確保できませんでした。既存の座席を整理してください。", "追加エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        return
    }

    $newPc = @{
        Name = $newName
        IP = $newIP
        MAC = $newMAC
        X = $seatX
        Y = $seatY
        Online = $false
        IsTeacher = $isTeacher
    }
    $newSeat = New-SeatButton -Pc $newPc
    $newSeat.BackColor = $Script:COLOR.EDIT_MODE
    $newSeat.Add_MouseDown($Script:SeatDragStart)
    $newSeat.Add_MouseMove($Script:SeatDragMove)
    $newSeat.Add_MouseUp($Script:SeatDragEnd)
    $form.Controls.Add($newSeat)
    $Script:SeatButtons += $newSeat
    Write-Log "PCを追加: $newName ($newIP)"
})
$editPanel.Controls.Add($Script:AddPcButton)

# -----------------------------------------------------------------
# 右グループボタンを ClientSize 基準で再配置するヘルパー
# フォーム構築直後・ウィンドウリサイズ時に呼び出す
# -----------------------------------------------------------------
function Update-RightButtons {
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

# -----------------------------------------------------------------
# ステータスバー
# -----------------------------------------------------------------
$statusStrip           = New-Object System.Windows.Forms.StatusStrip
$statusStrip.SizingGrip = $false
$Script:StatusLabel    = New-Object System.Windows.Forms.ToolStripStatusLabel
$Script:StatusLabel.Text = "準備完了"
$statusStrip.Items.Add($Script:StatusLabel) | Out-Null
$form.Controls.Add($statusStrip)

# =====================================================================
# 座席ボタン生成(追加・削除でも再利用できるよう関数化)
# =====================================================================
function New-SeatButton {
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
    $seat.Text      = Get-SeatButtonText -Button $seat -Selected $false -Online $false

    # 左クリック: 選択 / 解除(編集モード中は無視)
    $seat.Add_Click({
        param($sender, $e)
        if ($Script:EditMode) { return }
        if ($Script:SelectedSeats.Contains($sender)) {
            [void]$Script:SelectedSeats.Remove($sender)
            Reset-SeatButton -Button $sender
        } else {
            $Script:SelectedSeats.Add($sender)
            $sender.BackColor = $Script:COLOR.SELECTED
            $sender.ForeColor = $Script:COLOR.TEXT_NORMAL
            $sender.Text = Get-SeatButtonText -Button $sender -Selected $true -Online $sender.Tag.Online
        }
    })

    # 右クリック: 編集モード中のみコンテキストメニューを表示(MouseDownで検出)
    $seat.Add_MouseDown({
        param($sender, $e)
        if (-not $Script:EditMode) { return }
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }

        # クリックされたボタンをスクリプトスコープに保存
        $Script:RightClickedBtn = $sender

        $menu = New-Object System.Windows.Forms.ContextMenuStrip

        # 先生用PC設定 / 解除
        $isTeacher        = $Script:TeacherPCs -contains $sender.Tag.Name
        $teacherItem      = New-Object System.Windows.Forms.ToolStripMenuItem
        $teacherItem.Text = if ($isTeacher) { "先生用PCから解除" } else { "先生用PCに設定" }
        $teacherItem.Add_Click({
            $btn  = $Script:RightClickedBtn
            if ($null -eq $btn) { return }
            $name = [string]$btn.Tag.Name
            if ($Script:TeacherPCs -contains $name) {
                $Script:TeacherPCs     = @($Script:TeacherPCs | Where-Object { $_ -ne $name })
                $btn.Tag.IsTeacher     = $false
                Write-Log "先生用PCから解除: $name"
            } else {
                $Script:TeacherPCs    += $name
                $btn.Tag.IsTeacher     = $true
                Write-Log "先生用PCに設定: $name"
            }
            $btn.BackColor = $Script:COLOR.EDIT_MODE
            $btn.Text      = Get-SeatButtonText -Button $btn -Selected $false -Online $btn.Tag.Online
            $Script:ToolTip.SetToolTip($btn, (Get-SeatTooltip -Button $btn))
        })
        [void]$menu.Items.Add($teacherItem)

        # 区切り線
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        # 削除
        $deleteItem           = New-Object System.Windows.Forms.ToolStripMenuItem
        $deleteItem.Text      = "このPCを削除"
        $deleteItem.ForeColor = [System.Drawing.Color]::Red
        $deleteItem.Add_Click({
            $btn  = $Script:RightClickedBtn
            if ($null -eq $btn) { return }
            $name = [string]$btn.Tag.Name
            $ans  = [System.Windows.Forms.MessageBox]::Show(
                "「$name」を削除しますか？`nこの操作は編集モード終了時に保存されます。",
                "PC削除の確認",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }

            if ($Script:SelectedSeats.Contains($btn)) {
                [void]$Script:SelectedSeats.Remove($btn)
            }
            # WasTeacherはTeacherPCs除去前に評価する
            $wasTeacher = ($Script:TeacherPCs -contains $name)
            $Script:TeacherPCs  = @($Script:TeacherPCs  | Where-Object { $_ -ne $name })
            $Script:SeatButtons = @($Script:SeatButtons | Where-Object { $_ -ne $btn })
            $form.Controls.Remove($btn)
            # Dispose せずUndoスタックに積む(編集モード終了時にDispose)
            $Script:UndoStack.Push([PSCustomObject]@{
                Action      = 'Delete'
                Button      = $btn
                WasTeacher  = $wasTeacher
            })
            $Script:RightClickedBtn = $null
            Write-Log "PCを削除: $name"
        })
        [void]$menu.Items.Add($deleteItem)

        $menu.Show($sender, $e.Location)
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
        if ($now -lt $Script:ActiveModeEnd) {
            if ($pingTimer.Interval -ne $Script:CONST.PING_INTERVAL_ACTIVE) {
                $pingTimer.Interval = $Script:CONST.PING_INTERVAL_ACTIVE
                Write-Log "高頻度Pingモードへ切替 (更新間隔: 5秒)"
            }
        } else {
            if ($pingTimer.Interval -ne $Script:CONST.PING_INTERVAL_NORMAL) {
                $pingTimer.Interval = $Script:CONST.PING_INTERVAL_NORMAL
                Write-Log "通常Pingモードへ復帰 (更新間隔: 30秒)"
            }
        }

        $Script:StatusLabel.Text = "Ping確認中... $(Get-Date -Format 'HH:mm:ss')"
        if ($Script:SeatButtons.Count -eq 0) {
            Write-Log "Ping スキップ: SeatButtons が空です" -Level WARN
            return
        }
        Write-Log "自動Ping実行 ($($Script:SeatButtons.Count) 台)"
        # ステータス集計は Ping 完了後(OnFinished コールバック)で行う。
        # Update-PingStatus は非同期のため、呼び出し直後に集計すると
        # まだ反映されていない古い Online 状態を表示してしまうため。
        Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
            $allBtns    = @($Script:SeatButtons)
            $onlineBtns = @($allBtns | Where-Object { $_.Tag.Online -eq $true })
            $online     = $onlineBtns.Count
            $offline    = $allBtns.Count - $online
            $Script:StatusLabel.Text = "Online: $online / Offline: $offline | 最終確認: $(Get-Date -Format 'HH:mm:ss')"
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
    param($sender, $e)
    if ($Script:EditMode -and
        $e.Control -and
        $e.KeyCode -eq [System.Windows.Forms.Keys]::Z) {
        $e.Handled = $true
        Invoke-Undo
    }
})

$form.Add_Resize({
    Update-RightButtons
})

$form.Add_Shown({
    Update-RightButtons
    Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
        $allBtns    = @($Script:SeatButtons)
        $onlineBtns = @($allBtns | Where-Object { $_.Tag.Online -eq $true })
        $online     = $onlineBtns.Count
        $offline    = $allBtns.Count - $online
        $Script:StatusLabel.Text = "Online: $online / Offline: $offline | 最終確認: $(Get-Date -Format 'HH:mm:ss')"
    }
    $pingTimer.Start()
})

$form.Add_FormClosing({
    param($sender, $e)
    if ($Script:EditMode) {
        $saveResult = Save-PcListLayout
        if ($saveResult.Status -eq 'Cancelled' -or $saveResult.Status -eq 'Failed') {
            $e.Cancel = $true
            return
        }
        # UndoStack内の削除済みボタンをDispose
        while ($Script:UndoStack.Count -gt 0) {
            $entry = $Script:UndoStack.Pop()
            if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch {} }
        }
    }
    $pingTimer.Stop()
    $pingTimer.Dispose()
    # 背景画像のリソース解放
    if ($form.BackgroundImage) {
        try { $form.BackgroundImage.Dispose() } catch {}
    }
    Write-Log "=== ツール終了 ==="
})

# =====================================================================
# メインループ
# =====================================================================
[void]$form.ShowDialog()
) {
                    throw "MACアドレスが不正です: $pcName ($pcMAC)"
                }
                $pcMAC = ($pcMAC -replace ':', '-').ToUpperInvariant()
            } else {
                $pcMAC = '00-00-00-00-00-00'
            }

            $xProperty = $entry.PSObject.Properties['X']
            $yProperty = $entry.PSObject.Properties['Y']
            $hasCoordinates = ($null -ne $xProperty -and $null -ne $yProperty)
            $px = 0
            $py = 0
            if ($hasCoordinates) {
                if (-not [int]::TryParse([string]$xProperty.Value, [ref]$px) -or
                    -not [int]::TryParse([string]$yProperty.Value, [ref]$py)) {
                    throw "座席座標は整数で指定してください: $pcName"
                }
                if ($px -lt 0 -or $py -lt 0) { throw "座席座標に負数は指定できません: $pcName" }
                # X=0は有効な左端座標。Y=0は未配置を示す従来の値として自動配置する。
                if ($py -lt $Script:CONST.GRID_START_Y) { $hasCoordinates = $false }
            }

            if (-not $hasCoordinates) {
                $found = $false
                for ($row = 0; $row -lt 1000 -and -not $found; $row++) {
                    for ($col = 0; $col -lt $Script:CONST.GRID_COLS; $col++) {
                        $candidateX = $Script:CONST.GRID_START_X + $col * ($Script:CONST.BTN_WIDTH + $Script:CONST.SPACE_X)
                        $candidateY = $Script:CONST.GRID_START_Y + $row * ($Script:CONST.BTN_HEIGHT + $Script:CONST.SPACE_Y)
                        $overlap = @($usedPositions | Where-Object {
                            $candidateX -lt ($_.X + $Script:CONST.BTN_WIDTH) -and
                            ($candidateX + $Script:CONST.BTN_WIDTH) -gt $_.X -and
                            $candidateY -lt ($_.Y + $Script:CONST.BTN_HEIGHT) -and
                            ($candidateY + $Script:CONST.BTN_HEIGHT) -gt $_.Y
                        })
                        if ($overlap.Count -eq 0) {
                            $px = $candidateX
                            $py = $candidateY
                            $found = $true
                            break
                        }
                    }
                }
                if (-not $found) { throw "空き座席を割り当てられませんでした: $pcName" }
            }

            $usedPositions += [PSCustomObject]@{ X = $px; Y = $py }
            [void]$list.Add(@{
                Name = $pcName
                IP = $pcIP
                MAC = $pcMAC
                X = $px
                Y = $py
                Online = $false
                IsTeacher = ($Script:TeacherPCs -contains $pcName)
            })
        }

        Write-Log "PC一覧読み込み完了: $($list.Count) 台"
        return ,$list
    }
    catch {
        Write-Log "pc_list.json の読み込みに失敗: $_" -Level ERROR
        [System.Windows.Forms.MessageBox]::Show(
            "pc_list.json の読み込みに失敗しました。" + [Environment]::NewLine +
            "JSON形式とPC情報を確認してください。" + [Environment]::NewLine + [Environment]::NewLine + "$_",
            "設定ファイルエラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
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
        $posMap = @{}
        $dupList = @()
        foreach ($btn in $Script:SeatButtons) {
            $key = "$($btn.Location.X),$($btn.Location.Y)"
            if ($posMap.ContainsKey($key)) { $dupList += "$($btn.Tag.Name) と $($posMap[$key])" }
            else { $posMap[$key] = $btn.Tag.Name }
        }
        if ($dupList.Count -gt 0) {
            [System.Windows.Forms.MessageBox]::Show(
                "座標が重複しているPCがあります:" + [Environment]::NewLine + ($dupList -join [Environment]::NewLine) + [Environment]::NewLine + "保存は続行します。",
                "座標重複の警告",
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
            Move-Item -LiteralPath $tmpPath -Destination $Script:PcListPath -Force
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
            Move-Item -LiteralPath $configTmpPath -Destination $Script:ConfigPath -Force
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
        [System.Windows.Forms.Button]$Button,
        [bool]$Selected,
        [bool]$Online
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
    $pc     = $Button.Tag
    $status = if ($pc.Online) { "Online" } else { "Offline" }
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
        $Button.Text = Get-SeatButtonText -Button $Button -Selected $false -Online $isOnline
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

        $Targets     = $WorkArgs.Targets
        $PingTimeout = $WorkArgs.PingTimeout

        function Write-RsLog {
            param([string]$Msg, [string]$Level = "INFO")
            $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
            try { Add-Content -Path $LogPath -Value "[$ts][$Level] $Msg" -Encoding UTF8 } catch {}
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

        try {
            $allTasks = @($taskByIp.Values)
            if ($allTasks.Count -gt 0) {
                [System.Threading.Tasks.Task]::WaitAll($allTasks, $PingTimeout + 2000) | Out-Null
            }
        } catch {
            Write-RsLog "Ping待機中に例外: $_" "DEBUG"
        } finally {
            # WaitAllタイムアウト後に残タスクがある場合もDisposeして強制完了させる
            foreach ($p in $pingObjs.Values) { try { $p.Dispose() } catch {} }
        }

        # --- 結果集計 ---
        $results = @{}
        foreach ($pc in $Targets) {
            $online = $false
            try {
                if ($taskByIp.ContainsKey($pc.IP)) {
                    $task = $taskByIp[$pc.IP]
                    if ($task.IsCompleted -and -not $task.IsFaulted) {
                        $online = ($task.Result.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
                    }
                }
            } catch { $online = $false }

            $results[$pc.IP] = @{
                Online = $online
            }
        }

        return ,$results
    }

    # ------------------------------------------------------------------
    # Runspace 起動(既存 Start-AsyncAction と同じパターンだが
    # 完了時コールバックは PingRunning フラグの解除のみ担当する専用実装)
    # ------------------------------------------------------------------
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = "STA"
    $rs.ThreadOptions  = "ReuseThread"

    try {
        $rs.Open()
    } catch {
        Write-Log "Update-PingStatus: Runspace起動失敗: $_" -Level ERROR
        try { $rs.Dispose() } catch {}
        $Script:PingRunning = $false
        return
    }

    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($rsScript)
    [void]$ps.AddArgument($workArgs)
    [void]$ps.AddArgument($Script:LogPath)

    try {
        $handle = $ps.BeginInvoke()
    } catch {
        Write-Log "Update-PingStatus: BeginInvoke失敗: $_" -Level ERROR
        try { $ps.Dispose() } catch {}
        try { $rs.Close(); $rs.Dispose() } catch {}
        $Script:PingRunning = $false
        return
    }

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

            if ($null -eq $results) {
                Write-Log "Update-PingStatus: Ping結果が空でした" -Level WARN
                return
            }

            foreach ($btn in $capturedButtons) {
                $pc = $btn.Tag
                if (-not $results.ContainsKey($pc.IP)) { continue }
                $info = $results[$pc.IP]

                $pc.Online       = $info.Online

                if ($btn.IsHandleCreated) {
                    Set-SeatOnlineState -Button $btn -Online $info.Online
                }
            }
        }
        catch [System.Management.Automation.PipelineStoppedException] {
            Write-Log "Update-PingStatus: PipelineStoppedException" -Level ERROR
        }
        catch {
            Write-Log "Update-PingStatus 結果回収エラー: $_" -Level ERROR
        }
        finally {
            try { $capturedPs.Dispose() } catch {}
            try { $capturedRs.Close(); $capturedRs.Dispose() } catch {}
            $Script:PingRunning = $false
            # Ping結果が確定した後にコールバックを実行する
            # (非同期処理のため、呼び出し直後の集計は古い値を表示してしまうバグの修正)
            if ($capturedOnFin) {
                try { & $capturedOnFin } catch { Write-Log "OnFinished コールバックエラー: $_" -Level DEBUG }
            }
        }
    }
    # GetNewClosure() で上記スクリプトブロック内の変数値を確実に固定してから登録する
    $wt.Add_Tick($tickHandler.GetNewClosure())
    $wt.Start()
}

function Set-SeatOnlineState {
    <#
    .SYNOPSIS
        座席ボタンのオンライン/オフライン表示を更新する。
        Ping完了は非同期コールバックから呼ばれるため、その間にフォームが
        閉じられている等で Button が Dispose 済みの可能性がある。
        IsDisposed を確認し、解放済みなら何もせず安全に抜ける。
    #>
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
        $Button.Text = Get-SeatButtonText -Button $Button -Selected $false -Online $Online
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
    param(
        [scriptblock]$WorkScript,
        [object]$WorkArgs,
        [scriptblock]$OnComplete,
        [scriptblock]$OnError = $null,
        [string]$TagName = "AsyncWork"
    )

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
            if ($capturedComplete) {
                try { & $capturedComplete $result[0] }
                catch { Write-Log "$capturedTag OnComplete 内エラー: $_" -Level ERROR }
            }
        }
        catch [System.Management.Automation.PipelineStoppedException] {
            Write-Log "$capturedTag : PipelineStoppedException" -Level ERROR
            if ($capturedError) {
                try { & $capturedError $_ }
                catch { Write-Log "$capturedTag OnError 内エラー: $_" -Level ERROR }
            }
        }
        catch {
            Write-Log "$capturedTag 結果回収エラー: $_" -Level ERROR
            if ($capturedError) {
                try { & $capturedError $_ }
                catch { Write-Log "$capturedTag OnError 内エラー: $_" -Level ERROR }
            }
        }
        finally {
            try { $capturedPs.Dispose() } catch {}
            try { $capturedRs.Close(); $capturedRs.Dispose() } catch {}
        }
    }
    $wt.Add_Tick($tickHandler.GetNewClosure())
    $wt.Start()
}

function Start-AsyncAction {
    <#
    .SYNOPSIS
        座席アクション(WOL/Shutdown/Restart/Message/SignOut)専用の非同期実行。
        Start-AsyncWork を内部利用し、完了時に座席アクション特有の副作用
        (ActionRunning解除・PingTimer再開・高頻度Pingモード突入・ステータス表示リセット)
        をあわせて行う。
    .PARAMETER WorkScript
        Runspace で実行するスクリプトブロック。
        param($Args, $LogPath) を受け取り @{...} を返すこと。
    .PARAMETER WorkArgs
        WorkScript に渡す引数(ハッシュテーブル推奨)
    .PARAMETER OnComplete
        完了時に UIスレッドで呼ぶスクリプトブロック。
        param($Result, $Errors) を受け取る。
    #>
    param(
        [scriptblock]$WorkScript,
        [object]$WorkArgs,
        [scriptblock]$OnComplete
    )

    $capturedCallback = $OnComplete
    $capturedPingTmr  = $pingTimer
    $capturedStatusLabel = $Script:StatusLabel

    Start-AsyncWork -TagName "SeatAction" -WorkScript $WorkScript -WorkArgs $WorkArgs `
        -OnComplete {
            param($Result)
            try {
                & $capturedCallback $Result @()
            } finally {
                Reset-ActionState
                Enter-ActivePingMode
                # $null / Disposed の場合に NullReferenceException を防止する
                if ($capturedPingTmr -and -not $capturedPingTmr.IsDisposed) {
                    $capturedPingTmr.Start()
                }
                if ($capturedStatusLabel -and -not $capturedStatusLabel.IsDisposed) {
                    try { $capturedStatusLabel.Text = "準備完了" } catch {}
                }
            }
        }.GetNewClosure() `
        -OnError {
            param($ErrRecord)
            [System.Windows.Forms.MessageBox]::Show(
                "処理結果の取得に失敗しました。`n$ErrRecord",
                "内部エラー",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
            Reset-ActionState
            Enter-ActivePingMode
            # $null / Disposed の場合に NullReferenceException を防止する
            if ($capturedPingTmr -and -not $capturedPingTmr.IsDisposed) {
                $capturedPingTmr.Start()
            }
            if ($capturedStatusLabel -and -not $capturedStatusLabel.IsDisposed) {
                try { $capturedStatusLabel.Text = "準備完了" } catch {}
            }
        }.GetNewClosure()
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

    # 先生用PCが含まれる場合は確認ダイアログを表示
    $protectedActions = @("WOL", "Shutdown", "Restart", "SignOut")
    if ($protectedActions -contains $Action) {
        $teacherSelected = @($Script:SelectedSeats | Where-Object { $_.Tag.IsTeacher })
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

    # PCスナップショット(Runspace に渡す: ランタイム状態は除外)
    $targets = @($Script:SelectedSeats | ForEach-Object {
        @{ Name = $_.Tag.Name; IP = $_.Tag.IP; MAC = $_.Tag.MAC
           Online = $_.Tag.Online }
    })

    Clear-Selection
    $pingTimer.Stop()
    $Script:ActionRunning = $true

    $actionLabel = @{
        WOL      = "電源ON (WOL)"
        Shutdown = "シャットダウン"
        Restart  = "再起動"
        Message  = "メッセージ送信"
        SignOut  = "サインアウト"
    }[$Action]
    $Script:StatusLabel.Text = "$actionLabel 実行中..."

    # ------------------------------------------------------------------
    # Runspace スクリプトブロック
    # ------------------------------------------------------------------
    $rsScript = {
        param($WorkArgs, $LogPath)

        $Targets     = $WorkArgs.Targets
        $Action      = $WorkArgs.Action
        $PingTimeout = $WorkArgs.PingTimeout
        $MsgText     = $WorkArgs.MessageText
        $PsExecPath  = $WorkArgs.PsExecPath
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
            $mtx = New-Object System.Threading.Mutex($false, "PCRoomManagerLog", [ref]$createdNew)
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
                        try { $mtx.ReleaseMutex() } catch {}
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
            param($pc, $Action, $PingTimeout, $MsgText, $PsExecPath, $LogPath, $VerboseLog)

            function Write-RsLog {
                param([string]$Msg, [string]$Level = "INFO")
                if ($Level -eq "DEBUG" -and -not $VerboseLog) { return }
                $ts  = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
                $line = "[$ts][$Level] $Msg"
                $createdNew = $false
                $mtx = New-Object System.Threading.Mutex($false, "PCRoomManagerLog", [ref]$createdNew)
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
                            try { $mtx.ReleaseMutex() } catch {}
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

            $result = @{ Success = $false; Skipped = $false; SkipReason = ""; Error = "" }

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
                        $argList = "/s /m \\$($pc.IP) /f /t 0 /c `"Remote shutdown ($($pc.Name))`""
                        Start-Process "shutdown.exe" -ArgumentList $argList -WindowStyle Hidden
                        Write-RsLog "[Shutdown] $($pc.Name) ($($pc.IP)) 送信"
                    }

                    # --- Restart ---
                    "Restart" {
                        $argList = "/r /m \\$($pc.IP) /f /t 0 /c `"Remote restart ($($pc.Name))`""
                        Start-Process "shutdown.exe" -ArgumentList $argList -WindowStyle Hidden
                        Write-RsLog "[Restart] $($pc.Name) ($($pc.IP)) 送信"
                    }

                    # --- Message ---
                    "Message" {
                        $argList = "/server:$($pc.IP) * `"$MsgText`""
                        $proc = Start-Process "msg.exe" -ArgumentList $argList `
                                    -WindowStyle Hidden -PassThru -Wait
                        if ($proc.ExitCode -ne 0) {
                            throw "msg.exe 終了コード $($proc.ExitCode)"
                        }
                        Write-RsLog "[Message] $($pc.Name) 送信: $MsgText"
                    }

                    # --- SignOut ---
                    "SignOut" {
                        $qOut = & query.exe session /server:$($pc.IP) 2>&1
                        $sessionIds = @($qOut | Where-Object {
                            $_ -notmatch 'SESSIONNAME' -and
                            $_ -match '^\s*>?\S+\s+(\S+)\s+(\d+)\s+'
                        } | ForEach-Object {
                            if ($_ -match '^\s*>?\S+\s+\S+\s+(\d+)\s+') { $Matches[1] }
                        } | Where-Object { $_ })
                        if (@($sessionIds).Count -eq 0) {
                            Write-RsLog "[SignOut] $($pc.Name) ログオン中のユーザーセッションなし" "WARN"
                            $result.Skipped    = $true
                            $result.SkipReason = "$($pc.Name) (セッションなし)"
                            return $result
                        }
                        foreach ($sid in $sessionIds) {
                            $proc = Start-Process "logoff.exe" `
                                        -ArgumentList "$sid /server:$($pc.IP)" `
                                        -WindowStyle Hidden -PassThru -Wait
                            if ($proc.ExitCode -ne 0) {
                                throw "logoff.exe セッション $sid 終了コード $($proc.ExitCode)"
                            }
                        }
                        Write-RsLog "[SignOut] $($pc.Name) ($($pc.IP)) セッション $($sessionIds -join ',')"
                    }

                }
                $result.Success = $true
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
        $successCount = 0

        # 並列数を 1以上・ターゲット数以下に丸める(誤った定数を指定しても安全)
        $parallel = [Math]::Max(1, [Math]::Min($MaxParallel, @($Targets).Count))
        $pool = [RunspaceFactory]::CreateRunspacePool(1, $parallel)
        $logMutex = New-Object System.Threading.Mutex($false, "PCRoomManagerLog")
        try {
            $pool.Open()
            # 全PCのジョブを投入
            $jobs = @($Targets | ForEach-Object {
                $ps = [PowerShell]::Create()
                $ps.RunspacePool = $pool
                [void]$ps.AddScript($jobScript)
                [void]$ps.AddArgument($_)          # $pc
                [void]$ps.AddArgument($Action)
                [void]$ps.AddArgument($PingTimeout)
                [void]$ps.AddArgument($MsgText)
                [void]$ps.AddArgument($PsExecPath)
                [void]$ps.AddArgument($LogPath)
                [void]$ps.AddArgument($VerboseLog)
                @{ PS = $ps; Handle = $ps.BeginInvoke() }
            })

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
                    } elseif ($item.Skipped) {
                        [void]$skipped.Add($item.SkipReason)
                    } elseif ($item.Success) {
                        $successCount++
                    } elseif ($item.Error) {
                        [void]$errors.Add($item.Error)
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
            SuccessCount = $successCount
            Errors       = @($errors)
            Skipped      = @($skipped)
        }
    }

    # PsExec パスを探す(PATH + スクリプトフォルダ)
    $psExecPath = ""
    foreach ($candidate in @("psexec.exe","PsExec64.exe","PsExec.exe")) {
        $found = Get-Command $candidate -ErrorAction SilentlyContinue
        if ($found) { $psExecPath = $found.Source; break }
        $local = Join-Path $Script:ScriptDir $candidate
        if (Test-Path $local) { $psExecPath = $local; break }
    }

    $workArgs = @{
        Targets          = $targets
        Action           = $Action
        PingTimeout      = $Script:CONST.PING_TIMEOUT
        MessageText      = $MessageText
        PsExecPath       = $psExecPath
        MaxParallel      = $Script:CONST.MAX_PARALLEL_ACTIONS
        VerboseLog       = ($VerbosePreference -eq ‘Continue’)
    }

    try {
        Start-AsyncAction -WorkScript $rsScript -WorkArgs $workArgs -OnComplete {
            param($data, $ignored)

            $label = @{
                WOL      = "電源ON (WOL)"
                Shutdown = "シャットダウン"
                Restart  = "再起動"
                Message  = "メッセージ送信"
                SignOut  = "サインアウト"
            }[$data.Action]

            $errors  = @($data.Errors)
            $skipped = @($data.Skipped)
            $msg = "$label コマンドを $($data.SuccessCount) 台に送信しました。"

            if ($skipped.Count -gt 0) {
                $msg += "`n`n以下のPCはオフライン / 対象外のためスキップしました:`n"
                $msg += ($skipped | ForEach-Object { "  $_" }) -join "`n"
            }

            [System.Windows.Forms.MessageBox]::Show($msg, "実行完了",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null

            if ($errors.Count -gt 0) {
                $errText = "以下のPCで失敗しました:`n`n" + ($errors -join "`n")
                [System.Windows.Forms.MessageBox]::Show($errText, "エラー",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
            }
        }
    } catch {
        Reset-ActionState
        $pingTimer.Start()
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
        $Script:StatusLabel.Text = "構成編集モード: ボタンをドラッグして移動 | Ctrl+Z で元に戻す | 終了ボタンで自動保存"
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
    if ($saveResult.Status -eq 'Cancelled' -or $saveResult.Status -eq 'Failed') {
        $Script:StatusLabel.Text = "保存されていません。編集を継続できます。"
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
    if ($saveResult.Status -eq 'Partial') { $Script:StatusLabel.Text = "PC一覧は保存しましたが、設定ファイルの保存に失敗しました。" }
    else { $Script:StatusLabel.Text = "レイアウトと設定を保存しました" }
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
    while ($Script:UndoStack.Count -gt 0) {
        $entry = $Script:UndoStack.Pop()
        if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch {} }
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
    param($sender, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $Script:DragButton  = $sender
        $Script:DragOffset  = New-Object System.Drawing.Point($e.X, $e.Y)
        # 移動前座標を走年Undo用に保持
        $Script:DragStartX  = $sender.Tag.X
        $Script:DragStartY  = $sender.Tag.Y
    }
}

$Script:SeatDragMove = {
    param($sender, $e)
    if ($Script:DragButton -eq $sender -and $e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $newX = $sender.Location.X + $e.X - $Script:DragOffset.X
        $newY = $sender.Location.Y + $e.Y - $Script:DragOffset.Y
        # フォーム内に収める。Y座標の下限はコントロールバー(2行分)の高さとし、
        # 座席ボタンがコントロールバーの裏に隠れてクリックできなくなるのを防ぐ
        $minY = $Script:CONST.GRID_START_Y
        $newX = [Math]::Max(0,    [Math]::Min($newX, $form.ClientSize.Width  - $sender.Width))
        $newY = [Math]::Max($minY,[Math]::Min($newY, $form.ClientSize.Height - $sender.Height))
        $sender.Location = New-Object System.Drawing.Point($newX, $newY)
        # Tag の座標も更新
        $sender.Tag.X = $newX
        $sender.Tag.Y = $newY
    }
}

$Script:SeatDragEnd = {
    param($sender, $e)
    if ($Script:DragButton -eq $sender) {
        # 移動が発生した場合のみ Undo スタックに移動前後を記録
        $newX = $sender.Tag.X
        $newY = $sender.Tag.Y
        if ($newX -ne $Script:DragStartX -or $newY -ne $Script:DragStartY) {
            $Script:UndoStack.Push([PSCustomObject]@{
                Action = 'Move'
                Button = $sender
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
Rotate-Logs     # 起動時に1回のみログローテーションを実施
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
    $path = Join-Path $Script:ScriptDir ($Script:CONST.BG_IMAGE_BASENAME + $ext)
    if (Test-Path $path) { $bgImagePath = $path; break }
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
        if ($btn.Tag.IsTeacher) { continue }   # 先生用PCは全選択から除外
        if (-not $Script:SelectedSeats.Contains($btn)) {
            $Script:SelectedSeats.Add($btn)
            $btn.BackColor = $Script:COLOR.SELECTED
            $btn.ForeColor = $Script:COLOR.TEXT_NORMAL
            $btn.Text = Get-SeatButtonText -Button $btn -Selected $true -Online $btn.Tag.Online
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
        $allBtns    = @($Script:SeatButtons)
        $onlineBtns = @($allBtns | Where-Object { $_.Tag.Online -eq $true })
        $online     = $onlineBtns.Count
        $offline    = $allBtns.Count - $online
        $Script:StatusLabel.Text = "Online: $online / Offline: $offline | 最終確認: $(Get-Date -Format 'HH:mm:ss')"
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
            if ($entry.WasTeacher -and -not ($Script:TeacherPCs -contains $entry.Button.Tag.Name)) {
                $Script:TeacherPCs += $entry.Button.Tag.Name
                $entry.Button.Tag.IsTeacher = $true
            }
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
    $dlg.Text = "PC追加"
    $dlg.Size = New-Object System.Drawing.Size(320, 220)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false

    $labels = @("PC名 (Name):", "IPアドレス:", "MACアドレス:")
    $texts = @()
    for ($i = 0; $i -lt 3; $i++) {
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = $labels[$i]
        $lbl.Location = New-Object System.Drawing.Point(10, (15 + $i * 45))
        $lbl.Size = New-Object System.Drawing.Size(100, 20)
        $dlg.Controls.Add($lbl)
        $txt = New-Object System.Windows.Forms.TextBox
        $txt.Location = New-Object System.Drawing.Point(115, (12 + $i * 45))
        $txt.Size = New-Object System.Drawing.Size(175, 20)
        $dlg.Controls.Add($txt)
        $texts += $txt
    }
    $texts[2].Text = "00-00-00-00-00-00"

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "追加"
    $btnOk.Location = New-Object System.Drawing.Point(115, 150)
    $btnOk.Size = New-Object System.Drawing.Size(80, 28)
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.AcceptButton = $btnOk
    $dlg.Controls.Add($btnOk)
    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "キャンセル"
    $btnCancel.Location = New-Object System.Drawing.Point(205, 150)
    $btnCancel.Size = New-Object System.Drawing.Size(85, 28)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.CancelButton = $btnCancel
    $dlg.Controls.Add($btnCancel)

    $res = $dlg.ShowDialog($form)
    $newName = ([string]$texts[0].Text).Trim()
    $newIP = ([string]$texts[1].Text).Trim()
    $newMAC = ([string]$texts[2].Text).Trim()
    $dlg.Dispose()
    if ($res -ne [System.Windows.Forms.DialogResult]::OK) { return }

    if (-not $newName -or $newName.Length -gt 64 -or $newName -match '[\x00-\x1F\x7F]') {
        [System.Windows.Forms.MessageBox]::Show(
            "PC名は1～64文字で、制御文字を含めないでください。",
            "入力エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }

    $parsedIP = $null
    if (-not [System.Net.IPAddress]::TryParse($newIP, [ref]$parsedIP) -or
        $parsedIP.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        [System.Windows.Forms.MessageBox]::Show(
            "IPアドレスには正しいIPv4アドレスを入力してください。",
            "入力エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        return
    }
    $newIP = $parsedIP.ToString()

    $emptyMac = (-not $newMAC -or $newMAC -eq '00-00-00-00-00-00')
    if (-not $emptyMac) {
        if ($newMAC -notmatch '^(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}

# -----------------------------------------------------------------
# 右グループボタンを ClientSize 基準で再配置するヘルパー
# フォーム構築直後・ウィンドウリサイズ時に呼び出す
# -----------------------------------------------------------------
function Update-RightButtons {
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

# -----------------------------------------------------------------
# ステータスバー
# -----------------------------------------------------------------
$statusStrip           = New-Object System.Windows.Forms.StatusStrip
$statusStrip.SizingGrip = $false
$Script:StatusLabel    = New-Object System.Windows.Forms.ToolStripStatusLabel
$Script:StatusLabel.Text = "準備完了"
$statusStrip.Items.Add($Script:StatusLabel) | Out-Null
$form.Controls.Add($statusStrip)

# =====================================================================
# 座席ボタン生成(追加・削除でも再利用できるよう関数化)
# =====================================================================
function New-SeatButton {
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
    $seat.Text      = Get-SeatButtonText -Button $seat -Selected $false -Online $false

    # 左クリック: 選択 / 解除(編集モード中は無視)
    $seat.Add_Click({
        param($sender, $e)
        if ($Script:EditMode) { return }
        if ($Script:SelectedSeats.Contains($sender)) {
            [void]$Script:SelectedSeats.Remove($sender)
            Reset-SeatButton -Button $sender
        } else {
            $Script:SelectedSeats.Add($sender)
            $sender.BackColor = $Script:COLOR.SELECTED
            $sender.ForeColor = $Script:COLOR.TEXT_NORMAL
            $sender.Text = Get-SeatButtonText -Button $sender -Selected $true -Online $sender.Tag.Online
        }
    })

    # 右クリック: 編集モード中のみコンテキストメニューを表示(MouseDownで検出)
    $seat.Add_MouseDown({
        param($sender, $e)
        if (-not $Script:EditMode) { return }
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }

        # クリックされたボタンをスクリプトスコープに保存
        $Script:RightClickedBtn = $sender

        $menu = New-Object System.Windows.Forms.ContextMenuStrip

        # 先生用PC設定 / 解除
        $isTeacher        = $Script:TeacherPCs -contains $sender.Tag.Name
        $teacherItem      = New-Object System.Windows.Forms.ToolStripMenuItem
        $teacherItem.Text = if ($isTeacher) { "先生用PCから解除" } else { "先生用PCに設定" }
        $teacherItem.Add_Click({
            $btn  = $Script:RightClickedBtn
            if ($null -eq $btn) { return }
            $name = [string]$btn.Tag.Name
            if ($Script:TeacherPCs -contains $name) {
                $Script:TeacherPCs     = @($Script:TeacherPCs | Where-Object { $_ -ne $name })
                $btn.Tag.IsTeacher     = $false
                Write-Log "先生用PCから解除: $name"
            } else {
                $Script:TeacherPCs    += $name
                $btn.Tag.IsTeacher     = $true
                Write-Log "先生用PCに設定: $name"
            }
            $btn.BackColor = $Script:COLOR.EDIT_MODE
            $btn.Text      = Get-SeatButtonText -Button $btn -Selected $false -Online $btn.Tag.Online
            $Script:ToolTip.SetToolTip($btn, (Get-SeatTooltip -Button $btn))
        })
        [void]$menu.Items.Add($teacherItem)

        # 区切り線
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        # 削除
        $deleteItem           = New-Object System.Windows.Forms.ToolStripMenuItem
        $deleteItem.Text      = "このPCを削除"
        $deleteItem.ForeColor = [System.Drawing.Color]::Red
        $deleteItem.Add_Click({
            $btn  = $Script:RightClickedBtn
            if ($null -eq $btn) { return }
            $name = [string]$btn.Tag.Name
            $ans  = [System.Windows.Forms.MessageBox]::Show(
                "「$name」を削除しますか？`nこの操作は編集モード終了時に保存されます。",
                "PC削除の確認",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }

            if ($Script:SelectedSeats.Contains($btn)) {
                [void]$Script:SelectedSeats.Remove($btn)
            }
            # WasTeacherはTeacherPCs除去前に評価する
            $wasTeacher = ($Script:TeacherPCs -contains $name)
            $Script:TeacherPCs  = @($Script:TeacherPCs  | Where-Object { $_ -ne $name })
            $Script:SeatButtons = @($Script:SeatButtons | Where-Object { $_ -ne $btn })
            $form.Controls.Remove($btn)
            # Dispose せずUndoスタックに積む(編集モード終了時にDispose)
            $Script:UndoStack.Push([PSCustomObject]@{
                Action      = 'Delete'
                Button      = $btn
                WasTeacher  = $wasTeacher
            })
            $Script:RightClickedBtn = $null
            Write-Log "PCを削除: $name"
        })
        [void]$menu.Items.Add($deleteItem)

        $menu.Show($sender, $e.Location)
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
        if ($now -lt $Script:ActiveModeEnd) {
            if ($pingTimer.Interval -ne $Script:CONST.PING_INTERVAL_ACTIVE) {
                $pingTimer.Interval = $Script:CONST.PING_INTERVAL_ACTIVE
                Write-Log "高頻度Pingモードへ切替 (更新間隔: 5秒)"
            }
        } else {
            if ($pingTimer.Interval -ne $Script:CONST.PING_INTERVAL_NORMAL) {
                $pingTimer.Interval = $Script:CONST.PING_INTERVAL_NORMAL
                Write-Log "通常Pingモードへ復帰 (更新間隔: 30秒)"
            }
        }

        $Script:StatusLabel.Text = "Ping確認中... $(Get-Date -Format 'HH:mm:ss')"
        if ($Script:SeatButtons.Count -eq 0) {
            Write-Log "Ping スキップ: SeatButtons が空です" -Level WARN
            return
        }
        Write-Log "自動Ping実行 ($($Script:SeatButtons.Count) 台)"
        # ステータス集計は Ping 完了後(OnFinished コールバック)で行う。
        # Update-PingStatus は非同期のため、呼び出し直後に集計すると
        # まだ反映されていない古い Online 状態を表示してしまうため。
        Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
            $allBtns    = @($Script:SeatButtons)
            $onlineBtns = @($allBtns | Where-Object { $_.Tag.Online -eq $true })
            $online     = $onlineBtns.Count
            $offline    = $allBtns.Count - $online
            $Script:StatusLabel.Text = "Online: $online / Offline: $offline | 最終確認: $(Get-Date -Format 'HH:mm:ss')"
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
    param($sender, $e)
    if ($Script:EditMode -and
        $e.Control -and
        $e.KeyCode -eq [System.Windows.Forms.Keys]::Z) {
        $e.Handled = $true
        Invoke-Undo
    }
})

$form.Add_Resize({
    Update-RightButtons
})

$form.Add_Shown({
    Update-RightButtons
    Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
        $allBtns    = @($Script:SeatButtons)
        $onlineBtns = @($allBtns | Where-Object { $_.Tag.Online -eq $true })
        $online     = $onlineBtns.Count
        $offline    = $allBtns.Count - $online
        $Script:StatusLabel.Text = "Online: $online / Offline: $offline | 最終確認: $(Get-Date -Format 'HH:mm:ss')"
    }
    $pingTimer.Start()
})

$form.Add_FormClosing({
    param($sender, $e)
    if ($Script:EditMode) {
        $saveResult = Save-PcListLayout
        if ($saveResult.Status -eq 'Cancelled' -or $saveResult.Status -eq 'Failed') {
            $e.Cancel = $true
            return
        }
        # UndoStack内の削除済みボタンをDispose
        while ($Script:UndoStack.Count -gt 0) {
            $entry = $Script:UndoStack.Pop()
            if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch {} }
        }
    }
    $pingTimer.Stop()
    $pingTimer.Dispose()
    # 背景画像のリソース解放
    if ($form.BackgroundImage) {
        try { $form.BackgroundImage.Dispose() } catch {}
    }
    Write-Log "=== ツール終了 ==="
})

# =====================================================================
# メインループ
# =====================================================================
[void]$form.ShowDialog()
) {
            [System.Windows.Forms.MessageBox]::Show(
                "MACアドレスは AA-BB-CC-DD-EE-FF または AA:BB:CC:DD:EE:FF の形式で入力してください。",
                "入力エラー",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            return
        }
        $newMAC = ($newMAC -replace ':', '-').ToUpperInvariant()
    } else {
        $newMAC = "00-00-00-00-00-00"
        [System.Windows.Forms.MessageBox]::Show(
            "MACアドレスが未設定です。Wake on LAN は使用できません。",
            "MACアドレス未設定",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
    }

    $duplicateInSeats = @($Script:SeatButtons | Where-Object {
        $_.Tag.Name -eq $newName -or $_.Tag.IP -eq $newIP
    })
    $duplicateInUndo = @($Script:UndoStack.ToArray() | Where-Object {
        $_.Action -eq 'Delete' -and ($_.Button.Tag.Name -eq $newName -or $_.Button.Tag.IP -eq $newIP)
    })
    if ($duplicateInSeats.Count -gt 0 -or $duplicateInUndo.Count -gt 0) {
        [System.Windows.Forms.MessageBox]::Show(
            "同じPC名またはIPアドレスが既に登録済み、もしくはUndoで復元可能な状態です。",
            "重複エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        return
    }

    $isSelf = ($newName -ieq ([string]$env:COMPUTERNAME))
    if (-not $isSelf) {
        $localIPs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty IPAddress)
        $isSelf = ($localIPs -contains $newIP)
    }
    $isTeacher = $isSelf -or ($Script:TeacherPCs -contains $newName)
    if ($isSelf -and -not ($Script:TeacherPCs -contains $newName)) {
        $Script:TeacherPCs += $newName
    }

    # 既存座席と矩形が重ならない最初のグリッド位置を探す。
    $seatX = $Script:CONST.GRID_START_X
    $seatY = $Script:CONST.GRID_START_Y
    $foundPosition = $false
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
            if ($overlap.Count -eq 0) {
                $seatX = $candidateX
                $seatY = $candidateY
                $foundPosition = $true
                break
            }
        }
    }
    if (-not $foundPosition) {
        [System.Windows.Forms.MessageBox]::Show("空き座席を確保できませんでした。既存の座席を整理してください。", "追加エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        return
    }

    $newPc = @{
        Name = $newName
        IP = $newIP
        MAC = $newMAC
        X = $seatX
        Y = $seatY
        Online = $false
        IsTeacher = $isTeacher
    }
    $newSeat = New-SeatButton -Pc $newPc
    $newSeat.BackColor = $Script:COLOR.EDIT_MODE
    $newSeat.Add_MouseDown($Script:SeatDragStart)
    $newSeat.Add_MouseMove($Script:SeatDragMove)
    $newSeat.Add_MouseUp($Script:SeatDragEnd)
    $form.Controls.Add($newSeat)
    $Script:SeatButtons += $newSeat
    Write-Log "PCを追加: $newName ($newIP)"
})
$editPanel.Controls.Add($Script:AddPcButton)

# -----------------------------------------------------------------
# 右グループボタンを ClientSize 基準で再配置するヘルパー
# フォーム構築直後・ウィンドウリサイズ時に呼び出す
# -----------------------------------------------------------------
function Update-RightButtons {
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

# -----------------------------------------------------------------
# ステータスバー
# -----------------------------------------------------------------
$statusStrip           = New-Object System.Windows.Forms.StatusStrip
$statusStrip.SizingGrip = $false
$Script:StatusLabel    = New-Object System.Windows.Forms.ToolStripStatusLabel
$Script:StatusLabel.Text = "準備完了"
$statusStrip.Items.Add($Script:StatusLabel) | Out-Null
$form.Controls.Add($statusStrip)

# =====================================================================
# 座席ボタン生成(追加・削除でも再利用できるよう関数化)
# =====================================================================
function New-SeatButton {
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
    $seat.Text      = Get-SeatButtonText -Button $seat -Selected $false -Online $false

    # 左クリック: 選択 / 解除(編集モード中は無視)
    $seat.Add_Click({
        param($sender, $e)
        if ($Script:EditMode) { return }
        if ($Script:SelectedSeats.Contains($sender)) {
            [void]$Script:SelectedSeats.Remove($sender)
            Reset-SeatButton -Button $sender
        } else {
            $Script:SelectedSeats.Add($sender)
            $sender.BackColor = $Script:COLOR.SELECTED
            $sender.ForeColor = $Script:COLOR.TEXT_NORMAL
            $sender.Text = Get-SeatButtonText -Button $sender -Selected $true -Online $sender.Tag.Online
        }
    })

    # 右クリック: 編集モード中のみコンテキストメニューを表示(MouseDownで検出)
    $seat.Add_MouseDown({
        param($sender, $e)
        if (-not $Script:EditMode) { return }
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }

        # クリックされたボタンをスクリプトスコープに保存
        $Script:RightClickedBtn = $sender

        $menu = New-Object System.Windows.Forms.ContextMenuStrip

        # 先生用PC設定 / 解除
        $isTeacher        = $Script:TeacherPCs -contains $sender.Tag.Name
        $teacherItem      = New-Object System.Windows.Forms.ToolStripMenuItem
        $teacherItem.Text = if ($isTeacher) { "先生用PCから解除" } else { "先生用PCに設定" }
        $teacherItem.Add_Click({
            $btn  = $Script:RightClickedBtn
            if ($null -eq $btn) { return }
            $name = [string]$btn.Tag.Name
            if ($Script:TeacherPCs -contains $name) {
                $Script:TeacherPCs     = @($Script:TeacherPCs | Where-Object { $_ -ne $name })
                $btn.Tag.IsTeacher     = $false
                Write-Log "先生用PCから解除: $name"
            } else {
                $Script:TeacherPCs    += $name
                $btn.Tag.IsTeacher     = $true
                Write-Log "先生用PCに設定: $name"
            }
            $btn.BackColor = $Script:COLOR.EDIT_MODE
            $btn.Text      = Get-SeatButtonText -Button $btn -Selected $false -Online $btn.Tag.Online
            $Script:ToolTip.SetToolTip($btn, (Get-SeatTooltip -Button $btn))
        })
        [void]$menu.Items.Add($teacherItem)

        # 区切り線
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        # 削除
        $deleteItem           = New-Object System.Windows.Forms.ToolStripMenuItem
        $deleteItem.Text      = "このPCを削除"
        $deleteItem.ForeColor = [System.Drawing.Color]::Red
        $deleteItem.Add_Click({
            $btn  = $Script:RightClickedBtn
            if ($null -eq $btn) { return }
            $name = [string]$btn.Tag.Name
            $ans  = [System.Windows.Forms.MessageBox]::Show(
                "「$name」を削除しますか？`nこの操作は編集モード終了時に保存されます。",
                "PC削除の確認",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }

            if ($Script:SelectedSeats.Contains($btn)) {
                [void]$Script:SelectedSeats.Remove($btn)
            }
            # WasTeacherはTeacherPCs除去前に評価する
            $wasTeacher = ($Script:TeacherPCs -contains $name)
            $Script:TeacherPCs  = @($Script:TeacherPCs  | Where-Object { $_ -ne $name })
            $Script:SeatButtons = @($Script:SeatButtons | Where-Object { $_ -ne $btn })
            $form.Controls.Remove($btn)
            # Dispose せずUndoスタックに積む(編集モード終了時にDispose)
            $Script:UndoStack.Push([PSCustomObject]@{
                Action      = 'Delete'
                Button      = $btn
                WasTeacher  = $wasTeacher
            })
            $Script:RightClickedBtn = $null
            Write-Log "PCを削除: $name"
        })
        [void]$menu.Items.Add($deleteItem)

        $menu.Show($sender, $e.Location)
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
        if ($now -lt $Script:ActiveModeEnd) {
            if ($pingTimer.Interval -ne $Script:CONST.PING_INTERVAL_ACTIVE) {
                $pingTimer.Interval = $Script:CONST.PING_INTERVAL_ACTIVE
                Write-Log "高頻度Pingモードへ切替 (更新間隔: 5秒)"
            }
        } else {
            if ($pingTimer.Interval -ne $Script:CONST.PING_INTERVAL_NORMAL) {
                $pingTimer.Interval = $Script:CONST.PING_INTERVAL_NORMAL
                Write-Log "通常Pingモードへ復帰 (更新間隔: 30秒)"
            }
        }

        $Script:StatusLabel.Text = "Ping確認中... $(Get-Date -Format 'HH:mm:ss')"
        if ($Script:SeatButtons.Count -eq 0) {
            Write-Log "Ping スキップ: SeatButtons が空です" -Level WARN
            return
        }
        Write-Log "自動Ping実行 ($($Script:SeatButtons.Count) 台)"
        # ステータス集計は Ping 完了後(OnFinished コールバック)で行う。
        # Update-PingStatus は非同期のため、呼び出し直後に集計すると
        # まだ反映されていない古い Online 状態を表示してしまうため。
        Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
            $allBtns    = @($Script:SeatButtons)
            $onlineBtns = @($allBtns | Where-Object { $_.Tag.Online -eq $true })
            $online     = $onlineBtns.Count
            $offline    = $allBtns.Count - $online
            $Script:StatusLabel.Text = "Online: $online / Offline: $offline | 最終確認: $(Get-Date -Format 'HH:mm:ss')"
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
    param($sender, $e)
    if ($Script:EditMode -and
        $e.Control -and
        $e.KeyCode -eq [System.Windows.Forms.Keys]::Z) {
        $e.Handled = $true
        Invoke-Undo
    }
})

$form.Add_Resize({
    Update-RightButtons
})

$form.Add_Shown({
    Update-RightButtons
    Update-PingStatus -SeatButtons $Script:SeatButtons -OnFinished {
        $allBtns    = @($Script:SeatButtons)
        $onlineBtns = @($allBtns | Where-Object { $_.Tag.Online -eq $true })
        $online     = $onlineBtns.Count
        $offline    = $allBtns.Count - $online
        $Script:StatusLabel.Text = "Online: $online / Offline: $offline | 最終確認: $(Get-Date -Format 'HH:mm:ss')"
    }
    $pingTimer.Start()
})

$form.Add_FormClosing({
    param($sender, $e)
    if ($Script:EditMode) {
        $saveResult = Save-PcListLayout
        if ($saveResult.Status -eq 'Cancelled' -or $saveResult.Status -eq 'Failed') {
            $e.Cancel = $true
            return
        }
        # UndoStack内の削除済みボタンをDispose
        while ($Script:UndoStack.Count -gt 0) {
            $entry = $Script:UndoStack.Pop()
            if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch {} }
        }
    }
    $pingTimer.Stop()
    $pingTimer.Dispose()
    # 背景画像のリソース解放
    if ($form.BackgroundImage) {
        try { $form.BackgroundImage.Dispose() } catch {}
    }
    Write-Log "=== ツール終了 ==="
})

# =====================================================================
# メインループ
# =====================================================================
[void]$form.ShowDialog()
