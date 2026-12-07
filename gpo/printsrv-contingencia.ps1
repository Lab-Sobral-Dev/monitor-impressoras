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

function Write-Log {
    param([string]$Msg)
    Write-LogRotativo -Arquivo $LogArq -Rotulo 'Contingencia' -Msg $Msg
}

function Write-Evento {
    param([int]$Id, [string]$Msg, [string]$Tipo = 'Information')
    Write-Log "evento $Id : $Msg"
    try { Write-EventLog -LogName Application -Source $FONTE -EventId $Id -EntryType $Tipo -Message $Msg } catch { Write-Log "falha ao gravar evento: $_" }
}

# exclusao mutua entre execucoes (GPO e contingencia nao mexem nas impressoras ao mesmo tempo)
$mutex = New-Object System.Threading.Mutex($false, 'Global\PrintsrvGpo')
$tem = $false
try { $tem = $mutex.WaitOne(2000) } catch [System.Threading.AbandonedMutexException] { $tem = $true }
if (-not $tem) {
    try { if (-not (Test-Path -LiteralPath $Pasta)) { New-Item -ItemType Directory -Path $Pasta -Force | Out-Null } } catch { }
    try { Add-Content -LiteralPath $LogArq -Value ('{0} [Contingencia] outra execucao em andamento' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) } catch { }
    exit 0
}
try {
# --- pasta e modulo ------------------------------------------------------------------------------
try {
    if (-not (Test-Path -LiteralPath $Pasta)) { New-Item -ItemType Directory -Path $Pasta -Force | Out-Null }
} catch {
    Write-Error "nao foi possivel criar $Pasta : $_"
    exit 1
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
    try { Write-EventLog -LogName Application -Source $FONTE -EventId 290 -EntryType Error -Message "contingencia: modulo ou mapa ausente em $Pasta; nada a fazer." } catch { }
    exit 1
}
try {
    Import-Module $moduloArq -Force
    $mapa = Import-PrintsrvMapa -Caminho $mapaArq
} catch {
    try { Write-EventLog -LogName Application -Source $FONTE -EventId 290 -EntryType Error -Message "contingencia: falha ao carregar modulo/mapa: $_" } catch { }
    exit 1
}
try {
    if (-not [System.Diagnostics.EventLog]::SourceExists($FONTE)) { New-EventLog -LogName Application -Source $FONTE }
} catch { Write-Log "nao foi possivel criar a origem de eventos: $_" }

# --- estado e passo ------------------------------------------------------------------------------
$estado = Read-EstadoContingencia -Caminho $EstadoArq
if ($estado.Aviso) { Write-Log "aviso: $($estado.Aviso)" }
$respondeu = Test-PortaTcp -Servidor $HostPrintsrv -Porta $Porta -TimeoutMs 3000
$passo = Get-PassoContingencia -Estado $estado -Respondeu $respondeu
$novo = $passo.Estado
$novo.Pendentes = @($estado.Pendentes)
Write-Log ("{0}:{1} respondeu={2} modo={3} falhas={4} sucessos={5} acao={6}" -f $HostPrintsrv, $Porta, $respondeu, $novo.Modo, $novo.Falhas, $novo.Sucessos, $passo.Acao)

# --- impressoras gerenciadas ---------------------------------------------------------------------
$itens = @()
try {
    foreach ($p in @(Get-Printer | Where-Object { $_.Type -eq 'Local' -and $_.Name -like $SomenteNomes })) {
        $monitor = ''; $hostPorta = ''
        try {
            $pt = Get-PrinterPort -Name $p.PortName -ErrorAction Stop
            $monitor = [string]$pt.PortMonitor; $hostPorta = [string]$pt.PrinterHostAddress
        } catch { Write-Log "aviso: porta de $($p.Name) ilegivel: $_" }
        $dec = Get-DecisaoImpressora -Nome $p.Name -Porta $p.PortName -Monitor $monitor -HostPorta $hostPorta -Mapa $mapa
        $itens += [pscustomobject]@{ Printer = $p; Decisao = $dec }
    }
} catch {
    Write-Evento 290 "contingencia: falha ao listar impressoras: $_" 'Error'
    exit 1
}

# Em contingencia: as que estao no PRINTSRV vao para a URL direta. Em normal: as que estao em contingencia voltam.
# Em modo normal tenta todas as que ainda estao em contingencia (autocorrecao, inclusive se o estado.json se perdeu).
# Em contingencia, na passada em que o modo muda tenta todas; nas outras, so as pendentes (fila com trabalhos ou troca que falhou).
if ($novo.Modo -eq 'contingencia') { $acaoAlvo = 'ja-no-printsrv'; $idEvento = 400 } else { $acaoAlvo = 'em-contingencia'; $idEvento = 401 }
$todas = ($passo.Acao -ne 'nada') -or ($novo.Modo -eq 'normal')
$pendentesAgora = @()
$contadores = @{}
$agoraDt = Get-Date
$agoraTxt = $agoraDt.ToString('yyyy-MM-dd HH:mm:ss')

function Get-Contador {
    param([string]$Nome)
    if ($estado.Contadores -and $estado.Contadores.ContainsKey($Nome)) {
        $c = $estado.Contadores[$Nome]
        return @{ Falhas = [int]$c.Falhas; Ocupadas = [int]$c.Ocupadas; Ultima = [string]$c.Ultima; Aviso = [string]$c.Aviso }
    }
    return @{ Falhas = 0; Ocupadas = 0; Ultima = ''; Aviso = '' }
}

foreach ($i in ($itens | Where-Object { $_.Decisao.Acao -eq $acaoAlvo })) {
    $p = $i.Printer; $dec = $i.Decisao; $nome = $p.Name
    if (-not $todas -and (@($estado.Pendentes) -inotcontains $nome)) { continue }
    if ($acaoAlvo -eq 'ja-no-printsrv') { $destino = $dec.UrlDireta } else { $destino = $dec.UrlPrintsrv }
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
            }
        } elseif (-not (Test-PodeMexer -Trabalhos $qtd)) {
            # volta: nunca cancela (a fila mostrada pode ser a do equipamento, com trabalhos de outras pessoas)
            $motivo = if ($qtd -lt 0) { 'fila ilegivel' } else { 'fila com trabalhos' }
            $cont.Ocupadas++
            Write-Log "$nome pendente: $motivo ($($cont.Ocupadas) passadas); tenta de novo na proxima passada"
            if (Test-DeveAvisarSemCaptura -Ocupadas $cont.Ocupadas -Aviso $cont.Aviso -Agora $agoraDt) {
                Write-Evento 290 "impressora $nome segue direta (sem captura) por $motivo." 'Warning'
                $cont.Aviso = $agoraTxt
            }
            $pendentesAgora += $nome; $contadores[$nome] = $cont
            continue
        }
        $sids = @(Get-SidsComPadrao $nome)
        $res = Invoke-TrocaComVolta -Nome $nome -EsperaSegundos 15 `
            -Alvo @{ Tipo = 'ipp'; Url = $destino } -Volta @{ Tipo = 'ipp'; Url = $p.PortName }
        if ($res -eq 'ausente') {
            $falhou = $true
            Write-Evento 290 "${nome} : IMPRESSORA AUSENTE. A troca para $destino e a volta para $($p.PortName) falharam. Recriar manualmente (dados do estado original em $BackupArq) ; o -Modo Desfazer nao recria impressora ausente." 'Error'
        } elseif ($res -eq 'mantido') {
            $falhou = $true
            Write-Evento 290 "${nome} : o Windows nao conseguiu remover a impressora; nada foi criado e ela continua em $($p.PortName). Nova tentativa na proxima passada." 'Warning'
        } else {
            Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
            if ($res -eq 'ok') {
                if ($idEvento -eq 400) { Write-Evento 400 "$nome apontada direto para $destino (PRINTSRV $HostPrintsrv`:$Porta fora do ar)." }
                else { Write-Evento 401 "$nome devolvida ao PRINTSRV: $destino." }
            } else {
                $falhou = $true
                Write-Evento 290 "${nome} : a troca para $destino falhou; a impressora foi restaurada em $($p.PortName)." 'Error'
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

$novo.Pendentes = @($pendentesAgora)
$novo.Contadores = $contadores
try { Save-EstadoContingencia -Caminho $EstadoArq -Estado $novo }
catch { Write-Evento 290 "contingencia: estado.json nao gravado em ${EstadoArq}: $_" 'Error'; exit 1 }
exit 0
} finally {
    if ($tem) { try { $mutex.ReleaseMutex() } catch { } }
}
