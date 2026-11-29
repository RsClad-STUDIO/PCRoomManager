[CmdletBinding()]
param(
    [string]$ReleaseApiUrl = "http://127.0.0.1:8080/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest"
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$appPath = Join-Path $repoRoot "PCRoomManager.ps1"

if (-not (Test-Path -LiteralPath $appPath -PathType Leaf)) {
    throw "PCRoomManager.ps1 が見つかりません: $appPath"
}

$runspace = $null
$powerShell = $null
$result = $null

try {
    $apiUri = [Uri]$ReleaseApiUrl
    if ($apiUri.Scheme -ne "http" -or $apiUri.Host -notin @("127.0.0.1", "localhost") -or $apiUri.Port -ne 8080 -or $apiUri.AbsolutePath -ne "/api/repos/RsClad-STUDIO/PCRoomManager/releases/latest") {
        throw "安全確認: Release API URLはローカル疑似サーバーの8080番ポートに限定しています。"
    }
    Write-Host "[INFO] ローカル疑似Release APIを確認します: $ReleaseApiUrl"
    $releaseResponse = Invoke-RestMethod -Uri $ReleaseApiUrl -Method Get -TimeoutSec 10 -Headers @{ Accept = "application/vnd.github+json"; "User-Agent" = "PCRoomManager-Download-Test" }

    $tag = [string]$releaseResponse.tag_name
    if ($tag -notmatch '^v(?<Version>\d+\.\d+\.\d+)$') {
        throw "Release tagの形式が不正です: $tag"
    }
    $version = $Matches.Version
    $zipName = "PCRoomManager-$tag.zip"

    $zipAsset = @($releaseResponse.assets | Where-Object { $_.name -eq $zipName } | Select-Object -First 1)
    $hashAsset = @($releaseResponse.assets | Where-Object { $_.name -eq "$zipName.sha256" } | Select-Object -First 1)
    if ($zipAsset.Count -eq 0 -or $hashAsset.Count -eq 0) {
        throw "Release APIにZIPまたはSHA-256アセットがありません。"
    }

    foreach ($assetUrl in @([string]$zipAsset[0].browser_download_url, [string]$hashAsset[0].browser_download_url)) {
        $uri = [Uri]$assetUrl
        if ($uri.Scheme -ne "http" -or $uri.Host -notin @("127.0.0.1", "localhost") -or $uri.Port -ne 8080) {
            throw "安全確認: アセットURLがローカルHTTPではありません: $assetUrl"
        }
    }

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($appPath, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        throw "PCRoomManager.ps1 のParserエラー: $($parseErrors[0].Message)"
    }

    $assignments = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
        $node.Left.VariablePath.UserPath -eq "downloadScript"
    }, $true)

    if ($assignments.Count -ne 1) {
        throw "アプリ内のダウンロード処理の代入文を一意に取得できません: $($assignments.Count) 件"
    }

    # AssignmentStatementAst.Right は PipelineAst で包まれるため、
    # 右辺配下から here-string の StringConstantExpressionAst を取得する。
    $stringNodes = @($assignments[0].Right.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
    }, $true))

    if ($stringNodes.Count -ne 1) {
        throw "アプリ内のダウンロード処理 here-string を一意に取得できません: $($stringNodes.Count) 件"
    }

    $downloadScript = $stringNodes[0].Value
    $releaseInfo = @{
        Version = $version
        ZipName = $zipName
        ZipUrl = [string]$zipAsset[0].browser_download_url
        HashUrl = [string]$hashAsset[0].browser_download_url
    }

    Write-Host "[INFO] アプリ本体と同じダウンロード・検証スクリプトを専用Runspaceで実行します。"
    $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.ApartmentState = [System.Threading.ApartmentState]::MTA
    $runspace.Open()

    $powerShell = [PowerShell]::Create()
    $powerShell.Runspace = $runspace
    [void]$powerShell.AddScript($downloadScript).AddArgument($releaseInfo)
    $output = $powerShell.Invoke()

    if ($output.Count -gt 0) {
        $result = $output[$output.Count - 1]
    }
    if ($powerShell.Streams.Error.Count -gt 0) {
        $errors = ($powerShell.Streams.Error | ForEach-Object { $_.ToString() }) -join "; "
        throw "ダウンロードRunspaceでエラーが発生しました: $errors"
    }
    if (-not $result -or -not $result.Success) {
        $reason = if ($result -and $result.Error) { [string]$result.Error } else { "結果を取得できませんでした。" }
        throw "更新パッケージの取得・検証に失敗しました: $reason"
    }

    if (-not (Test-Path -LiteralPath $result.ZipPath -PathType Leaf)) {
        throw "検証済みZIPが一時フォルダーに見つかりません。"
    }
    if (-not (Test-Path -LiteralPath $result.UpdaterPath -PathType Leaf)) {
        throw "ZIP内のUpdate-Application.ps1が見つかりません。"
    }

    Write-Host "[PASS] Release APIからアセット情報を取得"
    Write-Host "[PASS] ZIPとSHA-256ファイルをダウンロード"
    Write-Host "[PASS] ZIPのSHA-256照合"
    Write-Host "[PASS] ZIP展開とrelease-manifest.json検証"
    Write-Host "[PASS] PCRoomManager.ps1のSHA-256検証"
    Write-Host "[PASS] Update-Application.ps1の存在確認"
    Write-Host "[INFO] Updaterは起動していません。アプリ本体・既存ファイルは変更していません。"
}
finally {
    if ($powerShell) {
        try { $powerShell.Dispose() } catch { $null = $_ }
    }
    if ($runspace) {
        try { $runspace.Close(); $runspace.Dispose() } catch { $null = $_ }
    }
    if ($result -and $result.TempRoot -and (Test-Path -LiteralPath $result.TempRoot -PathType Container)) {
        Remove-Item -LiteralPath $result.TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "[INFO] テスト用一時ファイルを削除しました。"
    }
}
