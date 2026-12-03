. "$PSScriptRoot\lib-hosts.ps1"
$hs = Invoke-Zbx 'host.get' @{ filter = @{ host = @('IMP-Financeiro-HP-32', 'IMP-RH-Canon-13') }; output = @('hostid', 'host') }
foreach ($h in $hs) { Set-PrinterHost $h.hostid $(if ($h.host -like '*-32') { 2 } else { 1 }); "aplicado: $($h.host)" }
"itens forçados: " + (Invoke-CheckNow $hs.hostid)
