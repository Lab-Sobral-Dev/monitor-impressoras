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
                if ($fila -ne '' -and $Mapa[$ip].Fila -ieq $fila) {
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
        $ip = & $Resolver $HostPorta | Select-Object -First 1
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

function Merge-Backup {
    # Acrescenta $Novo ao backup, sem nunca trocar uma entrada que ja tem o mesmo Nome.
    param($Atual, [Parameter(Mandatory)][hashtable]$Novo)
    $lista = @()
    if ($null -ne $Atual) { $lista = @($Atual) }
    foreach ($e in $lista) {
        if ($e.Nome -ieq $Novo.Nome) { return $lista }
    }
    return ($lista + @($Novo))
}

function Test-PodeMexer {
    param([int]$Trabalhos)
    return ($Trabalhos -le 0)
}

function Get-NomeDoDevice {
    # Valor do registro Device: '<nome>,winspool,Ne22:'. O nome pode ter virgula.
    param([string]$Valor)
    $i = $Valor.LastIndexOf(',winspool,', [System.StringComparison]::OrdinalIgnoreCase)
    if ($i -lt 0) { return '' }
    return $Valor.Substring(0, $i)
}

function Test-DeviceEhImpressora {
    # O Device pode ser '<nome>,winspool,Ne22:' ou '<nome>,<driver>,<porta>' (formato antigo).
    param([string]$Valor, [string]$Nome)
    $n = Get-NomeDoDevice $Valor
    if ($n -ne '') { return ($n -ieq $Nome) }
    return $Valor.StartsWith($Nome + ',', [System.StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-CampoCsv {
    param([string]$Valor)
    if ($Valor -match '[;"\r\n]') { return '"' + $Valor.Replace('"', '""') + '"' }
    return $Valor
}

function Format-LinhaRelatorio {
    param([string]$Data, [string]$Computador, [string]$Impressora, [string]$Driver, [string]$Porta,
          [string]$TipoPorta, [string]$Ip, [string]$Fila, [string]$Acao, [string]$Motivo)
    $campos = $Data, $Computador, $Impressora, $Driver, $Porta, $TipoPorta, $Ip, $Fila, $Acao, $Motivo
    return (($campos | ForEach-Object { ConvertTo-CampoCsv $_ }) -join ';')
}

function Invoke-RecriarImpressora {
    # Remove e recria a impressora com o driver IPP Class apontando para a URL.
    # Se a nova nao aparecer em 15 s, recria a antiga (driver e porta antigos) e devolve $false.
    param(
        [Parameter(Mandatory)][string]$Nome,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$DriverAntigo,
        [Parameter(Mandatory)][string]$PortaAntiga
    )
    Remove-Printer -Name $Nome -ErrorAction SilentlyContinue
    & rundll32 printui.dll,PrintUIEntry /if /b "$Nome" /r "$Url" /m "Microsoft IPP Class Driver" /z /u
    $fim = (Get-Date).AddSeconds(15)
    $ok = $false
    while ((Get-Date) -lt $fim) {
        $p = Get-Printer -Name $Nome -ErrorAction SilentlyContinue
        if ($p -and $p.PortName -eq $Url) { $ok = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $ok) {
        Remove-Printer -Name $Nome -ErrorAction SilentlyContinue
        Add-Printer -Name $Nome -DriverName $DriverAntigo -PortName $PortaAntiga -ErrorAction SilentlyContinue
    }
    return $ok
}

Export-ModuleMember -Function Import-PrintsrvMapa, Get-DecisaoImpressora, Resolve-HostIPv4, Merge-Backup, Test-PodeMexer, Get-NomeDoDevice, Test-DeviceEhImpressora, Format-LinhaRelatorio, Invoke-RecriarImpressora -Variable PRINTSRV_BASE
