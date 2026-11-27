#Requires -Version 5.1
<#
.SYNOPSIS
    PC教室 リモート管理ツール
.DESCRIPTION
    WOL / Shutdown / Restart / Message / SignOut / Lock 対応。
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

    # 座席ボタン（グリッド自動配置用）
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
    INFO_TIMEOUT_SEC      = 3       # CIM/WMI タイムアウト秒

    # WOL
    WOL_PORT              = 9
    WOL_SYNC_BYTES        = 6
    WOL_MAC_REPEAT        = 16

    # ファイル
    PC_LIST_FILENAME      = "pc_list.json"
    LOG_FILENAME          = "log.txt"
    BG_IMAGE_FILENAME     = "classroom.png"
}

# =====================================================================
# アセンブリ読み込み
# =====================================================================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# =====================================================================
# 色定数（System.Drawing.Color オブジェクト直接定義）
# PS5.1 では [Color]::$変数名 の動的参照が非対応のため
# =====================================================================
$Script:COLOR = @{
    ONLINE        = [System.Drawing.Color]::White
    OFFLINE       = [System.Drawing.Color]::LightGray
    SELECTED      = [System.Drawing.Color]::Yellow
    EDIT_MODE     = [System.Drawing.Color]::FromArgb(255, 240, 200)  # 編集モード時ボタン色
    TEXT_NORMAL   = [System.Drawing.Color]::Black
    TEXT_OFFLINE  = [System.Drawing.Color]::DarkGray
    FORM_BG       = [System.Drawing.Color]::FromArgb(240, 242, 245)
    CTRL_BAR      = [System.Drawing.Color]::FromArgb(50, 50, 60)
}

# =====================================================================
# スクリプトスコープ変数
# =====================================================================
$Script:ScriptDir      = Split-Path -Parent $MyInvocation.MyCommand.Path
$Script:LogPath        = Join-Path $Script:ScriptDir $Script:CONST.LOG_FILENAME
$Script:PcListPath     = Join-Path $Script:ScriptDir $Script:CONST.PC_LIST_FILENAME
$Script:BgImagePath    = Join-Path $Script:ScriptDir $Script:CONST.BG_IMAGE_FILENAME
$Script:SelectedSeats  = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
$Script:SeatButtons    = @()
$Script:PingRunning    = $false
$Script:ActiveModeEnd  = [datetime]::MinValue
$Script:ActionRunning  = $false
$Script:EditMode       = $false   # レイアウト編集モード

# ドラッグ状態
$Script:DragButton     = $null
$Script:DragOffset     = [System.Drawing.Point]::Empty

# =====================================================================
# ログ関数
# =====================================================================
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO","WARN","ERROR")]
        [string]$Level = "INFO"
    )
    $ts   = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "[$ts][$Level] $Message"
    try { Add-Content -Path $Script:LogPath -Value $line -Encoding UTF8 } catch {}
}

# =====================================================================
# JSON からPC一覧を読み込む
# =====================================================================
function Import-PcList {
    <#
    .SYNOPSIS
        pc_list.json を読み込む。
        X/Y 座標が未設定の PC はグリッド自動配置値で補完する。
        Online / CurrentUser / LastBootTime / Uptime も初期化する。
    #>
    if (-not (Test-Path $Script:PcListPath)) {
        $sample = @(
            @{ Name="[REDACTED-PC]"; IP="[REDACTED-IP]"; MAC="[REDACTED-MAC]"; X=20;  Y=110 },
            @{ Name="[REDACTED-PC]"; IP="[REDACTED-IP]"; MAC="[REDACTED-MAC]"; X=138; Y=110 }
        ) | ConvertTo-Json -Depth 3
        $sample | Out-File -FilePath $Script:PcListPath -Encoding UTF8
        Write-Log "pc_list.json が存在しないためサンプルを生成: $Script:PcListPath" -Level WARN
        [System.Windows.Forms.MessageBox]::Show(
            "PC一覧ファイルが見つかりませんでした。`nサンプルを生成しました:`n$Script:PcListPath`n`n編集後ツールを再起動してください。",
            "設定ファイル未検出",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        exit 0
    }

    try {
        $json = Get-Content -Path $Script:PcListPath -Encoding UTF8 -Raw
        # 重要: パイプライン経由 "$json | ConvertFrom-Json" を @() で包むと
        # ConvertFrom-Json が返す配列がパイプラインで1個のオブジェクトとして流れ、
        # @() がそれをさらに外側で包むため「要素数1（中身が配列）」になってしまう。
        # ConvertFrom-Json を直接呼び出して結果を @() で包むことで正しく配列化する。
        $parsed = ConvertFrom-Json -InputObject $json
        $raw    = @($parsed)
        $list = New-Object System.Collections.ArrayList
        $idx  = 0

        foreach ($entry in $raw) {
            $row  = [Math]::Floor($idx / $Script:CONST.GRID_COLS)
            $col  = $idx % $Script:CONST.GRID_COLS
            $defX = $Script:CONST.GRID_START_X + $col * ($Script:CONST.BTN_WIDTH  + $Script:CONST.SPACE_X)
            $defY = $Script:CONST.GRID_START_Y + $row * ($Script:CONST.BTN_HEIGHT + $Script:CONST.SPACE_Y)

            # PS5.1 の ConvertFrom-Json は PSCustomObject を返す。
            # プロパティ値を ToString() 経由で文字列化してから整数に変換することで
            # Int64 / Object[] など型の違いによるキャスト失敗を回避する。
            # X/Y が存在しない・空・0 の場合はグリッド自動配置値を使う。
            $props = @{}
            foreach ($p in $entry.PSObject.Properties) { $props[$p.Name] = $p.Value }

            $xStr = if ($props.ContainsKey('X')) { "$($props['X'])" } else { '0' }
            $yStr = if ($props.ContainsKey('Y')) { "$($props['Y'])" } else { '0' }
            $xVal = 0; [int]::TryParse($xStr, [ref]$xVal) | Out-Null
            $yVal = 0; [int]::TryParse($yStr, [ref]$yVal) | Out-Null
            $px   = if ($xVal -gt 0) { $xVal } else { $defX }
            $py   = if ($yVal -gt 0) { $yVal } else { $defY }

            [void]$list.Add(@{
                Name         = [string]$props['Name']
                IP           = [string]$props['IP']
                MAC          = [string]$props['MAC']
                X            = $px
                Y            = $py
                Online       = $false
                CurrentUser  = ''
                LastBootTime = $null
                Uptime       = ''
            })
            $idx++
        }

        Write-Log "PC一覧読み込み完了: $($list.Count) 台"
        # カンマ演算子でラップして返す: ArrayList をそのまま return すると
        # PowerShell のパイプライン展開で要素が1つずつ流れ、
        # 要素数が1件だった場合に呼び出し元で配列ではなく単一オブジェクトとして
        # 代入されてしまうことがあるため、必ず配列として返す
        return ,$list
    }
    catch {
        Write-Log "pc_list.json の読み込みに失敗: $_" -Level ERROR
        [System.Windows.Forms.MessageBox]::Show(
            "pc_list.json の読み込みに失敗しました。`nJSON形式を確認してください。`n`n$_",
            "設定ファイルエラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        exit 1
    }
}

# =====================================================================
# JSONへ座標を保存（レイアウト編集後）
# =====================================================================
function Save-PcListLayout {
    <#
    .SYNOPSIS
        各ボタンの現在位置を pc_list.json へ書き戻す。
        座標重複チェックを行い、重複時は警告を表示する（保存は続行）。
    #>
    try {
        # 座標重複チェック
        $posMap = @{}
        $dupList = @()
        foreach ($btn in $Script:SeatButtons) {
            $key = "$($btn.Location.X),$($btn.Location.Y)"
            if ($posMap.ContainsKey($key)) {
                $dupList += "$($btn.Tag.Name) と $($posMap[$key])"
            } else {
                $posMap[$key] = $btn.Tag.Name
            }
        }
        if (@($dupList).Count -gt 0) {
            [System.Windows.Forms.MessageBox]::Show(
                "座標が重複しているPCがあります:`n" + ($dupList -join "`n") + "`n`n保存は続行しますが、レイアウトを確認してください。",
                "座標重複の警告",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        }

        # JSON 構築（ランタイム状態プロパティは除外）
        $saveList = @($Script:SeatButtons | ForEach-Object {
            @{
                Name = $_.Tag.Name
                IP   = $_.Tag.IP
                MAC  = $_.Tag.MAC
                X    = $_.Location.X
                Y    = $_.Location.Y
            }
        })

        $tmpPath = $Script:PcListPath + ".tmp"
        $saveList | ConvertTo-Json -Depth 3 | Out-File -FilePath $tmpPath -Encoding UTF8
        Move-Item -Path $tmpPath -Destination $Script:PcListPath -Force
        Write-Log "レイアウトを保存: $Script:PcListPath"
    }
    catch {
        Write-Log "レイアウト保存に失敗: $_" -Level ERROR
        [System.Windows.Forms.MessageBox]::Show(
            "レイアウトの保存に失敗しました。`n$_",
            "保存エラー",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    }
}


# =====================================================================
# PC詳細情報ダイアログ
# =====================================================================
function New-DetailRow {
    <#
    .SYNOPSIS
        詳細ダイアログ用の「ラベル : 値」ペアを Panel に追加するヘルパー。
        Y座標を [ref] で受け取りラベル1行分だけインクリメントして返す。
    #>
    param(
        [System.Windows.Forms.Panel]$Panel,
        [string]$LabelText,
        [string]$ValueText,
        [ref]$Y,
        [System.Drawing.Color]$ValueColor = [System.Drawing.Color]::Black
    )
    $lbl           = New-Object System.Windows.Forms.Label
    $lbl.Text      = $LabelText
    $lbl.Location  = New-Object System.Drawing.Point(10, $Y.Value)
    $lbl.Size      = New-Object System.Drawing.Size(140, 20)
    $lbl.Font      = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    $lbl.ForeColor = [System.Drawing.Color]::FromArgb(80, 80, 80)
    $Panel.Controls.Add($lbl)

    $val           = New-Object System.Windows.Forms.Label
    $val.Text      = $ValueText
    $val.Location  = New-Object System.Drawing.Point(155, $Y.Value)
    $val.Size      = New-Object System.Drawing.Size(340, 20)
    $val.Font      = New-Object System.Drawing.Font("Segoe UI", 8)
    $val.ForeColor = $ValueColor
    $Panel.Controls.Add($val)

    $Y.Value += 24
    return $val   # 呼び出し元が後から Text を更新できるよう参照を返す
}

function Show-PCDetailDialog {
    <#
    .SYNOPSIS
        指定PCの詳細情報をダイアログで表示する。
        情報取得は Runspace で非同期実行するため UIがブロックされない。
        [更新] ボタンで再取得可能。
        [プロセス一覧] ボタンで Show-ProcessListDialog を呼ぶ。
        ダブルクリック / 右クリックメニューの「詳細情報」から起動される。
    #>
    param([hashtable]$Pc)

    Write-Log "[PCDetail] ダイアログ表示: $($Pc.Name)"

    # ------------------------------------------------------------------
    # ダイアログフォーム
    # ------------------------------------------------------------------
    $dlg                  = New-Object System.Windows.Forms.Form
    $dlg.Text             = "PC詳細情報 - $($Pc.Name)"
    $dlg.Size             = New-Object System.Drawing.Size(560, 660)
    $dlg.StartPosition    = "CenterParent"
    $dlg.FormBorderStyle  = "FixedDialog"
    $dlg.MaximizeBox      = $false
    $dlg.MinimizeBox      = $false
    $dlg.BackColor        = [System.Drawing.Color]::FromArgb(248, 249, 250)

    # --- タイトルパネル ---
    $titlePanel           = New-Object System.Windows.Forms.Panel
    $titlePanel.Location  = New-Object System.Drawing.Point(0, 0)
    $titlePanel.Size      = New-Object System.Drawing.Size(560, 50)
    $titlePanel.BackColor = [System.Drawing.Color]::FromArgb(50, 50, 60)
    $dlg.Controls.Add($titlePanel)

    $titleLbl             = New-Object System.Windows.Forms.Label
    $titleLbl.Text        = "$($Pc.Name)  ($($Pc.IP))"
    $titleLbl.Location    = New-Object System.Drawing.Point(12, 12)
    $titleLbl.Size        = New-Object System.Drawing.Size(400, 26)
    $titleLbl.Font        = New-Object System.Drawing.Font("Segoe UI", 12, [System.Drawing.FontStyle]::Bold)
    $titleLbl.ForeColor   = [System.Drawing.Color]::White
    $titlePanel.Controls.Add($titleLbl)

    # --- 情報表示パネル（スクロール対応）---
    $infoPanel            = New-Object System.Windows.Forms.Panel
    $infoPanel.Location   = New-Object System.Drawing.Point(10, 58)
    $infoPanel.Size       = New-Object System.Drawing.Size(524, 450)
    $infoPanel.AutoScroll = $true
    $infoPanel.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $infoPanel.BackColor  = [System.Drawing.Color]::White
    $dlg.Controls.Add($infoPanel)

    # セクション区切りラベル生成ヘルパー
    $addSection = {
        param([string]$Title, [ref]$Y)
        $sep           = New-Object System.Windows.Forms.Label
        $sep.Text      = $Title
        $sep.Location  = New-Object System.Drawing.Point(8, ($Y.Value + 4))
        $sep.Size      = New-Object System.Drawing.Size(490, 18)
        $sep.Font      = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
        $sep.ForeColor = [System.Drawing.Color]::SteelBlue
        $infoPanel.Controls.Add($sep)
        $Y.Value += 26
    }

    $y = [ref]8

    # --- 基本情報セクション ---
    & $addSection "-- 基本情報" $y
    $vName = New-DetailRow -Panel $infoPanel -LabelText "PC名"        -ValueText $Pc.Name      -Y $y
    $vIp   = New-DetailRow -Panel $infoPanel -LabelText "IPアドレス"  -ValueText $Pc.IP        -Y $y
    $vMac  = New-DetailRow -Panel $infoPanel -LabelText "MACアドレス" -ValueText $Pc.MAC       -Y $y

    # --- ユーザーセクション ---
    & $addSection "-- ユーザー" $y
    $vUser = New-DetailRow -Panel $infoPanel -LabelText "ログインユーザー" -ValueText "取得中..." -Y $y

    # --- システムセクション ---
    & $addSection "-- システム" $y
    $vOs    = New-DetailRow -Panel $infoPanel -LabelText "Windowsエディション" -ValueText "取得中..." -Y $y
    $vVer   = New-DetailRow -Panel $infoPanel -LabelText "バージョン"          -ValueText "取得中..." -Y $y
    $vBuild = New-DetailRow -Panel $infoPanel -LabelText "ビルド番号"           -ValueText "取得中..." -Y $y
    $vCpu   = New-DetailRow -Panel $infoPanel -LabelText "CPU"                  -ValueText "取得中..." -Y $y
    $vMem   = New-DetailRow -Panel $infoPanel -LabelText "物理メモリ"           -ValueText "取得中..." -Y $y

    # --- リソースセクション ---
    & $addSection "-- リソース" $y
    $vCpuPct  = New-DetailRow -Panel $infoPanel -LabelText "CPU使用率"      -ValueText "取得中..." -Y $y
    $vMemPct  = New-DetailRow -Panel $infoPanel -LabelText "メモリ使用率"   -ValueText "取得中..." -Y $y
    $vDiskPct = New-DetailRow -Panel $infoPanel -LabelText "Cドライブ使用率" -ValueText "取得中..." -Y $y
    $vPing    = New-DetailRow -Panel $infoPanel -LabelText "Ping"            -ValueText "取得中..." -Y $y

    # --- 稼働情報セクション ---
    & $addSection "-- 稼働情報" $y
    $vBoot   = New-DetailRow -Panel $infoPanel -LabelText "最終起動時刻" -ValueText "取得中..." -Y $y
    $vUptime = New-DetailRow -Panel $infoPanel -LabelText "稼働時間"     -ValueText "取得中..." -Y $y

    # --- ステータスラベル（infoPanel 直下、ボタンパネルとは別行）---
    $statusLbl           = New-Object System.Windows.Forms.Label
    $statusLbl.Text      = "取得中..."
    $statusLbl.Location  = New-Object System.Drawing.Point(10, 514)
    $statusLbl.Size      = New-Object System.Drawing.Size(534, 20)
    $statusLbl.Font      = New-Object System.Drawing.Font("Segoe UI", 8)
    $statusLbl.ForeColor = [System.Drawing.Color]::Gray
    $dlg.Controls.Add($statusLbl)

    # --- ボタン専用パネル（ステータスラベルの下、ダイアログ最下部）---
    # ボタン群をパネルに収めることで重なり・幅不足を解消する
    $btnPanel            = New-Object System.Windows.Forms.Panel
    $btnPanel.Location   = New-Object System.Drawing.Point(0, 540)
    $btnPanel.Size       = New-Object System.Drawing.Size(560, 52)
    $btnPanel.BackColor  = [System.Drawing.Color]::FromArgb(50, 50, 60)
    $dlg.Controls.Add($btnPanel)

    # ボタン配置: 左から [更新] [プロセス一覧]、右端に [閉じる]
    $btnRefresh          = New-Object System.Windows.Forms.Button
    $btnRefresh.Text     = "[更新]"
    $btnRefresh.Location = New-Object System.Drawing.Point(10, 10)
    $btnRefresh.Size     = New-Object System.Drawing.Size(90, 30)
    $btnRefresh.Font     = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    $btnRefresh.BackColor = [System.Drawing.Color]::SteelBlue
    $btnRefresh.ForeColor = [System.Drawing.Color]::White
    $btnRefresh.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnRefresh.FlatAppearance.BorderSize = 0
    $btnPanel.Controls.Add($btnRefresh)

    $btnProc             = New-Object System.Windows.Forms.Button
    $btnProc.Text        = "[プロセス一覧]"
    $btnProc.Location    = New-Object System.Drawing.Point(108, 10)
    $btnProc.Size        = New-Object System.Drawing.Size(120, 30)
    $btnProc.Font        = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    $btnProc.BackColor   = [System.Drawing.Color]::FromArgb(80, 80, 90)
    $btnProc.ForeColor   = [System.Drawing.Color]::White
    $btnProc.FlatStyle   = [System.Windows.Forms.FlatStyle]::Flat
    $btnProc.FlatAppearance.BorderSize = 0
    $btnPanel.Controls.Add($btnProc)

    $btnClose            = New-Object System.Windows.Forms.Button
    $btnClose.Text       = "[閉じる]"
    $btnClose.Location   = New-Object System.Drawing.Point(450, 10)
    $btnClose.Size       = New-Object System.Drawing.Size(90, 30)
    $btnClose.Font       = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    $btnClose.BackColor  = [System.Drawing.Color]::FromArgb(80, 80, 90)
    $btnClose.ForeColor  = [System.Drawing.Color]::White
    $btnClose.FlatStyle  = [System.Windows.Forms.FlatStyle]::Flat
    $btnClose.FlatAppearance.BorderSize = 0
    $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $btnPanel.Controls.Add($btnClose)
    $dlg.CancelButton    = $btnClose

    # ------------------------------------------------------------------
    # 情報をダイアログ上の値ラベルに反映するヘルパー
    # パーセントに応じて色分け: 0-59=緑 60-79=橙 80+=赤
    # ------------------------------------------------------------------
    $pctColor = {
        param([int]$Pct)
        if ($Pct -ge 80) { return [System.Drawing.Color]::Crimson }
        if ($Pct -ge 60) { return [System.Drawing.Color]::DarkOrange }
        return [System.Drawing.Color]::SeaGreen
    }

    # GetNewClosure() で $vUser,$vOs 等の関数ローカル変数への参照を固定する
    $applyInfo = {
        param($info)
        if ($null -eq $info) {
            $statusLbl.Text      = "情報の取得に失敗しました。ログを確認してください。"
            $statusLbl.ForeColor = [System.Drawing.Color]::Crimson
            return
        }

        $vUser.Text   = if ($info.CurrentUser)   { $info.CurrentUser }   else { "未ログイン" }
        $vOs.Text     = if ($info.OsCaption)      { $info.OsCaption }    else { "取得失敗" }
        $vVer.Text    = if ($info.OsVersion)      { $info.OsVersion }    else { "取得失敗" }
        $vBuild.Text  = if ($info.OsBuild)        { $info.OsBuild }      else { "取得失敗" }
        $vCpu.Text    = if ($info.CpuName)        { $info.CpuName }      else { "取得失敗" }
        $vMem.Text    = if ($info.TotalMemoryGB -ne "取得失敗") { "$($info.TotalMemoryGB) GB" } else { "取得失敗" }

        if ($info.PingMs -ge 0) {
            $vPing.Text      = "$($info.PingMs) ms"
            $vPing.ForeColor = & $pctColor ([Math]::Min(100, $info.PingMs))
        } else {
            $vPing.Text      = "タイムアウト / オフライン"
            $vPing.ForeColor = [System.Drawing.Color]::Crimson
        }

        if ($info.CpuUsagePct -ge 0) {
            $vCpuPct.Text      = "$($info.CpuUsagePct) %"
            $vCpuPct.ForeColor = & $pctColor $info.CpuUsagePct
        } else { $vCpuPct.Text = "取得失敗" }

        if ($info.MemUsagePct -ge 0) {
            $vMemPct.Text      = "$($info.MemUsagePct) %"
            $vMemPct.ForeColor = & $pctColor $info.MemUsagePct
        } else { $vMemPct.Text = "取得失敗" }

        if ($info.DiskUsagePct -ge 0) {
            $vDiskPct.Text      = "$($info.DiskUsagePct) %"
            $vDiskPct.ForeColor = & $pctColor $info.DiskUsagePct
        } else { $vDiskPct.Text = "取得失敗" }

        $vBoot.Text   = if ($null -ne $info.LastBootTime) {
            $info.LastBootTime.ToString("yyyy-MM-dd HH:mm:ss")
        } else { "取得失敗" }
        $vUptime.Text = if ($info.Uptime) { $info.Uptime } else { "取得失敗" }

        $statusLbl.Text      = "最終取得: $(Get-Date -Format 'HH:mm:ss')"
        $statusLbl.ForeColor = [System.Drawing.Color]::Gray
    }.GetNewClosure()

    # ------------------------------------------------------------------
    # 情報取得処理（Runspace 非同期）
    # ------------------------------------------------------------------
    $capturedPc       = $Pc
    $capturedApply    = $applyInfo
    $capturedStatus   = $statusLbl
    $capturedRefresh  = $btnRefresh

    $doFetch = {
        $capturedRefresh.Enabled = $false
        $capturedStatus.Text     = "取得中..."
        $capturedStatus.ForeColor = [System.Drawing.Color]::Gray

        $workArgs = @{
            Name       = $capturedPc.Name
            IP         = $capturedPc.IP
            MAC        = $capturedPc.MAC
            TimeoutSec = $Script:CONST.INFO_TIMEOUT_SEC
        }

        Start-AsyncWork -TagName "PCDetail" `
            -WorkScript (Get-PCSystemInfo) `
            -WorkArgs $workArgs `
            -OnComplete {
                param($result)
                # $result が null の場合でも $capturedApply 内で null チェックするが
                # 明示的に渡して確実に失敗メッセージを表示させる
                & $capturedApply $result
                $capturedRefresh.Enabled = $true
            }.GetNewClosure() `
            -OnError {
                param($err)
                $capturedStatus.Text      = "取得エラー: $err"
                $capturedStatus.ForeColor = [System.Drawing.Color]::Crimson
                $capturedRefresh.Enabled  = $true
            }.GetNewClosure()
    }.GetNewClosure()

    # --- [更新] ボタン ---
    $btnRefresh.Add_Click({ & $doFetch }.GetNewClosure())

    # --- [プロセス一覧] ボタン ---
    $capturedDlg = $dlg
    $btnProc.Add_Click({
        Show-ProcessListDialog -Pc $capturedPc -Owner $capturedDlg
    }.GetNewClosure())

    # --- 初回取得 ---
    & $doFetch

    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
    Write-Log "[PCDetail] ダイアログ終了: $($Pc.Name)"
}

# =====================================================================
# プロセス一覧ダイアログ
# =====================================================================
function Show-ProcessListDialog {
    <#
    .SYNOPSIS
        指定PCのプロセス一覧を DataGridView で表示するダイアログ。
        取得は Runspace で非同期実行。
        ソート: 列ヘッダークリックで Name/CPU/MEM 順に並び替え。
        プロセス終了: 選択行で [終了] / [強制終了] ボタンを押す。
        終了前に確認ダイアログを表示する。
        PC詳細ダイアログの [プロセス一覧] ボタン、または
        座席ボタン右クリックメニューの「プロセス一覧」から起動される。
    #>
    param(
        [hashtable]$Pc,
        [System.Windows.Forms.Form]$Owner = $null
    )

    Write-Log "[ProcessList] ダイアログ表示: $($Pc.Name)"

    $dlg                  = New-Object System.Windows.Forms.Form
    $dlg.Text             = "プロセス一覧 - $($Pc.Name) ($($Pc.IP))"
    $dlg.Size             = New-Object System.Drawing.Size(680, 560)
    $dlg.StartPosition    = "CenterParent"
    $dlg.FormBorderStyle  = "Sizable"
    $dlg.MinimumSize      = New-Object System.Drawing.Size(500, 400)
    $dlg.BackColor        = [System.Drawing.Color]::FromArgb(248, 249, 250)
    if ($Owner) { $dlg.Owner = $Owner }

    # --- ツールバーパネル ---
    $toolPanel           = New-Object System.Windows.Forms.Panel
    $toolPanel.Dock      = [System.Windows.Forms.DockStyle]::Top
    $toolPanel.Height    = 44
    $toolPanel.BackColor = [System.Drawing.Color]::FromArgb(50, 50, 60)
    $dlg.Controls.Add($toolPanel)

    $mkBtn = {
        param([string]$Text, [int]$X, [int]$W, [System.Drawing.Color]$Bg)
        $b              = New-Object System.Windows.Forms.Button
        $b.Text         = $Text
        $b.Location     = New-Object System.Drawing.Point($X, 6)
        $b.Size         = New-Object System.Drawing.Size($W, 30)
        $b.Font         = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
        $b.BackColor    = $Bg
        $b.ForeColor    = [System.Drawing.Color]::White
        $b.FlatStyle    = [System.Windows.Forms.FlatStyle]::Flat
        $b.FlatAppearance.BorderSize = 0
        $toolPanel.Controls.Add($b)
        return $b
    }

    $btnUpdate  = & $mkBtn "[更新]"   10  80 ([System.Drawing.Color]::SteelBlue)
    $btnKill    = & $mkBtn "[終了]"   98  80 ([System.Drawing.Color]::DarkOrange)
    $btnForce   = & $mkBtn "[強制終了]" 186 100 ([System.Drawing.Color]::Crimson)
    $btnKill.Enabled  = $false
    $btnForce.Enabled = $false

    $statusLbl           = New-Object System.Windows.Forms.Label
    $statusLbl.Text      = "取得中..."
    $statusLbl.Location  = New-Object System.Drawing.Point(294, 12)
    $statusLbl.Size      = New-Object System.Drawing.Size(360, 20)
    $statusLbl.Font      = New-Object System.Drawing.Font("Segoe UI", 8)
    $statusLbl.ForeColor = [System.Drawing.Color]::Silver
    $toolPanel.Controls.Add($statusLbl)

    # --- DataGridView ---
    $dgv                         = New-Object System.Windows.Forms.DataGridView
    $dgv.Dock                    = [System.Windows.Forms.DockStyle]::Fill
    $dgv.ReadOnly                = $true
    $dgv.AllowUserToAddRows      = $false
    $dgv.AllowUserToDeleteRows   = $false
    $dgv.MultiSelect             = $false
    $dgv.SelectionMode           = [System.Windows.Forms.DataGridViewSelectionMode]::FullRowSelect
    $dgv.BackgroundColor         = [System.Drawing.Color]::White
    $dgv.BorderStyle             = [System.Windows.Forms.BorderStyle]::None
    $dgv.RowHeadersVisible       = $false
    $dgv.AutoSizeColumnsMode     = [System.Windows.Forms.DataGridViewAutoSizeColumnsMode]::Fill
    $dgv.Font                    = New-Object System.Drawing.Font("Segoe UI", 8)
    $dgv.ColumnHeadersDefaultCellStyle.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    $dgv.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)
    $dlg.Controls.Add($dgv)

    # 列定義
    $cols = @(
        @{ Name="ProcName"; Header="プロセス名"; FillW=40 },
        @{ Name="PID";      Header="PID";        FillW=15 },
        @{ Name="CpuPct";   Header="CPU %";      FillW=15 },
        @{ Name="MemMB";    Header="MEM (MB)";   FillW=20 }
    )
    foreach ($col in $cols) {
        $c              = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $c.Name         = $col.Name
        $c.HeaderText   = $col.Header
        $c.FillWeight   = $col.FillW
        $c.SortMode     = [System.Windows.Forms.DataGridViewColumnSortMode]::Programmatic
        [void]$dgv.Columns.Add($c)
    }

    # -- ソート管理 --
    $Script:ProcSortCol = "ProcName"
    $Script:ProcSortAsc = $true
    $Script:ProcData    = @()

    $refreshGrid = {
        $dgv.Rows.Clear()
        $sorted = if ($Script:ProcSortAsc) {
            $Script:ProcData | Sort-Object { $_[$Script:ProcSortCol] }
        } else {
            $Script:ProcData | Sort-Object { $_[$Script:ProcSortCol] } -Descending
        }
        foreach ($p in $sorted) {
            $cpu = if ($p.CpuPct -ge 0) { "$($p.CpuPct)" } else { "-" }
            [void]$dgv.Rows.Add($p.Name, $p.PID, $cpu, $p.MemMB)
        }
        $btnKill.Enabled  = $false
        $btnForce.Enabled = $false
    }.GetNewClosure()

    $dgv.Add_ColumnHeaderMouseClick({
        param($s, $e)
        $colName = $dgv.Columns[$e.ColumnIndex].Name
        if ($Script:ProcSortCol -eq $colName) {
            $Script:ProcSortAsc = -not $Script:ProcSortAsc
        } else {
            $Script:ProcSortCol = $colName
            $Script:ProcSortAsc = $true
        }
        & $refreshGrid
    }.GetNewClosure())

    $dgv.Add_SelectionChanged({
        $sel = $dgv.SelectedRows.Count -gt 0
        $btnKill.Enabled  = $sel
        $btnForce.Enabled = $sel
    }.GetNewClosure())

    # ------------------------------------------------------------------
    # プロセス一覧取得
    # ------------------------------------------------------------------
    $capturedPc      = $Pc
    $capturedStatus  = $statusLbl
    $capturedRefresh = $refreshGrid
    $capturedUpdate  = $btnUpdate

    $doFetch = {
        $capturedUpdate.Enabled  = $false
        $capturedStatus.Text     = "取得中..."
        $capturedStatus.ForeColor = [System.Drawing.Color]::Silver

        $workArgs = @{
            Name       = $capturedPc.Name
            IP         = $capturedPc.IP
            TimeoutSec = $Script:CONST.INFO_TIMEOUT_SEC
        }

        Start-AsyncWork -TagName "ProcessList" `
            -WorkScript (Get-PCProcesses) `
            -WorkArgs $workArgs `
            -OnComplete {
                param($result)
                # $result が null（オフライン等でRunspaceが空を返した）場合は
                # .Success アクセスで例外になるため null チェックを先に行う
                if ($null -eq $result) {
                    $capturedStatus.Text      = "取得失敗: 結果が空です（オフラインの可能性）"
                    $capturedStatus.ForeColor = [System.Drawing.Color]::Tomato
                    $capturedUpdate.Enabled   = $true
                    return
                }
                if ($result.Success) {
                    $Script:ProcData      = $result.Processes
                    & $capturedRefresh
                    $capturedStatus.Text      = "$($result.Processes.Count) 件 | 最終取得: $(Get-Date -Format 'HH:mm:ss')"
                    $capturedStatus.ForeColor = [System.Drawing.Color]::Silver
                } else {
                    $capturedStatus.Text      = "取得失敗: $($result.ErrorMsg)"
                    $capturedStatus.ForeColor = [System.Drawing.Color]::Tomato
                }
                $capturedUpdate.Enabled = $true
            }.GetNewClosure() `
            -OnError {
                param($err)
                $capturedStatus.Text      = "取得エラー: $err"
                $capturedStatus.ForeColor = [System.Drawing.Color]::Tomato
                $capturedUpdate.Enabled   = $true
            }.GetNewClosure()
    }.GetNewClosure()

    $btnUpdate.Add_Click({ & $doFetch }.GetNewClosure())

    # ------------------------------------------------------------------
    # プロセス終了処理（終了 / 強制終了 共通）
    # ------------------------------------------------------------------
    $killProc = {
        param([bool]$Force)
        if ($dgv.SelectedRows.Count -eq 0) { return }

        $row      = $dgv.SelectedRows[0]
        $pid      = [int]$row.Cells["PID"].Value
        $procName = [string]$row.Cells["ProcName"].Value
        $label    = if ($Force) { "強制終了" } else { "終了" }

        $ans = [System.Windows.Forms.MessageBox]::Show(
            "以下のプロセスを${label}しますか?`n`nPC    : $($capturedPc.Name)`nプロセス: $procName`nPID   : $pid",
            "プロセス${label}の確認",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }

        $btnKill.Enabled      = $false
        $btnForce.Enabled     = $false
        $capturedStatus.Text  = "$procName (PID=$pid) を${label}中..."

        $workArgs = @{
            Name       = $capturedPc.Name
            IP         = $capturedPc.IP
            ProcId     = $pid
            ProcName   = $procName
            Force      = $Force
            TimeoutSec = $Script:CONST.INFO_TIMEOUT_SEC
        }

        $capturedKillStatus = $capturedStatus
        $capturedKillFetch  = $doFetch
        $capturedKill       = $btnKill
        $capturedForce      = $btnForce

        Start-AsyncWork -TagName "ProcessKill" `
            -WorkScript (Stop-PCProcess) `
            -WorkArgs $workArgs `
            -OnComplete {
                param($result)
                if ($result.Success) {
                    $capturedKillStatus.Text      = "$($result.ProcName) (PID=$($result.ProcId)) を終了しました"
                    $capturedKillStatus.ForeColor = [System.Drawing.Color]::SeaGreen
                    # 終了後に一覧を自動更新
                    & $capturedKillFetch
                } else {
                    $capturedKillStatus.Text      = "終了失敗: $($result.ErrorMsg)"
                    $capturedKillStatus.ForeColor = [System.Drawing.Color]::Tomato
                    $capturedKill.Enabled         = $true
                    $capturedForce.Enabled        = $true
                }
            }.GetNewClosure() `
            -OnError {
                param($err)
                $capturedKillStatus.Text      = "終了エラー: $err"
                $capturedKillStatus.ForeColor = [System.Drawing.Color]::Tomato
                $capturedKill.Enabled         = $true
                $capturedForce.Enabled        = $true
            }.GetNewClosure()
    }.GetNewClosure()

    $btnKill.Add_Click({  & $killProc $false }.GetNewClosure())
    $btnForce.Add_Click({ & $killProc $true  }.GetNewClosure())

    # 初回取得
    & $doFetch

    [void]$dlg.ShowDialog()
    $dgv.Dispose()
    $dlg.Dispose()
    Write-Log "[ProcessList] ダイアログ終了: $($Pc.Name)"
}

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
    $icon   = if ($Selected) { "[*]" } elseif ($Online) { "[ ]" } else { "[X]" }
    $sel    = if ($Selected) { "[選択中]`n" } else { "" }
    $name   = if ($pc.Name) { $pc.Name } else { "?" }
    $ip     = if ($pc.IP)   { $pc.IP }   else { "?" }
    $user   = if ($pc.CurrentUser -and $pc.CurrentUser -ne "") { "`n$($pc.CurrentUser)" } else { "" }
    return "$icon $sel$name`n$ip$user"
}

# =====================================================================
# ToolTip テキスト生成（PC詳細情報）
# =====================================================================
function Get-SeatTooltip {
    param([System.Windows.Forms.Button]$Button)
    $pc     = $Button.Tag
    $status = if ($pc.Online) { "Online" } else { "Offline" }
    $user   = if ($pc.CurrentUser -and $pc.CurrentUser -ne "") { $pc.CurrentUser } else { "未ログイン" }
    $boot   = if ($null -ne $pc.LastBootTime) { $pc.LastBootTime.ToString("yyyy-MM-dd HH:mm:ss") } else { "不明" }
    $uptime = if ($pc.Uptime -and $pc.Uptime -ne "") { $pc.Uptime } else { "-" }
    return @"
$($pc.Name)
IP      : $($pc.IP)
状態    : $status
ユーザー: $user
起動日時: $boot
稼働時間: $uptime
"@
}

# =====================================================================
# 座席ボタン状態リセット
# =====================================================================
function Reset-SeatButton {
    <#
    .SYNOPSIS
        座席ボタンの色・テキストを「未選択」状態に戻す。
        オンライン判定は必ず Tag.Online（実データ）から取得する。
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
# Ping + PC情報取得（Runspace内から UI を更新）
# =====================================================================
function Update-PingStatus {
    <#
    .SYNOPSIS
        全PCの Ping / ユーザー情報取得を Runspace 上で非同期実行する。
        メインUIスレッドは一切ブロックしない。
        台数分の Ping を並列実行するため、到達不可なPCが多くても
        待ち時間は最大1台分のタイムアウト程度で済む（直列待ちにならない）。
    .PARAMETER OnFinished
        Ping完了後（UIスレッド上）に呼ばれる任意のコールバック。
        ステータスバー更新など、結果反映後に行いたい処理を渡す。
    #>
    param(
        [System.Windows.Forms.Button[]]$SeatButtons,
        [scriptblock]$OnFinished = $null
    )

    if ($Script:PingRunning) { return }
    $Script:PingRunning = $true

    # ボタンは Runspace に渡せないため IP/Name のみのスナップショットを作る
    $targets = @($SeatButtons | ForEach-Object {
        @{ Name = $_.Tag.Name; IP = $_.Tag.IP }
    })

    $workArgs = @{
        Targets      = $targets
        PingTimeout  = $Script:CONST.PING_TIMEOUT
        InfoTimeout  = $Script:CONST.INFO_TIMEOUT_SEC
    }

    # ------------------------------------------------------------------
    # Runspace 内で実行するスクリプトブロック
    # 各PCへの Ping を SendPingAsync で並列発行し、Task.WhenAll で待ち合わせる。
    # 直列実行（1台ずつ Send -> 待機）と異なり、到達不可なPCが大量にあっても
    # 全体の待ち時間は「最も遅い1台分のタイムアウト」で済む。
    # ------------------------------------------------------------------
    $rsScript = {
        param($WorkArgs, $LogPath)

        $Targets     = $WorkArgs.Targets
        $PingTimeout = $WorkArgs.PingTimeout
        $InfoTimeout = $WorkArgs.InfoTimeout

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
                Write-RsLog "Ping発行失敗 $($pc.IP): $_" "ERROR"
            }
        }

        try {
            $allTasks = @($taskByIp.Values)
            if ($allTasks.Count -gt 0) {
                [System.Threading.Tasks.Task]::WaitAll($allTasks, $PingTimeout + 2000) | Out-Null
            }
        } catch {
            Write-RsLog "Ping待機中に例外: $_" "ERROR"
        }

        # --- 結果集計 + オンラインPCのみ CIM 情報取得（順次・タイムアウト付き）---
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

            $userName = ""
            $bootTime = $null
            $uptime   = ""

            if ($online) {
                try {
                    $cimOpt = New-CimSessionOption -Protocol Wsman
                    $cimSes = New-CimSession -ComputerName $pc.IP `
                        -SessionOption $cimOpt `
                        -OperationTimeoutSec $InfoTimeout `
                        -ErrorAction Stop

                    $cs = Get-CimInstance -CimSession $cimSes -ClassName Win32_ComputerSystem `
                          -Property UserName -ErrorAction SilentlyContinue
                    $userName = if ($cs -and $cs.UserName) { $cs.UserName } else { "未ログイン" }

                    $os = Get-CimInstance -CimSession $cimSes -ClassName Win32_OperatingSystem `
                          -Property LastBootUpTime -ErrorAction SilentlyContinue
                    if ($os -and $os.LastBootUpTime) {
                        $bootTime = $os.LastBootUpTime
                        $span = [datetime]::Now - $os.LastBootUpTime
                        $uptime = if ($span.Days -gt 0) {
                            "$($span.Days)日$($span.Hours)時間$($span.Minutes)分"
                        } else {
                            "$($span.Hours)時間$($span.Minutes)分"
                        }
                    }
                    Remove-CimSession -CimSession $cimSes -ErrorAction SilentlyContinue
                }
                catch {
                    $userName = "取得失敗"
                }
            }

            $results[$pc.IP] = @{
                Online       = $online
                CurrentUser  = $userName
                LastBootTime = $bootTime
                Uptime       = $uptime
            }
        }

        # Ping オブジェクト解放
        foreach ($p in $pingObjs.Values) { try { $p.Dispose() } catch {} }

        return $results
    }

    # ------------------------------------------------------------------
    # Runspace 起動（既存 Start-AsyncAction と同じパターンだが
    # 完了時コールバックは PingRunning フラグの解除のみ担当する専用実装）
    # ------------------------------------------------------------------
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = "STA"
    $rs.ThreadOptions  = "ReuseThread"
    $rs.Open()

    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($rsScript)
    [void]$ps.AddArgument($workArgs)
    [void]$ps.AddArgument($Script:LogPath)

    $handle = $ps.BeginInvoke()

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
        if (-not $capturedHandle.IsCompleted) { return }
        $capturedWt.Stop()
        $capturedWt.Dispose()

        try {
            $resultArr = $capturedPs.EndInvoke($capturedHandle)
            $results   = $resultArr[0]

            foreach ($btn in $capturedButtons) {
                $pc = $btn.Tag
                if (-not $results.ContainsKey($pc.IP)) { continue }
                $info = $results[$pc.IP]

                $pc.Online       = $info.Online
                $pc.CurrentUser  = $info.CurrentUser
                $pc.LastBootTime = $info.LastBootTime
                $pc.Uptime       = $info.Uptime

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
            # （非同期処理のため、呼び出し直後の集計は古い値を表示してしまうバグの修正）
            if ($capturedOnFin) {
                try { & $capturedOnFin } catch { Write-Log "OnFinished コールバックエラー: $_" -Level ERROR }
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
# WOL パケット送信（Runspace内で直接実装）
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
# PC詳細情報 / プロセス一覧 取得・操作
# Runspace 内で実行するスクリプトブロックとして定義する。
# Runspace は新しいセッション空間のため、外部の関数（Write-Log 等）を
# そのまま呼び出せない。各スクリプトブロック内に Write-RsLog を都度定義する。
# =====================================================================

function Get-PCSystemInfo {
    <#
    .SYNOPSIS
        指定PCのシステム情報（CIM経由）を取得するスクリプトブロックを返す。
        Start-AsyncWork の WorkScript として使用する。
        取得項目: ユーザー / Windowsエディション・バージョン・ビルド /
                  CPU名・物理メモリ / CPU使用率・メモリ使用率・Cドライブ使用率 /
                  Ping応答時間 / 最終起動時刻・稼働時間
        取得失敗した項目は個別に「取得失敗」とし、他の項目取得は継続する。
    .OUTPUTS
        Runspace 内で実行するための [scriptblock]
    #>
    return {
        param($WorkArgs, $LogPath)

        function Write-RsLog {
            param([string]$Msg, [string]$Level = "INFO")
            $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
            try { Add-Content -Path $LogPath -Value "[$ts][$Level] $Msg" -Encoding UTF8 } catch {}
        }

        $pcName = $WorkArgs.Name
        $ip     = $WorkArgs.IP
        $mac    = $WorkArgs.MAC
        $timeoutSec = $WorkArgs.TimeoutSec

        $info = @{
            Name           = $pcName
            IP             = $ip
            MAC            = $mac
            PingMs         = -1
            CurrentUser    = "取得失敗"
            OsCaption      = "取得失敗"
            OsVersion      = "取得失敗"
            OsBuild        = "取得失敗"
            CpuName        = "取得失敗"
            TotalMemoryGB  = "取得失敗"
            CpuUsagePct    = -1
            MemUsagePct    = -1
            DiskUsagePct   = -1
            LastBootTime   = $null
            Uptime         = "取得失敗"
            FetchedAt      = Get-Date
        }

        # --- Ping応答時間 ---
        try {
            $ping  = New-Object System.Net.NetworkInformation.Ping
            $reply = $ping.Send($ip, 1000)
            if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                $info.PingMs = [int]$reply.RoundtripTime
            }
            $ping.Dispose()
        } catch {
            Write-RsLog "[PCInfo] $pcName Ping失敗: $_" "WARN"
        }

        if ($info.PingMs -lt 0) {
            # オフラインなら以降の CIM 取得は行わない
            Write-RsLog "[PCInfo] $pcName オフラインのため詳細情報取得をスキップ" "WARN"
            return $info
        }

        try {
            $cimOpt = New-CimSessionOption -Protocol Wsman
            $cimSes = New-CimSession -ComputerName $ip -SessionOption $cimOpt `
                -OperationTimeoutSec $timeoutSec -ErrorAction Stop

            # ユーザー
            try {
                $cs = Get-CimInstance -CimSession $cimSes -ClassName Win32_ComputerSystem -ErrorAction Stop
                $info.CurrentUser   = if ($cs.UserName) { $cs.UserName } else { "未ログイン" }
                $info.TotalMemoryGB = [Math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
            } catch { Write-RsLog "[PCInfo] $pcName Win32_ComputerSystem 取得失敗: $_" "ERROR" }

            # OS情報・起動時刻
            try {
                $os = Get-CimInstance -CimSession $cimSes -ClassName Win32_OperatingSystem -ErrorAction Stop
                $info.OsCaption = $os.Caption
                $info.OsVersion = $os.Version
                $info.OsBuild   = $os.BuildNumber
                if ($os.LastBootUpTime) {
                    $info.LastBootTime = $os.LastBootUpTime
                    $span = [datetime]::Now - $os.LastBootUpTime
                    $info.Uptime = if ($span.Days -gt 0) {
                        "$($span.Days)日$($span.Hours)時間$($span.Minutes)分"
                    } else {
                        "$($span.Hours)時間$($span.Minutes)分"
                    }
                }
                # メモリ使用率
                if ($os.TotalVisibleMemorySize -gt 0) {
                    $usedKb = $os.TotalVisibleMemorySize - $os.FreePhysicalMemory
                    $info.MemUsagePct = [Math]::Round(($usedKb / $os.TotalVisibleMemorySize) * 100, 0)
                }
            } catch { Write-RsLog "[PCInfo] $pcName Win32_OperatingSystem 取得失敗: $_" "ERROR" }

            # CPU名
            try {
                $cpu = Get-CimInstance -CimSession $cimSes -ClassName Win32_Processor -ErrorAction Stop |
                       Select-Object -First 1
                if ($cpu) { $info.CpuName = $cpu.Name }
            } catch { Write-RsLog "[PCInfo] $pcName Win32_Processor 取得失敗: $_" "ERROR" }

            # CPU使用率（LoadPercentage、瞬間値のため参考値）
            try {
                $cpuLoad = Get-CimInstance -CimSession $cimSes -ClassName Win32_Processor -ErrorAction Stop |
                           Select-Object -ExpandProperty LoadPercentage -ErrorAction Stop
                if ($cpuLoad) {
                    $info.CpuUsagePct = [int]($cpuLoad | Measure-Object -Average | Select-Object -ExpandProperty Average)
                }
            } catch { Write-RsLog "[PCInfo] $pcName CPU使用率取得失敗: $_" "ERROR" }

            # Cドライブ使用率
            try {
                $disk = Get-CimInstance -CimSession $cimSes -ClassName Win32_LogicalDisk `
                        -Filter "DeviceID='C:'" -ErrorAction Stop
                if ($disk -and $disk.Size -gt 0) {
                    $usedBytes = $disk.Size - $disk.FreeSpace
                    $info.DiskUsagePct = [Math]::Round(($usedBytes / $disk.Size) * 100, 0)
                }
            } catch { Write-RsLog "[PCInfo] $pcName Cドライブ情報取得失敗: $_" "ERROR" }

            Remove-CimSession -CimSession $cimSes -ErrorAction SilentlyContinue
        }
        catch {
            Write-RsLog "[PCInfo] $pcName CIMセッション確立失敗: $_" "ERROR"
        }

        return $info
    }
}

function Get-PCProcesses {
    <#
    .SYNOPSIS
        指定PCのプロセス一覧（CIM経由）を取得するスクリプトブロックを返す。
        Start-AsyncWork の WorkScript として使用する。
        CPU使用率は Win32_PerfFormattedData_PerfProc_Process から取得を試みる
        （取得できない環境では -1 のまま返す）。
    .OUTPUTS
        Runspace 内で実行するための [scriptblock]
    #>
    return {
        param($WorkArgs, $LogPath)

        function Write-RsLog {
            param([string]$Msg, [string]$Level = "INFO")
            $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
            try { Add-Content -Path $LogPath -Value "[$ts][$Level] $Msg" -Encoding UTF8 } catch {}
        }

        $pcName     = $WorkArgs.Name
        $ip         = $WorkArgs.IP
        $timeoutSec = $WorkArgs.TimeoutSec

        $result = @{
            Name      = $pcName
            IP        = $ip
            Processes = @()
            Success   = $false
            ErrorMsg  = ""
        }

        try {
            $cimOpt = New-CimSessionOption -Protocol Wsman
            $cimSes = New-CimSession -ComputerName $ip -SessionOption $cimOpt `
                -OperationTimeoutSec $timeoutSec -ErrorAction Stop

            # CPU使用率（取得できない場合は -1 のまま続行）
            $cpuMap = @{}
            try {
                $perf = Get-CimInstance -CimSession $cimSes `
                        -ClassName Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop
                foreach ($p in $perf) {
                    $cpuMap[$p.IDProcess] = $p.PercentProcessorTime
                }
            } catch {
                Write-RsLog "[ProcessList] $pcName CPU使用率データ取得失敗（プロセス一覧は継続）: $_" "WARN"
            }

            $procs = Get-CimInstance -CimSession $cimSes -ClassName Win32_Process -ErrorAction Stop
            $list  = New-Object System.Collections.ArrayList
            foreach ($p in $procs) {
                $cpuPct = if ($cpuMap.ContainsKey([uint32]$p.ProcessId)) { [int]$cpuMap[[uint32]$p.ProcessId] } else { -1 }
                $memMb  = if ($p.WorkingSetSize) { [Math]::Round($p.WorkingSetSize / 1MB, 1) } else { 0 }
                [void]$list.Add(@{
                    Name   = $p.Name
                    PID    = [int]$p.ProcessId
                    CpuPct = $cpuPct
                    MemMB  = $memMb
                })
            }
            $result.Processes = @($list)
            $result.Success    = $true

            Remove-CimSession -CimSession $cimSes -ErrorAction SilentlyContinue
            Write-RsLog "[ProcessList] $pcName プロセス一覧取得完了: $($list.Count) 件"
        }
        catch {
            $result.ErrorMsg = "$_"
            Write-RsLog "[ProcessList] $pcName 取得失敗: $_" "ERROR"
        }

        return $result
    }
}

function Stop-PCProcess {
    <#
    .SYNOPSIS
        指定PC上の指定PIDのプロセスを終了するスクリプトブロックを返す。
        Start-AsyncWork の WorkScript として使用する。
    .OUTPUTS
        Runspace 内で実行するための [scriptblock]
    #>
    return {
        param($WorkArgs, $LogPath)

        function Write-RsLog {
            param([string]$Msg, [string]$Level = "INFO")
            $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
            try { Add-Content -Path $LogPath -Value "[$ts][$Level] $Msg" -Encoding UTF8 } catch {}
        }

        $pcName     = $WorkArgs.Name
        $ip         = $WorkArgs.IP
        $procId     = $WorkArgs.ProcId
        $procName   = $WorkArgs.ProcName
        $force      = $WorkArgs.Force
        $timeoutSec = $WorkArgs.TimeoutSec

        $result = @{ Success = $false; ErrorMsg = ""; ProcId = $procId; ProcName = $procName }

        try {
            $cimOpt = New-CimSessionOption -Protocol Wsman
            $cimSes = New-CimSession -ComputerName $ip -SessionOption $cimOpt `
                -OperationTimeoutSec $timeoutSec -ErrorAction Stop

            $proc = Get-CimInstance -CimSession $cimSes -ClassName Win32_Process `
                    -Filter "ProcessId=$procId" -ErrorAction Stop
            if (-not $proc) {
                throw "プロセスID $procId は既に存在しません"
            }

            # Win32_Process.Terminate() は強制終了相当。
            # 通常終了/強制終了の区別は Windows 標準 CIM では明確に分離できないため、
            # Force=false でも Terminate() を使用するが、結果はログで区別する。
            $invokeResult = Invoke-CimMethod -InputObject $proc -MethodName Terminate -ErrorAction Stop
            if ($invokeResult.ReturnValue -eq 0) {
                $result.Success = $true
                $modeLabel = if ($force) { "強制終了" } else { "終了" }
                Write-RsLog "[ProcessKill] $pcName PID=$procId ($procName) を$modeLabel しました"
            } else {
                throw "Terminate ReturnValue=$($invokeResult.ReturnValue)"
            }

            Remove-CimSession -CimSession $cimSes -ErrorAction SilentlyContinue
        }
        catch {
            $result.ErrorMsg = "$_"
            Write-RsLog "[ProcessKill] $pcName PID=$procId ($procName) 終了失敗: $_" "ERROR"
        }

        return $result
    }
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
        座席アクション（WOL/Shutdown等）専用の副作用は Start-AsyncAction 側で行う。
    .PARAMETER WorkScript
        Runspace で実行するスクリプトブロック。
        param($WorkArgs, $LogPath) を受け取り、結果オブジェクトを return すること。
    .PARAMETER WorkArgs
        WorkScript に渡す引数（ハッシュテーブル推奨）。
    .PARAMETER OnComplete
        正常完了時に UIスレッドで呼ぶスクリプトブロック。param($Result) を受け取る。
    .PARAMETER OnError
        例外発生時に UIスレッドで呼ぶスクリプトブロック（任意）。param($ErrorRecord) を受け取る。
        省略時は Write-Log のみ行い、MessageBox 等は表示しない。
    .PARAMETER TagName
        ログ出力時に処理を識別するための任意ラベル（例: "PCInfo", "ProcessList"）。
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

    # GetNewClosure() で変数値を固定する（関数 return 後もタイマーから安全に参照するため）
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
        座席アクション（WOL/Shutdown/Restart/Message/SignOut/Lock）専用の非同期実行。
        Start-AsyncWork を内部利用し、完了時に座席アクション特有の副作用
        （ActionRunning解除・PingTimer再開・高頻度Pingモード突入・ステータス表示リセット）
        をあわせて行う。
    .PARAMETER WorkScript
        Runspace で実行するスクリプトブロック。
        param($Args, $LogPath) を受け取り @{...} を返すこと。
    .PARAMETER WorkArgs
        WorkScript に渡す引数（ハッシュテーブル推奨）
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

    Start-AsyncWork -TagName "SeatAction" -WorkScript $WorkScript -WorkArgs $WorkArgs `
        -OnComplete {
            param($Result)
            try {
                & $capturedCallback $Result @()
            } finally {
                $Script:ActionRunning = $false
                Enter-ActivePingMode
                $capturedPingTmr.Start()
                $Script:StatusLabel.Text = "準備完了"
            }
        }.GetNewClosure() `
        -OnError {
            param($ErrRecord)
            [System.Windows.Forms.MessageBox]::Show(
                "処理結果の取得に失敗しました。`n$ErrRecord",
                "内部エラー",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
            $Script:ActionRunning = $false
            Enter-ActivePingMode
            $capturedPingTmr.Start()
            $Script:StatusLabel.Text = "準備完了"
        }.GetNewClosure()
}

# =====================================================================
# 座席アクション共通（WOL / Shutdown / Restart / Message / SignOut / Lock）
# =====================================================================
function Invoke-SeatAction {
    param(
        [ValidateSet("WOL","Shutdown","Restart","Message","SignOut","Lock")]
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

    # SignOut は確認ダイアログ
    if ($Action -eq "SignOut") {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "選択されたPCのユーザーをサインアウトします。`n`n保存されていない作業は失われます。`n`n続行しますか？",
            "サインアウト確認",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }

    # PCスナップショット（Runspace に渡す: ランタイム状態は除外）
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
        Lock     = "PCロック"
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

        function Write-RsLog {
            param([string]$Msg, [string]$Level = "INFO")
            $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
            try { Add-Content -Path $LogPath -Value "[$ts][$Level] $Msg" -Encoding UTF8 } catch {}
        }

        $errors       = New-Object System.Collections.ArrayList
        $skipped      = New-Object System.Collections.ArrayList
        $successCount = 0

        foreach ($pc in $Targets) {

            # -------------------------------------------------------
            # WOL 以外: オフライン PC はスキップ
            # -------------------------------------------------------
            if ($Action -ne "WOL") {
                $pingOk = $false
                try {
                    $ping  = New-Object System.Net.NetworkInformation.Ping
                    $reply = $ping.Send($pc.IP, $PingTimeout)
                    $pingOk = ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
                    $ping.Dispose()
                } catch { $pingOk = $false }

                if (-not $pingOk) {
                    [void]$skipped.Add($pc.Name)
                    Write-RsLog "[$Action] $($pc.Name) ($($pc.IP)) オフラインのためスキップ" "WARN"
                    continue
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

                    # --- Message (msg.exe) ---
                    "Message" {
                        # msg.exe /server:IP * "メッセージ"
                        $argList = "/server:$($pc.IP) * `"$MsgText`""
                        $proc = Start-Process "msg.exe" -ArgumentList $argList `
                                    -WindowStyle Hidden -PassThru -Wait
                        if ($proc.ExitCode -ne 0) {
                            throw "msg.exe 終了コード $($proc.ExitCode)"
                        }
                        Write-RsLog "[Message] $($pc.Name) 送信: $MsgText"
                    }

                    # --- SignOut (query session + logoff) ---
                    "SignOut" {
                        # セッション一覧取得
                        $qOut = & query.exe session /server:$($pc.IP) 2>&1
                        # Active セッションの ID を抽出
                        $sessionIds = @($qOut | Where-Object {
                            $_ -match 'Active' -or $_ -match 'Actif'
                        } | ForEach-Object {
                            if ($_ -match '\s+(\d+)\s+') { $Matches[1] }
                        })
                        if (@($sessionIds).Count -eq 0) {
                            Write-RsLog "[SignOut] $($pc.Name) アクティブセッションなし" "WARN"
                            [void]$skipped.Add("$($pc.Name) (セッションなし)")
                            continue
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

                    # --- Lock ---
                    "Lock" {
                        if ($PsExecPath -and (Test-Path $PsExecPath)) {
                            # 方法1: PsExec 経由
                            $proc = Start-Process $PsExecPath `
                                        -ArgumentList "\\$($pc.IP) -i rundll32.exe user32.dll,LockWorkStation" `
                                        -WindowStyle Hidden -PassThru -Wait
                            if ($proc.ExitCode -ne 0) {
                                throw "PsExec 終了コード $($proc.ExitCode)"
                            }
                            Write-RsLog "[Lock] $($pc.Name) PsExec 経由でロック"
                        } else {
                            # 方法2: タスクスケジューラ経由
                            $taskName = "PCMgrLock_$(Get-Random)"
                            $taskXml  = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <Triggers><TimeTrigger><StartBoundary>$(([datetime]::Now.AddSeconds(2)).ToString('yyyy-MM-ddTHH:mm:ss'))</StartBoundary><Enabled>true</Enabled></TimeTrigger></Triggers>
  <Actions><Exec><Command>rundll32.exe</Command><Arguments>user32.dll,LockWorkStation</Arguments></Exec></Actions>
  <Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><ExecutionTimeLimit>PT1M</ExecutionTimeLimit></Settings>
</Task>
"@
                            $tmpXml = [System.IO.Path]::GetTempFileName() + ".xml"
                            [System.IO.File]::WriteAllText($tmpXml, $taskXml, [System.Text.Encoding]::Unicode)
                            try {
                                $proc = Start-Process "schtasks.exe" `
                                    -ArgumentList "/create /s $($pc.IP) /tn `"$taskName`" /xml `"$tmpXml`" /f" `
                                    -WindowStyle Hidden -PassThru -Wait
                                if ($proc.ExitCode -ne 0) { throw "schtasks /create 終了コード $($proc.ExitCode)" }
                                Start-Sleep -Seconds 4
                                Start-Process "schtasks.exe" `
                                    -ArgumentList "/delete /s $($pc.IP) /tn `"$taskName`" /f" `
                                    -WindowStyle Hidden
                            } finally {
                                Remove-Item $tmpXml -Force -ErrorAction SilentlyContinue
                            }
                            Write-RsLog "[Lock] $($pc.Name) タスクスケジューラ経由でロック"
                        }
                    }
                }
                $successCount++
            }
            catch [System.Management.Automation.PipelineStoppedException] {
                [void]$errors.Add("$($pc.Name) : PipelineStoppedException")
                Write-RsLog "[$Action] $($pc.Name) PipelineStoppedException" "ERROR"
            }
            catch {
                [void]$errors.Add("$($pc.Name) : $_")
                Write-RsLog "[$Action] $($pc.Name) 失敗: $_" "ERROR"
            }
        }

        return @{
            Action       = $Action
            SuccessCount = $successCount
            Errors       = @($errors)
            Skipped      = @($skipped)
        }
    }

    # PsExec パスを探す（PATH + スクリプトフォルダ）
    $psExecPath = ""
    foreach ($candidate in @("psexec.exe","PsExec64.exe","PsExec.exe")) {
        $found = Get-Command $candidate -ErrorAction SilentlyContinue
        if ($found) { $psExecPath = $found.Source; break }
        $local = Join-Path $Script:ScriptDir $candidate
        if (Test-Path $local) { $psExecPath = $local; break }
    }

    $workArgs = @{
        Targets     = $targets
        Action      = $Action
        PingTimeout = $Script:CONST.PING_TIMEOUT
        MessageText = $MessageText
        PsExecPath  = $psExecPath
    }

    Start-AsyncAction -WorkScript $rsScript -WorkArgs $workArgs -OnComplete {
        param($data, $ignored)

        $label = @{
            WOL      = "電源ON (WOL)"
            Shutdown = "シャットダウン"
            Restart  = "再起動"
            Message  = "メッセージ送信"
            SignOut  = "サインアウト"
            Lock     = "PCロック"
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
}

# =====================================================================
# メッセージ入力ダイアログ（InputBox 代替）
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

    $res = $dlg.ShowDialog()
    $dlg.Dispose()
    if ($res -eq [System.Windows.Forms.DialogResult]::OK) { return $txt.Text }
    return $null
}

# =====================================================================
# レイアウト編集モードの切替
# =====================================================================
function Set-EditMode {
    param([bool]$Enable)
    $Script:EditMode = $Enable

    foreach ($btn in $Script:SeatButtons) {
        if ($Enable) {
            $btn.BackColor = $Script:COLOR.EDIT_MODE
            $btn.ForeColor = $Script:COLOR.TEXT_NORMAL
            # ドラッグ開始
            $btn.Add_MouseDown($Script:SeatDragStart)
            $btn.Add_MouseMove($Script:SeatDragMove)
            $btn.Add_MouseUp($Script:SeatDragEnd)
        } else {
            $btn.BackColor = if ($btn.Tag.Online) { $Script:COLOR.ONLINE } else { $Script:COLOR.OFFLINE }
            $btn.ForeColor = if ($btn.Tag.Online) { $Script:COLOR.TEXT_NORMAL } else { $Script:COLOR.TEXT_OFFLINE }
            $btn.Remove_MouseDown($Script:SeatDragStart)
            $btn.Remove_MouseMove($Script:SeatDragMove)
            $btn.Remove_MouseUp($Script:SeatDragEnd)
        }
    }

    if ($Enable) {
        $Script:EditModeButton.BackColor = [System.Drawing.Color]::OrangeRed
        $Script:EditModeButton.Text      = "[EDIT] 編集終了"
        $Script:StatusLabel.Text         = "レイアウト編集モード: ボタンをドラッグして移動 | 終了ボタンで自動保存"
    } else {
        $Script:EditModeButton.BackColor = [System.Drawing.Color]::Teal
        $Script:EditModeButton.Text      = "[EDIT] レイアウト編集"
        # 保存
        Save-PcListLayout
        $Script:StatusLabel.Text = "レイアウトを保存しました"
    }
}

# =====================================================================
# ドラッグ&ドロップ ハンドラー（スクリプトブロック変数）
# =====================================================================
$Script:SeatDragStart = {
    param($sender, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $Script:DragButton = $sender
        $Script:DragOffset = New-Object System.Drawing.Point($e.X, $e.Y)
    }
}

$Script:SeatDragMove = {
    param($sender, $e)
    if ($Script:DragButton -eq $sender -and $e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $newX = $sender.Location.X + $e.X - $Script:DragOffset.X
        $newY = $sender.Location.Y + $e.Y - $Script:DragOffset.Y
        # フォーム内に収める。Y座標の下限はコントロールバー（2行分）の高さとし、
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
        $Script:DragButton = $null
    }
}

# =====================================================================
# PC一覧読み込み
# =====================================================================
$pcList = Import-PcList
Write-Log "=== ツール起動 (PC数: $($pcList.Count)) ==="

# =====================================================================
# フォーム構築
# =====================================================================
$form              = New-Object System.Windows.Forms.Form
$form.Text         = $Script:CONST.WINDOW_TITLE
$form.Size         = New-Object System.Drawing.Size($Script:CONST.WINDOW_WIDTH, $Script:CONST.WINDOW_HEIGHT)
$form.StartPosition = "CenterScreen"
$form.BackColor    = $Script:COLOR.FORM_BG
$form.Font         = New-Object System.Drawing.Font("Segoe UI", 9)

# 背景画像（classroom.png が存在する場合）
if (Test-Path $Script:BgImagePath) {
    try {
        $bgImg = [System.Drawing.Image]::FromFile($Script:BgImagePath)
        $form.BackgroundImage       = $bgImg
        $form.BackgroundImageLayout = [System.Windows.Forms.ImageLayout]::Stretch
        Write-Log "背景画像を読み込み: $Script:BgImagePath"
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
# コントロールバー背景パネル（2行分）
# -----------------------------------------------------------------
$ctrlPanel            = New-Object System.Windows.Forms.Panel
$ctrlPanel.Location   = New-Object System.Drawing.Point(0, 0)
$ctrlPanel.Size       = New-Object System.Drawing.Size($Script:CONST.WINDOW_WIDTH, 100)
$ctrlPanel.BackColor  = $Script:COLOR.CTRL_BAR
$form.Controls.Add($ctrlPanel)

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
$ctrlPanel.Controls.Add($btnWOL)

$btnShutdown = New-CtrlButton -Text "[OFF] シャットダウン" -X 158 -Y $Script:CONST.CTRL_ROW1_Y `
    -Width 150 -BackColor ([System.Drawing.Color]::Crimson)
$btnShutdown.Add_Click({
    try { Invoke-SeatAction -Action "Shutdown" }
    catch { Write-Log "Shutdown クリックエラー: $_" -Level ERROR
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,"Shutdown Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null }
})
$ctrlPanel.Controls.Add($btnShutdown)

$btnRestart = New-CtrlButton -Text "[RST] 再起動" -X 316 -Y $Script:CONST.CTRL_ROW1_Y `
    -Width 140 -BackColor ([System.Drawing.Color]::DarkOrange)
$btnRestart.Add_Click({
    try { Invoke-SeatAction -Action "Restart" }
    catch { Write-Log "Restart クリックエラー: $_" -Level ERROR
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,"Restart Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null }
})
$ctrlPanel.Controls.Add($btnRestart)

$btnSelectAll = New-CtrlButton -Text "[+] 全選択" -X 600 -Y $Script:CONST.CTRL_ROW1_Y `
    -Width 110 -BackColor ([System.Drawing.Color]::SteelBlue)
$btnSelectAll.Add_Click({
    foreach ($btn in $Script:SeatButtons) {
        if (-not $Script:SelectedSeats.Contains($btn)) {
            $Script:SelectedSeats.Add($btn)
            $btn.BackColor = $Script:COLOR.SELECTED
            $btn.ForeColor = $Script:COLOR.TEXT_NORMAL
            $btn.Text = Get-SeatButtonText -Button $btn -Selected $true -Online $btn.Tag.Online
        }
    }
})
$ctrlPanel.Controls.Add($btnSelectAll)

$btnClearAll = New-CtrlButton -Text "[-] 全解除" -X 718 -Y $Script:CONST.CTRL_ROW1_Y `
    -Width 110 -BackColor ([System.Drawing.Color]::SlateGray)
$btnClearAll.Add_Click({ Clear-Selection })
$ctrlPanel.Controls.Add($btnClearAll)

$btnPing = New-CtrlButton -Text "[P] Ping更新" -X 836 -Y $Script:CONST.CTRL_ROW1_Y `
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
$ctrlPanel.Controls.Add($btnPing)

# -----------------------------------------------------------------
# 2行目: メッセージ / サインアウト / ロック / レイアウト編集
# -----------------------------------------------------------------
$btnMessage = New-CtrlButton -Text "[MSG] メッセージ送信" -X 10 -Y $Script:CONST.CTRL_ROW2_Y `
    -Width 165 -BackColor ([System.Drawing.Color]::MediumSlateBlue)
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
$ctrlPanel.Controls.Add($btnMessage)

$btnSignOut = New-CtrlButton -Text "[OUT] サインアウト" -X 183 -Y $Script:CONST.CTRL_ROW2_Y `
    -Width 150 -BackColor ([System.Drawing.Color]::DarkSlateBlue)
$btnSignOut.Add_Click({
    try { Invoke-SeatAction -Action "SignOut" }
    catch { Write-Log "SignOut クリックエラー: $_" -Level ERROR
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,"SignOut Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null }
})
$ctrlPanel.Controls.Add($btnSignOut)

$btnLock = New-CtrlButton -Text "[LCK] PCロック" -X 341 -Y $Script:CONST.CTRL_ROW2_Y `
    -Width 130 -BackColor ([System.Drawing.Color]::DarkRed)
$btnLock.Add_Click({
    try { Invoke-SeatAction -Action "Lock" }
    catch { Write-Log "Lock クリックエラー: $_" -Level ERROR
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message,"Lock Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null }
})
$ctrlPanel.Controls.Add($btnLock)

$Script:EditModeButton = New-CtrlButton -Text "[EDIT] レイアウト編集" -X 836 -Y $Script:CONST.CTRL_ROW2_Y `
    -Width 155 -BackColor ([System.Drawing.Color]::Teal)
$Script:EditModeButton.Add_Click({
    Set-EditMode -Enable (-not $Script:EditMode)
})
$ctrlPanel.Controls.Add($Script:EditModeButton)

# -----------------------------------------------------------------
# ステータスバー
# -----------------------------------------------------------------
$statusStrip           = New-Object System.Windows.Forms.StatusStrip
$Script:StatusLabel    = New-Object System.Windows.Forms.ToolStripStatusLabel
$Script:StatusLabel.Text = "準備完了"
$statusStrip.Items.Add($Script:StatusLabel) | Out-Null
$form.Controls.Add($statusStrip)

# =====================================================================
# 座席ボタン生成（X/Y 座標を pc_list.json から取得、未設定はグリッド自動配置）
# =====================================================================
foreach ($pc in $pcList) {
    $seat           = New-Object System.Windows.Forms.Button
    $seat.Location  = New-Object System.Drawing.Point($pc.X, $pc.Y)
    $seat.Size      = New-Object System.Drawing.Size($Script:CONST.BTN_WIDTH, $Script:CONST.BTN_HEIGHT)
    $seat.Font      = New-Object System.Drawing.Font("Segoe UI", 8)
    $seat.BackColor = $Script:COLOR.ONLINE
    $seat.ForeColor = $Script:COLOR.TEXT_NORMAL
    $seat.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $seat.FlatAppearance.BorderSize  = 1
    $seat.FlatAppearance.BorderColor = [System.Drawing.Color]::Silver
    $seat.Tag       = $pc
    $seat.Text      = Get-SeatButtonText -Button $seat -Selected $false -Online $false

    # クリック: 選択 / 解除（編集モード中は無視）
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

    # ダブルクリック: PC詳細ダイアログを開く
    $seat.Add_DoubleClick({
        param($sender, $e)
        if ($Script:EditMode) { return }
        Show-PCDetailDialog -Pc $sender.Tag
    })

    # 右クリックメニュー: 詳細情報 / プロセス一覧
    $ctxMenu       = New-Object System.Windows.Forms.ContextMenuStrip
    $menuDetail    = New-Object System.Windows.Forms.ToolStripMenuItem("詳細情報")
    $menuProcess   = New-Object System.Windows.Forms.ToolStripMenuItem("プロセス一覧")

    # GetNewClosure() で $seat の参照を確定させる
    $capturedSeat = $seat
    $menuDetail.Add_Click({
        Show-PCDetailDialog -Pc $capturedSeat.Tag
    }.GetNewClosure())
    $menuProcess.Add_Click({
        Show-ProcessListDialog -Pc $capturedSeat.Tag -Owner $form
    }.GetNewClosure())

    [void]$ctxMenu.Items.Add($menuDetail)
    [void]$ctxMenu.Items.Add($menuProcess)
    $seat.ContextMenuStrip = $ctxMenu

    $Script:ToolTip.SetToolTip($seat, (Get-SeatTooltip -Button $seat))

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
                Write-Log "Ping間隔: 5秒 (高頻度モード)"
            }
        } else {
            if ($pingTimer.Interval -ne $Script:CONST.PING_INTERVAL_NORMAL) {
                $pingTimer.Interval = $Script:CONST.PING_INTERVAL_NORMAL
                Write-Log "Ping間隔: 30秒 (通常モード)"
            }
        }

        $Script:StatusLabel.Text = "Ping確認中... $(Get-Date -Format 'HH:mm:ss')"
        # ステータス集計は Ping 完了後（OnFinished コールバック）で行う。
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
$form.Add_Shown({
    Write-Log "初回Ping実行"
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
    $pingTimer.Stop()
    $pingTimer.Dispose()
    if ($Script:EditMode) { Save-PcListLayout }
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
