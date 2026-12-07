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

    # '<nome> (Copiar 1)' / '(Copy 1)': o Windows cria quando ja existe uma impressora com o nome. Nao mexe; aparece no inventario.
    if ($Nome -match ' \((Copiar|Copy) \d+\)$') {
        $d.Acao = 'ignorar'; $d.Motivo = 'copia duplicada'
        return $d
    }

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
    return ($Trabalhos -eq 0)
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

function Test-ImpressoraComoAlvo {
    # $true se a impressora existe com a porta (e, para alvo 'porta', o driver) esperados.
    param([string]$Nome, [hashtable]$Alvo)
    $p = Get-Printer -Name $Nome -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    if ($Alvo.Tipo -eq 'ipp') { return ($p.PortName -eq $Alvo.Url) }
    return ($p.PortName -eq $Alvo.Porta -and $p.DriverName -eq $Alvo.Driver)
}

function New-ImpressoraComoAlvo {
    # Cria a impressora conforme o alvo e espera ela aparecer.
    #  Tipo 'ipp'  : printui /if com o driver IPP Class apontando para $Alvo.Url
    #  Tipo 'porta': Add-Printer com $Alvo.Driver e $Alvo.Porta (cria a porta TCP/IP com $Alvo.Ip se faltar)
    param([string]$Nome, [hashtable]$Alvo, [int]$EsperaSegundos)
    try {
        if ($Alvo.Tipo -eq 'ipp') {
            $args2 = 'printui.dll,PrintUIEntry /if /b "' + $Nome + '" /r "' + $Alvo.Url + '" /m "Microsoft IPP Class Driver" /z /u'
            $proc = Start-Process -FilePath 'rundll32' -ArgumentList $args2 -PassThru -WindowStyle Hidden
            $limite = (Get-Date).AddSeconds(60)
            while ($proc -and -not $proc.HasExited -and (Get-Date) -lt $limite) { Start-Sleep -Milliseconds 500 }
        } else {
            if (-not (Get-PrinterPort -Name $Alvo.Porta -ErrorAction SilentlyContinue)) {
                Add-PrinterPort -Name $Alvo.Porta -PrinterHostAddress $Alvo.Ip -ErrorAction Stop
            }
            Add-Printer -Name $Nome -DriverName $Alvo.Driver -PortName $Alvo.Porta -ErrorAction Stop
        }
    } catch { }
    $fim = (Get-Date).AddSeconds($EsperaSegundos)
    do {
        if (Test-ImpressoraComoAlvo -Nome $Nome -Alvo $Alvo) { return $true }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $fim)
    return $false
}

function Remove-ImpressoraConfirmada {
    # Remove a impressora e CONFIRMA que sumiu (espera ate $EsperaSegundos). $false = continua la (nao criar nada).
    param([string]$Nome, [int]$EsperaSegundos = 10)
    if (-not (Get-Printer -Name $Nome -ErrorAction SilentlyContinue)) { return $true }
    try { Remove-Printer -Name $Nome -ErrorAction Stop } catch { }
    $fim = (Get-Date).AddSeconds($EsperaSegundos)
    do {
        if (-not (Get-Printer -Name $Nome -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $fim)
    return $false
}

function Invoke-TrocaComVolta {
    # Remove a impressora, cria o $Alvo e, se falhar, recria o $Volta.
    # Devolve 'ok' (alvo criado), 'revertido' (voltou ao estado anterior), 'ausente' (impressora sumiu)
    # ou 'mantido' (a remocao nao foi confirmada: nada foi criado e a impressora ficou como estava).
    param([string]$Nome, [hashtable]$Alvo, [hashtable]$Volta, [int]$EsperaSegundos = 15, [int]$EsperaRemocaoSegundos = 10)
    if (-not (Remove-ImpressoraConfirmada -Nome $Nome -EsperaSegundos $EsperaRemocaoSegundos)) { return 'mantido' }
    if (New-ImpressoraComoAlvo -Nome $Nome -Alvo $Alvo -EsperaSegundos $EsperaSegundos) { return 'ok' }
    # a tentativa pode ter deixado algo pela metade
    if (-not (Remove-ImpressoraConfirmada -Nome $Nome -EsperaSegundos $EsperaRemocaoSegundos)) { return 'mantido' }
    if (New-ImpressoraComoAlvo -Nome $Nome -Alvo $Volta -EsperaSegundos $EsperaSegundos) { return 'revertido' }
    return 'ausente'
}

function Invoke-RecriarImpressora {
    # Ida: recria no PRINTSRV (driver IPP Class + URL). Se falhar, volta ao driver e porta antigos.
    param(
        [Parameter(Mandatory)][string]$Nome,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$DriverAntigo,
        [Parameter(Mandatory)][string]$PortaAntiga,
        [string]$IpAntigo = '',
        [int]$EsperaSegundos = 15
    )
    return Invoke-TrocaComVolta -Nome $Nome -EsperaSegundos $EsperaSegundos `
        -Alvo @{ Tipo = 'ipp'; Url = $Url } `
        -Volta @{ Tipo = 'porta'; Driver = $DriverAntigo; Porta = $PortaAntiga; Ip = $IpAntigo }
}

function Invoke-DesfazerImpressora {
    # Volta: recria com o driver e a porta do backup. Se falhar, volta para a URL em que estava.
    param(
        [Parameter(Mandatory)][string]$Nome,
        [Parameter(Mandatory)][string]$Driver,
        [Parameter(Mandatory)][string]$Porta,
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][string]$UrlAtual,
        [int]$EsperaSegundos = 15
    )
    return Invoke-TrocaComVolta -Nome $Nome -EsperaSegundos $EsperaSegundos `
        -Alvo @{ Tipo = 'porta'; Driver = $Driver; Porta = $Porta; Ip = $Ip } `
        -Volta @{ Tipo = 'ipp'; Url = $UrlAtual }
}

function Test-RestamNoPrintsrv {
    # $true se alguma das acoes (decisoes de todas as impressoras locais) ainda e PRINTSRV ou contingencia,
    # ou 'incerta' (porta ilegivel: na duvida, conta como restante).
    param([string[]]$Acoes)
    foreach ($a in @($Acoes)) {
        if ($a -eq 'ja-no-printsrv' -or $a -eq 'em-contingencia' -or $a -eq 'incerta') { return $true }
    }
    return $false
}

function Test-BackupDesfazivel {
    # Valida uma entrada do backup ANTES de remover a impressora. Devolve '' se ok, ou o motivo.
    param($Entrada)
    if ([string]::IsNullOrWhiteSpace([string]$Entrada.Driver)) { return 'driver vazio no backup' }
    if ([string]::IsNullOrWhiteSpace([string]$Entrada.Porta)) { return 'porta vazia no backup' }
    if ([string]::IsNullOrWhiteSpace([string]$Entrada.Ip)) { return 'ip vazio no backup' }
    if (-not (Get-PrinterDriver -Name $Entrada.Driver -ErrorAction SilentlyContinue)) {
        return "driver '$($Entrada.Driver)' nao esta instalado"
    }
    if (-not (Get-PrinterPort -Name $Entrada.Porta -ErrorAction SilentlyContinue) -and
        [string]$Entrada.Ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        return "porta '$($Entrada.Porta)' nao existe e o ip do backup nao e valido"
    }
    return ''
}

function Get-PassoContingencia {
    # Maquina de estados da contingencia. Nao altera o $Estado recebido.
    # normal: 2 falhas seguidas -> 'ir-direto' (modo contingencia). contingencia: 2 sucessos seguidos -> 'voltar' (modo normal).
    param([Parameter(Mandatory)][hashtable]$Estado, [Parameter(Mandatory)][bool]$Respondeu)
    $e = $Estado.Clone()
    $acao = 'nada'
    if ($e.Modo -eq 'contingencia') {
        if ($Respondeu) {
            $e.Sucessos = [int]$e.Sucessos + 1
            if ($e.Sucessos -ge 2) { $e.Modo = 'normal'; $e.Falhas = 0; $e.Sucessos = 0; $acao = 'voltar' }
        } else { $e.Sucessos = 0 }
    } else {
        if ($Respondeu) { $e.Falhas = 0 }
        else {
            $e.Falhas = [int]$e.Falhas + 1
            if ($e.Falhas -ge 2) { $e.Modo = 'contingencia'; $e.Falhas = 0; $e.Sucessos = 0; $acao = 'ir-direto' }
        }
    }
    return @{ Estado = $e; Acao = $acao }
}

function Read-EstadoContingencia {
    # Le estado.json. Ausente, ilegivel ou invalido: comeca 'normal' (falha segura: nao troca nada no primeiro passo).
    # Quando o arquivo existe mas nao serve, o motivo vai em $e.Aviso.
    param([Parameter(Mandatory)][string]$Caminho)
    $e = @{ Modo = 'normal'; Falhas = 0; Sucessos = 0; Pendentes = @(); Contadores = @{} }
    if (-not (Test-Path -LiteralPath $Caminho)) { return $e }
    try {
        $j = Get-Content -LiteralPath $Caminho -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($j.Modo -ne 'normal' -and $j.Modo -ne 'contingencia') { throw "modo invalido: $($j.Modo)" }
        $e.Modo = [string]$j.Modo
        $e.Falhas = [int]$j.Falhas
        $e.Sucessos = [int]$j.Sucessos
        $e.Pendentes = @($j.Pendentes | Where-Object { $_ })
        # Contadores por impressora pendente: Falhas (trocas que falharam), Ocupadas (passadas com fila com trabalhos), Ultima, Aviso
        if ($j.Contadores) {
            foreach ($c in $j.Contadores.PSObject.Properties) {
                $e.Contadores[$c.Name] = @{ Falhas = [int]$c.Value.Falhas; Ocupadas = [int]$c.Value.Ocupadas; Ultima = [string]$c.Value.Ultima; Aviso = [string]$c.Value.Aviso }
            }
        }
    } catch {
        $e = @{ Modo = 'normal'; Falhas = 0; Sucessos = 0; Pendentes = @(); Contadores = @{}; Aviso = "estado.json ilegivel ($_); comecando em normal" }
    }
    return $e
}

function Save-EstadoContingencia {
    # Grava estado.json de forma atomica (temporario + Move-Item -Force).
    param([Parameter(Mandatory)][string]$Caminho, [Parameter(Mandatory)][hashtable]$Estado)
    $o = [ordered]@{ Modo = $Estado.Modo; Falhas = [int]$Estado.Falhas; Sucessos = [int]$Estado.Sucessos; Pendentes = @($Estado.Pendentes); Contadores = $(if ($Estado.Contadores) { $Estado.Contadores } else { @{} }) }
    $json = ConvertTo-Json -InputObject $o -Depth 5
    $tmp = "$Caminho.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Caminho -Force
}

function Test-PodeTentarDeNovo {
    # Trocas que falharam: ate 12 tentativas seguidas a cada passada; depois, so uma por hora.
    param([int]$Falhas, [string]$Ultima, [datetime]$Agora)
    if ($Falhas -lt 12 -or [string]::IsNullOrWhiteSpace($Ultima)) { return $true }
    $u = [datetime]::MinValue
    if (-not [datetime]::TryParse($Ultima, [ref]$u)) { return $true }
    return (($Agora - $u).TotalMinutes -ge 60)
}

function Test-DeveAvisarSemCaptura {
    # Fila com trabalhos impede a volta ao PRINTSRV: depois de 12 passadas seguidas avisa, e repete no maximo uma vez por hora.
    param([int]$Ocupadas, [string]$Aviso, [datetime]$Agora)
    if ($Ocupadas -lt 12) { return $false }
    if ([string]::IsNullOrWhiteSpace($Aviso)) { return $true }
    $u = [datetime]::MinValue
    if (-not [datetime]::TryParse($Aviso, [ref]$u)) { return $true }
    return (($Agora - $u).TotalMinutes -ge 60)
}

function Test-PortaTcp {
    # $true se conecta em $Servidor:$Porta dentro de $TimeoutMs. Nunca trava alem do timeout.
    param([Parameter(Mandatory)][string]$Servidor, [Parameter(Mandatory)][int]$Porta, [int]$TimeoutMs = 3000)
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $t = $c.ConnectAsync($Servidor, $Porta)
        if (-not $t.Wait($TimeoutMs)) { return $false }
        return $c.Connected
    } catch { return $false }
    finally { $c.Dispose() }
}

function Write-LogRotativo {
    # Linha no log; acima de 1 MB o log vira log.old.txt na mesma pasta. Nunca lanca erro.
    param([Parameter(Mandatory)][string]$Arquivo, [string]$Rotulo, [string]$Msg)
    try {
        if ((Test-Path -LiteralPath $Arquivo) -and (Get-Item -LiteralPath $Arquivo).Length -gt 1MB) {
            Move-Item -LiteralPath $Arquivo -Destination (Join-Path (Split-Path -Parent $Arquivo) 'log.old.txt') -Force
        }
        Add-Content -LiteralPath $Arquivo -Value ("{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Rotulo, $Msg)
    } catch { }
}

function Get-CaminhoWindowsUsuario {
    param([string]$Sid)
    return "Registry::HKEY_USERS\$Sid\Software\Microsoft\Windows NT\CurrentVersion\Windows"
}

function Get-SidsComPadrao {
    # SIDs de usuario cuja impressora padrao e $Nome.
    param([string]$Nome)
    $achados = @()
    foreach ($k in Get-ChildItem -Path 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue) {
        $sid = $k.PSChildName
        if ($sid -notmatch '^S-1-5-21-[\d-]+$') { continue }
        try {
            $dev = (Get-ItemProperty -Path (Get-CaminhoWindowsUsuario $sid) -Name Device -ErrorAction Stop).Device
            if (Test-DeviceEhImpressora -Valor $dev -Nome $Nome) { $achados += $sid }
        } catch { }
    }
    return $achados
}

function Set-PadraoDosSids {
    param([string[]]$Sids, [string]$Nome, [scriptblock]$Log = { param($m) })
    foreach ($sid in $Sids) {
        try {
            Set-ItemProperty -Path (Get-CaminhoWindowsUsuario $sid) -Name Device -Value "$Nome,winspool,Ne00:"
            & $Log "padrao restaurada para $Nome em $sid"
        } catch { & $Log "falha ao restaurar padrao de $Nome em ${sid}: $_" }
    }
}

function Get-QtdTrabalhos {
    param([string]$Nome)
    # -1 = fila ilegivel: quem chama trata como ocupada (nao mexe).
    try { return @(Get-PrintJob -PrinterName $Nome -ErrorAction Stop).Count } catch { return -1 }
}

Export-ModuleMember -Function Import-PrintsrvMapa, Get-DecisaoImpressora, Resolve-HostIPv4, Merge-Backup, Test-PodeMexer, Get-NomeDoDevice, Test-DeviceEhImpressora, Format-LinhaRelatorio, Invoke-RecriarImpressora, Invoke-TrocaComVolta, Get-CaminhoWindowsUsuario, Get-SidsComPadrao, Set-PadraoDosSids, Get-QtdTrabalhos, Invoke-DesfazerImpressora, Get-PassoContingencia, Read-EstadoContingencia, Save-EstadoContingencia, Test-PortaTcp, Test-PodeTentarDeNovo, Test-DeveAvisarSemCaptura, Write-LogRotativo, Test-BackupDesfazivel, Test-RestamNoPrintsrv -Variable PRINTSRV_BASE
