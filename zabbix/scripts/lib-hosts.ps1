# Aplica o template novo a um host: versão SNMP, inventário automático, troca de template
. "$PSScriptRoot\lib-zabbix.ps1"
function Set-PrinterHost([string]$HostId, [int]$SnmpVersion) {  # 1 = v1, 2 = v2c
    $tpl = (Invoke-Zbx 'template.get' @{ filter = @{ host = 'Impressora SNMP Printer-MIB' }; output = @('templateid') }).templateid
    $h = Invoke-Zbx 'host.get' @{ hostids = $HostId; output = @('hostid'); selectInterfaces = @('interfaceid', 'type'); selectParentTemplates = @('templateid', 'host') }
    $snmp = $h.interfaces | Where-Object { $_.type -eq '2' } | Select-Object -First 1
    Invoke-Zbx 'hostinterface.update' @{ interfaceid = $snmp.interfaceid; details = @{ version = "$SnmpVersion"; community = 'public'; bulk = $(if ($SnmpVersion -eq 2) { '1' } else { '0' }) } } | Out-Null
    $clear = @($h.parentTemplates | Where-Object { $_.host -eq 'Generic by SNMP' } | ForEach-Object { @{ templateid = $_.templateid } })
    $p = @{ hostid = $HostId; inventory_mode = '1'; templates = @(@{ templateid = $tpl }) }
    if ($clear.Count) { $p.templates_clear = $clear }
    Invoke-Zbx 'host.update' $p | Out-Null
}
# Força coleta imediata dos itens SNMP do host
function Invoke-CheckNow([string[]]$HostIds) {
    $items = Invoke-Zbx 'item.get' @{ hostids = $HostIds; output = @('itemid'); filter = @{ type = '20' }; templated = $false }
    if ($items) { Invoke-Zbx 'task.create' @(@($items | ForEach-Object { @{ type = '6'; request = @{ itemid = $_.itemid } } })) | Out-Null }
    @($items).Count
}
