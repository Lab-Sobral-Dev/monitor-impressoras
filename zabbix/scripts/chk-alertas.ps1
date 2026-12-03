. "$PSScriptRoot\lib-zabbix.ps1"
$al = Invoke-Zbx 'alert.get' @{ mediatypeids = @('34'); output = @('clock','sendto','status','error','subject'); sortfield = 'clock'; sortorder = 'DESC'; limit = 5 }
if (-not $al) { 'Nenhum envio registrado pela mídia Gmail' }
$al | ForEach-Object { '{0} | {1} | status={2} | {3} | {4}' -f ([DateTimeOffset]::FromUnixTimeSeconds([long]$_.clock).LocalDateTime), $_.sendto, $_.status, $_.subject, $_.error }
