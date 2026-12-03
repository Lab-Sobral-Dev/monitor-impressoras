# Cliente mínimo da API do Zabbix. O token nunca é impresso.
$script:ZbxUrl = 'http://192.86.221.216/api_jsonrpc.php'
$script:ZbxToken = (Get-Content 'C:\Users\vsantos\zabbix_token.txt' -Raw).Trim()
$script:ZbxId = 0
function Invoke-Zbx([string]$Method, $Params) {
    $script:ZbxId++
    $body = @{ jsonrpc = '2.0'; method = $Method; params = $Params; id = $script:ZbxId } | ConvertTo-Json -Depth 30 -Compress
    $r = Invoke-RestMethod -Uri $script:ZbxUrl -Method Post -ContentType 'application/json-rpc; charset=utf-8' `
        -Headers @{ Authorization = "Bearer $script:ZbxToken" } -Body ([Text.Encoding]::UTF8.GetBytes($body))
    if ($r.error) { throw "Zabbix $Method falhou: $($r.error.message) $($r.error.data)" }
    $r.result
}
# UUID determinístico (32 hex) a partir de um texto — mantém a importação idempotente
function Get-Uuid([string]$s) {
    $h = [Security.Cryptography.MD5]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes("imp-sobral:$s"))
    $h[6] = ($h[6] -band 0x0F) -bor 0x40; $h[8] = ($h[8] -band 0x3F) -bor 0x80
    ($h | ForEach-Object { $_.ToString('x2') }) -join ''
}
