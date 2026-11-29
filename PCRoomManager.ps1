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
    APP_VERSION           = "0.0.0-dev"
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
$Script:AppScriptPath  = $PSCommandPath
$Script:ScriptDir      = Split-Path -Parent $Script:AppScriptPath
$Script:UpdateCheckWorker = $null
$Script:UpdateCheckTimer = $null
$Script:UpdateDownloadWorker = $null
$Script:UpdateDownloadTimer = $null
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
    catch { $null = $_ }
    finally {
        if ($locked -and $mutex) { try { $mutex.ReleaseMutex() } catch { $null = $_ } }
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
            $confirmUpdate = {
                param($release)
                $message = "新しいバージョンが公開されています。" + [Environment]::NewLine +
                    [Environment]::NewLine + "現在: $($release.Current)" +
                    [Environment]::NewLine + "最新版: $($release.Version)" +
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

        $argumentLine = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -TargetScriptPath "{1}" -ArchivePath "{2}" -ExpectedVersion "{3}" -ParentProcessId {4}' -f $UpdaterPath,$TargetScriptPath,$ArchivePath,$ExpectedVersion,$ParentProcessId)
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
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-Update-" + [guid]::NewGuid().ToString("N"))
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    [void](New-Item -ItemType Directory -Path $tempRoot -Force)
    function Save-RemoteUpdateFile {
        param([string]$Url,[string]$Path)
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
            $outputStream = [IO.File]::Open($Path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
            [long]$bytesReceived = 0
            [byte[]]$buffer = New-Object byte[] 65536
            while (($readCount = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $outputStream.Write($buffer, 0, $readCount)
                $bytesReceived += $readCount
            }
            if ($response.ContentLength -ge 0 -and $bytesReceived -ne $response.ContentLength) {
                throw ("ダウンロード応答が途中で終了しました。受信: {0} bytes / 期待: {1} bytes" -f $bytesReceived, $response.ContentLength)
            }
        } finally {
            if ($outputStream) { $outputStream.Dispose() }
            if ($inputStream) { $inputStream.Dispose() }
            if ($response) { $response.Dispose() }
        }
    }
    $zipPath = Join-Path $tempRoot $info.ZipName
    $hashPath = "$zipPath.sha256"
    Save-RemoteUpdateFile -Url $info.ZipUrl -Path $zipPath
    Save-RemoteUpdateFile -Url $info.HashUrl -Path $hashPath
    $hashText = [IO.File]::ReadAllText($hashPath).Trim()
    if ($hashText -notmatch '^(?<Hash>[A-Fa-f0-9]{64})(?:\s+.*)?$') { throw "SHA-256ファイルの形式が不正です。" }
    $expectedHash = $Matches.Hash.ToUpperInvariant()
    $actualHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($actualHash -ne $expectedHash) { throw "更新ZIPのSHA-256が一致しません。" }

    $packagePath = Join-Path $tempRoot "package"
    Expand-Archive -LiteralPath $zipPath -DestinationPath $packagePath -Force
    $manifestPath = Join-Path $packagePath "release-manifest.json"
    $appPath = Join-Path $packagePath "PCRoomManager.ps1"
    $updaterPath = Join-Path $packagePath "Update-Application.ps1"
    foreach ($required in @($manifestPath,$appPath,$updaterPath)) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "更新パッケージに必要なファイルがありません。" }
    }
    $manifest = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8)
    if ([string]$manifest.version -ne [string]$info.Version -or [string]$manifest.appFile -ne "PCRoomManager.ps1") {
        throw "更新パッケージのバージョン情報が一致しません。"
    }
    $appHash = (Get-FileHash -LiteralPath $appPath -Algorithm SHA256).Hash
    if ($appHash -ne [string]$manifest.appSha256) { throw "アプリケーション本体の検証に失敗しました。" }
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
            $closeApplication = {
                $form.Close()
                return [bool]$form.IsDisposed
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
            $null = Invoke-ReleaseUpdateDownloadCompletion -Result $result -AppClosing $Script:AppClosing -ActionRunning $Script:ActionRunning -EditMode $Script:EditMode -PowerShellPath (Join-Path $PSHOME "powershell.exe") -TargetScriptPath $Script:AppScriptPath -ParentProcessId $PID -StartProcess $startUpdater -CloseApplication $closeApplication -StopProcess $stopUpdater -WriteLog $writeUpdateLog -ShowMessage $showUpdateMessage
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
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification='内部WinFormsヘルパーです。PowerShellコマンドレットとして公開せず、操作確認はUI側の呼び出し元で行うため、ShouldProcessは適用しません。')]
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
            $null = $menuEventArgs
            $menuSender.Dispose()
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
    Update-RightButtonLayout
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
