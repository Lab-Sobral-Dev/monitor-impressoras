param([int]$Wait = 0)
. "$PSScriptRoot\lib-hosts.ps1"
$grp = (Invoke-Zbx 'hostgroup.get' @{ filter = @{ name = 'Impressoras LAN' }; output = @('groupid') }).groupid
$hs = Invoke-Zbx 'host.get' @{ groupids = $grp; output = @('hostid', 'host'); selectParentTemplates = @('host'); selectInventory = @('model', 'serialno_a', 'macaddress_a', 'location'); selectHostGroups = @('name'); selectTags = 'extend'; sortfield = 'host' }
if ($Wait) { [void](Invoke-CheckNow $hs.hostid); Start-Sleep $Wait; [void](Invoke-CheckNow $hs.hostid); Start-Sleep $Wait
  $hs = Invoke-Zbx 'host.get' @{ groupids = $grp; output = @('hostid', 'host'); selectParentTemplates = @('host'); selectInventory = @('model', 'serialno_a', 'macaddress_a', 'location'); selectHostGroups = @('name'); selectTags = 'extend'; sortfield = 'host' } }
$it = Invoke-Zbx 'item.get' @{ hostids = $hs.hostid; output = @('hostid', 'key_', 'lastvalue', 'state', 'lastclock', 'error'); search = @{ key_ = 'printer.' } }
"hosts no grupo: $(@($hs).Count)"
foreach ($h in $hs) {
  $mine = $it | Where-Object { $_.hostid -eq $h.hostid }
  $v = { param($k) ($mine | Where-Object { $_.key_ -eq $k }).lastvalue }
  $sup = ($mine | Where-Object { $_.key_ -like 'printer.supply.pct*' -and $_.state -eq '0' -and $_.lastclock -ne '0' } | ForEach-Object { [math]::Round([double]$_.lastvalue) }) -join '/'
  "{0,-22} tpl={1,-28} setor={2,-13} modelo={3,-32} serie={4,-15} pag={5,-7} erros={6,-25} sup=[{7}]" -f $h.host, ($h.parentTemplates.host -join ','), (($h.tags | ? tag -eq 'setor').value), $h.inventory.model, $h.inventory.serialno_a, (& $v 'printer.pages'), (& $v 'printer.errors.text'), $sup
}
"--- problemas abertos"
Invoke-Zbx 'trigger.get' @{ groupids = $grp; only_true = $true; filter = @{ value = 1 }; output = @('description', 'priority'); selectHosts = @('host'); expandDescription = $true; monitored = $true } | Sort-Object { $_.hosts[0].host } | ForEach-Object { "  [{0}] {1,-22} {2}" -f $_.priority, $_.hosts[0].host, $_.description }
