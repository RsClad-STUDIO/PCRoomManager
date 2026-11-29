[CmdletBinding()]
param(
    [switch]$KeepTestData,
    [ValidateRange(10, 120)][int]$StartupTimeoutSeconds = 30
)

$ErrorActionPreference = "Stop"
if ($env:OS -ne "Windows_NT") { throw "このGUIテストはWindows上で実行してください。" }
if ($PSVersionTable.PSVersion.Major -ne 5) { throw "Windows PowerShell 5.1で実行してください。" }

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

# UIAのデスクトップ直下列挙では、所有者付きモーダルウィンドウが漏れる環境がある。
# 対象プロセスの各スレッドが所有するトップレベルウィンドウをWin32 APIで列挙する。
if (-not ([System.Management.Automation.PSTypeName]'PcrmNativeWindowEnumerator').Type) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class PcrmNativeWindowEnumerator
{
    private delegate bool EnumThreadWindowsProc(IntPtr hWnd, IntPtr lParam);
    private delegate bool EnumChildWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool EnumThreadWindows(
        uint threadId,
        EnumThreadWindowsProc callback,
        IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool EnumChildWindows(
        IntPtr parent,
        EnumChildWindowsProc callback,
        IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern int GetWindowText(
        IntPtr hWnd,
        StringBuilder text,
        int maxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern int GetClassName(
        IntPtr hWnd,
        StringBuilder className,
        int maxCount);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SendMessage(
        IntPtr hWnd,
        uint message,
        IntPtr wParam,
        IntPtr lParam);

    public static IntPtr[] Enumerate(uint threadId)
    {
        var handles = new List<IntPtr>();
        EnumThreadWindowsProc callback = delegate(IntPtr hWnd, IntPtr lParam)
        {
            handles.Add(hWnd);
            return true;
        };
        EnumThreadWindows(threadId, callback, IntPtr.Zero);
        GC.KeepAlive(callback);
        return handles.ToArray();
    }

    public static string GetTitle(IntPtr hWnd)
    {
        var text = new StringBuilder(512);
        GetWindowText(hWnd, text, text.Capacity);
        return text.ToString();
    }

    // UIAがWinFormsのモーダルダイアログ配下のボタンを返さない環境向け。
    // 対象ダイアログの子HWNDから、指定された表示名のButtonだけをクリックする。
    public static string ClickChildButton(IntPtr parent, string[] names)
    {
        string clicked = null;
        EnumChildWindowsProc callback = delegate(IntPtr hWnd, IntPtr lParam)
        {
            var className = new StringBuilder(128);
            GetClassName(hWnd, className, className.Capacity);
            if (!String.Equals(className.ToString(), "Button", StringComparison.OrdinalIgnoreCase))
                return true;

            var text = new StringBuilder(256);
            GetWindowText(hWnd, text, text.Capacity);
            foreach (var name in names)
            {
                if (String.Equals(text.ToString().Trim(), name, StringComparison.OrdinalIgnoreCase))
                {
                    SendMessage(hWnd, 0x00F5, IntPtr.Zero, IntPtr.Zero); // BM_CLICK
                    clicked = text.ToString();
                    return false;
                }
            }
            return true;
        };
        EnumChildWindows(parent, callback, IntPtr.Zero);
        GC.KeepAlive(callback);
        return clicked;
    }
}
'@
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$appSource = Join-Path $repoRoot "PCRoomManager.ps1"
if (-not (Test-Path -LiteralPath $appSource -PathType Leaf)) {
    throw "PCRoomManager.ps1 が見つかりません: $appSource"
}

# 実GitHubへ誤接続しないよう、起動前にFiddler経由のno-update応答を確認する。
$apiUrl = "https://api.github.com/repos/RsClad-STUDIO/PCRoomManager/releases/latest"
try {
    $mockRelease = Invoke-RestMethod -Uri $apiUrl -Method Get -Headers @{
        "User-Agent" = "PCRoomManager-GUI-Test"
        "Accept" = "application/vnd.github+json"
    } -TimeoutSec 8
} catch {
    throw "疑似Release APIへ接続できません。Dockerのno-updateシナリオとFiddlerのAutoResponderを確認してください。詳細: $($_.Exception.Message)"
}
if ([string]$mockRelease.tag_name -ne "v0.0.0") {
    throw "Fiddlerの差し替え確認に失敗しました。期待値 v0.0.0 / 実際 $($mockRelease.tag_name)。実GitHubへ接続している可能性があるため中止します。"
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("PCRoomManager-GuiTest-" + [guid]::NewGuid().ToString("N"))
$appDir = Join-Path $testRoot "PCRoomManager"
$appPath = Join-Path $appDir "PCRoomManager.ps1"
$process = $null
$results = New-Object System.Collections.Generic.List[string]
$mainTitle = "PC教室 リモート管理"
$normalPcName = "PCRM-TEST-01"
$teacherPcName = "PCRM-TEACHER-01"

function Add-TestResult {
    param([string]$Name)
    $results.Add($Name)
    Write-Host "[PASS] $Name" -ForegroundColor Green
}

function Get-DesktopWindows {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $root.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition
    )
}

function Get-ProcessWindows {
    param([System.Diagnostics.Process]$TargetProcess)
    $TargetProcess.Refresh()
    foreach ($thread in $TargetProcess.Threads) {
        foreach ($handle in [PcrmNativeWindowEnumerator]::Enumerate([uint32]$thread.Id)) {
            try {
                $window = [System.Windows.Automation.AutomationElement]::FromHandle($handle)
                if ($window) { $window }
            } catch { $null = $_ }
        }
    }
}

function Get-WindowDiagnostics {
    param([System.Diagnostics.Process]$TargetProcess)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($thread in $TargetProcess.Threads) {
        foreach ($handle in [PcrmNativeWindowEnumerator]::Enumerate([uint32]$thread.Id)) {
            $nativeTitle = [PcrmNativeWindowEnumerator]::GetTitle($handle)
            try {
                $window = [System.Windows.Automation.AutomationElement]::FromHandle($handle)
                $current = $window.Current
                $lines.Add(("PID={0}; TID={1}; HWND=0x{2:X}; NativeTitle=[{3}]; Type={4}; UIAName=[{5}]" -f
                    $TargetProcess.Id, $thread.Id, $handle.ToInt64(), $nativeTitle,
                    $current.ControlType.ProgrammaticName, $current.Name))
            } catch {
                $lines.Add(("PID={0}; TID={1}; HWND=0x{2:X}; NativeTitle=[{3}]; UIA取得失敗={4}" -f
                    $TargetProcess.Id, $thread.Id, $handle.ToInt64(), $nativeTitle, $_.Exception.Message))
            }
        }
    }
    $lines -join [Environment]::NewLine
}

function Wait-MainWindow {
    param([System.Diagnostics.Process]$TargetProcess, [int]$TimeoutSeconds)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        $TargetProcess.Refresh()
        # メインフォームは従来どおりデスクトップUIAツリーから取得する。
        # FromHandleで取得した要素は、WinForms子コントロールの検索結果が
        # 従来と異なる環境があったため、座席ボタン検索のルートには使用しない。
        foreach ($window in (Get-DesktopWindows)) {
            try {
                $current = $window.Current
                if ($current.ProcessId -eq [int]$TargetProcess.Id -and
                    $current.ControlType -eq [System.Windows.Automation.ControlType]::Window -and
                    $current.Name -eq $mainTitle) { return $window }
            } catch { $null = $_ }
        }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "メインウィンドウが $TimeoutSeconds 秒以内に見つかりませんでした。"
}

function Wait-Dialog {
    param([System.Diagnostics.Process]$TargetProcess, [string]$Title, [int]$TimeoutSeconds = 8)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        foreach ($window in (Get-ProcessWindows -TargetProcess $TargetProcess)) {
            try {
                if ($window.Current.Name -eq $Title) { return $window }
            } catch { $null = $_ }
        }

        # Win32スレッド列挙でも取得できない特殊な環境向けに、デスクトップUIAも最後に確認する。
        foreach ($window in (Get-DesktopWindows)) {
            try {
                $current = $window.Current
                if ($current.Name -eq $Title -and $current.ProcessId -eq [int]$TargetProcess.Id) {
                    Write-Host "[INFO] ダイアログをデスクトップ列挙による検索で検出しました。" -ForegroundColor Yellow
                    return $window
                }
            } catch { $null = $_ }
        }
        Start-Sleep -Milliseconds 150
    } while ([DateTime]::UtcNow -lt $deadline)

    $diagnostics = Get-WindowDiagnostics -TargetProcess $TargetProcess
    $message = "ダイアログ「{0}」が見つかりませんでした。対象PID={1}" -f $Title, $TargetProcess.Id
    $message += [Environment]::NewLine + "対象プロセスのスレッドウィンドウ:" + [Environment]::NewLine + $diagnostics
    throw $message
}

function Find-Button {
    param([System.Windows.Automation.AutomationElement]$Root, [string]$Name)
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button
    )
    $buttons = $Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)
    foreach ($button in $buttons) {
        try { if ($button.Current.Name -eq $Name) { return $button } } catch { $null = $_ }
    }
    throw "ボタンが見つかりません: $Name"
}

function Invoke-UiButton {
    param([System.Windows.Automation.AutomationElement]$Button)
    $pattern = $Button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
    ([System.Windows.Automation.InvokePattern]$pattern).Invoke()
}

function Invoke-ButtonClick {
    param([System.Windows.Automation.AutomationElement]$Root, [string]$Name)
    Invoke-UiButton -Button (Find-Button -Root $Root -Name $Name)
}

function Invoke-DialogChoice {
    param(
        [System.Windows.Automation.AutomationElement]$Dialog,
        [ValidateSet("Yes", "No", "OK", "Cancel", "Add")][string]$Choice
    )
    $names = switch ($Choice) {
        # WindowsのMessageBoxはUIA Nameにアクセスキーを含める場合がある。
        "Yes" { @("はい(Y)", "はい", "Yes") }
        "No" { @("いいえ(N)", "いいえ", "No") }
        "OK" { @("OK") }
        "Cancel" { @("キャンセル", "Cancel") }
        "Add" { @("追加", "Add") }
    }
    foreach ($name in $names) {
        try {
            Invoke-UiButton -Button (Find-Button -Root $Dialog -Name $name)
            return
        } catch { $null = $_ }
    }

    # UIAで子ボタンを取得できない場合は、ダイアログのHWNDからWin32子ボタンを操作する。
    try {
        $handle = [IntPtr]$Dialog.Current.NativeWindowHandle
        if ($handle -ne [IntPtr]::Zero) {
            $clickedName = [PcrmNativeWindowEnumerator]::ClickChildButton($handle, [string[]]$names)
            if ($clickedName) {
                Write-Host "[INFO] ダイアログ選択肢をWin32経由で操作しました: $clickedName" -ForegroundColor Yellow
                return
            }
        }
    } catch { $null = $_ }

    $elementNames = Get-ElementNames -Root $Dialog
    throw "ダイアログ「$($Dialog.Current.Name)」に選択肢 $Choice が見つかりません。UIA子要素: $elementNames"
}

function Get-ElementNames {
    param([System.Windows.Automation.AutomationElement]$Root)
    $all = $Root.FindAll(
        [System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition
    )
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($item in $all) {
        try { if ($item.Current.Name) { $names.Add([string]$item.Current.Name) } } catch { $null = $_ }
    }
    $names -join [Environment]::NewLine
}

function Find-SeatButton {
    param([System.Windows.Automation.AutomationElement]$Root, [string]$PcName)
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button
    )
    $buttons = $Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)
    foreach ($button in $buttons) {
        try {
            $accessibleName = [string]$button.Current.Name
            # 先生用PCは表示名の先頭に [T] と改行が付くため、識別表示を除去してPC名を照合する。
            $normalizedName = $accessibleName -replace '^\[T\]\s*', ''
            if ($normalizedName.StartsWith($PcName, [StringComparison]::Ordinal)) { return $button }
        } catch { $null = $_ }
    }
    $availableNames = @($buttons | ForEach-Object {
        try { [string]$_.Current.Name } catch { '' }
    }) -join ' / '
    throw "座席ボタンが見つかりません: $PcName。検出したボタン名: $availableNames"
}

try {
    [void](New-Item -ItemType Directory -Path $appDir -Force)
    Copy-Item -LiteralPath $appSource -Destination $appPath -Force

    $pcList = @(
        [ordered]@{ Name = $normalPcName; IP = "192.0.2.10"; MAC = "02-00-00-00-00-10"; X = 20; Y = 110 },
        [ordered]@{ Name = $teacherPcName; IP = "192.0.2.11"; MAC = "02-00-00-00-00-11"; X = 138; Y = 110 }
    )
    $pcList | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $appDir "pc_list.json") -Encoding UTF8
    [ordered]@{
        ProtectEnabled = $true
        TeacherPCs = @($teacherPcName)
        WindowWidth = 1100
        WindowHeight = 780
    } | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $appDir "config.json") -Encoding UTF8

    $powerShellExe = Join-Path $PSHOME "powershell.exe"
    $arguments = @("-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-File", ('"{0}"' -f $appPath))
    $process = Start-Process -FilePath $powerShellExe -ArgumentList $arguments -WorkingDirectory $appDir -PassThru
    $main = Wait-MainWindow -TargetProcess $process -TimeoutSeconds $StartupTimeoutSeconds
    Add-TestResult "アプリ起動・メインウィンドウ表示"

    Invoke-UiButton -Button (Find-SeatButton -Root $main -PcName $normalPcName)
    Invoke-ButtonClick -Root $main -Name "[-] 全解除"
    Invoke-ButtonClick -Root $main -Name "[+] 全選択"
    Invoke-ButtonClick -Root $main -Name "[-] 全解除"
    Add-TestResult "座席選択・全選択・全解除"

    # すべてのリモート操作は共通確認で「いいえ」を選択し、コマンドを実行しない。
    Invoke-UiButton -Button (Find-SeatButton -Root $main -PcName $normalPcName)
    foreach ($actionButton in @("[WOL] 電源ON", "[OFF] シャットダウン", "[RST] 再起動", "[OUT] サインアウト")) {
        $main = Wait-MainWindow -TargetProcess $process -TimeoutSeconds 5
        Invoke-ButtonClick -Root $main -Name $actionButton
        $dialog = Wait-Dialog -TargetProcess $process -Title "操作実行の確認"
        if ((Get-ElementNames -Root $dialog) -notmatch [regex]::Escape($normalPcName)) {
            throw "$actionButton の確認ダイアログに対象PC名が表示されていません。"
        }
        Invoke-DialogChoice -Dialog $dialog -Choice No
    }
    Add-TestResult "WOL・シャットダウン・再起動・サインアウトの確認とキャンセル"

    $main = Wait-MainWindow -TargetProcess $process -TimeoutSeconds 5
    Invoke-ButtonClick -Root $main -Name "[MSG] メッセージ送信"
    $messageDialog = Wait-Dialog -TargetProcess $process -Title "メッセージ送信"
    $editCondition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit
    )
    $editFields = $messageDialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($editFields.Count -lt 1) { throw "メッセージ入力欄が見つかりません。" }
    $valuePattern = $editFields[0].GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    ([System.Windows.Automation.ValuePattern]$valuePattern).SetValue("PCRoomManager GUI test - cancel")
    Invoke-DialogChoice -Dialog $messageDialog -Choice OK
    $confirm = Wait-Dialog -TargetProcess $process -Title "操作実行の確認"
    Invoke-DialogChoice -Dialog $confirm -Choice No
    Add-TestResult "メッセージ入力・送信前キャンセル"

    $main = Wait-MainWindow -TargetProcess $process -TimeoutSeconds 5
    Invoke-ButtonClick -Root $main -Name "[-] 全解除"
    Invoke-UiButton -Button (Find-SeatButton -Root $main -PcName $teacherPcName)
    Invoke-ButtonClick -Root $main -Name "[WOL] 電源ON"
    $confirm = Wait-Dialog -TargetProcess $process -Title "操作実行の確認"
    Invoke-DialogChoice -Dialog $confirm -Choice Yes
    $teacherDialog = Wait-Dialog -TargetProcess $process -Title "先生用PC保護"
    if ((Get-ElementNames -Root $teacherDialog) -notmatch [regex]::Escape($teacherPcName)) {
        throw "先生用PC保護ダイアログに対象PC名が表示されていません。"
    }
    Invoke-DialogChoice -Dialog $teacherDialog -Choice No
    Add-TestResult "先生用PC保護の確認とキャンセル"

    $main = Wait-MainWindow -TargetProcess $process -TimeoutSeconds 5
    Invoke-ButtonClick -Root $main -Name "[構成編集]"
    $main = Wait-MainWindow -TargetProcess $process -TimeoutSeconds 5
    Invoke-ButtonClick -Root $main -Name "[+PC] PC追加"
    $addDialog = Wait-Dialog -TargetProcess $process -Title "PC追加"
    $editFields = $addDialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($editFields.Count -lt 3) { throw "PC追加ダイアログの入力欄が3つ見つかりません。" }
    $values = @("PCRM-TEST-02", "192.0.2.12", "02-00-00-00-00-12")
    for ($index = 0; $index -lt 3; $index++) {
        $pattern = $editFields[$index].GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        ([System.Windows.Automation.ValuePattern]$pattern).SetValue($values[$index])
    }
    Invoke-DialogChoice -Dialog $addDialog -Choice Add
    $main = Wait-MainWindow -TargetProcess $process -TimeoutSeconds 5
    $null = Find-SeatButton -Root $main -PcName "PCRM-TEST-02"
    Invoke-ButtonClick -Root $main -Name "[構成編集] 終了"
    Start-Sleep -Milliseconds 500

    $savedList = @(Get-Content -LiteralPath (Join-Path $appDir "pc_list.json") -Raw -Encoding UTF8 | ConvertFrom-Json)
    if (@($savedList | Where-Object { $_.Name -eq "PCRM-TEST-02" }).Count -ne 1) {
        throw "PC追加後のpc_list.json保存を確認できません。"
    }
    Add-TestResult "PC追加・編集モード終了・pc_list.json保存"

    Write-Host ""
    Write-Host ("GUIテスト完了: {0}項目成功" -f $results.Count) -ForegroundColor Cyan
    Write-Host "テスト対象は一時フォルダー内のコピーです。リモート操作コマンドはすべて確認画面でキャンセルしています。"
    if ($KeepTestData) { Write-Host "テストデータ: $testRoot" }
}
finally {
    if ($process) {
        try {
            $process.Refresh()
            if (-not $process.HasExited) {
                $null = $process.CloseMainWindow()
                if (-not $process.WaitForExit(5000)) {
                    Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
                }
            }
        } catch { $null = $_ }
    }
    if (-not $KeepTestData -and (Test-Path -LiteralPath $testRoot)) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
