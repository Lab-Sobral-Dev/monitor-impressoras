param([string[]]$Hosts, [int]$Wait = 60)
. "$PSScriptRoot\lib-hosts.ps1"
$hs = Invoke-Zbx 'host.get' @{ filter = @{ host = $Hosts }; output = @('hostid', 'host') }
if ($Wait) { Start-Sleep $Wait; [void](Invoke-CheckNow $hs.hostid); Start-Sleep $Wait }
foreach ($h in $hs) {
  "===== $($h.host)"
  Invoke-Zbx 'item.get' @{ hostids = $h.hostid; output = @('key_', 'name', 'lastvalue', 'state', 'error', 'units'); sortfield = 'key_' } |
    Where-Object { $_.key_ -ne 'printer.supplies.walk' } |
    ForEach-Object { "  {0,-36} = {1} {2} {3}" -f $_.key_, $_.lastvalue, $_.units, $(if ($_.state -eq '1') { "[NAO SUPORTADO: $($_.error)]" }) }
  $inv = (Invoke-Zbx 'host.get' @{ hostids = $h.hostid; output = @('hostid'); selectInventory = @('model', 'serialno_a', 'macaddress_a', 'name') }).inventory
  "  inventario: modelo=$($inv.model) serie=$($inv.serialno_a) mac=$($inv.macaddress_a) nome=$($inv.name)"
  Invoke-Zbx 'problem.get' @{ hostids = $h.hostid; output = @('name', 'severity') } | ForEach-Object { "  PROBLEMA [sev $($_.severity)] $($_.name)" }
}
