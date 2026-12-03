. "$PSScriptRoot\lib-zabbix.ps1"
. "$PSScriptRoot\lib-snmp.ps1"
$h = (Invoke-Zbx 'host.get' @{ filter = @{ host = 'IMP-Producao-98' } }).hostid
Invoke-Zbx 'item.get' @{ hostids = $h; filter = @{ key_ = @('printer.errors', 'printer.mac') }; output = @('key_', 'state', 'error', 'lastclock') } |
  ForEach-Object { "$($_.key_) state=$($_.state) clock=$($_.lastclock) err=$($_.error)" }
'--- SNMP direto na .98'
'erros:'; Invoke-SnmpWalk '192.86.221.98' '1.3.6.1.2.1.25.3.5.1.2' -Max 3 -Hex | Format-Table -AutoSize | Out-String
'mac:'; Invoke-SnmpWalk '192.86.221.98' '1.3.6.1.2.1.2.2.1.6' -Max 5 -Hex | Format-Table -AutoSize | Out-String
'--- alerta fora do ar (.101 / .210)'
$ids = @((Invoke-Zbx 'host.get' @{ filter = @{ host = @('IMP-Qualidade-101', 'IMP-SemSetor-210') } }).hostid)
Invoke-Zbx 'trigger.get' @{ hostids = $ids; search = @{ description = 'fora do ar' }; output = @('value', 'state', 'error'); selectHosts = @('host') } |
  ForEach-Object { "$($_.hosts[0].host) value=$($_.value) state=$($_.state) $($_.error)" }
