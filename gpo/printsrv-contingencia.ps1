# Contingencia: se o PRINTSRV (CUPS) parar de responder, aponta as impressoras gerenciadas direto para a impressora
# (UrlDireta do mapa); quando ele volta, devolve para o PRINTSRV. Roda a cada 5 minutos como SYSTEM.
# ASCII apenas (PowerShell 5.1 le BOM-less como ANSI).
param(
    [string]$HostPrintsrv = '192.86.221.216',
    [int]$Porta = 631,
    [string]$SomenteNomes = '*',
    [string]$Pasta = 'C:\ProgramData\PrintsrvGpo'
)

$ErrorActionPreference = 'Stop'
$FONTE = 'PrintsrvGpo'
$LogArq = Join-Path $Pasta 'log.txt'
$EstadoArq = Join-Path $Pasta 'estado.json'
$BackupArq = Join-Path $Pasta 'backup.json'
$SIDS_ADMIN = 'S-1-5-18', 'S-1-5-32-544'

function Write-Log {
    param([string]$Msg)
    Write-LogRotativo -Arquivo $LogArq -Rotulo 'Contingencia' -Msg $Msg
}

function Write-Evento {
    param([int]$Id, [string]$Msg, [string]$Tipo = 'Information')
    Write-Log "evento $Id : $Msg"
    try { Write-EventLog -LogName Application -Source $FONTE -EventId $Id -EntryType $Tipo -Message $Msg } catch { Write-Log "falha ao gravar evento: $_" }
}

function Write-EventoSemLog {
    param([string]$Msg)
    try { Write-EventLog -LogName Application -Source $FONTE -EventId 290 -EntryType Error -Message $Msg } catch { }
}

function Test-PastaConfiavel {
    # Pasta que so SYSTEM/Administradores controlam: dono SYSTEM ou Administradores, heranca desligada,
    # so regras Allow desses dois, e nao e link/juncao. (Mesma regra de Test-AclEndurecida, antes de carregar o modulo.)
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

$elevado = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
# como SYSTEM/administrador, so le e escreve em pasta protegida (quem a protege e o printsrv-gpo.ps1)
$pastaOk = (-not $elevado) -or (Test-PastaConfiavel $Pasta)

# exclusao mutua entre execucoes (GPO e contingencia nao mexem nas impressoras ao mesmo tempo)
$tem = $false
try {
    $mutex = New-Object System.Threading.Mutex($false, 'Global\PrintsrvGpo')
    try { $tem = $mutex.WaitOne(2000) } catch [System.Threading.AbandonedMutexException] { $tem = $true }
} catch {
    if ($pastaOk) { try { Add-Content -LiteralPath $LogArq -Value ('{0} [Contingencia] mutex inacessivel; outra execucao em andamento' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) } catch { } }
    exit 0
}
if (-not $tem) {
    if ($pastaOk) { try { Add-Content -LiteralPath $LogArq -Value ('{0} [Contingencia] outra execucao em andamento' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) } catch { } }
    exit 0
}
try {
# --- pasta e modulo ------------------------------------------------------------------------------
if (-not $pastaOk) {
    Write-EventoSemLog "contingencia: a pasta $Pasta nao tem a ACL protegida (so SYSTEM e Administradores); modulo nao carregado. Rodar o printsrv-gpo.ps1 (Trocar) para recriar a pasta."
    exit 1
}
if (-not (Test-Path -LiteralPath $Pasta)) {
    try { New-Item -ItemType Directory -Path $Pasta -Force | Out-Null } catch { Write-Error "nao foi possivel criar $Pasta : $_"; exit 1 }
}
# prefere as copias locais (as que o printsrv-gpo.ps1 mantem); cai para a pasta do proprio script
function Resolve-Arquivo {
    param([string]$Nome)
    foreach ($d in $Pasta, $PSScriptRoot) {
        if ($d) {
            $c = Join-Path $d $Nome
            if (Test-Path -LiteralPath $c) { return $c }
        }
    }
    return $null
}
$moduloArq = Resolve-Arquivo 'PrintsrvGpo.psm1'
$mapaArq = Resolve-Arquivo 'mapa.csv'
if (-not $moduloArq -or -not $mapaArq) {
    Write-EventoSemLog "contingencia: modulo ou mapa ausente em $Pasta; nada a fazer."
    exit 1
}
if ($elevado) {
    foreach ($d in (Split-Path -Parent $moduloArq), (Split-Path -Parent $mapaArq)) {
        if (-not (Test-PastaConfiavel $d)) {
            Write-EventoSemLog "contingencia: $d nao tem a ACL protegida (so SYSTEM e Administradores); modulo/mapa recusado."
            exit 1
        }
    }
}
try {
    Import-Module $moduloArq -Force
    $mapa = Import-PrintsrvMapa -Caminho $mapaArq
} catch {
    Write-EventoSemLog "contingencia: falha ao carregar modulo/mapa: $_"
    exit 1
}
try {
    if (-not [System.Diagnostics.EventLog]::SourceExists($FONTE)) { New-EventLog -LogName Application -Source $FONTE }
} catch { Write-Log "nao foi possivel criar a origem de eventos: $_" }
if (-not $elevado) { Write-Log "aviso: execucao sem privilegio de administrador; ACL de $Pasta nao conferida (so para teste)" }

# --- estado e passo ------------------------------------------------------------------------------
$estado = Read-EstadoContingencia -Caminho $EstadoArq
if ($estado.Aviso) { Write-Log "aviso: $($estado.Aviso)" }
$respondeu = Test-PortaTcp -Servidor $HostPrintsrv -Porta $Porta -TimeoutMs 3000
$passo = Get-PassoContingencia -Estado $estado -Respondeu $respondeu
$novo = $passo.Estado
$novo.Pendentes = @($estado.Pendentes)
Write-Log ("{0}:{1} respondeu={2} modo={3} falhas={4} sucessos={5} acao={6}" -f $HostPrintsrv, $Porta, $respondeu, $novo.Modo, $novo.Falhas, $novo.Sucessos, $passo.Acao)

$agoraDt = Get-Date
$agoraTxt = $agoraDt.ToString('yyyy-MM-dd HH:mm:ss')
$contadores = @{}

function Get-Contador {
    param([string]$Nome)
    if ($estado.Contadores -and $estado.Contadores.ContainsKey($Nome)) {
        $c = $estado.Contadores[$Nome]
        return @{ Falhas = [int]$c.Falhas; Ocupadas = [int]$c.Ocupadas; Ultima = [string]$c.Ultima; Aviso = [string]$c.Aviso }
    }
    return @{ Falhas = 0; Ocupadas = 0; Ultima = ''; Aviso = '' }
}

# --- backup.json: reserva das trocas e recuperacao de impressoras que sumiram --------------------
$backup = @()
try { $backup = @(Read-BackupPrintsrv -Caminho $BackupArq) } catch { Write-Log "aviso: backup.json ilegivel ($_); sem reserva nem recuperacao" }
function Get-ReservaDoBackup {
    param([string]$Nome)
    $b = $backup | Where-Object { [string]$_.Nome -ieq $Nome } | Select-Object -First 1
    if (-not $b -or [string]::IsNullOrWhiteSpace([string]$b.Driver) -or [string]::IsNullOrWhiteSpace([string]$b.Porta)) { return $null }
    return @{ Tipo = 'porta'; Driver = [string]$b.Driver; Porta = [string]$b.Porta; Ip = [string]$b.Ip }
}
if ($backup.Count -gt 0) {
    $nomesExistentes = $null
    try { $nomesExistentes = @(Get-Printer -ErrorAction Stop | ForEach-Object { $_.Name }) } catch { Write-Log "aviso: recuperacao pulada, Get-Printer falhou: $_" }
    if ($null -ne $nomesExistentes) {
        foreach ($b in @(Get-ImpressorasARecuperar -Backup $backup -Existentes $nomesExistentes -Filtro $SomenteNomes)) {
            $chave = 'recuperar|' + [string]$b.Nome
            $cont = Get-Contador $chave
            if (-not (Test-PodeTentarDeNovo -Falhas $cont.Falhas -Ultima $cont.Ultima -Agora $agoraDt)) { $contadores[$chave] = $cont; continue }
            $ok = $false
            try { $ok = Invoke-RecuperarDoBackup -Entrada $b } catch { Write-Log "erro ao recuperar $($b.Nome): $_" }
            if ($ok) {
                Write-Evento 290 "$($b.Nome) recriada a partir do backup (driver '$($b.Driver)', porta '$($b.Porta)'): a impressora tinha sumido. A troca horaria devolve ao PRINTSRV quando ele responder." 'Warning'
            } else {
                $cont.Falhas++; $cont.Ultima = $agoraTxt; $contadores[$chave] = $cont
                Write-Evento 290 "$($b.Nome) : IMPRESSORA AUSENTE e a recriacao a partir do backup falhou (driver '$($b.Driver)', porta '$($b.Porta)', ip $($b.Ip)); nova tentativa na proxima passada." 'Error'
            }
        }
    }
}

# --- impressoras gerenciadas ---------------------------------------------------------------------
$itens = @()
$ippModerno = Test-IppModernoDisponivel
try {
    foreach ($p in @(Get-Printer -ErrorAction Stop | Where-Object { $_.Type -eq 'Local' -and $_.Name -like $SomenteNomes })) {
        $monitor = ''; $hostPorta = ''
        try {
            $pt = Get-PrinterPort -Name $p.PortName -ErrorAction Stop
            $monitor = [string]$pt.PortMonitor; $hostPorta = [string]$pt.PrinterHostAddress
        } catch { if (Test-PortaPodeSerGerenciada $p.PortName) { Write-Log "aviso: porta de $($p.Name) ilegivel: $_" } }
        # IPP moderno: porta WSD-... com a URL no dispositivo, tratada como porta de internet
        $log = Get-PortaLogica -PortaNome $p.PortName -Monitor $monitor
        $dec = Get-DecisaoImpressora -Nome $p.Name -Porta $log.Porta -Monitor $log.Monitor -HostPorta $hostPorta -Mapa $mapa
        $itens += [pscustomobject]@{ Printer = $p; Decisao = $dec; PortaUrl = $log.Porta; Moderno = $log.Moderno }
    }
} catch {
    Write-Evento 290 "contingencia: falha ao listar impressoras: $_" 'Error'
    exit 1
}

# Em contingencia: as que estao no PRINTSRV vao para a URL direta. Em normal: as que estao em contingencia voltam.
# Em modo normal tenta todas as que ainda estao em contingencia (autocorrecao, inclusive se o estado.json se perdeu).
# Em contingencia, na passada em que o modo muda tenta todas; nas outras, so as pendentes (fila com trabalhos ou troca que falhou).
# Modo driver (mapa): a ida e para uma porta TCP/IP RAW <ip>:9100 com o mesmo driver; a volta, para a fila <fila>-driver.
if ($novo.Modo -eq 'contingencia') { $acoesAlvo = @('ja-no-printsrv', 'ja-no-driver'); $idEvento = 400 } else { $acoesAlvo = @('em-contingencia'); $idEvento = 401 }
$acaoAlvo = $acoesAlvo[0]
$todas = ($passo.Acao -ne 'nada') -or ($novo.Modo -eq 'normal')
$pendentesAgora = @()
$alvos = @($itens | Where-Object { $acoesAlvo -contains $_.Decisao.Acao })
# volta ao PRINTSRV so com ele respondendo nesta passada (em normal com 1 falha, nao mexe em nada)
if ($acaoAlvo -eq 'em-contingencia' -and -not $respondeu) {
    if ($alvos.Count -gt 0) { Write-Log "PRINTSRV nao respondeu; volta de $($alvos.Count) impressora(s) adiada" }
    $alvos = @()
    $pendentesAgora = @($estado.Pendentes)
    foreach ($k in $estado.Contadores.Keys) { if (-not $contadores.ContainsKey($k)) { $contadores[$k] = $estado.Contadores[$k] } }
}

foreach ($i in $alvos) {
    $p = $i.Printer; $dec = $i.Decisao; $nome = $p.Name
    if (-not $todas -and (@($estado.Pendentes) -inotcontains $nome)) { continue }
    $ac = Get-AlvosContingencia -Decisao $dec -Ida ($idEvento -eq 400) -Driver ([string]$p.DriverName) -PortaAtual ([string]$p.PortName) `
        -PortaUrl $i.PortaUrl -Moderno ([bool]$i.Moderno) -IppModerno $ippModerno
    $destino = $ac.Destino
    if ([string]::IsNullOrWhiteSpace($destino)) {
        Write-Log "$nome pulada: sem URL direta no mapa (fila $($dec.Fila))"
        continue
    }
    $cont = Get-Contador $nome
    $falhou = $false
    try {
        if (-not (Test-PodeTentarDeNovo -Falhas $cont.Falhas -Ultima $cont.Ultima -Agora $agoraDt)) {
            Write-Log "$nome : $($cont.Falhas) tentativas falharam; so tenta de novo a cada hora (ultima $($cont.Ultima))"
            $pendentesAgora += $nome; $contadores[$nome] = $cont
            continue
        }
        # destino precisa responder ANTES de remover (senao a impressora seria apagada sem ter para onde ir)
        if ($idEvento -eq 400) {
            $hp = if ($ac.Host) { @{ Host = $ac.Host; Porta = $ac.PortaTcp } } else { Get-HostPortaDaUrl $destino }
            if (-not $hp -or -not (Test-PortaTcp -Servidor $hp.Host -Porta $hp.Porta -TimeoutMs 3000)) {
                Write-Log "$nome pendente: o equipamento ($destino) nao responde; nada removido"
                $pendentesAgora += $nome; $contadores[$nome] = $cont
                continue
            }
        }
        $qtd = Get-QtdTrabalhos $nome
        if ($idEvento -eq 400) {
            # PRINTSRV fora do ar: os trabalhos locais nao imprimem de qualquer jeito; sem cancelar, a contingencia nunca entraria.
            if ($qtd -lt 0) { $qtd = 0 }
            if ($qtd -gt 0) {
                $lista = @()
                try {
                    $jobs = @(Get-PrintJob -PrinterName $nome -ErrorAction Stop)
                    foreach ($j in $jobs) { $lista += ("{0} ({1}, {2})" -f $j.DocumentName, $j.UserName, $j.SubmittedTime) }
                    Write-Evento 290 "${nome} : trabalhos cancelados para contingencia: $($lista -join '; ') - reimprimir." 'Warning'
                    foreach ($j in $jobs) {
                        try { Remove-PrintJob -PrinterName $nome -ID $j.Id -ErrorAction Stop } catch { Write-Log "falha ao cancelar o trabalho $($j.Id) de ${nome}: $_" }
                    }
                } catch { Write-Log "falha ao listar/cancelar trabalhos de ${nome}: $_" }
                # o spooler cancela de forma assincrona: so remove a impressora com a fila vazia
                if (-not (Wait-FilaVazia -Nome $nome -EsperaSegundos 30)) {
                    Write-Log "$nome pendente: a fila nao esvaziou em 30 s depois do cancelamento"
                    $pendentesAgora += $nome; $contadores[$nome] = $cont
                    continue
                }
            }
        } elseif (-not (Test-PodeMexer -Trabalhos ($qtdPc = Get-QtdTrabalhosNoPc $nome))) {
            # volta: nunca cancela. So espera os trabalhos ainda no PC; os que o Windows mostra do
            # equipamento (porta IPP direta) ja estao nele e imprimem mesmo com a impressora recriada.
            $qtd = $qtdPc
            $motivo = if ($qtd -lt 0) { 'fila ilegivel' } else { 'trabalhos ainda no PC' }
            $cont.Ocupadas++
            Write-Log "$nome pendente: $motivo ($($cont.Ocupadas) passadas); tenta de novo na proxima passada"
            if (Test-DeveAvisarSemCaptura -Ocupadas $cont.Ocupadas -Aviso $cont.Aviso -Agora $agoraDt) {
                Write-Evento 290 "impressora $nome segue direta (sem captura) por $motivo." 'Warning'
                $cont.Aviso = $agoraTxt
            }
            $pendentesAgora += $nome; $contadores[$nome] = $cont
            continue
        }
        if ($idEvento -eq 401 -and $qtd -gt 0) {
            Write-Log "$nome : a fila do equipamento mostra $qtd trabalho(s); ignorados na volta (ja estao no equipamento)"
        }
        $sids = @(Get-SidsComPadrao $nome)
        $res = Invoke-TrocaComVolta -Nome $nome -EsperaSegundos 15 -Alvo $ac.Alvo -Volta $ac.Volta -Reserva (Get-ReservaDoBackup $nome)
        if ($res -eq 'ausente') {
            $falhou = $true
            Write-Evento 290 "${nome} : IMPRESSORA AUSENTE. A troca para $destino e a volta para $($i.PortaUrl) falharam (sem entrada valida em $BackupArq). Recriar manualmente." 'Error'
        } elseif ($res -eq 'reserva') {
            Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
            Write-Evento 290 "${nome} : a troca para $destino e a volta para $($i.PortaUrl) falharam; a impressora foi recriada com o driver e a porta originais do backup (fora do PRINTSRV). A troca horaria devolve ao PRINTSRV quando ele responder." 'Error'
        } elseif ($res -eq 'mantido') {
            $falhou = $true
            Write-Evento 290 "${nome} : o Windows nao conseguiu remover a impressora; nada foi criado e ela continua em $($i.PortaUrl). Nova tentativa na proxima passada." 'Warning'
        } else {
            Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
            if ($res -eq 'ok') {
                if ($idEvento -eq 400) { Write-Evento 400 "$nome apontada direto para $destino (PRINTSRV $HostPrintsrv`:$Porta fora do ar)." }
                else { Write-Evento 401 "$nome devolvida ao PRINTSRV: $destino." }
            } else {
                $falhou = $true
                Write-Evento 290 "${nome} : a troca para $destino falhou; a impressora foi restaurada em $($i.PortaUrl)." 'Error'
            }
        }
    } catch {
        $falhou = $true
        Write-Evento 290 "${nome} : erro na contingencia: $_ (conferir se a impressora existe; backup em $BackupArq)" 'Error'
    }
    if ($falhou) {
        $cont.Falhas++; $cont.Ultima = $agoraTxt
        $pendentesAgora += $nome; $contadores[$nome] = $cont
    }
}

# HP Universal colorido (6a coluna 'cor' no mapa): pela porta do PRINTSRV o driver sairia preto e branco.
try {
    $corHp = Invoke-GarantirCorHpUpd -Mapa $mapa -Impressoras @(Get-Printer -ErrorAction Stop)
    foreach ($n in $corHp.Corrigidas) { Write-Evento 204 "$n : driver HP Universal marcado como colorido (sem isso sai preto e branco pelo PRINTSRV)." }
    foreach ($e in $corHp.Erros) { Write-Evento 290 "HP Universal nao marcado como colorido: $e" 'Warning' }
} catch { Write-Log "aviso: conferencia de cor do HP Universal nao feita: $_" }

$novo.Pendentes = @($pendentesAgora)
$novo.Contadores = $contadores
try { Save-EstadoContingencia -Caminho $EstadoArq -Estado $novo }
catch { Write-Evento 290 "contingencia: estado.json nao gravado em ${EstadoArq}: $_" 'Error'; exit 1 }
exit 0
} finally {
    if ($tem) { try { $mutex.ReleaseMutex() } catch { } }
}
