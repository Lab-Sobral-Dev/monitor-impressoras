. "$PSScriptRoot\lib-snmp.ps1"
$ips = 8,13,20,32,61,77,92,97,98,99,101,111,130,177,180,210 | % { "192.86.221.$_" }
foreach ($ip in $ips) {
  $v = Get-SnmpVersion $ip
  if ($v -lt 0) { "===== $ip  SEM RESPOSTA SNMP"; continue }
  $d = @{}; foreach ($k in @{desc=6;max=8;nivel=9}.GetEnumerator()) { foreach ($x in (Invoke-SnmpWalk $ip "1.3.6.1.2.1.43.11.1.1.$($k.Value).1" -Version $v)) { $i=$x.Oid.Split('.')[-1]; if(-not $d[$i]){$d[$i]=@{}}; $d[$i][$k.Key]=$x.Value } }
  $st = (Invoke-SnmpWalk $ip '1.3.6.1.2.1.25.3.5.1.1' -Max 1 -Version $v).Value
  $er = (Invoke-SnmpWalk $ip '1.3.6.1.2.1.25.3.5.1.2' -Max 1 -Version $v -Hex).Value
  $pg = (Invoke-SnmpWalk $ip '1.3.6.1.2.1.43.10.2.1.4' -Max 1 -Version $v).Value
  $mac = (Invoke-SnmpWalk $ip '1.3.6.1.2.1.2.2.1.6' -Max 4 -Version $v -Hex | ? { $_.Value -match '^..:..:..:..:..:..$' } | select -First 1).Value
  "===== $ip  snmp=$(@('v1','v2c')[$v])  status=$st  erro=[$er]  paginas=$pg  mac=$mac"
  $d.Keys | sort {[int]$_} | % { "   [$_] $($d[$_].desc) | max=$($d[$_].max) nivel=$($d[$_].nivel)" }
}
