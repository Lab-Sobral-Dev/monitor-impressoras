# Importa/atualiza o template "Impressora SNMP Printer-MIB" (idempotente)
. "$PSScriptRoot\lib-zabbix.ps1"
$yaml = Get-Content "$PSScriptRoot\template-impressora.yaml" -Raw -Encoding UTF8
$yaml = [regex]::Replace($yaml, "'UUID:([^']+)'", { param($m) "'" + (Get-Uuid $m.Groups[1].Value) + "'" })
$rule = @{ createMissing = $true; updateExisting = $true }
$ruleDel = @{ createMissing = $true; updateExisting = $true; deleteMissing = $true }
Invoke-Zbx 'configuration.import' @{
    format = 'yaml'; source = $yaml
    rules  = @{ template_groups = $rule; templates = $rule; valueMaps = $ruleDel; templateLinkage = @{ createMissing = $true }
                items = $ruleDel; discoveryRules = $ruleDel; triggers = $ruleDel }
} | Out-Null
$t = Invoke-Zbx 'template.get' @{ filter = @{ host = 'Impressora SNMP Printer-MIB' }; output = @('templateid', 'name'); selectItems = 'count'; selectTriggers = 'count'; selectDiscoveries = 'count' }
"Template: $($t.name) id=$($t.templateid) itens=$($t.items) triggers=$($t.triggers) descobertas=$($t.discoveries)"
