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
    APP_VERSION           = "0.0.0-dev"  # Releaseビルド時にBuild-Release.ps1が置換
    RELEASE_API_URL       = "https://api.github.com/repos/RsClad-STUDIO/PCRoomManager/releases/latest"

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
$Script:AppScriptPath  = $MyInvocation.MyCommand.Path
$Script:UpdateCheckWorker = $null
$Script:UpdateDownloadWorker = $null
$Script:UpdateInProgress = $false
$Script:LogDir         = Join-Path (Split-Path -Parent $Script:ScriptDir) $Script:CONST.LOG_DIR
$Script:LogPath        = Join-Path $Script:LogDir    $Script:CONST.LOG_FILENAME
$Script:PcListPath     = Join-Path $Script:ScriptDir $Script:CONST.PC_LIST_FILENAME
$Script:ConfigPath     = Join-Path $Script:ScriptDir $Script:CONST.CONFIG_FILENAME
$Script:SelectedSeats  = New-Object System.Collections.Generic.List[System.Windows.Forms.Button]
$Script:SeatButtons    = @()
$Script:PingRunning    = $false
$Script:PingHasCompleted = $false
$Script:PingLastCheckedAt = $null
$Script:AppClosing     = $false
$Script:ActiveModeEnd  = [datetime]::MinValue
$Script:ActionRunning  = $false
$Script:ActiveActionContext = $null
$Script:UnknownActionTargets = New-Object System.Collections.ArrayList
$Script:CloseWaitTimer = $null
$Script:TeacherPCs     = @()   # config.jsonで管理する先生用PC一覧
$Script:SelfTeacherPCs = @()   # 自PCとして常時保護するPC一覧
$Script:ProtectEnabled = $true # 設定された先生用PCの保護フラグ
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
        New-Item -ItemType Directory -Path $Script:LogDir -Force -ErrorAction Stop | Out-Null
    }

    # 2. 旧 log.txt の移行：Logs\PCRoomManager.log が存在しない場合のみ
    $oldLog = Join-Path $Script:ScriptDir 'log.txt'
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
    catch {}
    finally {
        if ($locked -and $mutex) { try { $mutex.ReleaseMutex() } catch {} }
        if ($mutex) { $mutex.Dispose() }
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
    $Script:ActionRunning = $false
}

function Add-UnknownActionTargets {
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
            @{ Name="[REDACTED-PC]"; IP="[REDACTED-IP]"; MAC="[REDACTED-MAC]"; X=20; Y=110 },
            @{ Name="[REDACTED-PC]"; IP="[REDACTED-IP]"; MAC="[REDACTED-MAC]"; X=138; Y=110 }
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
            $mutex = $null
            $locked = $false
            try {
                $mutex = [System.Threading.Mutex]::new($false, "Local\PCRoomManager.Log")
                try { $locked = $mutex.WaitOne(3000) }
                catch [System.Threading.AbandonedMutexException] { $locked = $true }
                if ($locked) { Add-Content -Path $LogPath -Value "[$ts][$Level] $Msg" -Encoding UTF8 }
            }
            catch {}
            finally {
                if ($locked -and $mutex) { try { $mutex.ReleaseMutex() } catch {} }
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
                try { $ping.Dispose() } catch {}
                continue
            }

            $timedOutIps[$ip] = $true
            try {
                $pingToDispose = $ping
                $cleanupHandler = {
                    param($completedTask)
                    try { $pingToDispose.Dispose() } catch {}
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
            $detection = 'None'

            # WaitAllの期限までに完了しなかったPingはOfflineと断定しない。
            # ARP補助判定も実行せず、前回の状態を維持して「未確認」として返す。
            if ($timedOutIps.ContainsKey($pc.IP)) {
                $results[$pc.IP] = @{
                    Online = $false
                    Detection = 'Timeout'
                }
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

            if ($online) {
                $detection = 'Ping'
            } else {
                try {
                    $neighborCommand = Get-Command Get-NetNeighbor -ErrorAction SilentlyContinue
                    if ($neighborCommand) {
                        $neighbors = @(Get-NetNeighbor -IPAddress $pc.IP -ErrorAction Stop)
                        $reachableNeighbor = @($neighbors | Where-Object {
                            ([string]$_.State -eq 'Reachable') -and
                            ([string]$_.LinkLayerAddress -notmatch '^00([-:]00){5}$')
                        } | Select-Object -First 1)
                        if ($reachableNeighbor.Count -gt 0) {
                            $online = $true
                            $detection = 'ARP'
                        }
                    }
                } catch {
                    Write-RsLog "ARP補助判定を利用できません $($pc.IP): $_" "DEBUG"
                }
            }

            $results[$pc.IP] = @{
                Online = $online
                Detection = $detection
            }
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
        if ($rs) { try { $rs.Close(); $rs.Dispose() } catch {} }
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
        if ($ps) { try { $ps.Stop() } catch {}; try { $ps.Dispose() } catch {} }
        try { $rs.Close(); $rs.Dispose() } catch {}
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
            try { $capturedPs.Dispose() } catch {}
            try { $capturedRs.Close(); $capturedRs.Dispose() } catch {}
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
        if ($wt) { try { $wt.Stop(); $wt.Dispose() } catch {} }
        if ($ps) { try { $ps.Stop() } catch {}; try { $ps.Dispose() } catch {} }
        if ($rs) { try { $rs.Close(); $rs.Dispose() } catch {} }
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
            try { $capturedPs.Dispose() } catch {}
            try { $capturedRs.Close(); $capturedRs.Dispose() } catch {}
        }
    }
    $wt.Add_Tick($tickHandler.GetNewClosure())
    $wt.Start()
    }
    catch {
        if ($wt) { try { $wt.Stop(); $wt.Dispose() } catch {} }
        if ($ps) { try { $ps.Stop() } catch {}; try { $ps.Dispose() } catch {} }
        if ($rs) { try { $rs.Close(); $rs.Dispose() } catch {} }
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
    param(
        [scriptblock]$WorkScript,
        [object]$WorkArgs,
        [scriptblock]$OnComplete,
        [Parameter(Mandatory=$true)][object]$Context
    )
    $capturedCallback = $OnComplete
    $capturedPingTmr = $pingTimer
    $capturedContext = $Context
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
            if ($Script:ActiveActionContext -and $Script:ActiveActionContext.Id -eq $capturedContext.Id) {
                $Script:ActiveActionContext = $null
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
            ($Script:ProtectEnabled -and ($Script:TeacherPCs -contains $_.Tag.Name)) -or
            ($Script:SelfTeacherPCs -contains $_.Tag.Name)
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
                        try { $process.Kill() } catch {}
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
                $matches = 0
                while ($watch.ElapsedMilliseconds -lt $TimeoutMilliseconds) {
                    $isOnline = Test-RemotePing -Address $Address -TimeoutMilliseconds $PingTimeout
                    if ($isOnline -eq $ExpectedOnline) {
                        $matches++
                        if ($matches -ge $ConsecutiveReplies) { return $true }
                    } else { $matches = 0 }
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
                    [void]$ps.AddArgument($PsExecPath)
                    [void]$ps.AddArgument($LogPath)
                    [void]$ps.AddArgument($VerboseLog)
                    $handle = $ps.BeginInvoke()
                    [void]$jobs.Add(@{ PS = $ps; Handle = $handle; Target = $target })
                    $ps = $null # EndInvoke後の共通後始末へ所有権を移す
                } catch {
                    if ($ps) {
                        try { $ps.Stop() } catch {}
                        try { $ps.Dispose() } catch {}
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
        Start-AsyncAction -WorkScript $rsScript -WorkArgs $workArgs -Context $actionContext -OnComplete {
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
# 同一Windowsセッション内での多重起動・同時保存を防止する。
$Script:InstanceMutex = [System.Threading.Mutex]::new($false, "Local\PCRoomManager.Instance")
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
try { Rotate-Logs } catch {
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
        $pcName = [string]$btn.Tag.Name
        # 自PCは常に全選択から除外。他の先生用PCは保護有効時のみ除外する。
        if ($Script:SelfTeacherPCs -contains $pcName) { continue }
        if ($Script:ProtectEnabled -and ($Script:TeacherPCs -contains $pcName)) { continue }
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
$Script:StatusLabel.Text = "PCの接続状態を確認しています..."
$statusStrip.Items.Add($Script:StatusLabel) | Out-Null
$form.Controls.Add($statusStrip)

# -----------------------------------------------------------------
# GitHub Releases によるオンライン更新
# -----------------------------------------------------------------
function Start-ReleaseUpdateCheck {
    if ($Script:UpdateCheckWorker -or $Script:AppClosing) { return }

    $worker = New-Object System.ComponentModel.BackgroundWorker
    $Script:UpdateCheckWorker = $worker
    $worker.add_DoWork({
        param($sender, $e)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $request = [Net.HttpWebRequest]::Create($Script:CONST.RELEASE_API_URL)
            $request.Method = "GET"
            $request.UserAgent = "PCRoomManager"
            $request.Accept = "application/vnd.github+json"
            $request.Timeout = 7000
            $request.ReadWriteTimeout = 7000
            $response = $null
            $reader = $null
            try {
                $response = $request.GetResponse()
                $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [Text.Encoding]::UTF8)
                $json = $reader.ReadToEnd()
            } finally {
                if ($reader) { $reader.Dispose() }
                if ($response) { $response.Dispose() }
            }

            $release = ConvertFrom-Json -InputObject $json
            $tag = [string]$release.tag_name
            if ($tag -notmatch '^v(?<Version>\d+\.\d+\.\d+)# -----------------------------------------------------------------
function Set-StatusMessage {
    param([string]$Message)
    if ($Script:StatusLabel -and -not $Script:StatusLabel.IsDisposed -and -not $Script:AppClosing) {
        $Script:StatusLabel.Text = $Message
    }
}

function Set-ConnectionStatus {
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
        $isTeacher        = ($Script:TeacherPCs -contains $sender.Tag.Name) -or ($Script:SelfTeacherPCs -contains $sender.Tag.Name)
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
            $wasSelf = ($Script:SelfTeacherPCs -contains $name)
            $Script:TeacherPCs = @($Script:TeacherPCs | Where-Object { $_ -ne $name })
            $Script:SelfTeacherPCs = @($Script:SelfTeacherPCs | Where-Object { $_ -ne $name })
            $Script:SeatButtons = @($Script:SeatButtons | Where-Object { $_ -ne $btn })
            $form.Controls.Remove($btn)
            # Dispose せずUndoスタックに積む(編集モード終了時にDispose)
            $Script:UndoStack.Push([PSCustomObject]@{
                Action      = 'Delete'
                Button      = $btn
                WasTeacher  = $wasTeacher
                WasSelf     = $wasSelf
            })
            $Script:RightClickedBtn = $null
            Write-Log "PCを削除: $name"
        })
        [void]$menu.Items.Add($deleteItem)

        $menu.Add_Closed({
            param($menuSender, $menuEventArgs)
            $menuSender.Dispose()
        })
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
    param($sender, $e)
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
                    Add-UnknownActionTargets -Context $timedOutContext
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
        try { $Script:CloseWaitTimer.Stop(); $Script:CloseWaitTimer.Dispose() } catch {}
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
            if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch {} }
        }
    }
    # 終了確定後はPing結果をUIへ反映させない。
    $Script:AppClosing = $true
    $pingTimer.Stop()
    $pingTimer.Dispose()
    if ($Script:ToolTip) { try { $Script:ToolTip.Dispose() } catch {} }
    # 背景画像のリソース解放
    if ($form.BackgroundImage) {
        try { $form.BackgroundImage.Dispose() } catch {}
    }
    Write-Log "=== ツール終了 ==="
})

# =====================================================================
# メインループ
# =====================================================================
$form.Add_FormClosed({
    if ($Script:InstanceMutexOwned -and $Script:InstanceMutex) {
        try { $Script:InstanceMutex.ReleaseMutex() } catch {}
        $Script:InstanceMutex.Dispose()
        $Script:InstanceMutexOwned = $false
    }
})

[void]$form.ShowDialog()
) {
                $e.Result = @{ Available = $false; Error = "Release tag is not stable SemVer: $tag" }
                return
            }
            $latestVersionText = $Matches.Version
            $latestVersion = [version]$latestVersionText
            $currentText = [string]$Script:CONST.APP_VERSION
            if ($currentText -notmatch '^(?<Version>\d+\.\d+\.\d+)') {
                $e.Result = @{ Available = $false; Error = "Current version is invalid: $currentText" }
                return
            }
            $currentVersion = [version]$Matches.Version
            if ($latestVersion -le $currentVersion) {
                $e.Result = @{ Available = $false; Current = $currentText; Latest = $tag }
                return
            }

            $zipName = "PCRoomManager-$tag.zip"
            $checksumName = "$zipName.sha256"
            $zipAsset = @($release.assets | Where-Object { $_.name -eq $zipName } | Select-Object -First 1)
            $checksumAsset = @($release.assets | Where-Object { $_.name -eq $checksumName } | Select-Object -First 1)
            if ($zipAsset.Count -eq 0 -or $checksumAsset.Count -eq 0) {
                $e.Result = @{ Available = $false; Error = "Release assets are incomplete." }
                return
            }
            $e.Result = @{
                Available = $true
                Current = $currentText
                Version = $latestVersionText
                Tag = $tag
                Name = [string]$release.name
                Body = [string]$release.body
                HtmlUrl = [string]$release.html_url
                ZipUrl = [string]$zipAsset[0].browser_download_url
                ChecksumUrl = [string]$checksumAsset[0].browser_download_url
                ZipName = $zipName
            }
        } catch {
            $e.Result = @{ Available = $false; Error = $_.Exception.Message }
        }
    })
    $worker.add_RunWorkerCompleted({
        param($sender, $e)
        $sender.Dispose()
        $Script:UpdateCheckWorker = $null
        if ($Script:AppClosing -or $e.Error -or $e.Cancelled) { return }
        $result = $e.Result
        if ($result.Error) {
            Write-Log "オンライン更新確認をスキップ: $($result.Error)" -Level DEBUG
            return
        }
        if (-not $result.Available) { return }

        Write-Log "新しいバージョンを検出: $($result.Version)"
        $nl = [Environment]::NewLine
        $message = "新しいバージョンが公開されています。" + $nl + $nl +
            "現在: $($result.Current)" + $nl + "最新版: $($result.Version)" + $nl + $nl +
            "今すぐ更新しますか？"
        if ($result.Body) {
            $notes = ([string]$result.Body).Trim()
            if ($notes.Length -gt 500) { $notes = $notes.Substring(0, 500) + "..." }
            if ($notes) { $message += $nl + $nl + "リリース内容:" + $nl + $notes }
        }
        $answer = [System.Windows.Forms.MessageBox]::Show(
            $message, "PCRoomManager 更新確認",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Information)
        if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
            if ($Script:ActionRunning -or $Script:EditMode) {
                [System.Windows.Forms.MessageBox]::Show(
                    "コマンド実行中、または構成編集モード中は更新できません。処理を終えてからアプリを再起動してください。",
                    "更新できません",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                return
            }
            Start-ReleaseUpdateDownload -Release $result
        }
    })
    $worker.RunWorkerAsync()
}

function Start-ReleaseUpdateDownload {
    param([Parameter(Mandatory=$true)][hashtable]$Release)
    if ($Script:UpdateDownloadWorker -or $Script:AppClosing) { return }

    $worker = New-Object System.ComponentModel.BackgroundWorker
    $Script:UpdateDownloadWorker = $worker
    Set-StatusMessage "アプリケーション更新をダウンロードしています..."
    $worker.add_DoWork({
        param($sender, $e)
        $releaseInfo = $e.Argument
        $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-" + [guid]::NewGuid().ToString("N"))
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            [void](New-Item -ItemType Directory -Path $tempRoot -Force)
            function Save-UpdateAsset {
                param([string]$Url, [string]$Destination)
                $request = [Net.HttpWebRequest]::Create($Url)
                $request.Method = "GET"
                $request.UserAgent = "PCRoomManager"
                $request.Timeout = 30000
                $request.ReadWriteTimeout = 30000
                $response = $null
                $inputStream = $null
                $outputStream = $null
                try {
                    $response = $request.GetResponse()
                    $inputStream = $response.GetResponseStream()
                    $outputStream = [IO.File]::Open($Destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                    $inputStream.CopyTo($outputStream)
                } finally {
                    if ($outputStream) { $outputStream.Dispose() }
                    if ($inputStream) { $inputStream.Dispose() }
                    if ($response) { $response.Dispose() }
                }
            }

            $zipPath = Join-Path $tempRoot $releaseInfo.ZipName
            $checksumPath = "$zipPath.sha256"
            Save-UpdateAsset -Url $releaseInfo.ZipUrl -Destination $zipPath
            Save-UpdateAsset -Url $releaseInfo.ChecksumUrl -Destination $checksumPath

            $checksumText = [IO.File]::ReadAllText($checksumPath).Trim()
            if ($checksumText -notmatch '^(?<Hash>[A-Fa-f0-9]{64})(?:\s+.*)?# -----------------------------------------------------------------
function Set-StatusMessage {
    param([string]$Message)
    if ($Script:StatusLabel -and -not $Script:StatusLabel.IsDisposed -and -not $Script:AppClosing) {
        $Script:StatusLabel.Text = $Message
    }
}

function Set-ConnectionStatus {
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
        $isTeacher        = ($Script:TeacherPCs -contains $sender.Tag.Name) -or ($Script:SelfTeacherPCs -contains $sender.Tag.Name)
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
            $wasSelf = ($Script:SelfTeacherPCs -contains $name)
            $Script:TeacherPCs = @($Script:TeacherPCs | Where-Object { $_ -ne $name })
            $Script:SelfTeacherPCs = @($Script:SelfTeacherPCs | Where-Object { $_ -ne $name })
            $Script:SeatButtons = @($Script:SeatButtons | Where-Object { $_ -ne $btn })
            $form.Controls.Remove($btn)
            # Dispose せずUndoスタックに積む(編集モード終了時にDispose)
            $Script:UndoStack.Push([PSCustomObject]@{
                Action      = 'Delete'
                Button      = $btn
                WasTeacher  = $wasTeacher
                WasSelf     = $wasSelf
            })
            $Script:RightClickedBtn = $null
            Write-Log "PCを削除: $name"
        })
        [void]$menu.Items.Add($deleteItem)

        $menu.Add_Closed({
            param($menuSender, $menuEventArgs)
            $menuSender.Dispose()
        })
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
})

$form.Add_FormClosing({
    param($sender, $e)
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
                    Add-UnknownActionTargets -Context $timedOutContext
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
        try { $Script:CloseWaitTimer.Stop(); $Script:CloseWaitTimer.Dispose() } catch {}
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
            if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch {} }
        }
    }
    # 終了確定後はPing結果をUIへ反映させない。
    $Script:AppClosing = $true
    $pingTimer.Stop()
    $pingTimer.Dispose()
    if ($Script:ToolTip) { try { $Script:ToolTip.Dispose() } catch {} }
    # 背景画像のリソース解放
    if ($form.BackgroundImage) {
        try { $form.BackgroundImage.Dispose() } catch {}
    }
    Write-Log "=== ツール終了 ==="
})

# =====================================================================
# メインループ
# =====================================================================
$form.Add_FormClosed({
    if ($Script:InstanceMutexOwned -and $Script:InstanceMutex) {
        try { $Script:InstanceMutex.ReleaseMutex() } catch {}
        $Script:InstanceMutex.Dispose()
        $Script:InstanceMutexOwned = $false
    }
})

[void]$form.ShowDialog()
) {
                throw "SHA-256チェックサムファイルの形式が不正です。"
            }
            $expectedHash = $Matches.Hash.ToUpperInvariant()
            $actualHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToUpperInvariant()
            if ($actualHash -ne $expectedHash) { throw "ダウンロードした更新ファイルのSHA-256が一致しません。" }

            $extractPath = Join-Path $tempRoot "package"
            Expand-Archive -LiteralPath $zipPath -DestinationPath $extractPath -Force
            $manifestPath = Join-Path $extractPath "release-manifest.json"
            $newScriptPath = Join-Path $extractPath "PCRoomManager.ps1"
            $updaterPath = Join-Path $extractPath "Update-Application.ps1"
            if (-not (Test-Path -LiteralPath $manifestPath) -or
                -not (Test-Path -LiteralPath $newScriptPath) -or
                -not (Test-Path -LiteralPath $updaterPath)) {
                throw "更新パッケージに必要なファイルがありません。"
            }
            $manifest = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8)
            if ([string]$manifest.version -ne [string]$releaseInfo.Version -or
                [string]$manifest.appFile -ne "PCRoomManager.ps1") {
                throw "更新パッケージのバージョン情報が一致しません。"
            }
            $appHash = (Get-FileHash -LiteralPath $newScriptPath -Algorithm SHA256).Hash
            if ($appHash -ne [string]$manifest.appSha256) { throw "アプリケーション本体の検証に失敗しました。" }

            $e.Result = @{
                Success = $true
                TempRoot = $tempRoot
                ZipPath = $zipPath
                UpdaterPath = $updaterPath
                Version = [string]$releaseInfo.Version
            }
        } catch {
            $e.Result = @{ Success = $false; TempRoot = $tempRoot; Error = $_.Exception.Message }
        }
    })
    $worker.add_RunWorkerCompleted({
        param($sender, $e)
        $sender.Dispose()
        $Script:UpdateDownloadWorker = $null
        if ($e.Error) {
            Write-Log "更新ダウンロード処理に失敗: $($e.Error.Exception.Message)" -Level ERROR
            if (-not $Script:AppClosing) {
                [System.Windows.Forms.MessageBox]::Show(
                    "更新の準備に失敗しました。現在のバージョンは変更されていません。" +
                    [Environment]::NewLine + [Environment]::NewLine + $e.Error.Exception.Message,
                    "更新エラー",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
            }
            return
        }
        if ($e.Cancelled) { return }
        $result = $e.Result
        if (-not $result.Success) {
            if ($result.TempRoot -and (Test-Path -LiteralPath $result.TempRoot)) {
                Remove-Item -LiteralPath $result.TempRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
            Write-Log "更新パッケージの準備に失敗: $($result.Error)" -Level ERROR
            if (-not $Script:AppClosing) {
                [System.Windows.Forms.MessageBox]::Show(
                    "更新の準備に失敗しました。現在のバージョンは変更されていません。" +
                    [Environment]::NewLine + [Environment]::NewLine + $result.Error,
                    "更新エラー",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
            }
            return
        }
        if ($Script:AppClosing -or $Script:ActionRunning -or $Script:EditMode) {
            Remove-Item -LiteralPath $result.TempRoot -Recurse -Force -ErrorAction SilentlyContinue
            return
        }

        try {
            $powerShellExe = Join-Path $PSHOME "powershell.exe"
            $argumentLine = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -TargetScriptPath "{1}" -ArchivePath "{2}" -ExpectedVersion "{3}" -ParentProcessId {4}' -f $result.UpdaterPath, $Script:AppScriptPath, $result.ZipPath, $result.Version, $PID)
            Start-Process -FilePath $powerShellExe -ArgumentList $argumentLine -WindowStyle Hidden -ErrorAction Stop
            $Script:UpdateInProgress = $true
            Write-Log "更新処理を別プロセスへ引き継ぎます: $($result.Version)"
            $form.Close()
        } catch {
            Write-Log "更新プロセスの起動に失敗: $_" -Level ERROR
            [System.Windows.Forms.MessageBox]::Show(
                "更新プログラムを起動できませんでした。現在のバージョンは変更されていません。" +
                [Environment]::NewLine + [Environment]::NewLine + $_,
                "更新エラー",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
        }
    })
    $worker.RunWorkerAsync($Release)
}

# -----------------------------------------------------------------
# ステータス表示の共通処理
# -----------------------------------------------------------------
function Set-StatusMessage {
    param([string]$Message)
    if ($Script:StatusLabel -and -not $Script:StatusLabel.IsDisposed -and -not $Script:AppClosing) {
        $Script:StatusLabel.Text = $Message
    }
}

function Set-ConnectionStatus {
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
        $isTeacher        = ($Script:TeacherPCs -contains $sender.Tag.Name) -or ($Script:SelfTeacherPCs -contains $sender.Tag.Name)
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
            $wasSelf = ($Script:SelfTeacherPCs -contains $name)
            $Script:TeacherPCs = @($Script:TeacherPCs | Where-Object { $_ -ne $name })
            $Script:SelfTeacherPCs = @($Script:SelfTeacherPCs | Where-Object { $_ -ne $name })
            $Script:SeatButtons = @($Script:SeatButtons | Where-Object { $_ -ne $btn })
            $form.Controls.Remove($btn)
            # Dispose せずUndoスタックに積む(編集モード終了時にDispose)
            $Script:UndoStack.Push([PSCustomObject]@{
                Action      = 'Delete'
                Button      = $btn
                WasTeacher  = $wasTeacher
                WasSelf     = $wasSelf
            })
            $Script:RightClickedBtn = $null
            Write-Log "PCを削除: $name"
        })
        [void]$menu.Items.Add($deleteItem)

        $menu.Add_Closed({
            param($menuSender, $menuEventArgs)
            $menuSender.Dispose()
        })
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
})

$form.Add_FormClosing({
    param($sender, $e)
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
                    Add-UnknownActionTargets -Context $timedOutContext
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
        try { $Script:CloseWaitTimer.Stop(); $Script:CloseWaitTimer.Dispose() } catch {}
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
            if ($entry.Action -eq 'Delete') { try { $entry.Button.Dispose() } catch {} }
        }
    }
    # 終了確定後はPing結果をUIへ反映させない。
    $Script:AppClosing = $true
    $pingTimer.Stop()
    $pingTimer.Dispose()
    if ($Script:ToolTip) { try { $Script:ToolTip.Dispose() } catch {} }
    # 背景画像のリソース解放
    if ($form.BackgroundImage) {
        try { $form.BackgroundImage.Dispose() } catch {}
    }
    Write-Log "=== ツール終了 ==="
})

# =====================================================================
# メインループ
# =====================================================================
$form.Add_FormClosed({
    if ($Script:InstanceMutexOwned -and $Script:InstanceMutex) {
        try { $Script:InstanceMutex.ReleaseMutex() } catch {}
        $Script:InstanceMutex.Dispose()
        $Script:InstanceMutexOwned = $false
    }
})

[void]$form.ShowDialog()
