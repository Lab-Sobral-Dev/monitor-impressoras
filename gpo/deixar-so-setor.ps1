# Deixa o PC so com a impressora do proprio setor (driver original, fila <fila>-driver do PRINTSRV).
#  - manutencao: as duas da GX7000 (.180) pelo manutencao-impressoras.ps1 (normal e Frente e Verso).
#  - logistica : uma so HP E42540 (.61), 'HP LaserJet MFP E42540 PCL-6 (V4) (Rede)'.
#  - ti        : uma so Canon MF650C (.130), 'Canon MF650C Series UFR II'.
# Remove as impressoras de outros setores e as copias da impressora do setor. Mantem PDF/OneNote/XPS, acesso
# remoto (RustDesk/AnyDesk), impressoras ligadas no PC (USB, etiquetas), o fax do Windows e o fax do equipamento
# do setor. Quem tinha como padrao uma removida passa a ter a do setor. Tira do backup.json da GPO as removidas
# (senao a contingencia as recriaria).
# Uso (PowerShell como administrador):
#   powershell -ExecutionPolicy Bypass -File \\LABSRV05\NETLOGON\printsrv\deixar-so-setor.ps1 -Setor manutencao [-Simular]
param(
    [Parameter(Mandatory)][ValidateSet('manutencao', 'logistica', 'ti')][string]$Setor,
    [switch]$Simular
)

$ErrorActionPreference = 'Continue'
$b = [string][char]92
$BASE = 'http://192.86.221.216:631/printers/'
$PASTA_GPO = 'C:' + $b + 'ProgramData' + $b + 'PrintsrvGpo'
$SETORES = @{
    manutencao = @{ Ip = '192.86.221.180'; Fila = 'manutencao'
                    Canonicas = @('Canon GX7000 series (Manutenção)', 'Canon GX7000 (Manutenção) - Frente e Verso') }
    logistica  = @{ Ip = '192.86.221.61'; Fila = 'logistica'
                    Canonicas = @('HP LaserJet MFP E42540 PCL-6 (V4) (Rede)') }
    ti         = @{ Ip = '192.86.221.130'; Fila = 'ti-marketing'
                    Canonicas = @('Canon MF650C Series UFR II') }
}
$cfg = $SETORES[$Setor]

function Say($m) { Write-Host $m }

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { Say 'ERRO: abra o PowerShell como administrador.'; exit 1 }

# Modulo e mapa: os do NETLOGON (ao lado deste script) primeiro; senao a copia local da GPO.
$modulo = Join-Path $PSScriptRoot 'PrintsrvGpo.psm1'
if (-not (Test-Path -LiteralPath $modulo)) { $modulo = Join-Path $PASTA_GPO 'PrintsrvGpo.psm1' }
try { Import-Module $modulo -Force -ErrorAction Stop } catch { Say "ERRO: nao carreguei o modulo da GPO ($modulo): $_"; exit 1 }
$mod = Get-Module PrintsrvGpo
$mapaArq = Join-Path $PSScriptRoot 'mapa.csv'
if (-not (Test-Path -LiteralPath $mapaArq)) { $mapaArq = Join-Path $PASTA_GPO 'mapa.csv' }
try { $mapa = Import-PrintsrvMapa -Caminho $mapaArq } catch { Say "ERRO: nao li o mapa ($mapaArq): $_"; exit 1 }
$entrada = $mapa[$cfg.Ip]
$drivers = @($entrada.Drivers)

$t = New-Object Net.Sockets.TcpClient
try { $ok = $t.ConnectAsync('192.86.221.216', 631).Wait(4000) -and $t.Connected } catch { $ok = $false } finally { $t.Close() }
if (-not $ok) { Say 'ERRO: o PRINTSRV (192.86.221.216:631) nao responde agora. Nada foi alterado.'; exit 1 }

$backup = @()
$bkArq = Join-Path $PASTA_GPO 'backup.json'
if (Test-Path -LiteralPath $bkArq) { try { $backup = @(Read-BackupPrintsrv -Caminho $bkArq) } catch { Say "AVISO: backup.json ilegivel ($_)" } }

Say "$($env:COMPUTERNAME): deixar so a impressora de $Setor ($($cfg.Ip))"

# 1) a(s) impressora(s) do setor no driver original
if ($Setor -eq 'manutencao') {
    $args2 = @('-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'manutencao-impressoras.ps1'))
    if ($Simular) { $args2 += '-Simular' }
    & powershell.exe @args2
    if ($LASTEXITCODE -ne 0) { Say 'ERRO: o manutencao-impressoras.ps1 falhou; nada mais foi removido.'; exit 1 }
} else {
    $nome = $cfg.Canonicas[0]
    $url = $BASE + $cfg.Fila + '-driver'
    $instalados = @(Get-PrinterDriver -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Name })
    $atual = Get-Printer -Name $nome -ErrorAction SilentlyContinue
    $drv = Get-DriverOriginal -Nome $nome -DriverAtual ([string]$atual.DriverName) -Backup $backup -Aceitos $drivers -Instalados $instalados
    if ($drv -eq '') {
        Say "  AVISO: o driver do fabricante ($($drivers -join ' | ')) nao esta instalado; a '$nome' fica no IPP ($($BASE + $cfg.Fila)) ate instalar o driver"
        $alvo = @{ Tipo = 'ipp'; Url = $BASE + $cfg.Fila; Moderno = (Test-IppModernoDisponivel) }
    } else {
        $alvo = @{ Tipo = 'driver'; Url = $url; Driver = $drv }
    }
    $jaCerta = $atual -and (& $mod { param($n, $a) Test-ImpressoraComoAlvo -Nome $n -Alvo $a } $nome $alvo)
    if ($jaCerta) { Say "  ok: '$nome' ja esta certa" }
    elseif ($Simular) { Say "  [simular] deixaria '$nome' em $($alvo.Url) ($(if ($alvo.Driver) { $alvo.Driver } else { 'IPP Class' }))" }
    elseif ($atual) {
        # como estava, para voltar se a troca falhar; reserva: porta TCP/IP pelo IP
        $pt = Get-PrinterPort -Name $atual.PortName -ErrorAction SilentlyContinue
        $log = Get-PortaLogica -PortaNome $atual.PortName -Monitor ([string]$pt.PortMonitor)
        if ($log.Porta -match '^https?://') { $volta = @{ Tipo = $(if ($atual.DriverName -eq 'Microsoft IPP Class Driver') { 'ipp' } else { 'driver' }); Url = $log.Porta; Moderno = [bool]$log.Moderno; Driver = [string]$atual.DriverName } }
        else { $volta = @{ Tipo = 'porta'; Driver = [string]$atual.DriverName; Porta = [string]$atual.PortName; Ip = $cfg.Ip } }
        $reserva = if ($drv) { @{ Tipo = 'porta'; Driver = $drv; Porta = $cfg.Ip; Ip = $cfg.Ip } } else { $null }
        $sids = @(Get-SidsComPadrao $nome)
        $res = & $mod { param($n, $a, $v, $r) Invoke-TrocaComVolta -Nome $n -Alvo $a -Volta $v -Reserva $r -EsperaSegundos 30 } $nome $alvo $volta $reserva
        if ($sids.Count) { Set-PadraoDosSids -Sids $sids -Nome $nome -Log { param($m) Say "  $m" } }
        if ($res -ne 'ok') { Say "ERRO: nao consegui passar '$nome' para $($alvo.Url) ($res). Nada foi removido."; exit 1 }
        Say "  trocada: '$nome' -> $($alvo.Url)"
    } else {
        $ok = & $mod { param($n, $a) New-ImpressoraComoAlvo -Nome $n -Alvo $a -EsperaSegundos 30 } $nome $alvo
        if (-not $ok) { Say "ERRO: nao consegui criar '$nome' ($($alvo.Url)). Nada foi removido."; exit 1 }
        Say "  criada: '$nome' -> $($alvo.Url)"
    }
}

# 2) o que fica e o que sai
$lista = @()
foreach ($p in @(Get-Printer -ErrorAction Stop | Where-Object { $_.Type -eq 'Local' })) {
    $monitor = ''; $hostPorta = ''; $motivoEnd = ''; $portaLog = [string]$p.PortName
    try {
        $pt = Get-PrinterPort -Name $p.PortName -ErrorAction Stop
        $monitor = [string]$pt.PortMonitor
        $log = Get-PortaLogica -PortaNome $p.PortName -Monitor $monitor
        if ($log.Moderno) { $portaLog = $log.Porta; $monitorDec = $log.Monitor }
        else {
            $monitorDec = $monitor
            $end = Get-EnderecoDaPorta -NomeImpressora $p.Name -PortaNome $p.PortName -Monitor $monitor -HostTcp ([string]$pt.PrinterHostAddress) -IpsDoMapa @($mapa.Keys)
            $hostPorta = [string]$end.Host; $motivoEnd = [string]$end.Motivo
        }
    } catch { $monitorDec = $monitor }
    $ip = ''
    try {
        $dec = Get-DecisaoImpressora -Nome 'x' -Porta $portaLog -Monitor $monitorDec -HostPorta $hostPorta -MotivoEndereco $motivoEnd -Mapa $mapa
        $ip = [string]$dec.Ip
        if (-not $ip -and $hostPorta -match '^\d{1,3}(\.\d{1,3}){3}$') { $ip = $hostPorta }
    } catch { }
    $lista += [pscustomobject]@{ Nome = [string]$p.Name; Driver = [string]$p.DriverName; Porta = [string]$p.PortName; Monitor = $monitor; Ip = $ip }
}
$plano = @(Get-PlanoSetor -Impressoras $lista -IpSetor $cfg.Ip -Canonicas $cfg.Canonicas -DriversSetor $drivers)
foreach ($x in $plano) { Say ("  {0,-8} {1}  ({2})" -f $x.Acao, $x.Nome, $x.Motivo) }
$remover = @($plano | Where-Object { $_.Acao -eq 'remover' })
if ($Simular) { Say '  [simular] nada foi alterado.'; exit 0 }

# 3) remove, passando o padrao de quem usava a removida para a do setor
$removidas = @()
foreach ($x in $remover) {
    $sids = @(Get-SidsComPadrao -Nome $x.Nome)
    if (Remove-ImpressoraConfirmada -Nome $x.Nome -EsperaSegundos 15) {
        $removidas += $x.Nome; Say "  removida: '$($x.Nome)'"
        if ($sids.Count -and $x.PadraoPara) { Set-PadraoDosSids -Sids $sids -Nome $x.PadraoPara -Log { param($m) Say "  $m" } }
    } else { Say "  AVISO: nao consegui remover '$($x.Nome)' (trabalhos na fila?); rode de novo depois" }
}

# 4) backup.json da GPO: sem as removidas (a contingencia recria o que esta no backup e sumiu)
if ($removidas.Count -and (Test-Path -LiteralPath $bkArq)) {
    try {
        $fica = @($backup | Where-Object { $n = [string]$_.Nome; -not @($removidas | Where-Object { $_ -ieq $n }).Count })
        if ($fica.Count -ne $backup.Count) {
            Copy-Item -LiteralPath $bkArq -Destination ($bkArq + '.antes-setor') -Force
            $json = if ($fica.Count -eq 0) { '[]' } else { ConvertTo-Json -InputObject @($fica) -Depth 4 }
            [IO.File]::WriteAllText($bkArq, $json, (New-Object Text.UTF8Encoding($false)))
            Say ("  backup.json: {0} entrada(s) retirada(s)" -f ($backup.Count - $fica.Count))
        }
    } catch { Say "  AVISO: backup.json nao foi ajustado: $_" }
}

Say ''
Say 'Impressoras neste PC agora:'
Get-Printer | ForEach-Object { Say ("  {0}  [{1}]  {2}" -f $_.Name, $_.DriverName, $_.PortName) }
