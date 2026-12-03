. "$PSScriptRoot\lib-zabbix.ps1"
$h = Invoke-Zbx 'host.get' @{ filter = @{ host = 'IMP-Producao-98' }; selectInterfaces = @('available', 'error', 'details') }
"interface: available=$($h.interfaces[0].available) erro=$($h.interfaces[0].error) detalhes=$($h.interfaces[0].details | ConvertTo-Json -Compress)"
Invoke-Zbx 'item.get' @{ hostids = $h.hostid; output = @('key_', 'snmp_oid', 'state', 'error', 'lastclock', 'status'); search = @{ key_ = 'printer.' } } |
  ForEach-Object { "{0,-30} status={1} state={2} clock={3} oid={4} {5}" -f $_.key_, $_.status, $_.state, $_.lastclock, $_.snmp_oid, $_.error }
