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
    [System.IO.File]::WriteAllText($BackupArq, $json, (New-Object System.Text.UTF8Encoding($false)))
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
    param([string[]]$Sids, [string]$Nome)
    foreach ($sid in $Sids) {
        try {
            Set-ItemProperty -Path (Get-CaminhoWindowsUsuario $sid) -Name Device -Value "$Nome,winspool,Ne00:"
            Write-Log "padrao restaurada para $Nome em $sid"
        } catch { Write-Log "falha ao restaurar padrao de $Nome em ${sid}: $_" }
    }
}

function Get-QtdTrabalhos {
    param([string]$Nome)
    try { return @(Get-PrintJob -PrinterName $Nome -ErrorAction Stop).Count } catch { return 0 }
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
    $backup = @(Read-Backup)
    foreach ($i in ($itens | Where-Object { $_.Decisao.Acao -eq 'trocar' })) {
        $p = $i.Printer; $dec = $i.Decisao; $nome = $p.Name
        try {
            if (-not (Test-PodeMexer -Trabalhos (Get-QtdTrabalhos $nome))) {
                $i.Acao = 'adiado'
                Write-Evento 201 "$nome adiada: ha trabalhos na fila."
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
            $ok = Invoke-RecriarImpressora -Nome $nome -Url $dec.UrlPrintsrv -DriverAntigo $p.DriverName -PortaAntiga $p.PortName
            if ($ok) {
                Set-PadraoDosSids -Sids $sids -Nome $nome
                $i.Acao = 'trocado'
                Write-Evento 200 "$nome trocada para $($dec.UrlPrintsrv) (era $($p.DriverName) em $($p.PortName))."
            } else {
                Set-PadraoDosSids -Sids $sids -Nome $nome
                $i.Acao = 'falha'
                Write-Evento 290 "${nome}: a recriacao no PRINTSRV falhou; recriada com $($p.DriverName) em $($p.PortName)." 'Error'
            }
        } catch {
            $i.Acao = 'falha'
            Write-Evento 290 "${nome} : erro na troca: $_" 'Error'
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
    exit 0
}

# Desfazer
$backup = @(Read-Backup)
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
        if (-not (Test-PodeMexer -Trabalhos (Get-QtdTrabalhos $nome))) {
            $i.Acao = 'adiado'
            Write-Evento 201 "${nome} : desfazer adiado, ha trabalhos na fila."
            continue
        }
        if (-not (Get-PrinterDriver -Name $b.Driver -ErrorAction SilentlyContinue)) {
            Write-Evento 290 "${nome} : driver antigo '$($b.Driver)' nao esta instalado; mantida." 'Error'
            continue
        }
        $urlAtual = $i.Printer.PortName
        $sids = @(Get-SidsComPadrao $nome)
        Remove-Printer -Name $nome
        try {
            if (-not (Get-PrinterPort -Name $b.Porta -ErrorAction SilentlyContinue)) {
                Add-PrinterPort -Name $b.Porta -PrinterHostAddress $b.Ip
            }
            Add-Printer -Name $nome -DriverName $b.Driver -PortName $b.Porta
        } catch {
            # nao deixa a impressora sumir: volta para a URL em que estava
            & rundll32 printui.dll,PrintUIEntry /if /b "$nome" /r "$urlAtual" /m "Microsoft IPP Class Driver" /z /u
            Set-PadraoDosSids -Sids $sids -Nome $nome
            throw
        }
        Set-PadraoDosSids -Sids $sids -Nome $nome
        $i.Acao = 'desfeito'
        Write-Evento 300 "$nome voltou para $($b.Driver) em $($b.Porta)."
    } catch {
        $i.Acao = 'falha'
        Write-Evento 290 "${nome} : erro ao desfazer: $_" 'Error'
    }
}
Write-Relatorio
try {
    if (Get-ScheduledTask -TaskName $TAREFA -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TAREFA -Confirm:$false
        Write-Log "tarefa $TAREFA removida"
    }
} catch { Write-Log "aviso: tarefa $TAREFA nao removida: $_" }
exit 0
