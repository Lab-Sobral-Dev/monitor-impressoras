# Aplica template, nome IMP-<Setor>-<octeto>, tag setor e inventário em todas as impressoras (idempotente)
. "$PSScriptRoot\lib-hosts.ps1"
# octeto = setor, versão SNMP (1 = v1, 2 = v2c)
$tabela = [ordered]@{
  '8' = 'Recepcao', 2;  '13' = 'RH', 1;  '20' = 'Contabilidade', 1;  '32' = 'Financeiro', 2;  '61' = 'Logistica', 2
  '77' = 'SemSetor', 2;  '92' = 'FisQuim', 1;  '97' = 'Producao', 2;  '98' = 'Producao', 2;  '99' = 'Qualidade', 1
  '101' = 'Qualidade', 1;  '111' = 'SemSetor', 1;  '130' = 'TIMkt', 1;  '177' = 'Validacao', 1;  '180' = 'Manut', 1;  '210' = 'SemSetor', 1
}
$grp = (Invoke-Zbx 'hostgroup.get' @{ filter = @{ name = 'Impressoras LAN' }; output = @('groupid') }).groupid
$disc = (Invoke-Zbx 'hostgroup.get' @{ filter = @{ name = 'Discovered hosts' }; output = @('groupid') }).groupid
$todos = Invoke-Zbx 'host.get' @{ output = @('hostid', 'host'); selectInterfaces = @('ip', 'type'); selectHostGroups = @('groupid'); selectTags = 'extend' }
foreach ($oct in $tabela.Keys) {
  $setor, $ver = $tabela[$oct]; $ip = "192.86.221.$oct"; $nome = "IMP-$setor-$oct"
  $h = $todos | Where-Object { $_.interfaces | Where-Object { $_.ip -eq $ip -and $_.type -eq '2' } } | Select-Object -First 1
  if (-not $h) {
    $id = (Invoke-Zbx 'host.create' @{ host = $nome; groups = @(@{ groupid = $grp })
      interfaces = @(@{ type = 2; main = 1; useip = 1; ip = $ip; dns = ''; port = '161'; details = @{ version = "$ver"; community = 'public'; bulk = $(if ($ver -eq 2) { 1 } else { 0 }) } }) }).hostids[0]
    $acao = 'criado'
  } else { $id = $h.hostid; $acao = "atualizado (era $($h.host))" }
  Set-PrinterHost $id $ver
  $grupos = @(@{ groupid = $grp })
  $outros = @(Invoke-Zbx 'host.get' @{ hostids = $id; selectHostGroups = @('groupid') }).hostgroups | Where-Object { $_.groupid -ne $grp -and $_.groupid -ne $disc }
  $grupos += @($outros | ForEach-Object { @{ groupid = $_.groupid } })
  $tags = @(@($h.tags | Where-Object { $_ } | Where-Object { $_.tag -ne 'setor' } | ForEach-Object { @{ tag = $_.tag; value = $_.value } })) + @(@{ tag = 'setor'; value = $setor })
  Invoke-Zbx 'host.update' @{ hostid = $id; host = $nome; name = $nome; groups = $grupos; tags = $tags; inventory = @{ location = $setor } } | Out-Null
  "{0,-16} {1,-24} SNMPv{2}  {3}" -f $ip, $nome, $(if ($ver -eq 2) { '2c' } else { '1' }), $acao
}
