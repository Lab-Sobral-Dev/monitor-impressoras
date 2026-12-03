# Task 3: grupo + usuário dedicado + ação de alertas das impressoras (idempotente)
. "$PSScriptRoot\lib-zabbix.ps1"
$Email = 'vitor.santos@laboratoriosobral.com.br'
$MediaTypeId = '34'      # Gmail
$TemplateId = '10819'    # Impressora SNMP Printer-MIB

$hg = Invoke-Zbx 'hostgroup.get' @{ filter = @{ name = @('Impressoras LAN') }; output = @('groupid') }
$role = Invoke-Zbx 'role.get' @{ filter = @{ name = @('User role') }; output = @('roleid') }

# Grupo de usuários
$grp = Invoke-Zbx 'usergroup.get' @{ filter = @{ name = @('Alertas Impressoras') }; output = @('usrgrpid') }
if ($grp) { $grpId = $grp[0].usrgrpid; 'Grupo já existe' }
else {
  $grpId = (Invoke-Zbx 'usergroup.create' @{ name = 'Alertas Impressoras'; gui_access = 3
      hostgroup_rights = @(@{ id = $hg[0].groupid; permission = 2 }) }).usrgrpids[0]; 'Grupo criado'
}

# Usuário
$media = @(@{ mediatypeid = $MediaTypeId; sendto = @($Email); active = 0; severity = 63; period = '1-7,00:00-24:00' })
$u = Invoke-Zbx 'user.get' @{ filter = @{ username = @('alertas-impressoras') }; output = @('userid') }
if ($u) { $userId = $u[0].userid; [void](Invoke-Zbx 'user.update' @{ userid = $userId; medias = $media }); 'Usuário já existe (mídia atualizada)' }
else {
  $chars = 'abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'
  $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $b = New-Object byte[] 24; $rng.GetBytes($b)
  $pw = (-join ($b | ForEach-Object { $chars[$_ % $chars.Length] })) + '#9a'
  $userId = (Invoke-Zbx 'user.create' @{ username = 'alertas-impressoras'; name = 'Alertas'; surname = 'Impressoras'
      passwd = $pw; roleid = $role[0].roleid; usrgrps = @(@{ usrgrpid = $grpId }); medias = $media }).userids[0]; 'Usuário criado'
}

# Ação
$act = @{
  name = 'Impressoras - alertas'; eventsource = 0; status = 0; esc_period = '1h'
  filter = @{ evaltype = 0; conditions = @(@{ conditiontype = 13; operator = 0; value = $TemplateId }) }
  operations = @(@{ operationtype = 0; esc_step_from = 1; esc_step_to = 1
      opmessage = @{ default_msg = 1; mediatypeid = $MediaTypeId }; opmessage_usr = @(@{ userid = $userId }) })
  recovery_operations = @(@{ operationtype = 11; opmessage = @{ default_msg = 1 } })
}
$a = Invoke-Zbx 'action.get' @{ filter = @{ name = @('Impressoras - alertas') }; output = @('actionid') }
if ($a) { $act.actionid = $a[0].actionid; $act.Remove('eventsource'); [void](Invoke-Zbx 'action.update' $act); 'Ação atualizada' }
else { [void](Invoke-Zbx 'action.create' $act); 'Ação criada' }

# Verificação
$chk = Invoke-Zbx 'action.get' @{ filter = @{ name = @('Impressoras - alertas') }; output = @('name','status'); selectFilter = 'extend'; selectOperations = 'extend' }
"Ação: $($chk[0].name) status=$($chk[0].status) condições=$($chk[0].filter.conditions.Count) operações=$($chk[0].operations.Count)"
$uu = Invoke-Zbx 'user.get' @{ userids = @($userId); output = @('username'); selectMedias = 'extend'; selectUsrgrps = @('name') }
"Usuário: $($uu[0].username) grupo=$($uu[0].usrgrps.name -join ',') mídia=$($uu[0].medias.sendto -join ',') ativa=$($uu[0].medias.active)"
