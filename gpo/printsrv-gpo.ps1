# Aponta as impressoras locais do PC para a fila do PRINTSRV, mantendo o nome.
# Modos: Inventario (so relata), Trocar (recria no PRINTSRV, com backup), Desfazer (volta ao estado do backup).
# Roda como SYSTEM/administrador. ASCII apenas (PowerShell 5.1 le BOM-less como ANSI).
param(
    [Parameter(Mandatory)][ValidateSet('Inventario', 'Trocar', 'Desfazer')][string]$Modo,
    [string]$Relatorio = '',
    [string]$SomenteNomes = '*',
    [string]$Pasta = 'C:\ProgramData\PrintsrvGpo',
    # so para teste: o Trocar so roda se este host responder na 631
    [string]$HostPrintsrv = '192.86.221.216'
)

$ErrorActionPreference = 'Stop'
$FONTE = 'PrintsrvGpo'
$TAREFA = 'PrintsrvGpo-Contingencia'
$LogArq = Join-Path $Pasta 'log.txt'
$SIDS_ADMIN = 'S-1-5-18', 'S-1-5-32-544'
# ate a pasta ser conferida, o log fica em memoria (como SYSTEM, nunca escrever numa pasta que um usuario controla)
$script:LogPronto = $false
$script:LogMemoria = @()

function Write-Log {
    param([string]$Msg)
    $linha = "{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Modo, $Msg
    if (-not $script:LogPronto) { $script:LogMemoria += $linha; return }
    try {
        if ((Test-Path -LiteralPath $LogArq) -and (Get-Item -LiteralPath $LogArq).Length -gt 1MB) {
            Move-Item -LiteralPath $LogArq -Destination (Join-Path $Pasta 'log.old.txt') -Force
        }
        Add-Content -LiteralPath $LogArq -Value $linha
    } catch { }
}

function Enable-Log {
    $script:LogPronto = $true
    if ($script:LogMemoria.Count -gt 0) {
        try { Add-Content -LiteralPath $LogArq -Value $script:LogMemoria } catch { }
        $script:LogMemoria = @()
    }
}

function Write-Evento {
    param([int]$Id, [string]$Msg, [string]$Tipo = 'Information')
    Write-Log "evento $Id : $Msg"
    try { Write-EventLog -LogName Application -Source $FONTE -EventId $Id -EntryType $Tipo -Message $Msg } catch { Write-Log "falha ao gravar evento: $_" }
}

function Test-PastaConfiavel {
    # Pasta que so SYSTEM/Administradores controlam: dono SYSTEM ou Administradores, heranca desligada,
    # so regras Allow desses dois, e nao e link/juncao. (Versao curta de Test-AclEndurecida, usada antes do modulo carregar.)
    param([string]$Caminho)
    try {
        $it = Get-Item -LiteralPath $Caminho -Force -ErrorAction Stop
        if ($it.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $false }
        $sidT = [System.Security.Principal.SecurityIdentifier]
        $acl = Get-Acl -LiteralPath $Caminho
        if ($SIDS_ADMIN -notcontains $acl.GetOwner($sidT).Value) { return $false }
        if (-not $acl.AreAccessRulesProtected) { return $false }
        foreach ($r in $acl.GetAccessRules($true, $true, $sidT)) {
            if ([string]$r.AccessControlType -ne 'Allow' -or $SIDS_ADMIN -notcontains $r.IdentityReference.Value) { return $false }
        }
        return $true
    } catch { return $false }
}

# exclusao mutua entre execucoes (GPO e contingencia nao mexem nas impressoras ao mesmo tempo)
$tem = $false
try {
    $mutex = New-Object System.Threading.Mutex($false, 'Global\PrintsrvGpo')
    # A GPO dispara Inventario e Trocar juntos: a troca espera o inventario (segundos) em vez de perder a hora.
    $esperaMs = if ($Modo -eq 'Inventario') { 2000 } else { 600000 }
    try { $tem = $mutex.WaitOne($esperaMs) } catch [System.Threading.AbandonedMutexException] { $tem = $true }
} catch {
    # ex.: administrador rodando enquanto o SYSTEM segura o mutex (UnauthorizedAccess)
    if (Test-PastaConfiavel $Pasta) { $script:LogPronto = $true; Write-Log "mutex Global\PrintsrvGpo inacessivel ($_); outra execucao em andamento" }
    exit 0
}
if (-not $tem) {
    if (Test-PastaConfiavel $Pasta) { $script:LogPronto = $true; Write-Log 'outra execucao em andamento' }
    exit 0
}
try {
try {
    if (-not [System.Diagnostics.EventLog]::SourceExists($FONTE)) {
        New-EventLog -LogName Application -Source $FONTE
    }
} catch { Write-Log "nao foi possivel criar a origem de eventos: $_" }

$elevado = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# --- modulo: da origem (NETLOGON); a copia local so se a origem faltar e a pasta for confiavel -------
$origem = $PSScriptRoot
$moduloLocal = Join-Path $Pasta 'PrintsrvGpo.psm1'
$mapaLocal = Join-Path $Pasta 'mapa.csv'
$moduloFonte = Join-Path $origem 'PrintsrvGpo.psm1'
try {
    if (Test-Path -LiteralPath $moduloFonte) {
        Import-Module $moduloFonte -Force
    } elseif ($elevado -and -not (Test-PastaConfiavel $Pasta)) {
        Write-Evento 290 "modulo ausente em $origem e a pasta $Pasta nao e confiavel (ACL); nada a fazer." 'Error'
        exit 1
    } elseif (Test-Path -LiteralPath $moduloLocal) {
        Import-Module $moduloLocal -Force
    } else {
        Write-Evento 290 "modulo ausente em $origem e em $Pasta; nada a fazer." 'Error'
        exit 1
    }
} catch {
    Write-Evento 290 "falha ao carregar o modulo: $_" 'Error'
    exit 1
}

# --- pasta local protegida (so SYSTEM e Administradores) --------------------------------------------
function Initialize-PastaSegura {
    # Devolve 'ok' (ja estava protegida) ou 'nova' (criada agora: nenhuma copia local e confiavel). Lanca erro se nao conseguir.
    # Pasta existente sem a ACL protegida (criada por usuario, ou por versao antiga): e renomeada para
    # '<pasta>.nao-confiavel-<data>' (nunca apagada nem percorrida: pode ter links) e uma nova e criada.
    $velha = ''
    if (Test-Path -LiteralPath $Pasta) {
        $it = Get-Item -LiteralPath $Pasta -Force
        $ehLink = [bool]($it.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
        if (-not $ehLink -and (Test-AclEndurecida (Get-AclResumo -Caminho $Pasta))) { return 'ok' }
        if ($ehLink) {
            cmd.exe /c rmdir "$Pasta" | Out-Null   # remove so o link, nunca o destino
        } else {
            $velha = $Pasta + '.nao-confiavel-' + (Get-Date -Format 'yyyyMMddHHmmss')
            Move-Item -LiteralPath $Pasta -Destination $velha
        }
        if (Test-Path -LiteralPath $Pasta) { throw "$Pasta nao pode ser substituida" }
    }
    # cria ja com a ACL protegida (sem janela em que a pasta herda a ACL do ProgramData)
    $ds = New-Object System.Security.AccessControl.DirectorySecurity
    $ds.SetAccessRuleProtection($true, $false)
    foreach ($sid in $SIDS_ADMIN) {
        $id = New-Object System.Security.Principal.SecurityIdentifier($sid)
        $ds.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($id, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
    }
    [System.IO.Directory]::CreateDirectory($Pasta, $ds) | Out-Null
    $null = & icacls.exe $Pasta /setowner '*S-1-5-32-544' /C /Q 2>&1
    if (-not (Test-AclEndurecida (Get-AclResumo -Caminho $Pasta))) { throw "a ACL de $Pasta nao ficou protegida" }
    if ($velha -ne '') {
        # dados do PC (backup/estados) so vem da pasta antiga se ela e os arquivos eram do SYSTEM/Administradores
        $sidT = [System.Security.Principal.SecurityIdentifier]
        if ($SIDS_ADMIN -contains (Get-Acl -LiteralPath $velha).GetOwner($sidT).Value) {
            foreach ($arq in 'backup.json', 'estado.json', 'trocar-estado.json') {
                $f = Join-Path $velha $arq
                if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
                $fi = Get-Item -LiteralPath $f -Force
                if (($fi.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -or ($SIDS_ADMIN -notcontains (Get-Acl -LiteralPath $f).GetOwner($sidT).Value)) { continue }
                [System.IO.File]::WriteAllBytes((Join-Path $Pasta $arq), [System.IO.File]::ReadAllBytes($f))
            }
        }
        Write-Evento 290 "a pasta $Pasta nao tinha a ACL protegida; foi renomeada para $velha e recriada (so SYSTEM e Administradores). Conferir e apagar $velha (o log antigo pode ter nomes de documentos e usuarios)." 'Warning'
    }
    return 'nova'
}

$pastaEstado = 'ok'
if ($elevado) {
    try { $pastaEstado = Initialize-PastaSegura }
    catch { Write-Evento 290 "nao foi possivel proteger $Pasta : $_" 'Error'; exit 1 }
} else {
    try { if (-not (Test-Path -LiteralPath $Pasta)) { New-Item -ItemType Directory -Path $Pasta -Force | Out-Null } }
    catch { Write-Error "nao foi possivel criar $Pasta : $_"; exit 1 }
    Write-Log "aviso: execucao sem privilegio de administrador; a ACL de $Pasta nao foi protegida (so para teste)"
}
Enable-Log

# --- copias locais (usadas pela tarefa de contingencia) -------------------------------------------
$copiaFalhou = $false
foreach ($arq in 'PrintsrvGpo.psm1', 'printsrv-contingencia.ps1', 'mapa.csv') {
    $src = Join-Path $origem $arq
    $dst = Join-Path $Pasta $arq
    if ($origem -ieq $Pasta) { continue }
    if (-not (Test-Path -LiteralPath $src)) { Write-Log "aviso: $arq nao existe em $origem"; $copiaFalhou = $true; continue }
    try { Copy-Item -LiteralPath $src -Destination $dst -Force }
    catch { Write-Log "aviso: copia de $arq falhou ($_); usa a copia local, se houver"; $copiaFalhou = $true }
}
if ($copiaFalhou -and $pastaEstado -eq 'nova') {
    Write-Evento 290 "$Pasta foi recriada e a copia dos arquivos de $origem falhou; nada a fazer nesta execucao." 'Error'
    exit 1
}

$mapaFonte = Join-Path $origem 'mapa.csv'
$mapaArq = if (Test-Path -LiteralPath $mapaFonte) { $mapaFonte } else { $mapaLocal }
try {
    $mapa = Import-PrintsrvMapa -Caminho $mapaArq
} catch {
    Write-Evento 290 "falha ao carregar o mapa ${mapaArq}: $_" 'Error'
    exit 1
}

# --- funcoes do script -------------------------------------------------------------------------
$BackupArq = Join-Path $Pasta 'backup.json'

function Save-Backup {
    param($Lista)
    $json = ConvertTo-Json -InputObject @($Lista) -Depth 4
    $tmp = "$BackupArq.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $BackupArq -Force
}

function Read-BackupOuSai {
    try { return @(Read-BackupPrintsrv -Caminho $BackupArq) }
    catch { Write-Evento 290 "backup.json ilegivel em ${BackupArq}: $_" 'Error'; exit 1 }
}

function Invoke-Recuperacao {
    # Impressora do backup.json que sumiu (troca/contingencia interrompida, exclusao adiada do spooler):
    # recria com o driver e a porta originais. Leitura falha ou vazia: nao recupera nada.
    try { $bk = @(Read-BackupPrintsrv -Caminho $BackupArq) } catch { Write-Log "aviso: recuperacao pulada, backup.json ilegivel: $_"; return }
    if ($bk.Count -eq 0) { return }
    try { $nomes = @(Get-Printer -ErrorAction Stop | ForEach-Object { $_.Name }) } catch { Write-Log "aviso: recuperacao pulada, Get-Printer falhou: $_"; return }
    foreach ($b in @(Get-ImpressorasARecuperar -Backup $bk -Existentes $nomes -Filtro $SomenteNomes)) {
        # O Windows pode ter criado a impressora com o nome da fila (IPP moderno, no PRINTSRV): ela vira esta.
        if ($b.Fila) {
            $adotada = $false
            try { $adotada = Invoke-AdotarOrfa -Nome ([string]$b.Nome) -Url ($PRINTSRV_BASE + [string]$b.Fila) } catch { }
            if ($adotada) { Write-Evento 290 "$($b.Nome) recuperada: a impressora '$($b.Fila)' (IPP moderno no PRINTSRV) foi renomeada para o nome antigo." 'Warning'; continue }
        }
        $ok = $false
        try { $ok = Invoke-RecuperarDoBackup -Entrada $b } catch { Write-Log "erro ao recuperar $($b.Nome): $_" }
        if ($ok) { Write-Evento 290 "$($b.Nome) recriada a partir do backup (driver '$($b.Driver)', porta '$($b.Porta)'): a impressora tinha sumido." 'Warning' }
        else { Write-Evento 290 "$($b.Nome) : IMPRESSORA AUSENTE e a recriacao a partir do backup falhou (driver '$($b.Driver)', porta '$($b.Porta)', ip $($b.Ip)); nova tentativa na proxima execucao." 'Error' }
    }
}

if ($Modo -ne 'Inventario') { Invoke-Recuperacao }

# --- leitura das impressoras e decisao ---------------------------------------------------------
$agora = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
$itens = @()
try {
    $impressoras = @(Get-Printer -ErrorAction Stop | Where-Object { $_.Type -eq 'Local' -and $_.Name -like $SomenteNomes })
} catch {
    Write-Evento 290 "falha ao listar impressoras: $_" 'Error'
    exit 1
}
$ipsDoMapa = @($mapa.Keys)
$ippModerno = Test-IppModernoDisponivel
foreach ($p in $impressoras) {
    $monitor = ''; $hostPorta = ''; $motivoEndereco = ''; $portaUrl = $p.PortName; $moderno = $false; $tipoPorta = ''
    try {
        $porta = Get-PrinterPort -Name $p.PortName -ErrorAction Stop
        $monitor = [string]$porta.PortMonitor; $tipoPorta = $monitor
        # IPP moderno (Add-Printer -IppURL): porta WSD-... com a URL no dispositivo; tratada como a porta de internet antiga.
        $log = Get-PortaLogica -PortaNome $p.PortName -Monitor $monitor
        if ($log.Moderno) {
            $monitor = $log.Monitor; $portaUrl = $log.Porta; $moderno = $true; $tipoPorta = 'IPP moderno'
        } else {
            # TCP/IP: endereco da porta. Canon MFNP / EpsonNet / WSD: IP do registro ou do dispositivo, confirmado.
            $end = Get-EnderecoDaPorta -NomeImpressora $p.Name -PortaNome $p.PortName -Monitor $monitor `
                -HostTcp ([string]$porta.PrinterHostAddress) -IpsDoMapa $ipsDoMapa
            $hostPorta = [string]$end.Host; $motivoEndereco = [string]$end.Motivo
        }
    } catch { if (Test-PortaPodeSerGerenciada $p.PortName) { Write-Log "aviso: porta de $($p.Name) ilegivel: $_" } }
    $dec = Get-DecisaoImpressora -Nome $p.Name -Driver $p.DriverName -Porta $portaUrl -Monitor $monitor -HostPorta $hostPorta `
        -MotivoEndereco $motivoEndereco -Mapa $mapa
    $itens += [pscustomobject]@{ Printer = $p; Monitor = $tipoPorta; Decisao = $dec; Acao = $dec.Acao; PortaUrl = $portaUrl; Moderno = $moderno }
}

function Write-Relatorio {
    if ($Relatorio -eq '') { return }
    try {
        $linhas = @('data;computador;impressora;driver;porta;tipo_porta;ip;fila;acao;motivo')
        foreach ($i in $itens) {
            $linhas += Format-LinhaRelatorio -Data $agora -Computador $env:COMPUTERNAME -Impressora $i.Printer.Name `
                -Driver $i.Printer.DriverName -Porta $i.Printer.PortName -TipoPorta $i.Monitor `
                -Ip $i.Decisao.Ip -Fila $i.Decisao.Fila -Acao $i.Acao -Motivo $i.Decisao.Motivo
        }
        $dest = Join-Path $Relatorio "$($env:COMPUTERNAME).csv"
        [System.IO.File]::WriteAllLines($dest, $linhas, (New-Object System.Text.UTF8Encoding($true)))
    } catch { Write-Log "aviso: relatorio nao gravado: $_" }
}

# --- modos -------------------------------------------------------------------------------------
if ($Modo -eq 'Inventario') {
    $porAcao = $itens | Group-Object { $_.Decisao.Acao }
    $resumo = @("impressoras locais: $($itens.Count)")
    foreach ($g in $porAcao) { $resumo += "$($g.Name): $($g.Count)" }
    $motivos = $itens | Where-Object { $_.Decisao.Acao -eq 'ignorar' } | Group-Object { $_.Decisao.Motivo }
    foreach ($m in $motivos) { $resumo += "  ignorar ($($m.Name)): $($m.Count)" }
    Write-Relatorio
    Write-Evento 100 ($resumo -join [Environment]::NewLine)
    exit 0
}

if ($Modo -eq 'Trocar') {
    $backup = @(Read-BackupOuSai)
    # trocar: TCP/IP original; para-driver: no PRINTSRV pelo IPP e o mapa pede driver original; para-ipp: o contrario
    $aTrocar = @($itens | Where-Object { @('trocar', 'para-driver', 'para-ipp') -contains $_.Decisao.Acao })
    # PRINTSRV fora ou contingencia ativa: nao troca nada (a troca falharia e seria revertida a cada hora)
    $estadoCont = Read-EstadoContingencia -Caminho (Join-Path $Pasta 'estado.json')
    $responde = Test-PortaTcp -Servidor $HostPrintsrv -Porta 631 -TimeoutMs 3000
    $motivoAdiar = Get-MotivoAdiarTrocar -PrintsrvResponde $responde -ModoContingencia $estadoCont.Modo
    if ($motivoAdiar -ne '') {
        foreach ($i in $aTrocar) { $i.Acao = 'adiado'; $i.Decisao.Motivo = $motivoAdiar }
        if ($aTrocar.Count -gt 0) { Write-Evento 201 "${motivoAdiar} ($HostPrintsrv`:631); troca adiada ($($aTrocar.Count) impressora(s))." }
        else { Write-Log "$motivoAdiar; nada a trocar" }
        $aTrocar = @()
    }
    $TrocarEstadoArq = Join-Path $Pasta 'trocar-estado.json'
    $contTrocar = Read-EstadoTrocar -Caminho $TrocarEstadoArq
    $agoraDt = Get-Date
    foreach ($i in $aTrocar) {
        $p = $i.Printer; $dec = $i.Decisao; $nome = $p.Name
        $c = if ($contTrocar.ContainsKey($nome)) { $contTrocar[$nome] } else { @{ Falhas = 0; Ultima = '' } }
        # troca revertida 3 vezes seguidas: so uma tentativa por dia
        if (-not (Test-PodeTentarDeNovo -Falhas $c.Falhas -Ultima $c.Ultima -Agora $agoraDt -Limite 3 -IntervaloMinutos 1440)) {
            $i.Acao = 'adiado'; $i.Decisao.Motivo = "$($c.Falhas) trocas falharam; nova tentativa 24 h apos $($c.Ultima)"
            Write-Log "$nome adiada: $($i.Decisao.Motivo)"
            continue
        }
        $falhou = $false
        try {
            $qtd = Get-QtdTrabalhos $nome
            if (-not (Test-PodeMexer -Trabalhos $qtd)) {
                $i.Acao = 'adiado'
                $i.Decisao.Motivo = if ($qtd -lt 0) { 'fila ilegivel' } else { 'fila com trabalhos' }
                Write-Evento 201 "$nome adiada: $($i.Decisao.Motivo)."
                continue
            }
            $modoDriver = ($dec.Modo -eq 'driver')
            $drvOrig = ''
            if ($modoDriver) {
                # driver do fabricante: o do backup, o atual (TCP/IP original) ou um dos aceitos pelo mapa, se instalado
                $instalados = @(Get-PrinterDriver -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Name })
                $aceitos = @($mapa[$dec.Ip].Drivers)
                $drvOrig = Get-DriverOriginal -Nome $nome -DriverAtual $p.DriverName -Backup $backup -Aceitos $aceitos -Instalados $instalados
                if ($drvOrig -eq '') {
                    $i.Acao = 'sem-driver-original'
                    $i.Decisao.Motivo = 'nenhum driver do fabricante instalado (' + ($aceitos -join ' | ') + ')'
                    Write-Log "$nome mantida: $($i.Decisao.Motivo)"
                    continue
                }
            } elseif (-not (Get-PrinterDriver -Name 'Microsoft IPP Class Driver' -ErrorAction SilentlyContinue)) {
                Add-PrinterDriver -Name 'Microsoft IPP Class Driver' -ErrorAction Stop
            }
            if ($dec.Acao -eq 'trocar') {
                # so o estado original (TCP/IP do fabricante) entra no backup
                $novo = @{ Nome = $nome; Driver = $p.DriverName; Porta = $p.PortName; Ip = $dec.Ip; Fila = $dec.Fila; Data = $agora }
                $backup = @(Merge-Backup -Atual $backup -Novo $novo)
                Save-Backup $backup
            }
            # backup gravado em disco: so agora mexe na impressora
            $sids = @(Get-SidsComPadrao $nome)
            if ($modoDriver) {
                $destino = $dec.UrlDriver
                if ($dec.Acao -eq 'trocar') {
                    # volta = como estava; reserva = porta TCP/IP pelo IP (a porta WSD/fabricante nao volta depois de removida)
                    $volta = @{ Tipo = 'porta'; Driver = $p.DriverName; Porta = $p.PortName; Ip = $dec.Ip }
                    $reserva = @{ Tipo = 'porta'; Driver = $drvOrig; Porta = $dec.Ip; Ip = $dec.Ip }
                } else {
                    $volta = @{ Tipo = 'ipp'; Url = $i.PortaUrl; Moderno = [bool]$i.Moderno }
                    $b0 = $backup | Where-Object { [string]$_.Nome -ieq $nome -and [string]$_.Driver -ne '' -and [string]$_.Porta -ne '' } | Select-Object -First 1
                    $reserva = if ($b0) { @{ Tipo = 'porta'; Driver = [string]$b0.Driver; Porta = [string]$b0.Porta; Ip = [string]$b0.Ip } } else { $null }
                }
                $res = Invoke-ParaDriver -Nome $nome -Url $destino -Driver $drvOrig -Volta $volta -Reserva $reserva
                if ($res -eq 'reserva') { $res = 'revertido' }
            } elseif ($dec.Acao -eq 'para-ipp') {
                # mapa voltou para ipp: da fila -driver para a fila normal (ou a frente e verso), driver IPP Class
                $destino = $dec.UrlPrintsrv
                if (-not (Get-PrinterDriver -Name 'Microsoft IPP Class Driver' -ErrorAction SilentlyContinue)) { Add-PrinterDriver -Name 'Microsoft IPP Class Driver' -ErrorAction Stop }
                $res = Invoke-TrocaComVolta -Nome $nome -EsperaSegundos 45 -Alvo @{ Tipo = 'ipp'; Url = $destino; Moderno = $ippModerno } `
                    -Volta @{ Tipo = 'driver'; Url = $i.PortaUrl; Driver = $p.DriverName }
            } else {
                $destino = $dec.UrlPrintsrv
                $res = Invoke-RecriarImpressora -Nome $nome -Url $dec.UrlPrintsrv -DriverAntigo $p.DriverName -PortaAntiga $p.PortName -IpAntigo $dec.Ip
            }
            if ($res -eq 'ok') {
                Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
                $i.Acao = 'trocado'
                if ($modoDriver) {
                    $duplex = if ($dec.FrenteVerso) { 'TwoSidedLongEdge' } else { 'OneSided' }
                    try { Set-PrintConfiguration -PrinterName $nome -DuplexingMode $duplex -ErrorAction Stop } catch { Write-Log "aviso: frente e verso de $nome nao ajustado ($duplex): $_" }
                    Write-Evento 203 "$nome trocada para driver original ($drvOrig) em $destino (era $($p.DriverName) em $($p.PortName))."
                } else {
                    Write-Evento 200 "$nome trocada para $destino (era $($p.DriverName) em $($p.PortName))."
                }
            } elseif ($res -eq 'mantido') {
                $i.Acao = 'adiado'; $i.Decisao.Motivo = 'remocao nao confirmada'
                Write-Evento 201 "$nome adiada: o Windows nao conseguiu remover a impressora (provavel fila com trabalhos); nada foi criado e ela continua como estava."
            } elseif ($res -eq 'revertido') {
                Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
                $i.Acao = 'falha'; $falhou = $true
                Write-Evento 290 "${nome}: a recriacao em $destino falhou; a impressora foi recriada como estava ($($p.DriverName) em $($p.PortName))." 'Error'
            } else {
                $i.Acao = 'ausente'; $falhou = $true
                Write-Evento 290 "${nome}: IMPRESSORA AUSENTE. A recriacao no PRINTSRV e a volta ao estado antigo falharam. A proxima execucao tenta recriar a partir de $BackupArq (driver '$($p.DriverName)', porta '$($p.PortName)')." 'Error'
            }
            if ($res -eq 'ok') { $null = $contTrocar.Remove($nome) }
        } catch {
            $i.Acao = 'falha'; $falhou = $true
            Write-Evento 290 "${nome} : erro na troca: $_ (conferir se a impressora existe; backup em $BackupArq)" 'Error'
        }
        if ($falhou) { $contTrocar[$nome] = @{ Falhas = [int]$c.Falhas + 1; Ultima = $agoraDt.ToString('yyyy-MM-dd HH:mm:ss') } }
    }
    # Ja no PRINTSRV pela porta de internet antiga (so Orientacao nas Propriedades): recria pelo IPP moderno,
    # que traz as opcoes do equipamento (frente e verso, cor, bandeja, qualidade). So com o PRINTSRV respondendo.
    if ($motivoAdiar -eq '') {
        foreach ($i in @($itens | Where-Object { Test-DeveAtualizarParaModerno -Acao $_.Decisao.Acao -Moderno $_.Moderno -Disponivel $ippModerno })) {
            $nome = $i.Printer.Name; $chave = 'moderno:' + $nome
            $c = if ($contTrocar.ContainsKey($chave)) { $contTrocar[$chave] } else { @{ Falhas = 0; Ultima = '' } }
            if (-not (Test-PodeTentarDeNovo -Falhas $c.Falhas -Ultima $c.Ultima -Agora $agoraDt -Limite 3 -IntervaloMinutos 1440)) {
                Write-Log "$nome : atualizacao para IPP moderno adiada ($($c.Falhas) falhas; ultima $($c.Ultima))"
                continue
            }
            $falhou = $false
            try {
                $qtd = Get-QtdTrabalhosNoPc $nome
                if (-not (Test-PodeMexer -Trabalhos $qtd)) { Write-Log "$nome : atualizacao para IPP moderno adiada (trabalhos no PC)"; continue }
                $sids = @(Get-SidsComPadrao $nome)
                $res = Invoke-AtualizarParaModerno -Nome $nome -Url $i.Decisao.UrlPrintsrv
                if ($res -eq 'ok') {
                    Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
                    $i.Acao = 'atualizado'; $i.Monitor = 'IPP moderno'
                    $null = $contTrocar.Remove($chave)
                    Write-Evento 202 "$nome recriada pelo IPP moderno em $($i.Decisao.UrlPrintsrv) (opcoes do equipamento no driver)."
                } elseif ($res -eq 'mantido') {
                    Write-Log "$nome : atualizacao para IPP moderno adiada (remocao nao confirmada)"
                } elseif ($res -eq 'revertido') {
                    Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
                    $falhou = $true
                    Write-Evento 290 "${nome}: a recriacao pelo IPP moderno falhou; voltou para a porta antiga $($i.Decisao.UrlPrintsrv) (continua no PRINTSRV)." 'Warning'
                } else {
                    $i.Acao = 'ausente'; $falhou = $true
                    Write-Evento 290 "${nome}: IMPRESSORA AUSENTE. A recriacao pelo IPP moderno e a volta para $($i.Decisao.UrlPrintsrv) falharam. A proxima execucao tenta recriar a partir de $BackupArq." 'Error'
                }
            } catch {
                $falhou = $true
                Write-Evento 290 "${nome} : erro na atualizacao para IPP moderno: $_" 'Error'
            }
            if ($falhou) { $contTrocar[$chave] = @{ Falhas = [int]$c.Falhas + 1; Ultima = $agoraDt.ToString('yyyy-MM-dd HH:mm:ss') } }
        }
    }
    # Copia com nome de fila (o Windows a criou numa troca) ao lado da impressora de sempre, na mesma porta:
    # remove a copia e passa o "padrao" dos usuarios para a de sempre.
    foreach ($d in @(Get-OrfasDuplicadas)) {
        try {
            if (-not (Test-PodeMexer -Trabalhos (Get-QtdTrabalhos $d.Orfa))) { continue }
            $sidsOrfa = @(Get-SidsComPadrao $d.Orfa)
            if (Remove-ImpressoraConfirmada -Nome $d.Orfa) {
                if ($sidsOrfa.Count) { Set-PadraoDosSids -Sids $sidsOrfa -Nome $d.Outra -Log { param($m) Write-Log $m } }
                Write-Evento 202 "$($d.Orfa) removida: era copia de '$($d.Outra)' (mesma fila do PRINTSRV, criada pelo Windows numa troca)."
            }
        } catch { Write-Log "aviso: copia $($d.Orfa) nao removida: $_" }
    }
    # HP Universal colorido (6a coluna 'cor' no mapa): pela porta do PRINTSRV o driver sairia preto e branco.
    try {
        $corHp = Invoke-GarantirCorHpUpd -Mapa $mapa -Impressoras @(Get-Printer -ErrorAction Stop)
        foreach ($n in $corHp.Corrigidas) { Write-Evento 204 "$n : driver HP Universal marcado como colorido (sem isso sai preto e branco pelo PRINTSRV)." }
        foreach ($e in $corHp.Erros) { Write-Evento 290 "HP Universal nao marcado como colorido: $e" 'Warning' }
    } catch { Write-Log "aviso: conferencia de cor do HP Universal nao feita: $_" }
    try { Save-EstadoTrocar -Caminho $TrocarEstadoArq -Contadores $contTrocar } catch { Write-Log "aviso: $TrocarEstadoArq nao gravado: $_" }
    Write-Relatorio
    try {
        if (-not (Get-ScheduledTask -TaskName $TAREFA -ErrorAction SilentlyContinue)) {
            $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $Pasta 'printsrv-contingencia.ps1') + '"'
            $acao = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
            # repeticao com duracao explicita: [TimeSpan]::MaxValue e recusado pelo Agendador em alguns builds
            $gatilho = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
            $cfg = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
            $princ = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            Register-ScheduledTask -TaskName $TAREFA -Action $acao -Trigger $gatilho -Principal $princ -Settings $cfg -ErrorAction Stop | Out-Null
            Write-Log "tarefa $TAREFA registrada"
        }
    } catch { Write-Log "aviso: tarefa $TAREFA nao registrada: $_" }
    if (@($itens | Where-Object { $_.Acao -eq 'falha' -or $_.Acao -eq 'ausente' }).Count -gt 0) { exit 1 }
    exit 0
}

# Desfazer
$backup = @(Read-BackupOuSai)
foreach ($b in $backup) {
    $nome = [string]$b.Nome
    if ($nome -notlike $SomenteNomes) { continue }
    $i = $itens | Where-Object { $_.Printer.Name -ieq $nome } | Select-Object -First 1
    if (-not $i) { Write-Log "$nome nao existe mais; nada a desfazer"; continue }
    if (@('ja-no-printsrv', 'ja-no-driver', 'para-driver', 'em-contingencia') -notcontains $i.Decisao.Acao) {
        Write-Log "$nome nao esta no PRINTSRV (acao $($i.Decisao.Acao)); mantida"
        continue
    }
    try {
        # porta IPP: o Windows lista tambem a fila remota (PRINTSRV ou equipamento); so os trabalhos no PC impedem
        $qtd = Get-QtdTrabalhosNoPc $nome
        if (-not (Test-PodeMexer -Trabalhos $qtd)) {
            $i.Acao = 'adiado'
            $i.Decisao.Motivo = if ($qtd -lt 0) { 'fila ilegivel' } else { 'trabalhos ainda no PC' }
            Write-Evento 201 "${nome} : desfazer adiado: $($i.Decisao.Motivo)."
            continue
        }
        $problema = Test-BackupDesfazivel -Entrada $b
        if ($problema -ne '') {
            $i.Acao = 'falha'
            Write-Evento 290 "${nome} : nao foi possivel desfazer ($problema); a impressora foi mantida." 'Error'
            continue
        }
        $sids = @(Get-SidsComPadrao $nome)
        # se o backup falhar, volta como estava: fila -driver com o driver original, porta direta da contingencia ou IPP
        $voltaDesf = $null
        if ($i.Decisao.Acao -eq 'ja-no-driver') { $voltaDesf = @{ Tipo = 'driver'; Url = $i.PortaUrl; Driver = [string]$i.Printer.DriverName } }
        elseif ($i.Decisao.Acao -eq 'em-contingencia' -and $i.Decisao.Modo -eq 'driver') {
            $voltaDesf = @{ Tipo = 'porta'; Driver = [string]$i.Printer.DriverName; Porta = [string]$i.Printer.PortName; Ip = $i.Decisao.Ip }
        }
        $res = Invoke-DesfazerImpressora -Nome $nome -Driver $b.Driver -Porta $b.Porta -Ip $b.Ip -UrlAtual $i.PortaUrl -Volta $voltaDesf
        if ($res -eq 'ok') {
            Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
            $i.Acao = 'desfeito'
            Write-Evento 300 "$nome voltou para $($b.Driver) em $($b.Porta)."
        } elseif ($res -eq 'mantido') {
            $i.Acao = 'adiado'; $i.Decisao.Motivo = 'remocao nao confirmada'
            Write-Evento 201 "${nome} : desfazer adiado: o Windows nao conseguiu remover a impressora (provavel fila com trabalhos); nada foi criado e ela continua como estava."
        } elseif ($res -eq 'revertido') {
            Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
            $i.Acao = 'falha'
            Write-Evento 290 "${nome} : desfazer falhou; a impressora foi recriada como estava ($($i.PortaUrl))." 'Error'
        } else {
            $i.Acao = 'ausente'
            Write-Evento 290 "${nome} : IMPRESSORA AUSENTE. Desfazer e a volta ao PRINTSRV falharam. A proxima execucao tenta recriar a partir de $BackupArq (driver '$($b.Driver)', porta '$($b.Porta)', ip $($b.Ip))." 'Error'
        }
    } catch {
        $i.Acao = 'falha'
        Write-Evento 290 "${nome} : erro ao desfazer: $_ (conferir se a impressora existe; backup em $BackupArq)" 'Error'
    }
}
Write-Relatorio
try {
    # le de novo TODAS as impressoras locais (sem o filtro -SomenteNomes) antes de decidir sobre a tarefa
    $acoesAgora = @()
    $locais = @(Get-Printer -ErrorAction Stop | Where-Object { $_.Type -eq 'Local' })
    # lista vazia: leitura nao confiavel (spooler parado?) -> mantem a tarefa
    if ($locais.Count -eq 0) { $acoesAgora += 'incerta'; Write-Log "aviso: nenhuma impressora local listada; tarefa de contingencia mantida" }
    foreach ($p in $locais) {
        $monitor = ''; $hostPorta = ''
        try {
            $pt = Get-PrinterPort -Name $p.PortName -ErrorAction Stop
            $monitor = [string]$pt.PortMonitor; $hostPorta = [string]$pt.PrinterHostAddress
            $log = Get-PortaLogica -PortaNome $p.PortName -Monitor $monitor
        } catch {
            if (Test-PortaPodeSerGerenciada $p.PortName) {
                Write-Log "aviso: porta de $($p.Name) ilegivel ($_); tarefa de contingencia mantida"
                $acoesAgora += 'incerta'
            }
            continue
        }
        $acoesAgora += (Get-DecisaoImpressora -Nome $p.Name -Porta $log.Porta -Monitor $log.Monitor -HostPorta $hostPorta -Mapa $mapa).Acao
    }
    if ((-not (Test-RestamNoPrintsrv -Acoes $acoesAgora)) -and (Get-ScheduledTask -TaskName $TAREFA -ErrorAction SilentlyContinue)) {
        Unregister-ScheduledTask -TaskName $TAREFA -Confirm:$false -ErrorAction Stop
        Write-Log "tarefa $TAREFA removida"
    }
} catch { Write-Log "aviso: tarefa $TAREFA nao removida: $_" }
if (@($itens | Where-Object { $_.Acao -eq 'falha' -or $_.Acao -eq 'ausente' }).Count -gt 0) { exit 1 }
exit 0
} finally {
    if ($tem) { try { $mutex.ReleaseMutex() } catch { } }
}
