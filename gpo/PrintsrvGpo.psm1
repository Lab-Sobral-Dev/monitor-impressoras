# Modulo de decisao: para cada impressora, decide se troca, ignora, etc.
# Nao chama nada do sistema; o DNS entra apenas pelo parametro -Resolver.

$PRINTSRV_BASE = 'http://192.86.221.216:631/printers/'
# Portas instaladas pelo fabricante ou descobertas na rede: o IP vem de Get-EnderecoDaPorta.
$MONITORES_FABRICANTE = @('Canon MFNP Port', 'EpsonNet Print Port', 'WSD Port Monitor')

function Import-PrintsrvMapa {
    # Cabecalho 'ip;fila;direta' (antigo: modo ipp) ou 'ip;fila;direta;modo;drivers'.
    #  modo: 'ipp' (IPP Class Driver na fila <fila>) ou 'driver' (driver original na fila <fila>-driver).
    #  drivers: nomes de driver original aceitos para a impressora, separados por '|'.
    #  6a coluna (opcional, sem cabecalho, ignorada por versoes antigas): opcoes separadas por espaco.
    #   'cor': o equipamento e colorido e o driver HP Universal precisa ser avisado (Invoke-GarantirCorHpUpd).
    param([Parameter(Mandatory)][string]$Caminho)
    $linhas = @(Get-Content -LiteralPath $Caminho -Encoding UTF8 | Where-Object { $_.Trim() -ne '' })
    $cab = if ($linhas.Count) { $linhas[0].Trim().TrimStart([char]0xFEFF) } else { '' }
    if ($cab -ne 'ip;fila;direta' -and $cab -ne 'ip;fila;direta;modo;drivers') {
        throw "mapa invalido: cabecalho 'ip;fila;direta' ausente em $Caminho"
    }
    $mapa = @{}
    foreach ($linha in ($linhas | Select-Object -Skip 1)) {
        $c = $linha.Split(';')
        $ip = $c[0].Trim()
        if ($ip -eq '') { continue }
        $fila = if ($c.Count -gt 1) { $c[1].Trim() } else { '' }
        $direta = if ($c.Count -gt 2) { $c[2].Trim() } else { '' }
        $modo = if ($c.Count -gt 3 -and $c[3].Trim() -ne '') { $c[3].Trim().ToLowerInvariant() } else { 'ipp' }
        if ($modo -ne 'ipp' -and $modo -ne 'driver') { throw "mapa invalido: modo '$modo' em $ip ($Caminho)" }
        $drivers = @()
        if ($c.Count -gt 4) { $drivers = @($c[4].Split('|') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }) }
        $cor = $false
        if ($c.Count -gt 5) {
            foreach ($o in @($c[5].Trim().ToLowerInvariant().Split(' ') | Where-Object { $_ -ne '' })) {
                if ($o -eq 'cor') { $cor = $true } else { throw "mapa invalido: opcao '$o' em $ip ($Caminho)" }
            }
        }
        $mapa[$ip] = @{ Fila = $fila; Direta = $direta; Modo = $modo; Drivers = $drivers; Cor = $cor }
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
        [scriptblock]$Resolver = { param($n) Resolve-HostIPv4 $n },
        [string]$Driver = '',
        # Portas de fabricante/WSD: por que o IP nao foi confirmado (Get-EnderecoDaPorta). Vazio = sem problema.
        [string]$MotivoEndereco = ''
    )
    $d = @{ Acao = ''; Motivo = ''; Ip = ''; Fila = ''; UrlPrintsrv = ''; UrlDireta = ''; Modo = ''; UrlDriver = ''; FrenteVerso = $false }

    # '<nome> (Copiar 1)' / '(Copy 1)': o Windows cria quando ja existe uma impressora com o nome. Nao mexe; aparece no inventario.
    if ($Nome -match ' \((Copiar|Copy) \d+\)$') {
        $d.Acao = 'ignorar'; $d.Motivo = 'copia duplicada'
        return $d
    }

    # Fax nunca vai para o PRINTSRV: o envio de fax sairia impresso.
    if (Test-ImpressoraFax -Nome $Nome -Driver $Driver) {
        $d.Acao = 'ignorar'; $d.Motivo = 'fax'
        return $d
    }

    $nomeFrenteVerso = ($Nome -match 'Frente e Verso')
    if ($Monitor -eq 'Internet Port') {
        if ($Porta.StartsWith($PRINTSRV_BASE, [System.StringComparison]::OrdinalIgnoreCase)) {
            $filaPorta = $Porta.Substring($PRINTSRV_BASE.Length).TrimEnd('/')
            $sufixo = ''
            if ($filaPorta -match '^(.+)-(driver|frente-verso)$') { $base = $Matches[1]; $sufixo = $Matches[2] } else { $base = $filaPorta }
            foreach ($ip in $Mapa.Keys) {
                if ($base -eq '' -or $Mapa[$ip].Fila -ine $base) { continue }
                Set-DadosDaFila -Decisao $d -Ip $ip -Entrada $Mapa[$ip]
                if ($d.Modo -eq 'driver') {
                    if ($sufixo -eq 'driver') { $d.Acao = 'ja-no-driver' }
                    else { $d.Acao = 'para-driver'; $d.FrenteVerso = ($sufixo -eq 'frente-verso') }
                } elseif ($sufixo -eq 'driver') {
                    # mapa voltou para ipp: a impressora volta para a fila normal ou a frente e verso
                    $d.Acao = 'para-ipp'; $d.FrenteVerso = $nomeFrenteVerso
                    if ($d.FrenteVerso) { $d.UrlPrintsrv = $PRINTSRV_BASE + $d.Fila + '-frente-verso' }
                } elseif ($sufixo -eq 'frente-verso') {
                    # Fila propria (frente e verso): a troca/contingencia nao junta com a principal
                    $d.Acao = 'ignorar'; $d.Motivo = 'frente e verso (fila propria)'; $d.FrenteVerso = $true
                } else {
                    $d.Acao = 'ja-no-printsrv'
                }
                return $d
            }
        } else {
            foreach ($ip in $Mapa.Keys) {
                $direta = $Mapa[$ip].Direta
                if ($direta -ne '' -and $direta -ieq $Porta) {
                    Set-DadosDaFila -Decisao $d -Ip $ip -Entrada $Mapa[$ip]
                    $d.Acao = 'em-contingencia'
                    return $d
                }
            }
        }
        $d.Acao = 'ignorar'; $d.Motivo = 'url fora do mapa'
        return $d
    }

    $ip = $HostPorta
    if ($MONITORES_FABRICANTE -contains $Monitor) {
        # IP lido do registro/dispositivo (Get-EnderecoDaPorta): sem DNS; sem IP confirmado nao troca.
        if ($MotivoEndereco -ne '') { $d.Acao = 'ignorar'; $d.Motivo = $MotivoEndereco; return $d }
        if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $d.Acao = 'ignorar'; $d.Motivo = 'ip da porta nao encontrado'; return $d }
    } elseif ($Monitor -ne 'TCPMON.DLL' -and $Monitor -ne 'Standard TCP/IP Port') {
        $d.Acao = 'ignorar'; $d.Motivo = "monitor de porta nao suportado: $Monitor"
        return $d
    } elseif ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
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
    Set-DadosDaFila -Decisao $d -Ip $d.Ip -Entrada $Mapa[$d.Ip]
    $d.FrenteVerso = $nomeFrenteVerso
    # Modo driver: a contingencia deixa a impressora numa porta TCP/IP direta com o mesmo driver;
    # o nome da porta (PRINTSRV-DIRETA-<ip>) e o que diferencia isso de uma impressora ainda nao trocada.
    if ($d.Modo -eq 'driver' -and $Porta -like ($PORTA_CONTINGENCIA + '*')) { $d.Acao = 'em-contingencia' }
    else { $d.Acao = 'trocar' }
    return $d
}

function Set-DadosDaFila {
    # Preenche na decisao os dados da impressora do mapa.
    param([hashtable]$Decisao, [string]$Ip, [hashtable]$Entrada)
    $Decisao.Ip = $Ip; $Decisao.Fila = $Entrada.Fila
    $Decisao.Modo = if ($Entrada.Modo) { $Entrada.Modo } else { 'ipp' }
    $Decisao.UrlPrintsrv = $PRINTSRV_BASE + $Entrada.Fila; $Decisao.UrlDireta = $Entrada.Direta
    $Decisao.UrlDriver = $PRINTSRV_BASE + $Entrada.Fila + '-driver'
}

$IPP_CLASS = 'Microsoft IPP Class Driver'
# Porta TCP/IP RAW (9100) que a contingencia cria no modo driver
$PORTA_CONTINGENCIA = 'PRINTSRV-DIRETA-'

function Get-DriverOriginal {
    # Driver do fabricante para a impressora: o do backup (ou o da impressora normal, para a
    # '<nome> - Frente e Verso'), o atual se nao for o IPP Class, ou o primeiro aceito pelo mapa
    # que esta instalado. '' = sem driver original neste PC.
    param([string]$Nome, [string]$DriverAtual, [object[]]$Backup = @(), [string[]]$Aceitos = @(), [string[]]$Instalados = @())
    $nomes = @($Nome, ($Nome -replace '\s*-\s*Frente e Verso$', '')) | Select-Object -Unique
    foreach ($n in $nomes) {
        foreach ($b in @($Backup)) {
            if ($b -and [string]$b.Nome -ieq $n -and [string]$b.Driver -ne $IPP_CLASS -and @($Instalados) -contains [string]$b.Driver) { return [string]$b.Driver }
        }
    }
    if ($DriverAtual -and $DriverAtual -ne $IPP_CLASS -and @($Instalados) -contains $DriverAtual) { return $DriverAtual }
    foreach ($a in @($Aceitos)) { if (@($Instalados) -contains $a) { return $a } }
    return ''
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

function Test-PortaIppModerna {
    # $true se a porta e do IPP moderno (Add-Printer -IppURL): porta WSD com 'IPP PortId' no registro.
    param([string]$PortaNome)
    $b = [string][char]92
    $k = 'HKLM:' + $b + 'SYSTEM' + $b + 'CurrentControlSet' + $b + 'Control' + $b + 'Print' + $b + 'Monitors' + $b + 'WSD Port' + $b + 'Ports' + $b + $PortaNome
    try { return [bool]((Get-ItemProperty -LiteralPath $k -ErrorAction Stop).'IPP PortId') } catch { return $false }
}

function Get-UrlIppModerno {
    # URL de uma porta do IPP moderno: fica no dispositivo SWD\IPP\<Printer UUID da porta>. '' se nao for IPP moderno.
    param([string]$PortaNome)
    $b = [string][char]92
    $k = 'HKLM:' + $b + 'SYSTEM' + $b + 'CurrentControlSet' + $b + 'Control' + $b + 'Print' + $b + 'Monitors' + $b + 'WSD Port' + $b + 'Ports' + $b + $PortaNome
    try {
        $r = Get-ItemProperty -LiteralPath $k -ErrorAction Stop
        if (-not $r.'IPP PortId' -or -not $r.'Printer UUID') { return '' }
        $id = 'SWD' + $b + 'IPP' + $b + [string]$r.'Printer UUID'
        foreach ($chave in '{A35996AB-11CF-4935-8B61-A6761081ECDF} 12', '{656A3BB3-ECC0-43FD-8477-4AE0404A96CD} 4102') {
            $v = [string](@((Get-PnpDeviceProperty -InstanceId $id -KeyName $chave -ErrorAction SilentlyContinue).Data) | Select-Object -First 1)
            if ($v -match '^https?://') { return $v }
        }
    } catch { }
    return ''
}

function Get-PortaLogica {
    # Porta do IPP moderno APONTANDO PARA O PRINTSRV se comporta como a 'Internet Port' antiga (URL + monitor 'Internet Port').
    # IPP moderno direto no equipamento (adicionado pelo usuario) segue como WSD: a troca normal cuida dela, com backup.
    # (A contingencia cria a impressora direta pela porta antiga, reconhecida pelo nome da porta.)
    param([string]$PortaNome, [string]$Monitor)
    if ($Monitor -eq 'WSD Port Monitor') {
        $u = Get-UrlIppModerno -PortaNome $PortaNome
        if ($u -and $u.StartsWith($PRINTSRV_BASE, [System.StringComparison]::OrdinalIgnoreCase)) {
            return @{ Porta = $u; Monitor = 'Internet Port'; Moderno = $true }
        }
    }
    return @{ Porta = $PortaNome; Monitor = $Monitor; Moderno = $false }
}

function Get-PortaIppModernaDaUrl {
    # Porta do IPP moderno ja usada por outra impressora para a URL. '' se nenhuma.
    param([string]$Url, [string]$Exceto = '')
    foreach ($p in @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne $Exceto -and $_.PortName -like 'WSD-*' })) {
        if ((Get-UrlIppModerno -PortaNome $p.PortName) -eq $Url) { return [string]$p.PortName }
    }
    return ''
}

function Test-IppModernoDisponivel {
    # Windows com Add-Printer -IppURL (Windows 11). Sem ele, usa a porta de internet antiga (menos opcoes no driver).
    try { return (Get-Command Add-Printer -ErrorAction Stop).Parameters.ContainsKey('IppURL') } catch { return $false }
}

function Test-DeveAtualizarParaModerno {
    # Impressora no PRINTSRV pela porta antiga, num Windows com IPP moderno: recriar pelo moderno (traz as opcoes do equipamento).
    param([string]$Acao, [bool]$Moderno, [bool]$Disponivel)
    return ($Acao -eq 'ja-no-printsrv' -and -not $Moderno -and $Disponivel)
}

function Test-ImpressoraComoAlvo {
    # $true se a impressora existe com a porta (e, para alvo 'porta', o driver) esperados.
    #  Alvo 'ipp': Moderno $true = URL no dispositivo IPP; $false = porta de internet com a URL; ausente = qualquer um.
    param([string]$Nome, [hashtable]$Alvo)
    $p = Get-Printer -Name $Nome -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    if ($Alvo.Tipo -eq 'driver') { return ($p.PortName -eq $Alvo.Url -and $p.DriverName -eq $Alvo.Driver) }
    if ($Alvo.Tipo -eq 'ipp') {
        $antiga = ($p.PortName -eq $Alvo.Url)
        if ($Alvo.ContainsKey('Moderno') -and -not $Alvo.Moderno) { return $antiga }
        $moderna = ((Get-UrlIppModerno -PortaNome $p.PortName) -eq $Alvo.Url)
        if ($Alvo.ContainsKey('Moderno') -and $Alvo.Moderno) { return $moderna }
        return ($antiga -or $moderna)
    }
    return ($p.PortName -eq $Alvo.Porta -and $p.DriverName -eq $Alvo.Driver)
}

function New-ImpressoraComoAlvo {
    # Cria a impressora conforme o alvo e espera ela aparecer.
    #  Tipo 'ipp'  : IPP moderno (Add-Printer -IppURL) se $Alvo.Moderno; senao printui /if com o driver IPP Class (porta de internet)
    #  Tipo 'driver': printui /if com o driver original $Alvo.Driver na porta de internet $Alvo.Url
    #  Tipo 'porta': Add-Printer com $Alvo.Driver e $Alvo.Porta (cria a porta TCP/IP com $Alvo.Ip se faltar)
    #  /q: printui sem janela de erro (como SYSTEM, uma janela na sessao 0 travaria para sempre).
    #  printui que passa de $LimitePrintuiSegundos (URL que nao responde) e encerrado.
    param([string]$Nome, [hashtable]$Alvo, [int]$EsperaSegundos, [int]$LimitePrintuiSegundos = 60)
    try {
        if ($Alvo.Tipo -eq 'ipp' -and $Alvo.Moderno) {
            # O Windows cria UM dispositivo IPP por fila: se outra impressora ja usa a fila pelo IPP moderno,
            # esta compartilha a porta dela (o -IppURL de novo falha).
            $portaExistente = Get-PortaIppModernaDaUrl -Url $Alvo.Url -Exceto $Nome
            if (Invoke-AdotarOrfa -Nome $Nome -Url $Alvo.Url) {
                # a impressora que o Windows tinha criado com o nome da fila virou esta
            } elseif ($portaExistente) {
                Add-Printer -Name $Nome -DriverName 'Microsoft IPP Class Driver' -PortName $portaExistente -ErrorAction Stop
            } else {
                Add-Printer -IppURL $Alvo.Url -Name $Nome -ErrorAction Stop
            }
        } elseif ($Alvo.Tipo -eq 'ipp' -or $Alvo.Tipo -eq 'driver') {
            # porta de internet com a URL; driver IPP Class ou (alvo 'driver') o driver original do fabricante
            $drv = if ($Alvo.Tipo -eq 'driver') { [string]$Alvo.Driver } else { 'Microsoft IPP Class Driver' }
            $args2 = 'printui.dll,PrintUIEntry /if /b "' + $Nome + '" /r "' + $Alvo.Url + '" /m "' + $drv + '" /z /u /q'
            $proc = Start-Process -FilePath 'rundll32' -ArgumentList $args2 -PassThru -WindowStyle Hidden
            $limite = (Get-Date).AddSeconds($LimitePrintuiSegundos)
            while ($proc -and -not $proc.HasExited -and (Get-Date) -lt $limite) { Start-Sleep -Milliseconds 500 }
            if ($proc -and -not $proc.HasExited) { try { $proc.Kill() } catch { } }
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
        # O Add-Printer -IppURL as vezes cria a impressora com o NOME DA FILA (ex.: 'qualidade'), nao com $Nome.
        if ($Alvo.Tipo -eq 'ipp' -and $Alvo.Moderno) { try { $null = Invoke-AdotarOrfa -Nome $Nome -Url $Alvo.Url } catch { } }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $fim)
    return $false
}

function Get-ImpressoraOrfaDaFila {
    # Impressora que o Windows criou com o NOME DA FILA (ex.: 'qualidade') no Add-Printer -IppURL, em vez do
    # nome pedido. So conta se esta no IPP moderno para essa mesma URL. '' se nao ha.
    param([string]$Url, [string]$Exceto = '')
    $fila = ([string]$Url).TrimEnd('/').Split('/')[-1]
    if ([string]::IsNullOrWhiteSpace($fila) -or $fila -eq $Exceto) { return '' }
    $p = Get-Printer -Name $fila -ErrorAction SilentlyContinue
    if ($p -and [string]$p.PortName -like 'WSD-*' -and (Get-UrlIppModerno -PortaNome $p.PortName) -eq $Url) { return [string]$p.Name }
    return ''
}

function Invoke-AdotarOrfa {
    # Renomeia para $Nome a impressora com nome de fila (Get-ImpressoraOrfaDaFila). $true se $Nome passou a existir.
    param([string]$Nome, [string]$Url)
    $orfa = Get-ImpressoraOrfaDaFila -Url $Url -Exceto $Nome
    if (-not $orfa) { return $false }
    if (Get-Printer -Name $Nome -ErrorAction SilentlyContinue) { return $false }
    try { Rename-Printer -Name $orfa -NewName $Nome -ErrorAction Stop }
    catch {
        # Rename-Printer falha em impressora IPP como o Remove-Printer (0x8007000d); o WMI antigo renomeia.
        try {
            $filtro = "Name='{0}'" -f ($orfa.Replace('\', '\\').Replace("'", "\'"))
            $ci = Get-CimInstance -ClassName Win32_Printer -Filter $filtro -ErrorAction Stop
            $null = Invoke-CimMethod -InputObject $ci -MethodName RenamePrinter -Arguments @{ NewPrinterName = $Nome } -ErrorAction Stop
        } catch { return $false }
    }
    return [bool](Get-Printer -Name $Nome -ErrorAction SilentlyContinue)
}

function Get-OrfasDuplicadas {
    # Impressoras com nome de fila (IPP moderno no PRINTSRV) cuja porta tambem e usada por outra impressora:
    # copias da mesma fila que sobraram de trocas. Devolve @{ Orfa; Outra }.
    $todas = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_ })
    $saida = @()
    foreach ($p in $todas) {
        if ([string]$p.PortName -notlike 'WSD-*') { continue }
        if ((Get-UrlIppModerno -PortaNome $p.PortName) -ne ($PRINTSRV_BASE + [string]$p.Name)) { continue }
        $outra = @($todas | Where-Object { $_.Name -ne $p.Name -and $_.PortName -eq $p.PortName }) | Select-Object -First 1
        if ($outra) { $saida += @{ Orfa = [string]$p.Name; Outra = [string]$outra.Name } }
    }
    return $saida
}

function Remove-ImpressoraConfirmada {
    # Remove a impressora e CONFIRMA que sumiu (espera ate $EsperaSegundos). $false = continua la (nao criar nada).
    param([string]$Nome, [int]$EsperaSegundos = 10)
    if (-not (Get-Printer -Name $Nome -ErrorAction SilentlyContinue)) { return $true }
    try { Remove-Printer -Name $Nome -ErrorAction Stop }
    catch {
        # Porta IPP cuja fila remota lista trabalhos (ex.: historico da MF650C): Remove-Printer falha com
        # 0x8007000d (dados invalidos). O WMI antigo (Win32_Printer) remove nesse caso.
        try {
            $filtro = "Name='{0}'" -f ($Nome.Replace('\', '\\').Replace("'", "\'"))
            Get-CimInstance -ClassName Win32_Printer -Filter $filtro -ErrorAction Stop | Remove-CimInstance -ErrorAction Stop
        } catch { }
    }
    $fim = (Get-Date).AddSeconds($EsperaSegundos)
    do {
        if (-not (Get-Printer -Name $Nome -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $fim)
    return $false
}

function Invoke-TrocaComVolta {
    # Remove a impressora, cria o $Alvo e, se falhar, recria o $Volta; se o $Volta tambem falhar e houver
    # $Reserva (o original do backup.json, tipo 'porta', que funciona sem rede), recria a $Reserva.
    # Devolve 'ok' (alvo criado), 'revertido' (voltou ao estado anterior), 'reserva' (recriada pelo backup),
    # 'ausente' (impressora sumiu) ou 'mantido' (a remocao nao foi confirmada: nada foi criado e a impressora ficou como estava).
    param([string]$Nome, [hashtable]$Alvo, [hashtable]$Volta, [hashtable]$Reserva = $null, [int]$EsperaSegundos = 15, [int]$EsperaRemocaoSegundos = 10)
    if (-not (Remove-ImpressoraConfirmada -Nome $Nome -EsperaSegundos $EsperaRemocaoSegundos)) { return 'mantido' }
    if (New-ImpressoraComoAlvo -Nome $Nome -Alvo $Alvo -EsperaSegundos $EsperaSegundos) { return 'ok' }
    # a tentativa pode ter deixado algo pela metade
    if (-not (Remove-ImpressoraConfirmada -Nome $Nome -EsperaSegundos $EsperaRemocaoSegundos)) { return 'mantido' }
    if (New-ImpressoraComoAlvo -Nome $Nome -Alvo $Volta -EsperaSegundos $EsperaSegundos) { return 'revertido' }
    if ($Reserva) {
        if (-not (Remove-ImpressoraConfirmada -Nome $Nome -EsperaSegundos $EsperaRemocaoSegundos)) { return 'mantido' }
        if (New-ImpressoraComoAlvo -Nome $Nome -Alvo $Reserva -EsperaSegundos $EsperaSegundos) { return 'reserva' }
    }
    return 'ausente'
}

function Get-ImpressorasARecuperar {
    # Entradas do backup cuja impressora nao existe mais (nem como '<nome> (Copiar n)'): devem ser recriadas
    # com o driver e a porta originais. Lista de existentes vazia = leitura nao confiavel: nao recupera nada.
    param($Backup, [string[]]$Existentes, [string]$Filtro = '*')
    $nomes = @($Existentes | Where-Object { $_ })
    if ($nomes.Count -eq 0) { return @() }
    $saida = @()
    foreach ($b in @($Backup | Where-Object { $_ })) {
        $n = [string]$b.Nome
        if ([string]::IsNullOrWhiteSpace($n) -or $n -notlike $Filtro) { continue }
        if ([string]::IsNullOrWhiteSpace([string]$b.Driver) -or [string]::IsNullOrWhiteSpace([string]$b.Porta)) { continue }
        $padrao = '^' + [regex]::Escape($n) + ' \((Copiar|Copy) \d+\)$'
        $existe = $false
        foreach ($e in $nomes) { if ($e -ieq $n -or $e -match $padrao) { $existe = $true; break } }
        if (-not $existe) { $saida += $b }
    }
    return $saida
}

function Invoke-RecuperarDoBackup {
    # Recria a impressora com o driver e a porta do backup (cria a porta TCP/IP se faltar). $true se apareceu.
    param([Parameter(Mandatory)]$Entrada, [int]$EsperaSegundos = 15)
    return (New-ImpressoraComoAlvo -Nome ([string]$Entrada.Nome) -EsperaSegundos $EsperaSegundos `
        -Alvo @{ Tipo = 'porta'; Driver = [string]$Entrada.Driver; Porta = [string]$Entrada.Porta; Ip = [string]$Entrada.Ip })
}

function Read-BackupPrintsrv {
    # Le backup.json. Ausente/vazio: lista vazia. Ilegivel: lanca erro (quem chama decide).
    param([Parameter(Mandatory)][string]$Caminho)
    if (-not (Test-Path -LiteralPath $Caminho)) { return @() }
    $txt = Get-Content -LiteralPath $Caminho -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($txt)) { return @() }
    return @($txt | ConvertFrom-Json | ForEach-Object { $_ })
}

function Get-HostPortaDaUrl {
    # http://h:631/x -> @{ Host = 'h'; Porta = 631 }. URL invalida: $null.
    param([string]$Url)
    $u = $null
    if (-not [System.Uri]::TryCreate($Url, [System.UriKind]::Absolute, [ref]$u)) { return $null }
    if ([string]::IsNullOrWhiteSpace($u.Host) -or $u.Port -le 0) { return $null }
    return @{ Host = $u.Host; Porta = $u.Port }
}

function Wait-FilaVazia {
    # Espera a fila esvaziar (Remove-PrintJob e assincrono no spooler). $true se esvaziou no prazo.
    param([Parameter(Mandatory)][string]$Nome, [int]$EsperaSegundos = 30)
    $fim = (Get-Date).AddSeconds($EsperaSegundos)
    do {
        if ((Get-QtdTrabalhos $Nome) -eq 0) { return $true }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $fim)
    return $false
}

function Get-MotivoAdiarTrocar {
    # '' = pode trocar; senao o motivo para adiar a troca inteira nesta passada.
    param([bool]$PrintsrvResponde, [string]$ModoContingencia)
    if ($ModoContingencia -eq 'contingencia') { return 'contingencia ativa (estado.json)' }
    if (-not $PrintsrvResponde) { return 'PRINTSRV fora' }
    return ''
}

function Read-EstadoTrocar {
    # trocar-estado.json: contadores por impressora das trocas revertidas (Falhas, Ultima). Ausente/ilegivel: vazio.
    param([Parameter(Mandatory)][string]$Caminho)
    $r = @{}
    if (-not (Test-Path -LiteralPath $Caminho)) { return $r }
    try {
        $j = Get-Content -LiteralPath $Caminho -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($c in $j.PSObject.Properties) { $r[$c.Name] = @{ Falhas = [int]$c.Value.Falhas; Ultima = [string]$c.Value.Ultima } }
    } catch { return @{} }
    return $r
}

function Save-EstadoTrocar {
    param([Parameter(Mandatory)][string]$Caminho, [Parameter(Mandatory)][hashtable]$Contadores)
    $json = ConvertTo-Json -InputObject $Contadores -Depth 4
    $tmp = "$Caminho.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Caminho -Force
}

$SID_SYSTEM = 'S-1-5-18'
$SID_ADMINS = 'S-1-5-32-544'

function Get-AclResumo {
    # Dono, protecao e regras (por SID) de um arquivo/pasta, no formato que Test-AclEndurecida le.
    param([Parameter(Mandatory)][string]$Caminho)
    $acl = Get-Acl -LiteralPath $Caminho
    $sidT = [System.Security.Principal.SecurityIdentifier]
    $regras = @()
    foreach ($r in $acl.GetAccessRules($true, $true, $sidT)) {
        $regras += [pscustomobject]@{ Sid = $r.IdentityReference.Value; Direitos = $r.FileSystemRights; Heranca = $r.InheritanceFlags; Tipo = [string]$r.AccessControlType }
    }
    return [pscustomobject]@{ DonoSid = $acl.GetOwner($sidT).Value; Protegida = $acl.AreAccessRulesProtected; Regras = $regras }
}

function Test-AclEndurecida {
    # $true se: dono SYSTEM ou Administradores; heranca desligada; so regras Allow de SYSTEM e Administradores;
    # e cada um dos dois com controle total herdavel por pastas e arquivos ((OI)(CI)F).
    param($Resumo)
    if ($null -eq $Resumo) { return $false }
    if ($Resumo.DonoSid -ne $SID_SYSTEM -and $Resumo.DonoSid -ne $SID_ADMINS) { return $false }
    if (-not $Resumo.Protegida) { return $false }
    $regras = @($Resumo.Regras | Where-Object { $_ })
    foreach ($r in $regras) {
        if ([string]$r.Tipo -ne 'Allow') { return $false }
        if ($r.Sid -ne $SID_SYSTEM -and $r.Sid -ne $SID_ADMINS) { return $false }
    }
    $full = [int][System.Security.AccessControl.FileSystemRights]::FullControl
    $genericAll = 0x10000000
    $oici = [int][System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    foreach ($sid in $SID_SYSTEM, $SID_ADMINS) {
        $temFull = $false; $temHeranca = $false
        foreach ($r in @($regras | Where-Object { $_.Sid -eq $sid })) {
            $d = [int64]$r.Direitos
            $ehFull = ((($d -band $full) -eq $full) -or (($d -band $genericAll) -ne 0))
            if ($ehFull) {
                $temFull = $true
                if (([int][System.Security.AccessControl.InheritanceFlags]$r.Heranca -band $oici) -eq $oici) { $temHeranca = $true }
            }
        }
        if (-not ($temFull -and $temHeranca)) { return $false }
    }
    return $true
}

function Invoke-RecriarImpressora {
    # Ida: recria no PRINTSRV (driver IPP Class + URL). Se falhar, volta ao driver e porta antigos.
    param(
        [Parameter(Mandatory)][string]$Nome,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$DriverAntigo,
        [Parameter(Mandatory)][string]$PortaAntiga,
        [string]$IpAntigo = '',
        [int]$EsperaSegundos = 15,
        [int]$EsperaModernoSegundos = 45
    )
    $original = @{ Tipo = 'porta'; Driver = $DriverAntigo; Porta = $PortaAntiga; Ip = $IpAntigo }
    if (-not (Test-IppModernoDisponivel)) {
        return Invoke-TrocaComVolta -Nome $Nome -EsperaSegundos $EsperaSegundos `
            -Alvo @{ Tipo = 'ipp'; Url = $Url; Moderno = $false } -Volta $original
    }
    # IPP moderno; se falhar, a porta de internet antiga do PRINTSRV (sempre funcionou: fica capturada, so com
    # Orientacao, e a proxima execucao tenta o moderno de novo); so entao o original. A porta WSD original
    # some junto com a impressora e nao pode ser recriada: voltar direto a ela deixava a impressora AUSENTE.
    $espera = [Math]::Max($EsperaSegundos, $EsperaModernoSegundos)
    $r = Invoke-TrocaComVolta -Nome $Nome -EsperaSegundos $espera `
        -Alvo @{ Tipo = 'ipp'; Url = $Url; Moderno = $true } `
        -Volta @{ Tipo = 'ipp'; Url = $Url; Moderno = $false } -Reserva $original
    if ($r -eq 'revertido') { return 'ok' }
    if ($r -eq 'reserva') { return 'revertido' }
    return $r
}

function Invoke-DesfazerImpressora {
    # Volta: recria com o driver e a porta do backup. Se falhar, volta para a URL em que estava.
    param(
        [Parameter(Mandatory)][string]$Nome,
        [Parameter(Mandatory)][string]$Driver,
        [Parameter(Mandatory)][string]$Porta,
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][string]$UrlAtual,
        [int]$EsperaSegundos = 15,
        # Como recriar se o backup falhar (modo driver: fila -driver ou porta direta da contingencia)
        [hashtable]$Volta = $null
    )
    if (-not $Volta) { $Volta = @{ Tipo = 'ipp'; Url = $UrlAtual; Moderno = (Test-IppModernoDisponivel) } }
    return Invoke-TrocaComVolta -Nome $Nome -EsperaSegundos $EsperaSegundos `
        -Alvo @{ Tipo = 'porta'; Driver = $Driver; Porta = $Porta; Ip = $Ip } -Volta $Volta
}

function Invoke-ParaDriver {
    # Recria a impressora com o driver original na porta de internet $Url (fila <fila>-driver).
    # Se falhar, recria o $Volta (como estava); se tambem falhar, a $Reserva (original do backup).
    param(
        [Parameter(Mandatory)][string]$Nome,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Driver,
        [Parameter(Mandatory)][hashtable]$Volta,
        [hashtable]$Reserva = $null,
        [int]$EsperaSegundos = 30
    )
    return Invoke-TrocaComVolta -Nome $Nome -EsperaSegundos $EsperaSegundos `
        -Alvo @{ Tipo = 'driver'; Url = $Url; Driver = $Driver } -Volta $Volta -Reserva $Reserva
}

function Get-PlanoSetor {
    # Deixar o PC so com a impressora do setor: o que fica e o que sai.
    #  Fica: as $Canonicas, virtuais (PDF/OneNote/XPS/acesso remoto/arquivo), as ligadas no PC (USB/porta dinamica),
    #        o fax do Windows e o fax do equipamento do setor (IP do setor ou, sem IP, o mesmo modelo).
    #  Sai: o resto (outros setores, copias do equipamento do setor, equipamento sem IP confirmado).
    #  PadraoPara: a canonica que assume o padrao de quem usava a removida (nome com frente/verso -> a Frente e Verso).
    #  Sem nenhuma canonica no PC: nada sai (ninguem fica sem impressora).
    param([object[]]$Impressoras, [string]$IpSetor, [string[]]$Canonicas, [string[]]$DriversSetor = @())
    $existentes = @($Impressoras | ForEach-Object { [string]$_.Nome })
    $canonPresentes = @($Canonicas | Where-Object { $existentes -contains $_ })
    $fv = $canonPresentes | Where-Object { $_ -match 'Frente e Verso' } | Select-Object -First 1
    $normal = $canonPresentes | Where-Object { $_ -notmatch 'Frente e Verso' } | Select-Object -First 1
    if (-not $normal) { $normal = $canonPresentes | Select-Object -First 1 }
    $plano = @()
    foreach ($i in @($Impressoras)) {
        $nome = [string]$i.Nome; $drv = [string]$i.Driver; $porta = [string]$i.Porta; $mon = [string]$i.Monitor; $ip = [string]$i.Ip
        $acao = 'remover'; $motivo = ''
        if ($Canonicas -contains $nome) { $acao = 'manter'; $motivo = 'impressora do setor' }
        elseif ($mon -eq 'Local Monitor' -or @('PORTPROMPT:', 'nul:', 'FILE:') -contains $porta -or $nome -match 'PDF|OneNote|XPS|RustDesk|AnyDesk') { $acao = 'manter'; $motivo = 'virtual' }
        elseif ($porta -match '^(USB|DOT4|LPT|COM)\d' -or $mon -match 'Dynamic Print Monitor|USB') { $acao = 'manter'; $motivo = 'ligada no PC' }
        elseif (Test-ImpressoraFax -Nome $nome -Driver $drv) {
            $mesmoModelo = @($DriversSetor | Where-Object { $_ -and $drv -like ($_ + '*') }).Count -gt 0
            # fax com driver generico (ex.: 'Canon MF650C Series Fax'): o modelo vem nas duas primeiras palavras do nome
            foreach ($c in @($Canonicas)) {
                $pal = @(([string]$c).Split(' ') | Where-Object { $_ })
                if ($pal.Count -ge 2 -and $nome -like (($pal[0..1] -join ' ') + ' *')) { $mesmoModelo = $true }
            }
            if ($drv -match 'Microsoft Shared Fax') { $acao = 'manter'; $motivo = 'fax do Windows' }
            elseif ($ip -eq $IpSetor -or ($ip -eq '' -and $mesmoModelo)) { $acao = 'manter'; $motivo = 'fax do equipamento do setor' }
            else { $motivo = 'fax de outro equipamento' }
        } elseif ($ip -eq $IpSetor) { $motivo = 'copia da impressora do setor' }
        elseif ($ip -eq '') { $motivo = 'equipamento sem IP confirmado' }
        else { $motivo = "outro setor ($ip)" }
        if ($acao -eq 'remover' -and $canonPresentes.Count -eq 0) { $acao = 'manter'; $motivo = 'sem a impressora do setor no PC: ' + $motivo }
        $para = ''
        if ($acao -eq 'remover') { $para = if ($fv -and $nome -match 'frente|verso|duplex') { $fv } else { $normal } }
        $plano += [pscustomobject]@{ Nome = $nome; Acao = $acao; Motivo = $motivo; PadraoPara = [string]$para; Ip = $ip; Driver = $drv; Porta = $porta }
    }
    return $plano
}

function Get-AlvosContingencia {
    # Alvo e volta de uma impressora na contingencia.
    #  Ida (PRINTSRV fora): ipp -> URL IPP direta; driver -> porta TCP/IP RAW PRINTSRV-DIRETA-<ip> (9100), mesmo driver.
    #  Volta (PRINTSRV de novo): ipp -> fila do PRINTSRV; driver -> fila <fila>-driver, mesmo driver.
    # Devolve @{ Alvo; Volta; Destino (texto); Host/PortaTcp (o que testar antes de remover, so na ida driver) }.
    param([hashtable]$Decisao, [bool]$Ida, [string]$Driver, [string]$PortaAtual, [string]$PortaUrl, [bool]$Moderno, [bool]$IppModerno)
    if ($Decisao.Modo -eq 'driver') {
        if ($Ida) {
            $porta = $PORTA_CONTINGENCIA + $Decisao.Ip
            return @{ Alvo = @{ Tipo = 'porta'; Driver = $Driver; Porta = $porta; Ip = $Decisao.Ip }
                      Volta = @{ Tipo = 'driver'; Url = $PortaUrl; Driver = $Driver }
                      Destino = "$($Decisao.Ip):9100"; Host = $Decisao.Ip; PortaTcp = 9100 }
        }
        return @{ Alvo = @{ Tipo = 'driver'; Url = $Decisao.UrlDriver; Driver = $Driver }
                  Volta = @{ Tipo = 'porta'; Driver = $Driver; Porta = $PortaAtual; Ip = $Decisao.Ip }
                  Destino = $Decisao.UrlDriver }
    }
    $destino = if ($Ida) { $Decisao.UrlDireta } else { $Decisao.UrlPrintsrv }
    return @{ Alvo = @{ Tipo = 'ipp'; Url = $destino; Moderno = ($IppModerno -and -not $Ida) }
              Volta = @{ Tipo = 'ipp'; Url = $PortaUrl; Moderno = $Moderno }
              Destino = $destino }
}

function Invoke-AtualizarParaModerno {
    # Recria pelo IPP moderno a impressora que esta no PRINTSRV pela porta de internet antiga. Se falhar, volta a antiga.
    param([Parameter(Mandatory)][string]$Nome, [Parameter(Mandatory)][string]$Url, [int]$EsperaSegundos = 20)
    return Invoke-TrocaComVolta -Nome $Nome -EsperaSegundos $EsperaSegundos `
        -Alvo @{ Tipo = 'ipp'; Url = $Url; Moderno = $true } `
        -Volta @{ Tipo = 'ipp'; Url = $Url; Moderno = $false }
}

function Test-RestamNoPrintsrv {
    # $true se alguma das acoes (decisoes de todas as impressoras locais) ainda e PRINTSRV ou contingencia,
    # ou 'incerta' (porta ilegivel: na duvida, conta como restante).
    param([string[]]$Acoes)
    foreach ($a in @($Acoes)) {
        if (@('ja-no-printsrv', 'ja-no-driver', 'para-driver', 'em-contingencia', 'incerta') -contains $a) { return $true }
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
    # Trocas que falharam: ate $Limite tentativas seguidas a cada passada; depois, so uma a cada $IntervaloMinutos.
    param([int]$Falhas, [string]$Ultima, [datetime]$Agora, [int]$Limite = 12, [int]$IntervaloMinutos = 60)
    if ($Falhas -lt $Limite -or [string]::IsNullOrWhiteSpace($Ultima)) { return $true }
    $u = [datetime]::MinValue
    if (-not [datetime]::TryParse($Ultima, [ref]$u)) { return $true }
    return (($Agora - $u).TotalMinutes -ge $IntervaloMinutos)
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
            Set-ItemProperty -Path (Get-CaminhoWindowsUsuario $sid) -Name Device -Value "$Nome,winspool,Ne00:" -ErrorAction Stop
            & $Log "padrao restaurada para $Nome em $sid"
        } catch { & $Log "falha ao restaurar padrao de $Nome em ${sid}: $_" }
    }
}

function Get-QtdTrabalhos {
    param([string]$Nome)
    # -1 = fila ilegivel: quem chama trata como ocupada (nao mexe).
    try { return @(Get-PrintJob -PrinterName $Nome -ErrorAction Stop).Count } catch { return -1 }
}

function Test-PortaPodeSerGerenciada {
    # Impressora no PRINTSRV ou em contingencia sempre tem porta de internet ('http://...'). Porta ilegivel com
    # outro nome (ex.: WSD-... de impressora cujo dispositivo sumiu) nunca e nossa: nem aviso, nem 'incerta'.
    # Porta do IPP moderno (WSD-... com 'IPP PortId') tambem e nossa.
    param([string]$Porta)
    if (([string]$Porta).StartsWith('http', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return (Test-PortaIppModerna -PortaNome $Porta)
}

function Test-TrabalhoNoPc {
    # Numa porta de internet (IPP) o Windows lista tambem a fila remota (do equipamento ou do PRINTSRV),
    # com trabalhos de outras pessoas. Esses chegam sem tipo de dados; um trabalho que ainda esta no
    # spooler deste PC sempre tem (RAW, NT EMF, XPS...). A data de envio NAO serve: na MF650C o trabalho
    # remoto ainda ativo vem com data (so perde depois de impresso).
    param($Job)
    return (-not [string]::IsNullOrWhiteSpace([string]$Job.Datatype))
}

function Get-QtdTrabalhosNoPc {
    # So os trabalhos ainda no spooler deste PC (ver Test-TrabalhoNoPc). -1 = fila ilegivel.
    param([string]$Nome)
    try { return @(Get-PrintJob -PrinterName $Nome -ErrorAction Stop | Where-Object { Test-TrabalhoNoPc $_ }).Count } catch { return -1 }
}

function Test-ImpressoraFax {
    # Nome ou driver com a palavra 'fax' (ex.: 'Canon Generic FAX Driver (FAX)', 'PC-FAX').
    param([string]$Nome, [string]$Driver)
    return (([string]$Nome -match '(?i)\bfax\b') -or ([string]$Driver -match '(?i)\bfax\b'))
}

function ConvertFrom-EnderecoMfnp {
    # TargetAddress da porta Canon MFNP (DWORD, bytes na ordem da rede) -> '192.86.221.130'. Invalido: ''.
    param($Valor)
    try { $n = [int64]$Valor } catch { return '' }
    if ($n -eq 0) { return '' }
    $u = [uint32]($n -band 0xFFFFFFFFL)
    return ([BitConverter]::GetBytes($u) -join '.')
}

function Test-MacIgual {
    param([string]$A, [string]$B)
    $x = ([string]$A -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    $y = ([string]$B -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    return ($x.Length -eq 12 -and $x -eq $y)
}

function Get-RegistroPorta {
    # Valores da porta no registro do monitor (Canon MFNP / EpsonNet). Ausente: $null.
    param([string]$Monitor, [string]$PortaNome)
    $b = [string][char]92
    $chave = 'HKLM:' + $b + 'SYSTEM' + $b + 'CurrentControlSet' + $b + 'Control' + $b + 'Print' + $b + 'Monitors' + $b + $Monitor + $b + 'Ports' + $b + $PortaNome
    return (Get-ItemProperty -LiteralPath $chave -ErrorAction SilentlyContinue)
}

function Get-MacNoIp {
    # MAC de quem responde hoje no IP (ping + tabela de vizinhos). Nao respondeu: ''.
    param([string]$Ip)
    try { [void](Test-Connection -ComputerName $Ip -Count 1 -Quiet -ErrorAction SilentlyContinue) } catch { }
    $v = Get-NetNeighbor -IPAddress $Ip -ErrorAction SilentlyContinue |
        Where-Object { $_.State -notin 'Unreachable', 'Incomplete' -and $_.LinkLayerAddress -match '[1-9A-Fa-f]' } |
        Select-Object -First 1
    if ($v) { return [string]$v.LinkLayerAddress }
    return ''
}

function Get-CandidatosMac {
    # MACs (ou o final deles) que aparecem em nomes/identificadores do dispositivo WSD.
    #  12 hex seguidos ('_542368CBA633', fim do UUID '...-6CF2D81AC67E') ou com separador ('a4-d7-3c-78-00-a1');
    #  so o final, entre parenteses, como o Windows poe no nome: '(1a:69:c0)'.
    param([string[]]$Textos)
    $saida = @()
    foreach ($t in @($Textos | Where-Object { $_ })) {
        $t = [string]$t
        foreach ($m in [regex]::Matches($t, '(?<![0-9A-Fa-f])(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f])|(?<![0-9A-Fa-f])[0-9A-Fa-f]{12}(?![0-9A-Fa-f])')) {
            $saida += ($m.Value -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
        }
        foreach ($m in [regex]::Matches($t, '\(([0-9A-Fa-f]{2})[:-]([0-9A-Fa-f]{2})[:-]([0-9A-Fa-f]{2})\)')) {
            $saida += ($m.Groups[1].Value + $m.Groups[2].Value + $m.Groups[3].Value).ToUpperInvariant()
        }
    }
    return @($saida | Where-Object { $_ -notmatch '^0+$' } | Select-Object -Unique)
}

function Test-MacNosCandidatos {
    # $true se o MAC (de quem responde no IP) e um dos candidatos: igual (12) ou termina com ele (6).
    param([string]$Mac, [string[]]$Candidatos)
    $m = ([string]$Mac -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    if ($m.Length -ne 12 -or $m -match '^0+$') { return $false }
    foreach ($c in @($Candidatos | Where-Object { $_ })) {
        if (($c.Length -eq 12 -and $m -eq $c) -or ($c.Length -eq 6 -and $m.EndsWith($c))) { return $true }
    }
    return $false
}

function Get-DispositivosWsd {
    # Dispositivos WSD (DAFWSDProvider) do mesmo aparelho da impressora: @{ Status; Ips (IPv4); Textos (nome e identificadores) }.
    param([string]$NomeImpressora)
    $b = [string][char]92
    $pnp = 'HKLM:' + $b + 'SYSTEM' + $b + 'CurrentControlSet' + $b + 'Control' + $b + 'Print' + $b + 'Printers' + $b + $NomeImpressora + $b + 'PnPData'
    $saida = @()
    try {
        $raw = (Get-ItemProperty -LiteralPath $pnp -ErrorAction Stop).DeviceContainerId
        if (-not $raw) { return @() }
        $cont = '{' + ([string](New-Object Guid (, [byte[]]$raw))) + '}'
        foreach ($d in @(Get-PnpDevice -ErrorAction Stop | Where-Object { $_.InstanceId -like ('SWD' + $b + 'DAFWSDPROVIDER' + $b + '*') })) {
            $c = [string](Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_ContainerId' -ErrorAction SilentlyContinue).Data
            if ($c -ne $cont) { continue }
            $ips = @(@((Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName '{656A3BB3-ECC0-43FD-8477-4AE0404A96CD} 12297' -ErrorAction SilentlyContinue).Data) |
                ForEach-Object { [string]$_ } | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' })
            $saida += @{ Status = [string]$d.Status; Ips = $ips; Textos = @([string]$d.FriendlyName, [string]$d.InstanceId, $cont) }
        }
    } catch { }
    return $saida
}

function Get-IpWsdDaImpressora {
    # IPv4 do aparelho WSD da impressora.
    #  Dispositivo presente (status OK): o IP dele.
    #  Ausente para o Windows (acontece com o aparelho ligado): o ultimo IP conhecido, SO se o MAC de quem responde
    #  nesse IP bater com o MAC que aparece no nome/identificador do dispositivo ou no nome da impressora.
    #  Sem confirmacao: ''.
    param([string]$NomeImpressora)
    $disp = @(Get-DispositivosWsd -NomeImpressora $NomeImpressora)
    foreach ($d in $disp) { if ($d.Status -eq 'OK' -and @($d.Ips).Count -gt 0) { return [string]@($d.Ips)[0] } }
    $cands = @(Get-CandidatosMac (@($NomeImpressora) + @($disp | ForEach-Object { $_.Textos })))
    if ($cands.Count -eq 0) { return '' }
    foreach ($ip in @($disp | ForEach-Object { $_.Ips } | Select-Object -Unique)) {
        $mac = Get-MacNoIp -Ip $ip
        if (Test-MacNosCandidatos -Mac $mac -Candidatos $cands) { return [string]$ip }
    }
    return ''
}

function Get-EnderecoDaPorta {
    # Endereco do equipamento por tras da porta. Devolve @{ Host; Motivo }.
    #  TCP/IP: o endereco da porta (pode ser nome; Get-DecisaoImpressora resolve).
    #  Canon MFNP / EpsonNet: IP guardado no registro; se o IP esta no mapa, confere o MAC de quem responde hoje
    #   (a porta acompanha o equipamento pelo MAC e o IP guardado pode estar velho).
    #  WSD: IP do dispositivo descoberto na rede, so se ele estiver presente agora.
    param([string]$NomeImpressora, [string]$PortaNome, [string]$Monitor, [string]$HostTcp = '', [string[]]$IpsDoMapa = @())
    $r = @{ Host = ''; Motivo = '' }
    if ($Monitor -eq 'TCPMON.DLL' -or $Monitor -eq 'Standard TCP/IP Port') { $r.Host = $HostTcp; return $r }
    if ($MONITORES_FABRICANTE -notcontains $Monitor) { return $r }
    if ($Monitor -eq 'WSD Port Monitor') {
        $ip = Get-IpWsdDaImpressora -NomeImpressora $NomeImpressora
        if ($ip) { $r.Host = $ip } else { $r.Motivo = 'dispositivo WSD fora da rede agora (ip nao confirmado)' }
        return $r
    }
    $reg = Get-RegistroPorta -Monitor $Monitor -PortaNome $PortaNome
    $ip = ''; $mac = ''
    if ($reg) {
        if ($Monitor -eq 'Canon MFNP Port') { $ip = ConvertFrom-EnderecoMfnp $reg.TargetAddress; $mac = [string]$reg.TargetMAC }
        else { $ip = [string]$reg.IpAddress; $mac = [string]$reg.MacAddress }
    }
    $doNome = $false
    if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -and $Monitor -eq 'EpsonNet Print Port' -and $PortaNome -match '^(\d{1,3}(\.\d{1,3}){3}):') {
        # EpsonNet sem IP no registro, porta nomeada 'IP:MODELO' (ex.: '192.86.221.8:WF-C5790 SERIES')
        $ip = $Matches[1]; $doNome = $true
    }
    if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $r.Motivo = 'ip da porta nao encontrado'; return $r }
    if ($doNome -and $IpsDoMapa -contains $ip -and -not (Get-MacNoIp -Ip $ip)) {
        # IP so do nome da porta (sem MAC para conferir): exige o equipamento respondendo agora
        $r.Motivo = "equipamento nao respondeu em $ip; ip da porta nao confirmado"; return $r
    }
    if ($IpsDoMapa -contains $ip -and ($mac -replace '[^0-9A-Fa-f]', '').Length -eq 12) {
        $atual = Get-MacNoIp -Ip $ip
        if (-not $atual) { $r.Motivo = "equipamento nao respondeu em $ip; ip da porta nao confirmado"; return $r }
        if (-not (Test-MacIgual $atual $mac)) { $r.Motivo = "ip $ip guardado na porta agora e de outro equipamento"; return $r }
    }
    $r.Host = $ip
    return $r
}

# --- HP Universal Printing PCL 6 colorido ------------------------------------------------------------
# Numa porta do PRINTSRV o HP Universal nao consegue perguntar ao equipamento o que ele e (autoconfiguracao)
# e o trata como monocromatico: tudo sai preto e branco (PJL GRAYSCALE=BLACKONLY). Para as impressoras com
# 'cor' na 6a coluna do mapa, grava nos dados do driver que o equipamento e colorido (o mesmo que a
# autoconfiguracao grava quando a impressora e instalada direto no IP). Testado em 15/12/2026 (HP E57540, .114).
$DRIVER_HP_UPD = 'HP Universal Printing'
$CHAVE_DADOS_DRIVER = 'PrinterDriverData'

function Get-FilasColoridas {
    param([hashtable]$Mapa)
    return @(foreach ($ip in $Mapa.Keys) { if ($Mapa[$ip].Cor) { @{ Ip = [string]$ip; Fila = [string]$Mapa[$ip].Fila } } })
}

function Test-PrecisaCorHpUpd {
    # Driver HP Universal numa fila do PRINTSRV de impressora colorida (normal, -driver ou -frente-verso)
    # ou na porta de contingencia direta dela.
    param([string]$Driver, [string]$Porta, [array]$Coloridas)
    if (-not $Driver -or -not $Driver.StartsWith($DRIVER_HP_UPD, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    foreach ($c in @($Coloridas)) {
        if (-not $c.Fila) { continue }
        $f = [regex]::Escape([string]$c.Fila)
        if ($Porta -match ('^https?://[^/]+/printers/' + $f + '(-driver|-frente-verso)?$')) { return $true }
        if ($c.Ip -and $Porta -ieq ($PORTA_CONTINGENCIA + $c.Ip)) { return $true }
    }
    return $false
}

function Initialize-SpoolDados {
    if ('PrintsrvSpoolDados' -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class PrintsrvSpoolDados {
    [StructLayout(LayoutKind.Sequential)]
    struct PRINTER_DEFAULTS { public IntPtr pDatatype; public IntPtr pDevMode; public int DesiredAccess; }
    [DllImport("winspool.drv", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool OpenPrinter(string nome, out IntPtr h, ref PRINTER_DEFAULTS d);
    [DllImport("winspool.drv", SetLastError = true)]
    static extern bool ClosePrinter(IntPtr h);
    [DllImport("winspool.drv", CharSet = CharSet.Unicode)]
    static extern int GetPrinterDataEx(IntPtr h, string chave, string valor, out int tipo, byte[] dados, int tamanho, out int preciso);
    [DllImport("winspool.drv", CharSet = CharSet.Unicode)]
    static extern int SetPrinterDataEx(IntPtr h, string chave, string valor, int tipo, byte[] dados, int tamanho);
    static IntPtr Abrir(string nome, int acesso) {
        PRINTER_DEFAULTS d = new PRINTER_DEFAULTS(); d.DesiredAccess = acesso;
        IntPtr h;
        if (!OpenPrinter(nome, out h, ref d)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        return h;
    }
    public static byte[] Ler(string nome, string chave, string valor) {
        IntPtr h = Abrir(nome, 0x8);
        try {
            int tipo, preciso;
            byte[] dados = new byte[256];
            int r = GetPrinterDataEx(h, chave, valor, out tipo, dados, dados.Length, out preciso);
            if (r == 234) { dados = new byte[preciso]; r = GetPrinterDataEx(h, chave, valor, out tipo, dados, dados.Length, out preciso); }
            if (r == 2) return null;
            if (r != 0) throw new System.ComponentModel.Win32Exception(r);
            byte[] saida = new byte[preciso]; Array.Copy(dados, saida, preciso); return saida;
        } finally { ClosePrinter(h); }
    }
    public static void Gravar(string nome, string chave, string valor, int tipo, byte[] dados) {
        IntPtr h = Abrir(nome, 0x000F000C);
        try {
            int r = SetPrinterDataEx(h, chave, valor, tipo, dados, dados.Length);
            if (r != 0) throw new System.ComponentModel.Win32Exception(r);
        } finally { ClosePrinter(h); }
    }
}
"@
}

function Get-DadoDoDriver {
    # Bytes do valor em PrinterDriverData da impressora (pelo spooler); $null se nao existe.
    param([string]$Nome, [string]$Valor)
    Initialize-SpoolDados
    return ,([PrintsrvSpoolDados]::Ler($Nome, $CHAVE_DADOS_DRIVER, $Valor))
}

function Set-DadoDoDriver {
    # Grava pelo spooler (SetPrinterDataEx): vale sem reiniciar o spooler. Tipo 3 = REG_BINARY, 4 = REG_DWORD.
    param([string]$Nome, [string]$Valor, [int]$Tipo, [byte[]]$Dados)
    Initialize-SpoolDados
    [PrintsrvSpoolDados]::Gravar($Nome, $CHAVE_DADOS_DRIVER, $Valor, $Tipo, $Dados)
}

function Invoke-GarantirCorHpUpd {
    # Marca como colorido o HP Universal das impressoras que precisam (Test-PrecisaCorHpUpd) e ainda nao estao.
    # Devolve @{ Corrigidas = nomes; Erros = 'nome: erro' }. Nao mexe em mais nada da impressora.
    param([hashtable]$Mapa, [array]$Impressoras)
    $r = @{ Corrigidas = @(); Erros = @() }
    $coloridas = @(Get-FilasColoridas -Mapa $Mapa)
    if ($coloridas.Count -eq 0) { return $r }
    $um = [byte[]](1, 0, 0, 0)
    foreach ($p in @($Impressoras)) {
        if (-not $p -or -not (Test-PrecisaCorHpUpd -Driver ([string]$p.DriverName) -Porta ([string]$p.PortName) -Coloridas $coloridas)) { continue }
        $nome = [string]$p.Name
        try {
            $falta = $false
            foreach ($v in 'MystIsColorDevice', 'MystBIDIIsColorDevice', 'printColor') {
                $atual = Get-DadoDoDriver -Nome $nome -Valor $v
                if (-not $atual -or $atual.Length -lt 1 -or $atual[0] -ne 1) { $falta = $true }
            }
            if (-not $falta) { continue }
            Set-DadoDoDriver -Nome $nome -Valor 'MystIsColorDevice' -Tipo 4 -Dados $um
            Set-DadoDoDriver -Nome $nome -Valor 'MystBIDIIsColorDevice' -Tipo 4 -Dados $um
            Set-DadoDoDriver -Nome $nome -Valor 'printColor' -Tipo 3 -Dados ([byte[]](1))
            $r.Corrigidas += $nome
        } catch {
            $r.Erros += "${nome}: $_"
        }
    }
    return $r
}

Export-ModuleMember -Function Import-PrintsrvMapa, Get-DecisaoImpressora, Resolve-HostIPv4, Merge-Backup, Test-PodeMexer, Get-NomeDoDevice, Test-DeviceEhImpressora, Format-LinhaRelatorio, Invoke-RecriarImpressora, Invoke-TrocaComVolta, Get-CaminhoWindowsUsuario, Get-SidsComPadrao, Set-PadraoDosSids, Get-QtdTrabalhos, Get-QtdTrabalhosNoPc, Test-TrabalhoNoPc, Test-PortaPodeSerGerenciada, Invoke-DesfazerImpressora, Get-PassoContingencia, Read-EstadoContingencia, Save-EstadoContingencia, Test-PortaTcp, Test-PodeTentarDeNovo, Test-DeveAvisarSemCaptura, Write-LogRotativo, Test-BackupDesfazivel, Test-RestamNoPrintsrv, Get-ImpressorasARecuperar, Invoke-RecuperarDoBackup, Read-BackupPrintsrv, Get-HostPortaDaUrl, Wait-FilaVazia, Get-MotivoAdiarTrocar, Read-EstadoTrocar, Save-EstadoTrocar, Get-AclResumo, Test-AclEndurecida, Test-ImpressoraFax, ConvertFrom-EnderecoMfnp, Test-MacIgual, Get-RegistroPorta, Get-MacNoIp, Get-IpWsdDaImpressora, Get-EnderecoDaPorta, Get-CandidatosMac, Test-MacNosCandidatos, Get-DispositivosWsd, Test-PortaIppModerna, Get-UrlIppModerno, Get-PortaLogica, Test-IppModernoDisponivel, Test-DeveAtualizarParaModerno, Test-ImpressoraComoAlvo, Invoke-AtualizarParaModerno, Get-PortaIppModernaDaUrl, Get-ImpressoraOrfaDaFila, Invoke-AdotarOrfa, Get-OrfasDuplicadas, Remove-ImpressoraConfirmada, Get-DriverOriginal, Invoke-ParaDriver, Get-AlvosContingencia, Get-PlanoSetor, Get-FilasColoridas, Test-PrecisaCorHpUpd, Get-DadoDoDriver, Set-DadoDoDriver, Invoke-GarantirCorHpUpd -Variable PRINTSRV_BASE, MONITORES_FABRICANTE, PORTA_CONTINGENCIA
