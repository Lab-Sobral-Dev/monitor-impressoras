# Walker SNMPv2c mínimo (GETNEXT) — leitura apenas
function ConvertTo-BerOid([string]$oid) {
    $p = $oid.Trim('.').Split('.') | ForEach-Object { [long]$_ }
    $b = New-Object System.Collections.Generic.List[byte]
    $b.Add([byte](40 * $p[0] + $p[1]))
    for ($i = 2; $i -lt $p.Count; $i++) {
        $n = $p[$i]; $t = @([byte]($n -band 0x7F)); $n = $n -shr 7
        while ($n -gt 0) { $t = @([byte](($n -band 0x7F) -bor 0x80)) + $t; $n = $n -shr 7 }
        $b.AddRange([byte[]]$t)
    }
    , $b.ToArray()
}
function New-Tlv([byte]$tag, [byte[]]$val) {
    $l = $val.Length
    if ($l -lt 128) { $len = @([byte]$l) } elseif ($l -lt 256) { $len = @(0x81, [byte]$l) } else { $len = @(0x82, [byte]($l -shr 8), [byte]($l -band 0xFF)) }
    , ([byte[]](@($tag) + $len + $val))
}
function Read-Tlv([byte[]]$d, [int]$pos) {
    $tag = $d[$pos]; $l = [int]$d[$pos + 1]; $s = $pos + 2
    if ($l -band 0x80) { $nb = $l -band 0x7F; $l = 0; for ($j = 0; $j -lt $nb; $j++) { $l = ($l -shl 8) + $d[$s + $j] }; $s += $nb }
    @{ Tag = $tag; Start = $s; Len = $l; Next = $s + $l }
}
function ConvertFrom-BerOid([byte[]]$d, [int]$s, [int]$l) {
    $o = @([int]([math]::Floor($d[$s] / 40)), [int]($d[$s] % 40)); $n = [long]0
    for ($i = $s + 1; $i -lt $s + $l; $i++) { $n = ($n -shl 7) -bor ($d[$i] -band 0x7F); if (-not ($d[$i] -band 0x80)) { $o += $n; $n = 0 } }
    $o -join '.'
}
function Invoke-SnmpWalk([string]$Ip, [string]$Root, [string]$Community = 'public', [int]$Max = 300, [int]$Version = 1, [switch]$Hex) {
    $u = New-Object System.Net.Sockets.UdpClient; $u.Client.ReceiveTimeout = 1500
    $cur = $Root.Trim('.'); $out = @()
    try {
        for ($k = 0; $k -lt $Max; $k++) {
            $vb = New-Tlv 0x30 ([byte[]]((New-Tlv 0x06 (ConvertTo-BerOid $cur)) + @(0x05, 0x00)))
            $pdu = New-Tlv 0xA1 ([byte[]](@(0x02, 1, 1, 0x02, 1, 0, 0x02, 1, 0) + (New-Tlv 0x30 $vb)))
            $msg = New-Tlv 0x30 ([byte[]](@(0x02, 1, [byte]$Version) + (New-Tlv 0x04 ([Text.Encoding]::ASCII.GetBytes($Community))) + $pdu))
            [void]$u.Send($msg, $msg.Length, $Ip, 161)
            $ep = New-Object System.Net.IPEndPoint([Net.IPAddress]::Any, 0)
            $r = $u.Receive([ref]$ep)
            $t = Read-Tlv $r 0; $p = $t.Start
            $p = (Read-Tlv $r $p).Next; $p = (Read-Tlv $r $p).Next   # versão, comunidade
            $pdu = Read-Tlv $r $p; $p = $pdu.Start
            $p = (Read-Tlv $r $p).Next; $p = (Read-Tlv $r $p).Next; $p = (Read-Tlv $r $p).Next
            $vbl = Read-Tlv $r $p; $vbt = Read-Tlv $r $vbl.Start
            $ot = Read-Tlv $r $vbt.Start; $oid = ConvertFrom-BerOid $r $ot.Start $ot.Len
            $vt = Read-Tlv $r $ot.Next
            if (-not $oid.StartsWith("$($Root.Trim('.')).") -or $vt.Tag -in 0x80, 0x81, 0x82) { break }
            $val = switch ($vt.Tag) {
                { $_ -in 0x02, 0x41, 0x42, 0x43, 0x46 } { $n = [long]0; for ($i = 0; $i -lt $vt.Len; $i++) { $n = ($n -shl 8) -bor $r[$vt.Start + $i] }
                    if ($vt.Tag -eq 0x02 -and $vt.Len -gt 0 -and ($r[$vt.Start] -band 0x80)) { $n -= [long][math]::Pow(2, 8 * $vt.Len) }; $n }
                0x04 { $bytes = $r[$vt.Start..($vt.Start + $vt.Len - 1)]
                    if ($vt.Len -eq 0) { '' } elseif ($Hex) { ($bytes | ForEach-Object { $_.ToString('X2') }) -join ':' } elseif (($bytes | Where-Object { $_ -lt 32 -and $_ -notin 9, 10, 13, 0 }).Count -gt 0) { 'HEX:' + (($bytes | ForEach-Object { $_.ToString('X2') }) -join ' ') }
                    else { ([Text.Encoding]::UTF8.GetString($bytes)).Trim([char]0).Trim() } }
                0x06 { ConvertFrom-BerOid $r $vt.Start $vt.Len }
                default { "tag$($vt.Tag)" }
            }
            $out += [pscustomobject]@{ Oid = $oid; Value = $val }
            $cur = $oid
        }
    } catch { } finally { $u.Close() }
    $out
}
# Descobre a versão SNMP aceita: 1 = v2c, 0 = v1, -1 = nenhuma
function Get-SnmpVersion([string]$Ip) {
    foreach ($v in 1, 0) { if (Invoke-SnmpWalk $Ip '1.3.6.1.2.1.1' -Max 1 -Version $v) { return $v } }
    -1
}
