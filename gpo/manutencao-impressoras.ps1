# Deixa o PC da Manutencao com exatamente duas impressoras da Canon GX7000 (.180), ambas pelo PRINTSRV:
#   'Canon GX7000 series (Manutenção)'            -> fila manutencao               (so frente)
#   'Canon GX7000 (Manutenção) - Frente e Verso'  -> fila manutencao-frente-verso  (frente e verso)
# Cada uma com porta propria. Remove as outras impressoras que apontam para a GX7000 da Manutencao
# (direto no .180 por TCP/WSD/IPP, ou no PRINTSRV pelas filas da Manutencao) e tira do backup.json da GPO
# as que removeu, para a contingencia nao recria-las. Nao mexe em fax nem em impressoras de outros equipamentos.
# Modo driver no mapa (.180): as duas usam o driver original do fabricante na fila manutencao-driver (mesma porta);
# a diferenca e so o frente e verso padrao. Sem o driver instalado no PC: nao mexe em nada.
# Uso (PowerShell como administrador):  powershell -ExecutionPolicy Bypass -File <este arquivo> [-Simular]
param([switch]$Simular)

$ErrorActionPreference = 'Continue'
$b = [string][char]92
$IP_GX = '192.86.221.180'
$BASE = 'http://192.86.221.216:631/printers/'
$DIRETA = "http://${IP_GX}:631/ipp/print"
$ALVOS = @(
    @{ Nome = 'Canon GX7000 series (Manutenção)'; Url = $BASE + 'manutencao'; Duplex = 'OneSided' },
    @{ Nome = 'Canon GX7000 (Manutenção) - Frente e Verso'; Url = $BASE + 'manutencao-frente-verso'; Duplex = 'TwoSidedLongEdge' }
)
$PASTA_GPO = 'C:' + $b + 'ProgramData' + $b + 'PrintsrvGpo'

function Say($m) { Write-Host $m }

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { Say 'ERRO: abra o PowerShell como administrador.'; exit 1 }

# Modulo da GPO: o do PC (PrintsrvGpo) ou o do NETLOGON, ao lado deste script.
$modulo = Join-Path $PASTA_GPO 'PrintsrvGpo.psm1'
if (-not (Test-Path -LiteralPath $modulo)) { $modulo = Join-Path $PSScriptRoot 'PrintsrvGpo.psm1' }
try { Import-Module $modulo -Force -ErrorAction Stop } catch { Say "ERRO: nao carreguei o modulo da GPO ($modulo): $_"; exit 1 }
$mod = Get-Module PrintsrvGpo

$t = New-Object Net.Sockets.TcpClient
try { $ok = $t.ConnectAsync('192.86.221.216', 631).Wait(4000) -and $t.Connected } catch { $ok = $false } finally { $t.Close() }
if (-not $ok) { Say 'ERRO: o PRINTSRV (192.86.221.216:631) nao responde agora. Nada foi alterado.'; exit 1 }

$moderno = Test-IppModernoDisponivel

# Modo do mapa da GPO para a GX7000 (.180): ipp (filas manutencao / manutencao-frente-verso) ou driver (manutencao-driver)
$mapaArq = Join-Path $PASTA_GPO 'mapa.csv'
if (-not (Test-Path -LiteralPath $mapaArq)) { $mapaArq = Join-Path $PSScriptRoot 'mapa.csv' }
try { $mapa = Import-PrintsrvMapa -Caminho $mapaArq } catch { Say "ERRO: nao li o mapa ($mapaArq): $_"; exit 1 }
$URLS_GX = @(($BASE + 'manutencao'), ($BASE + 'manutencao-frente-verso'), ($BASE + 'manutencao-driver'))
$DRIVER = ''
if ($mapa.ContainsKey($IP_GX) -and $mapa[$IP_GX].Modo -eq 'driver') {
    $bkLista = @()
    $bkArq = Join-Path $PASTA_GPO 'backup.json'
    if (Test-Path -LiteralPath $bkArq) { try { $bkLista = @(Read-BackupPrintsrv -Caminho $bkArq) } catch { } }
    $instalados = @(Get-PrinterDriver -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Name })
    foreach ($a in $ALVOS) {
        if ($DRIVER -eq '') { $DRIVER = Get-DriverOriginal -Nome $a.Nome -DriverAtual '' -Backup $bkLista -Aceitos @($mapa[$IP_GX].Drivers) -Instalados $instalados }
    }
    if ($DRIVER -eq '') { Say "ERRO: o driver do fabricante da GX7000 ($(@($mapa[$IP_GX].Drivers) -join ' | ')) nao esta instalado neste PC. Nada foi alterado."; exit 1 }
    foreach ($a in $ALVOS) { $a.Url = $BASE + 'manutencao-driver' }
    Say "Modo driver: driver '$DRIVER' na fila manutencao-driver"
}

function Get-UrlDaImpressora($p) {
    if ([string]$p.PortName -match '^https?://') { return [string]$p.PortName }
    if ([string]$p.PortName -like 'WSD-*') { return (Get-UrlIppModerno -PortaNome $p.PortName) }
    return ''
}

function Test-DaGxManutencao($p) {
    if (Test-ImpressoraFax -Nome $p.Name -Driver $p.DriverName) { return $false }
    $url = Get-UrlDaImpressora $p
    if ($url) { return ($url -ieq $DIRETA -or $URLS_GX -contains $url.TrimEnd('/')) }
    $porta = Get-PrinterPort -Name $p.PortName -ErrorAction SilentlyContinue
    if ($porta -and [string]$porta.PrinterHostAddress -eq $IP_GX) { return $true }
    if ($porta -and [string]$porta.PortMonitor -eq 'WSD Port Monitor') { return ((Get-IpWsdDaImpressora -NomeImpressora $p.Name) -eq $IP_GX) }
    return $false
}

function Rename-Impressora([string]$De, [string]$Para) {
    try { Rename-Printer -Name $De -NewName $Para -ErrorAction Stop }
    catch {
        $filtro = "Name='{0}'" -f ($De.Replace($b, $b + $b).Replace("'", "\'"))
        $ci = Get-CimInstance -ClassName Win32_Printer -Filter $filtro -ErrorAction SilentlyContinue
        if ($ci) { $null = Invoke-CimMethod -InputObject $ci -MethodName RenamePrinter -Arguments @{ NewPrinterName = $Para } -ErrorAction SilentlyContinue }
    }
    return [bool](Get-Printer -Name $Para -ErrorAction SilentlyContinue)
}

$todas = @(Get-Printer -ErrorAction Stop)
$daGx = @($todas | Where-Object { Test-DaGxManutencao $_ })
Say ("{0}: {1} impressora(s) da GX7000 da Manutencao encontradas" -f $env:COMPUTERNAME, $daGx.Count)
foreach ($p in $daGx) { Say ("  - {0}  [{1}]  {2}" -f $p.Name, $p.PortName, (Get-UrlDaImpressora $p)) }

# Alvo certo = existe com o nome, na URL certa, e a porta nao e usada por outra impressora.
$certos = @{}
foreach ($a in $ALVOS) {
    $p = $todas | Where-Object { $_.Name -ieq $a.Nome } | Select-Object -First 1
    if (-not $p) { continue }
    if ($DRIVER -ne '') {
        # modo driver: as duas dividem a porta da fila manutencao-driver; o que conta e a URL e o driver
        if ((Get-UrlDaImpressora $p).TrimEnd('/') -eq $a.Url -and [string]$p.DriverName -eq $DRIVER) { $certos[$a.Nome] = $true }
        continue
    }
    $outras = @($todas | Where-Object { $_.Name -ine $a.Nome -and $_.PortName -eq $p.PortName })
    if ((Get-UrlDaImpressora $p).TrimEnd('/') -eq $a.Url -and $outras.Count -eq 0) { $certos[$a.Nome] = $true }
}
$remover = @($daGx | Where-Object { $n = [string]$_.Name; -not @($certos.Keys | Where-Object { $_ -ieq $n }).Count })
$criar = @($ALVOS | Where-Object { $n = $_.Nome; -not @($certos.Keys | Where-Object { $_ -ieq $n }).Count })

foreach ($a in $ALVOS) { if (-not ($criar -contains $a)) { Say "  ok: '$($a.Nome)' ja esta certa" } }
if ($Simular) {
    foreach ($a in $criar) { Say "  [simular] criaria '$($a.Nome)' -> $($a.Url)" }
    foreach ($p in $remover) { Say "  [simular] removeria '$($p.Name)'" }
    Say '  [simular] nada foi alterado.'
    exit 0
}

# Padrao: quem tinha como padrao uma impressora que vai sair passa a ter a nova equivalente.
$padroes = @()
foreach ($p in $remover) {
    $destino = if ([string]$p.Name -match 'frente|verso|duplex') { $ALVOS[1].Nome } else { $ALVOS[0].Nome }
    foreach ($sid in @(Get-SidsComPadrao -Nome $p.Name)) { $padroes += @{ Sid = $sid; Nome = $destino } }
}

# 1) cria as que faltam com nome provisorio (o nome final ainda pode estar em uso pela antiga)
$provisorias = @{}
foreach ($a in $criar) {
    $tmp = $a.Nome + ' - nova'
    $alvo = if ($DRIVER -ne '') { @{ Tipo = 'driver'; Url = $a.Url; Driver = $DRIVER } } else { @{ Tipo = 'ipp'; Url = $a.Url; Moderno = $moderno } }
    $ok = & $mod { param($n, $al) New-ImpressoraComoAlvo -Nome $n -Alvo $al -EsperaSegundos 30 } $tmp $alvo
    if (-not $ok) { Say "ERRO: nao consegui criar '$($a.Nome)' ($($a.Url)). Nada foi removido."; exit 1 }
    $provisorias[$a.Nome] = $tmp
    Say "  criada: '$tmp' -> $($a.Url)"
}

# 2) remove as antigas
$removidas = @()
foreach ($p in $remover) {
    if (Remove-ImpressoraConfirmada -Nome $p.Name -EsperaSegundos 15) { $removidas += [string]$p.Name; Say "  removida: '$($p.Name)'" }
    else { Say "  AVISO: nao consegui remover '$($p.Name)' (remova a mao)" }
}

# 3) nome final
foreach ($a in $criar) {
    $tmp = $provisorias[$a.Nome]
    if (Get-Printer -Name $a.Nome -ErrorAction SilentlyContinue) { Say "  AVISO: '$($a.Nome)' ainda existe; a nova ficou como '$tmp'"; continue }
    if (Rename-Impressora $tmp $a.Nome) { Say "  renomeada: '$tmp' -> '$($a.Nome)'" } else { Say "  AVISO: nao consegui renomear '$tmp'" }
}

# 4) frente e verso / so frente como padrao da impressora
foreach ($a in $ALVOS) {
    if (-not (Get-Printer -Name $a.Nome -ErrorAction SilentlyContinue)) { continue }
    try { Set-PrintConfiguration -PrinterName $a.Nome -DuplexingMode $a.Duplex -ErrorAction Stop; Say "  $($a.Nome): $($a.Duplex)" }
    catch { Say "  AVISO: nao ajustei frente/verso de '$($a.Nome)': $_" }
}

# 5) padrao dos usuarios
foreach ($x in $padroes) { Set-PadraoDosSids -Sids @($x.Sid) -Nome $x.Nome -Log { param($m) Say "  $m" } }

# 6) backup.json da GPO: tira o que foi removido (senao a contingencia recria) e entradas antigas do .180
$bk = Join-Path $PASTA_GPO 'backup.json'
if (Test-Path -LiteralPath $bk) {
    try {
        $lista = @(Read-BackupPrintsrv -Caminho $bk)
        $nomesAlvo = @($ALVOS | ForEach-Object { $_.Nome })
        $fica = @($lista | Where-Object {
            $n = [string]$_.Nome
            $ehAlvo = @($nomesAlvo | Where-Object { $_ -ieq $n }).Count -gt 0
            $foi = @($removidas | Where-Object { $_ -ieq $n }).Count -gt 0
            -not $foi -and ($ehAlvo -or [string]$_.Ip -ne $IP_GX)
        })
        if ($fica.Count -ne $lista.Count) {
            Copy-Item -LiteralPath $bk -Destination ($bk + '.antes-manutencao') -Force
            $json = if ($fica.Count -eq 0) { '[]' } else { ConvertTo-Json -InputObject @($fica) -Depth 4 }
            [IO.File]::WriteAllText($bk, $json, (New-Object Text.UTF8Encoding($false)))
            Say ("  backup.json: {0} entrada(s) da GX7000 retirada(s)" -f ($lista.Count - $fica.Count))
        }
    } catch { Say "  AVISO: backup.json nao foi ajustado: $_" }
}

Say ''
Say 'Resultado:'
Get-Printer | Where-Object { Test-DaGxManutencao $_ } | ForEach-Object { Say ("  {0}  [{1}]  {2}" -f $_.Name, $_.PortName, (Get-UrlDaImpressora $_)) }
