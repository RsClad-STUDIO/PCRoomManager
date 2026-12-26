#requires -Version 5.1
function Get-PCRoomManagerInstanceMutexNameFromSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
        [string]$AppScriptPath
    )

    $tokens = $null
    $parseErrors = $null
    $scriptAst = [System.Management.Automation.Language.Parser]::ParseFile($AppScriptPath,[ref]$tokens,[ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        throw "PCRoomManager.ps1の構文解析に失敗しました: $AppScriptPath"
    }

    $functionAst = $scriptAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Get-PCRoomManagerInstanceMutexName'
    },$true)
    if (-not $functionAst) {
        throw 'Mutex名生成関数がPCRoomManager.ps1に見つかりません。'
    }

    . ([scriptblock]::Create($functionAst.Extent.Text))
    return (Get-PCRoomManagerInstanceMutexName -ScriptPath $AppScriptPath)
}
