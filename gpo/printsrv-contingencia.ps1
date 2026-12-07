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
# Em contingencia, na passada em que o modo muda tenta todas; nas outras, so as pendentes (puladas por fila com trabalhos).
if ($novo.Modo -eq 'contingencia') { $acaoAlvo = 'ja-no-printsrv'; $idEvento = 400 } else { $acaoAlvo = 'em-contingencia'; $idEvento = 401 }
$todas = ($passo.Acao -ne 'nada') -or ($novo.Modo -eq 'normal')
$pendentesAgora = @()

foreach ($i in ($itens | Where-Object { $_.Decisao.Acao -eq $acaoAlvo })) {
    $p = $i.Printer; $dec = $i.Decisao; $nome = $p.Name
    if (-not $todas -and (@($estado.Pendentes) -inotcontains $nome)) { continue }
    if ($acaoAlvo -eq 'ja-no-printsrv') { $destino = $dec.UrlDireta } else { $destino = $dec.UrlPrintsrv }
    if ([string]::IsNullOrWhiteSpace($destino)) {
        Write-Log "$nome pulada: sem URL direta no mapa (fila $($dec.Fila))"
        continue
    }
    try {
        $qtd = Get-QtdTrabalhos $nome
        if (-not (Test-PodeMexer -Trabalhos $qtd)) {
            $motivo = if ($qtd -lt 0) { 'fila ilegivel' } else { 'fila com trabalhos' }
            Write-Log "$nome pendente: $motivo; tenta de novo na proxima passada"
            $pendentesAgora += $nome
            continue
        }
        $sids = @(Get-SidsComPadrao $nome)
        $res = Invoke-TrocaComVolta -Nome $nome -EsperaSegundos 15 `
            -Alvo @{ Tipo = 'ipp'; Url = $destino } -Volta @{ Tipo = 'ipp'; Url = $p.PortName }
        if ($res -eq 'ausente') {
            Write-Evento 290 "${nome} : IMPRESSORA AUSENTE. A troca para $destino e a volta para $($p.PortName) falharam. Recriar manualmente (dados do estado original em $BackupArq) ou rodar printsrv-gpo.ps1 -Modo Desfazer." 'Error'
            continue
        }
        Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
        if ($res -eq 'ok') {
            if ($idEvento -eq 400) { Write-Evento 400 "$nome apontada direto para $destino (PRINTSRV $HostPrintsrv`:$Porta fora do ar)." }
            else { Write-Evento 401 "$nome devolvida ao PRINTSRV: $destino." }
        } else {
            Write-Evento 290 "${nome} : a troca para $destino falhou; a impressora foi recriada em $($p.PortName)." 'Error'
        }
    } catch {
        Write-Evento 290 "${nome} : erro na contingencia: $_ (conferir se a impressora existe; backup em $BackupArq)" 'Error'
    }
}

$novo.Pendentes = @($pendentesAgora)
try { Save-EstadoContingencia -Caminho $EstadoArq -Estado $novo }
catch { Write-Evento 290 "contingencia: estado.json nao gravado em ${EstadoArq}: $_" 'Error'; exit 1 }
exit 0
