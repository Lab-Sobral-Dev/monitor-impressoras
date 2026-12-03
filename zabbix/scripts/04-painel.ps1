# Cria/atualiza o painel "Impressoras" (idempotente)
. "$PSScriptRoot\lib-zabbix.ps1"
$grp = (Invoke-Zbx 'hostgroup.get' @{ filter = @{ name = 'Impressoras LAN' }; output = @('groupid') }).groupid
function F($type, $name, $value) { @{ type = "$type"; name = $name; value = "$value" } }
$soImp = @((F 1 'tags.0.tag' 'setor'), (F 0 'tags.0.operator' 4), (F 1 'tags.0.value' ''))
function Col($i, $nome, $data, $item, $display, $text) {
  $c = @((F 1 "columns.$i.name" $nome), (F 0 "columns.$i.data" $data))
  if ($item) { $c += (F 1 "columns.$i.item" $item) }
  if ($display) { $c += (F 0 "columns.$i.display" $display); $c += (F 0 "columns.$i.decimal_places" 0) }
  if ($text) { $c += (F 0 "columns.$i.display_value_as" 1) }
  $c
}
$inv = @((F 2 'groupids.0' $grp)) + $soImp + @((F 0 'column' 0), (F 0 'show_lines' 50)) +
  (Col 0 'Impressora' 2) + (Col 1 'Modelo' 1 'Modelo' 1 $true) + (Col 2 'Numero de serie' 1 'Numero de serie' 1 $true) +
  (Col 3 'MAC' 1 'Endereco MAC' 1 $true) + (Col 4 'Paginas' 1 'Contador de paginas' 1) + (Col 5 'Status' 1 'Status da impressora' 1) +
  (Col 6 'Erros' 1 'Erros detectados' 1 $true)
$widgets = @(
  @{ type = 'hostnavigator'; name = 'Impressoras por setor'; x = 0; y = 0; width = 16; height = 20; view_mode = 0
     fields = @((F 2 'groupids.0' $grp)) + $soImp + @((F 0 'group_by.0.attribute' 1), (F 1 'group_by.0.tag_name' 'setor'), (F 0 'show_problems' 1), (F 1 'reference' 'NAVIG')) }
  @{ type = 'problemsbysv'; name = 'Resumo'; x = 16; y = 0; width = 56; height = 3; view_mode = 0
     fields = @((F 2 'groupids.0' $grp), (F 0 'show_type' 1)) }
  @{ type = 'problems'; name = 'Problemas agora'; x = 16; y = 3; width = 56; height = 6; view_mode = 0
     fields = @((F 2 'groupids.0' $grp), (F 0 'show_lines' 25), (F 0 'show_timeline' 0)) }
  @{ type = 'honeycomb'; name = 'Niveis de toner / tinta'; x = 16; y = 9; width = 56; height = 11; view_mode = 0
     fields = @((F 2 'groupids.0' $grp), (F 1 'hostids._reference' 'NAVIG._hostids'), (F 1 'items.0' 'Nivel: *'),
                (F 0 'primary_label_type' 0), (F 1 'primary_label' '{HOST.NAME}'), (F 0 'secondary_label_type' 0), (F 1 'secondary_label' '{ITEM.NAME}: {ITEM.LASTVALUE}'),
                (F 0 'interpolation' 0), (F 1 'bg_color' '4CAF50'),
                (F 1 'thresholds.0.color' 'E53935'), (F 1 'thresholds.0.threshold' '0'),
                (F 1 'thresholds.1.color' 'FFB300'), (F 1 'thresholds.1.threshold' '10.01'),
                (F 1 'thresholds.2.color' '4CAF50'), (F 1 'thresholds.2.threshold' '25')) }
  @{ type = 'tophosts'; name = 'Inventario'; x = 0; y = 20; width = 72; height = 9; view_mode = 0; fields = $inv }
)
$d = @{ name = 'Impressoras'; display_period = 30; auto_start = 1; pages = @(@{ widgets = $widgets }) }
$ex = Invoke-Zbx 'dashboard.get' @{ filter = @{ name = 'Impressoras' }; output = @('dashboardid') }
if ($ex) { $d.dashboardid = $ex.dashboardid; Invoke-Zbx 'dashboard.update' $d | Out-Null; $id = $ex.dashboardid }
else { $id = (Invoke-Zbx 'dashboard.create' $d).dashboardids[0] }
$c = Invoke-Zbx 'dashboard.get' @{ dashboardids = $id; selectPages = 'extend'; output = @('name') }
"painel: $($c.name) id=$id widgets=$(@($c.pages[0].widgets).Count)"
"http://192.86.221.216/zabbix.php?action=dashboard.view&dashboardid=$id"
