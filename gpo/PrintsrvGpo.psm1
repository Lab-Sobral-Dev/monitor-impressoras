# Modulo de decisao: para cada impressora, decide se troca, ignora, etc.
# Nao chama nada do sistema; o DNS entra apenas pelo parametro -Resolver.

$PRINTSRV_BASE = 'http://192.86.221.216:631/printers/'

function Import-PrintsrvMapa {
    param([Parameter(Mandatory)][string]$Caminho)
    $linhas = @(Get-Content -LiteralPath $Caminho -Encoding UTF8 | Where-Object { $_.Trim() -ne '' })
    if ($linhas.Count -eq 0 -or ($linhas[0].Trim().TrimStart([char]0xFEFF)) -ne 'ip;fila;direta') {
        throw "mapa invalido: cabecalho 'ip;fila;direta' ausente em $Caminho"
    }
    $mapa = @{}
    foreach ($linha in ($linhas | Select-Object -Skip 1)) {
        $c = $linha.Split(';')
        $ip = $c[0].Trim()
        if ($ip -eq '') { continue }
        $fila = if ($c.Count -gt 1) { $c[1].Trim() } else { '' }
        $direta = if ($c.Count -gt 2) { $c[2].Trim() } else { '' }
        $mapa[$ip] = @{ Fila = $fila; Direta = $direta }
    }
    return $mapa
}

function Resolve-HostIPv4 {
    param([string]$Nome)
    try {
        $r = [System.Net.Dns]::GetHostAddresses($Nome) |
            Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
            Select-Object -First 1
        if ($r) { return $r.ToString() }
        return $null
    } catch {
        return $null
    }
}

function Get-DecisaoImpressora {
    param(
        [string]$Nome,
        [string]$Porta,
        [string]$Monitor,
        [string]$HostPorta,
        [Parameter(Mandatory)][hashtable]$Mapa,
        [scriptblock]$Resolver = { param($n) Resolve-HostIPv4 $n }
    )
    $d = @{ Acao = ''; Motivo = ''; Ip = ''; Fila = ''; UrlPrintsrv = ''; UrlDireta = '' }

    if ($Monitor -eq 'Internet Port') {
        if ($Porta.StartsWith($PRINTSRV_BASE, [System.StringComparison]::OrdinalIgnoreCase)) {
            $fila = $Porta.Substring($PRINTSRV_BASE.Length).TrimEnd('/')
            foreach ($ip in $Mapa.Keys) {
                if ($Mapa[$ip].Fila -ieq $fila) {
                    $d.Acao = 'ja-no-printsrv'; $d.Ip = $ip; $d.Fila = $Mapa[$ip].Fila
                    $d.UrlPrintsrv = $PRINTSRV_BASE + $d.Fila; $d.UrlDireta = $Mapa[$ip].Direta
                    return $d
                }
            }
        } else {
            foreach ($ip in $Mapa.Keys) {
                $direta = $Mapa[$ip].Direta
                if ($direta -ne '' -and $direta -ieq $Porta) {
                    $d.Acao = 'em-contingencia'; $d.Ip = $ip; $d.Fila = $Mapa[$ip].Fila
                    $d.UrlPrintsrv = $PRINTSRV_BASE + $d.Fila; $d.UrlDireta = $direta
                    return $d
                }
            }
        }
        $d.Acao = 'ignorar'; $d.Motivo = 'url fora do mapa'
        return $d
    }

    if ($Monitor -ne 'TCPMON.DLL' -and $Monitor -ne 'Standard TCP/IP Port') {
        $d.Acao = 'ignorar'; $d.Motivo = "monitor de porta nao suportado: $Monitor"
        return $d
    }

    $ip = $HostPorta
    if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        $ip = & $Resolver $HostPorta
        if (-not $ip) {
            $d.Acao = 'ignorar'; $d.Motivo = "host nao resolve: $HostPorta"
            return $d
        }
    }
    $d.Ip = [string]$ip
    if (-not $Mapa.ContainsKey($d.Ip)) {
        $d.Acao = 'ignorar'; $d.Motivo = 'ip fora do mapa'
        return $d
    }
    $d.Acao = 'trocar'; $d.Fila = $Mapa[$d.Ip].Fila
    $d.UrlPrintsrv = $PRINTSRV_BASE + $d.Fila; $d.UrlDireta = $Mapa[$d.Ip].Direta
    return $d
}

Export-ModuleMember -Function Import-PrintsrvMapa, Get-DecisaoImpressora, Resolve-HostIPv4 -Variable PRINTSRV_BASE
