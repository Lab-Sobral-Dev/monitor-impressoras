# Confere a sintaxe de todos os .ps1/.psm1 versionados, sem executar nenhum.
$raiz = (Resolve-Path "$PSScriptRoot\..\..").Path
$ruins = 0; $total = 0
foreach ($arquivo in (git -C $raiz ls-files '*.ps1' '*.psm1')) {
    $erros = $null; $tokens = $null
    [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $raiz $arquivo), [ref]$tokens, [ref]$erros)
    $total++
    foreach ($e in $erros) { $ruins++; Write-Output "${arquivo}:$($e.Extent.StartLineNumber): $($e.Message)" }
}
Write-Output "$total arquivos, $ruins erro(s) de sintaxe"
if ($ruins -gt 0 -or $total -eq 0) { exit 1 }
exit 0
