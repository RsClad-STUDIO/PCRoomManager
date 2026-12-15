[CmdletBinding()]
param(
    [string]$ReleaseApiUrl = "http://127.0.0.1:8080/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest",
    [int]$ExpectedApiStatusCode = 0,
    [switch]$ExpectedDownloadFailure,
    [switch]$ExpectedTransportFailure,
    [switch]$ExpectedPackageValidationFailure
)

$ErrorActionPreference = "Stop"
$InformationPreference = "Continue"
$failureModes = @()
if ($ExpectedDownloadFailure) { $failureModes += "download" }
if ($ExpectedTransportFailure) { $failureModes += "transport" }
if ($ExpectedPackageValidationFailure) { $failureModes += "package" }
if ($failureModes.Count -gt 1) { throw "失敗シナリオ用スイッチは同時に1つだけ指定してください。" }
if ($ExpectedApiStatusCode -ne 0 -and ($ExpectedApiStatusCode -lt 300 -or $ExpectedApiStatusCode -gt 599)) {
    throw "ExpectedApiStatusCode は300～599、または未指定の0を指定してください。"
}
$repoRoot = Split-Path -Parent $PSScriptRoot
$appPath = Join-Path $repoRoot "PCRoomManager.ps1"

if (-not (Test-Path -LiteralPath $appPath -PathType Leaf)) {
    throw "PCRoomManager.ps1 が見つかりません: $appPath"
}

function Get-HttpStatusCode {
    param([Parameter(Mandatory=$true)][string]$Url)

    $request = [Net.HttpWebRequest]::Create($Url)
    $request.Method = "GET"
    $request.UserAgent = "PCRoomManager-Download-Test"
    $request.Accept = "application/vnd.github+json"
    $request.Timeout = 10000
    $request.AllowAutoRedirect = $false
    try {
        $response = $request.GetResponse()
        try { return [int]$response.StatusCode }
        finally { $response.Dispose() }
    } catch [Net.WebException] {
        if ($_.Exception.Response) {
            try { return [int]$_.Exception.Response.StatusCode }
            finally { $_.Exception.Response.Dispose() }
        }
        throw
    }
}

function Invoke-EmbeddedUpdateScript {
    param(
        [Parameter(Mandatory=$true)][string]$ScriptText,
        [Parameter(Mandatory=$true)][hashtable]$Argument
    )

    $runspace = $null
    $powerShell = $null
    try {
        $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $runspace.ApartmentState = [System.Threading.ApartmentState]::MTA
        $runspace.Open()
        $powerShell = [PowerShell]::Create()
        $powerShell.Runspace = $runspace
        [void]$powerShell.AddScript($ScriptText).AddArgument($Argument)
        $output = $powerShell.Invoke()
        if ($powerShell.Streams.Error.Count -gt 0) {
            $errors = ($powerShell.Streams.Error | ForEach-Object { $_.ToString() }) -join "; "
            throw "更新Runspaceでエラーが発生しました: $errors"
        }
        if ($output.Count -eq 0) { throw "更新Runspaceから結果を取得できませんでした。" }
        return $output[$output.Count - 1]
    } finally {
        if ($powerShell) {
            try { $powerShell.Dispose() } catch { $null = $_ }
        }
        if ($runspace) {
            try { $runspace.Close(); $runspace.Dispose() } catch { $null = $_ }
        }
    }
}

$downloadResult = $null
$expectedFailureTempRoot = $null

try {
    $apiUri = [Uri]$ReleaseApiUrl
    if ($apiUri.Scheme -ne "http" -or $apiUri.Host -notin @("127.0.0.1", "localhost") -or $apiUri.Port -ne 8080 -or $apiUri.AbsolutePath -ne "/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest") {
        throw "安全確認: Release API URLはローカル疑似サーバーの8080番ポートに限定しています。"
    }

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($appPath, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        throw "PCRoomManager.ps1 のParserエラー: $($parseErrors[0].Message)"
    }

    # アプリ本体の更新確認・ダウンロード用here-stringをASTから取得する。
    $scriptTexts = @{}
    foreach ($scriptName in @("checkScript", "downloadScript")) {
        $assignments = $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
            $node.Left.VariablePath.UserPath -eq $scriptName
        }, $true)

        if ($assignments.Count -ne 1) {
            throw "アプリ内の $scriptName 代入文を一意に取得できません: $($assignments.Count) 件"
        }

        $stringNodes = @($assignments[0].Right.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
        }, $true))

        if ($stringNodes.Count -ne 1) {
            throw "アプリ内の $scriptName here-stringを一意に取得できません: $($stringNodes.Count) 件"
        }
        $scriptTexts[$scriptName] = $stringNodes[0].Value
    }

    Write-Information -MessageData "[INFO] アプリ本体と同じ更新確認スクリプトを専用Runspaceで実行します。"
    $checkResult = Invoke-EmbeddedUpdateScript -ScriptText $scriptTexts.checkScript -Argument @{
        ReleaseApiUrl = $ReleaseApiUrl
        CurrentVersion = "0.0.0-dev"
    }

    if (-not $checkResult.Available -and $checkResult.Error) {
        if ($ExpectedApiStatusCode -eq 0) {
            throw "更新確認APIがエラーを返しました（期待HTTPステータス未指定）: $($checkResult.Error)"
        }

        $actualStatusCode = Get-HttpStatusCode -Url $ReleaseApiUrl
        if ($actualStatusCode -ne $ExpectedApiStatusCode) {
            throw "APIエラーのHTTPステータスが一致しません。期待: $ExpectedApiStatusCode / 実際: $actualStatusCode"
        }
        if ($checkResult.Available -ne $false) {
            throw "APIエラー時に更新可能と判定されました。"
        }

        Write-Information -MessageData "[PASS] アプリ本体の更新確認処理がAPIエラーを捕捉"
        Write-Information -MessageData "[PASS] 更新可能と誤判定せず処理を終了 (HTTP: $actualStatusCode / 段階: $($checkResult.Stage))"
        Write-Information -MessageData "[INFO] ダウンロードRunspace・Updaterは起動していません。既存ファイルは変更していません。"
        return
    }

    if ($ExpectedApiStatusCode -ne 0) {
        throw "指定されたHTTP $ExpectedApiStatusCode が発生しませんでした。"
    }
    if (-not $checkResult.Available) {
        $reason = if ($checkResult.Error) { [string]$checkResult.Error } else { "更新情報を取得できませんでした。" }
        throw "更新確認に失敗しました: $reason"
    }

    $version = [string]$checkResult.Version
    $zipName = [string]$checkResult.ZipName
    $releaseInfo = @{
        Version = $version
        ZipName = $zipName
        ZipUrl = [string]$checkResult.ZipUrl
        HashUrl = [string]$checkResult.HashUrl
    }

    foreach ($assetUrl in @($releaseInfo.ZipUrl, $releaseInfo.HashUrl)) {
        $uri = [Uri]$assetUrl
        if ($uri.Scheme -ne "http" -or $uri.Host -notin @("127.0.0.1", "localhost") -or $uri.Port -ne 8080) {
            throw "安全確認: アセットURLがローカルHTTPではありません: $assetUrl"
        }
    }

    Write-Information -MessageData "[INFO] アプリ本体と同じダウンロード・検証スクリプトを専用Runspaceで実行します。"
    $downloadResult = Invoke-EmbeddedUpdateScript -ScriptText $scriptTexts.downloadScript -Argument $releaseInfo

    if ($ExpectedDownloadFailure) {
        if ($ExpectedPackageValidationFailure) { throw "ExpectedDownloadFailure と ExpectedPackageValidationFailure は同時に指定できません。" }
        if (-not $downloadResult -or $downloadResult.Success -or -not $downloadResult.Error) {
            throw "ZIP途中切断時にダウンロード失敗として検出されませんでした。"
        }
        if (-not $downloadResult.TempRoot -or -not (Test-Path -LiteralPath $downloadResult.TempRoot -PathType Container)) {
            throw "失敗時の一時フォルダーを確認できません。"
        }

        $expectedFailureTempRoot = [string]$downloadResult.TempRoot
        $partialZipPath = Join-Path $expectedFailureTempRoot $zipName
        $hashPath = "$partialZipPath.sha256"
        if (-not (Test-Path -LiteralPath $partialZipPath -PathType Leaf)) {
            throw "途中切断されたZIPの部分ファイルが確認できません。"
        }
        if ((Get-Item -LiteralPath $partialZipPath).Length -le 0) {
            throw "途中切断されたZIPの受信データが空です。"
        }
        if (Test-Path -LiteralPath $hashPath -PathType Leaf) {
            throw "ZIP受信失敗後にSHA-256ファイルまで取得されています。処理順序を確認してください。"
        }

        Write-Information -MessageData "[PASS] ZIP本体のHTTP応答途中切断をダウンロード失敗として検出"
        Write-Information -MessageData "[PASS] 不完全なZIPを検証・展開・Updater引き継ぎへ進めない"
        Write-Information -MessageData "[INFO] 部分ZIPはテスト終了時に一時フォルダーごと削除します。"
    } elseif ($ExpectedTransportFailure) {
        if (-not $downloadResult -or $downloadResult.Success -or -not $downloadResult.Error) {
            throw "URL/HTTP応答の異常がダウンロード段階で拒否されませんでした。"
        }
        if (-not $downloadResult.TempRoot -or -not (Test-Path -LiteralPath $downloadResult.TempRoot -PathType Container)) {
            throw "通信失敗時の一時フォルダーを確認できません。"
        }
        $expectedFailureTempRoot = [string]$downloadResult.TempRoot
        $partialZipPath = Join-Path $expectedFailureTempRoot $zipName
        $hashPath = "$partialZipPath.sha256"
        if (Test-Path -LiteralPath $partialZipPath) { throw "拒否されたアセットのZIPファイルが作成されています。" }
        if (Test-Path -LiteralPath $hashPath) { throw "ZIP取得失敗後にSHA-256ファイルまで取得されています。" }
        Write-Information -MessageData "[PASS] URLリダイレクトまたはサイズ上限超過をダウンロード段階で拒否"
        Write-Information -MessageData "[INFO] ZIP/チェックサムのファイル作成前に停止し、Updaterは起動していません。"
    } elseif ($ExpectedPackageValidationFailure) {
        if (-not $downloadResult -or $downloadResult.Success -or -not $downloadResult.Error) {
            throw "ZIP構造または電子署名が不正な更新パッケージが拒否されませんでした。"
        }
        Write-Information -MessageData "[PASS] ZIP構造または電子署名が不正な更新パッケージをアプリ側で拒否"
        Write-Information -MessageData "[INFO] Updaterは起動していません。アプリ本体・既存ファイルは変更していません。"
    } else {
        if (-not $downloadResult -or -not $downloadResult.Success) {
            $reason = if ($downloadResult -and $downloadResult.Error) { [string]$downloadResult.Error } else { "結果を取得できませんでした。" }
            throw "更新パッケージの取得・検証に失敗しました: $reason"
        }

        if (-not (Test-Path -LiteralPath $downloadResult.ZipPath -PathType Leaf)) {
            throw "検証済みZIPが一時フォルダーに見つかりません。"
        }
        if (-not (Test-Path -LiteralPath $downloadResult.UpdaterPath -PathType Leaf)) {
            throw "ZIP内のUpdate-Application.ps1が見つかりません。"
        }

        Write-Information -MessageData "[PASS] アプリ本体の更新確認処理でRelease APIからアセット情報を取得"
        Write-Information -MessageData "[PASS] ZIPとSHA-256ファイルをダウンロード"
        Write-Information -MessageData "[PASS] ZIPのSHA-256照合"
        Write-Information -MessageData "[PASS] 展開前のZIP構造・署名・内部ファイルSHA-256検証と安全な展開"
        Write-Information -MessageData "[PASS] PCRoomManager.ps1のSHA-256検証"
        Write-Information -MessageData "[PASS] Update-Application.ps1のSHA-256検証"
        Write-Information -MessageData "[INFO] Updaterは起動していません。アプリ本体・既存ファイルは変更していません。"
    }
}
finally {
    if ($downloadResult -and $downloadResult.TempRoot -and (Test-Path -LiteralPath $downloadResult.TempRoot -PathType Container)) {
        Remove-Item -LiteralPath $downloadResult.TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        Write-Information -MessageData "[INFO] テスト用一時ファイルを削除しました。"
    }
}

if ($ExpectedDownloadFailure -or $ExpectedTransportFailure) {
    if (-not $expectedFailureTempRoot) {
        throw "ZIP途中切断テストの一時フォルダー情報がありません。"
    }
    if (Test-Path -LiteralPath $expectedFailureTempRoot) {
        throw "ZIP途中切断テストの一時フォルダーが削除されていません: $expectedFailureTempRoot"
    }
    if ($ExpectedDownloadFailure) {
        Write-Information -MessageData "[PASS] ZIP途中切断で生成された部分ファイルと一時フォルダーを削除"
    } else {
        Write-Information -MessageData "[PASS] URL/HTTP異常時の一時フォルダーを削除"
    }
    Write-Information -MessageData "[INFO] Updaterは起動していません。アプリ本体・既存ファイルは変更していません。"
}
