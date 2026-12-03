. "$PSScriptRoot\lib-hosts.ps1"
$h = Invoke-Zbx 'host.get' @{ filter = @{ host = 'IMP-Producao-98' }; selectInterfaces = @('interfaceid', 'details') }
Invoke-Zbx 'hostinterface.update' @{ interfaceid = $h.interfaces[0].interfaceid; details = @{ version = '2'; community = 'public'; bulk = '0' } } | Out-Null
[void](Invoke-CheckNow @($h.hostid)); Start-Sleep 45; [void](Invoke-CheckNow @($h.hostid)); Start-Sleep 45
Invoke-Zbx 'item.get' @{ hostids = $h.hostid; filter = @{ key_ = @('printer.errors', 'printer.errors.text', 'printer.mac') }; output = @('key_', 'state', 'error', 'lastclock', 'lastvalue') } |
  ForEach-Object { "$($_.key_) = '$($_.lastvalue)' state=$($_.state) clock=$($_.lastclock) $($_.error)" }
