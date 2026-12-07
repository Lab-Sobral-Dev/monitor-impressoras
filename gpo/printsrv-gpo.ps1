# Aponta as impressoras locais do PC para a fila do PRINTSRV, mantendo o nome.
# Modos: Inventario (so relata), Trocar (recria no PRINTSRV, com backup), Desfazer (volta ao estado do backup).
# Roda como SYSTEM/administrador. ASCII apenas (PowerShell 5.1 le BOM-less como ANSI).
param(
    [Parameter(Mandatory)][ValidateSet('Inventario', 'Trocar', 'Desfazer')][string]$Modo,
    [string]$Relatorio = '',
    [string]$SomenteNomes = '*',
    [string]$Pasta = 'C:\ProgramData\PrintsrvGpo'
)

$ErrorActionPreference = 'Stop'
$FONTE = 'PrintsrvGpo'
$TAREFA = 'PrintsrvGpo-Contingencia'
$LogArq = Join-Path $Pasta 'log.txt'

function Write-Log {
    param([string]$Msg)
    try {
        if ((Test-Path -LiteralPath $LogArq) -and (Get-Item -LiteralPath $LogArq).Length -gt 1MB) {
            Move-Item -LiteralPath $LogArq -Destination (Join-Path $Pasta 'log.old.txt') -Force
        }
        Add-Content -LiteralPath $LogArq -Value ("{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Modo, $Msg)
    } catch { }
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
    Write-Log 'outra execucao em andamento'
    exit 0
}
try {
# --- pasta, origem de eventos, copias locais -------------------------------------------------
try {
    if (-not (Test-Path -LiteralPath $Pasta)) { New-Item -ItemType Directory -Path $Pasta -Force | Out-Null }
} catch {
    Write-Error "nao foi possivel criar $Pasta : $_"
    exit 1
}
try {
    if (-not [System.Diagnostics.EventLog]::SourceExists($FONTE)) {
        New-EventLog -LogName Application -Source $FONTE
    }
} catch { Write-Log "nao foi possivel criar a origem de eventos: $_" }

$origem = $PSScriptRoot
foreach ($arq in 'PrintsrvGpo.psm1', 'printsrv-contingencia.ps1', 'mapa.csv') {
    $src = Join-Path $origem $arq
    $dst = Join-Path $Pasta $arq
    if ($origem -ieq $Pasta) { continue }
    if (-not (Test-Path -LiteralPath $src)) { Write-Log "aviso: $arq nao existe em $origem"; continue }
    try { Copy-Item -LiteralPath $src -Destination $dst -Force }
    catch { Write-Log "aviso: copia de $arq falhou ($_); usa a copia local, se houver" }
}

$moduloLocal = Join-Path $Pasta 'PrintsrvGpo.psm1'
$mapaLocal = Join-Path $Pasta 'mapa.csv'
if (-not (Test-Path -LiteralPath $moduloLocal) -or -not (Test-Path -LiteralPath $mapaLocal)) {
    Write-Evento 290 "modulo ou mapa ausente em $Pasta; nada a fazer." 'Error'
    exit 1
}

try {
    Import-Module $moduloLocal -Force
    $mapa = Import-PrintsrvMapa -Caminho $mapaLocal
} catch {
    Write-Evento 290 "falha ao carregar modulo/mapa: $_" 'Error'
    exit 1
}

# --- funcoes do script -------------------------------------------------------------------------
$BackupArq = Join-Path $Pasta 'backup.json'

function Read-Backup {
    if (-not (Test-Path -LiteralPath $BackupArq)) { return @() }
    $txt = Get-Content -LiteralPath $BackupArq -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($txt)) { return @() }
    return @($txt | ConvertFrom-Json)
}

function Save-Backup {
    param($Lista)
    $json = ConvertTo-Json -InputObject @($Lista) -Depth 4
    $tmp = "$BackupArq.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $BackupArq -Force
}

function Read-BackupOuSai {
    try { return @(Read-Backup) }
    catch { Write-Evento 290 "backup.json ilegivel em ${BackupArq}: $_" 'Error'; exit 1 }
}

# --- leitura das impressoras e decisao ---------------------------------------------------------
$agora = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
$itens = @()
try {
    $impressoras = @(Get-Printer | Where-Object { $_.Type -eq 'Local' -and $_.Name -like $SomenteNomes })
} catch {
    Write-Evento 290 "falha ao listar impressoras: $_" 'Error'
    exit 1
}
foreach ($p in $impressoras) {
    $monitor = ''; $hostPorta = ''
    try {
        $porta = Get-PrinterPort -Name $p.PortName -ErrorAction Stop
        $monitor = [string]$porta.PortMonitor
        $hostPorta = [string]$porta.PrinterHostAddress
    } catch { Write-Log "aviso: porta de $($p.Name) ilegivel: $_" }
    $dec = Get-DecisaoImpressora -Nome $p.Name -Porta $p.PortName -Monitor $monitor -HostPorta $hostPorta -Mapa $mapa
    $itens += [pscustomobject]@{ Printer = $p; Monitor = $monitor; Decisao = $dec; Acao = $dec.Acao }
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
    foreach ($i in ($itens | Where-Object { $_.Decisao.Acao -eq 'trocar' })) {
        $p = $i.Printer; $dec = $i.Decisao; $nome = $p.Name
        try {
            $qtd = Get-QtdTrabalhos $nome
            if (-not (Test-PodeMexer -Trabalhos $qtd)) {
                $i.Acao = 'adiado'
                $i.Decisao.Motivo = if ($qtd -lt 0) { 'fila ilegivel' } else { 'fila com trabalhos' }
                Write-Evento 201 "$nome adiada: $($i.Decisao.Motivo)."
                continue
            }
            if (-not (Get-PrinterDriver -Name 'Microsoft IPP Class Driver' -ErrorAction SilentlyContinue)) {
                Add-PrinterDriver -Name 'Microsoft IPP Class Driver'
            }
            $novo = @{ Nome = $nome; Driver = $p.DriverName; Porta = $p.PortName; Ip = $dec.Ip; Fila = $dec.Fila; Data = $agora }
            $backup = @(Merge-Backup -Atual $backup -Novo $novo)
            Save-Backup $backup
            # backup gravado em disco: so agora mexe na impressora
            $sids = @(Get-SidsComPadrao $nome)
            $res = Invoke-RecriarImpressora -Nome $nome -Url $dec.UrlPrintsrv -DriverAntigo $p.DriverName -PortaAntiga $p.PortName -IpAntigo $dec.Ip
            if ($res -eq 'ok') {
                Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
                $i.Acao = 'trocado'
                Write-Evento 200 "$nome trocada para $($dec.UrlPrintsrv) (era $($p.DriverName) em $($p.PortName))."
            } elseif ($res -eq 'mantido') {
                $i.Acao = 'adiado'; $i.Decisao.Motivo = 'remocao nao confirmada'
                Write-Evento 201 "$nome adiada: o Windows nao conseguiu remover a impressora (provavel fila com trabalhos); nada foi criado e ela continua como estava."
            } elseif ($res -eq 'revertido') {
                Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Write-Log $m }
                $i.Acao = 'falha'
                Write-Evento 290 "${nome}: a recriacao no PRINTSRV falhou; a impressora foi recriada com o driver e a porta antigos ($($p.DriverName) em $($p.PortName))." 'Error'
            } else {
                $i.Acao = 'ausente'
                Write-Evento 290 "${nome}: IMPRESSORA AUSENTE. A recriacao no PRINTSRV e a volta ao estado antigo falharam. Recriar manualmente com o driver '$($p.DriverName)' e a porta '$($p.PortName)' (dados em $BackupArq); o -Modo Desfazer nao recria impressora ausente." 'Error'
            }
        } catch {
            $i.Acao = 'falha'
            Write-Evento 290 "${nome} : erro na troca: $_ (conferir se a impressora existe; backup em $BackupArq)" 'Error'
        }
    }
    Write-Relatorio
    try {
        if (-not (Get-ScheduledTask -TaskName $TAREFA -ErrorAction SilentlyContinue)) {
            $arg = "-NoProfile -ExecutionPolicy Bypass -File $Pasta\printsrv-contingencia.ps1"
            $acao = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
            $gatilho = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
            $princ = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            Register-ScheduledTask -TaskName $TAREFA -Action $acao -Trigger $gatilho -Principal $princ | Out-Null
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
    if ($i.Decisao.Acao -ne 'ja-no-printsrv' -and $i.Decisao.Acao -ne 'em-contingencia') {
        Write-Log "$nome nao esta no PRINTSRV (acao $($i.Decisao.Acao)); mantida"
        continue
    }
    try {
        $qtd = Get-QtdTrabalhos $nome
        if (-not (Test-PodeMexer -Trabalhos $qtd)) {
            $i.Acao = 'adiado'
            $i.Decisao.Motivo = if ($qtd -lt 0) { 'fila ilegivel' } else { 'fila com trabalhos' }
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
        $res = Invoke-DesfazerImpressora -Nome $nome -Driver $b.Driver -Porta $b.Porta -Ip $b.Ip -UrlAtual $i.Printer.PortName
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
            Write-Evento 290 "${nome} : desfazer falhou; a impressora foi recriada no PRINTSRV ($($i.Printer.PortName))." 'Error'
        } else {
            $i.Acao = 'ausente'
            Write-Evento 290 "${nome} : IMPRESSORA AUSENTE. Desfazer e a volta ao PRINTSRV falharam. Recriar manualmente (driver '$($b.Driver)', porta '$($b.Porta)', ip $($b.Ip); dados em $BackupArq); o -Modo Desfazer nao recria impressora ausente." 'Error'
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
    foreach ($p in @(Get-Printer | Where-Object { $_.Type -eq 'Local' })) {
        $monitor = ''; $hostPorta = ''
        try {
            $pt = Get-PrinterPort -Name $p.PortName -ErrorAction Stop
            $monitor = [string]$pt.PortMonitor; $hostPorta = [string]$pt.PrinterHostAddress
        } catch {
            Write-Log "aviso: porta de $($p.Name) ilegivel ($_); tarefa de contingencia mantida"
            $acoesAgora += 'incerta'
            continue
        }
        $acoesAgora += (Get-DecisaoImpressora -Nome $p.Name -Porta $p.PortName -Monitor $monitor -HostPorta $hostPorta -Mapa $mapa).Acao
    }
    if ((-not (Test-RestamNoPrintsrv -Acoes $acoesAgora)) -and (Get-ScheduledTask -TaskName $TAREFA -ErrorAction SilentlyContinue)) {
        Unregister-ScheduledTask -TaskName $TAREFA -Confirm:$false
        Write-Log "tarefa $TAREFA removida"
    }
} catch { Write-Log "aviso: tarefa $TAREFA nao removida: $_" }
if (@($itens | Where-Object { $_.Acao -eq 'falha' -or $_.Acao -eq 'ausente' }).Count -gt 0) { exit 1 }
exit 0
} finally {
    if ($tem) { try { $mutex.ReleaseMutex() } catch { } }
}
