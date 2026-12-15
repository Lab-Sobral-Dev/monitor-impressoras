# Acrescenta, para cada impressora de setor que o PC ja usa pelo PRINTSRV, uma segunda impressora
# '<mesmo nome> - Frente e Verso' na fila '<fila>-frente-verso' (mesmo equipamento, frente e verso e
# ajuste a pagina como padrao). Nao mexe nas impressoras que ja existem.
#  - Uma Frente e Verso por fila (duas impressoras da mesma fila no PC geram so uma).
#  - Fila que ja tem Frente e Verso no PC: nada a fazer.
#  - Contabilidade (Kyocera .20) nao tem duplex: sem Frente e Verso.
#  - Impressora que ainda nao esta no PRINTSRV (troca da GPO pendente): fica de fora; rodar de novo depois.
#  - Fila em modo driver no mapa: a Frente e Verso usa o driver original do fabricante na fila '<fila>-driver'
#    (a mesma da impressora normal), com frente e verso como padrao. Sem o driver instalado no PC: nao cria.
# Uso (PowerShell como administrador):  powershell -ExecutionPolicy Bypass -File <este arquivo> [-Simular]
param([switch]$Simular)

$ErrorActionPreference = 'Continue'
$b = [string][char]92
$BASE = 'http://192.86.221.216:631/printers/'
$SEM_DUPLEX = @('contabilidade')
$SUFIXO_FILA = '-frente-verso'
$SUFIXO_NOME = ' - Frente e Verso'
$PASTA_GPO = 'C:' + $b + 'ProgramData' + $b + 'PrintsrvGpo'

function Say($m) { Write-Host $m }

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { Say 'ERRO: abra o PowerShell como administrador.'; exit 1 }

$modulo = Join-Path $PASTA_GPO 'PrintsrvGpo.psm1'
if (-not (Test-Path -LiteralPath $modulo)) { $modulo = Join-Path $PSScriptRoot 'PrintsrvGpo.psm1' }
try { Import-Module $modulo -Force -ErrorAction Stop } catch { Say "ERRO: nao carreguei o modulo da GPO ($modulo): $_"; exit 1 }
$mod = Get-Module PrintsrvGpo

$t = New-Object Net.Sockets.TcpClient
try { $ok = $t.ConnectAsync('192.86.221.216', 631).Wait(4000) -and $t.Connected } catch { $ok = $false } finally { $t.Close() }
if (-not $ok) { Say 'ERRO: o PRINTSRV (192.86.221.216:631) nao responde agora. Nada foi alterado.'; exit 1 }

$moderno = Test-IppModernoDisponivel

# So filas de setor (mapa da GPO); outras filas do PRINTSRV (ex.: PIXMA130) ficam de fora.
$mapaArq = Join-Path $PASTA_GPO 'mapa.csv'
if (-not (Test-Path -LiteralPath $mapaArq)) { $mapaArq = Join-Path $PSScriptRoot 'mapa.csv' }
try { $mapa = Import-PrintsrvMapa -Caminho $mapaArq } catch { Say "ERRO: nao li o mapa ($mapaArq): $_"; exit 1 }
$filasDeSetor = @($mapa.Values | ForEach-Object { [string]$_.Fila })
$modoDaFila = @{}; $driversDaFila = @{}
foreach ($e in $mapa.Values) {
    $modoDaFila[[string]$e.Fila] = if ($e.Modo) { [string]$e.Modo } else { 'ipp' }
    $driversDaFila[[string]$e.Fila] = @($e.Drivers)
}
$backupGpo = @()
$bkArq = Join-Path $PASTA_GPO 'backup.json'
if (Test-Path -LiteralPath $bkArq) { try { $backupGpo = @(Read-BackupPrintsrv -Caminho $bkArq) } catch { Say "AVISO: backup.json ilegivel ($_)" } }
$SUFIXO_DRIVER = '-driver'

function Get-UrlDaImpressora($p) {
    if ([string]$p.PortName -match '^https?://') { return ([string]$p.PortName).TrimEnd('/') }
    if ([string]$p.PortName -like 'WSD-*') { return ([string](Get-UrlIppModerno -PortaNome $p.PortName)).TrimEnd('/') }
    return ''
}

# A fila existe no PRINTSRV? (nao cria impressora para fila que nao existe, ex.: almoxarifado-frente-verso fora do ar)
function Test-FilaExiste([string]$Url) {
    try {
        # O CUPS responde 200 mesmo para fila inexistente; so a existente traz o link para ela mesma.
        $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 8 -ErrorAction Stop
        $caminho = ([Uri]$Url).AbsolutePath
        $html = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { [string]$r.Content }
        return ($r.StatusCode -eq 200 -and $html -match ('HREF="' + [regex]::Escape($caminho) + '"'))
    } catch { return $false }
}

$todas = @(Get-Printer -ErrorAction Stop)
$porFila = [ordered]@{}
$jaTem = @{}
foreach ($p in $todas) {
    if (Test-ImpressoraFax -Nome $p.Name -Driver $p.DriverName) { continue }
    $url = Get-UrlDaImpressora $p
    if (-not $url.StartsWith($BASE, [StringComparison]::OrdinalIgnoreCase)) { continue }
    $fila = $url.Substring($BASE.Length)
    if ($fila -like "*$SUFIXO_DRIVER") {
        # modo driver: normal e Frente e Verso na mesma fila; a Frente e Verso se reconhece pelo nome
        $fila = $fila.Substring(0, $fila.Length - $SUFIXO_DRIVER.Length)
        if (([string]$p.Name).EndsWith($SUFIXO_NOME, [StringComparison]::OrdinalIgnoreCase)) { $jaTem[$fila] = [string]$p.Name; continue }
    } elseif ($fila -like "*$SUFIXO_FILA") { $jaTem[$fila.Substring(0, $fila.Length - $SUFIXO_FILA.Length)] = [string]$p.Name; continue }
    if ($filasDeSetor -notcontains $fila) { continue }
    if (-not $porFila.Contains($fila)) { $porFila[$fila] = @() }
    $porFila[$fila] += $p
}

Say ("{0}: {1} fila(s) do PRINTSRV neste PC" -f $env:COMPUTERNAME, $porFila.Count)
$fazer = @()
foreach ($fila in $porFila.Keys) {
    $nomes = (@($porFila[$fila]) | ForEach-Object { $_.Name }) -join ' | '
    if ($SEM_DUPLEX -contains $fila) { Say "  - $fila ($nomes): sem frente e verso nessa impressora"; continue }
    if ($jaTem.ContainsKey($fila)) { Say "  - $fila ($nomes): ja tem '$($jaTem[$fila])'"; continue }
    # Nome base: a impressora padrao de alguem, senao a primeira
    $base = @($porFila[$fila]) | Select-Object -First 1
    foreach ($p in @($porFila[$fila])) { if (@(Get-SidsComPadrao -Nome $p.Name).Count) { $base = $p; break } }
    $nome = ([string]$base.Name) + $SUFIXO_NOME
    if (Get-Printer -Name $nome -ErrorAction SilentlyContinue) { Say "  - $fila : ja existe '$nome' (outra fila); nada feito"; continue }
    if ($modoDaFila[$fila] -eq 'driver') {
        $instalados = @(Get-PrinterDriver -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Name })
        $drv = Get-DriverOriginal -Nome ([string]$base.Name) -DriverAtual ([string]$base.DriverName) -Backup $backupGpo -Aceitos $driversDaFila[$fila] -Instalados $instalados
        if ($drv -eq '') { Say "  - $fila ($nomes): o driver do fabricante nao esta instalado neste PC ($($driversDaFila[$fila] -join ' | ')); nada feito"; continue }
        $fazer += @{ Fila = $fila; Nome = $nome; Url = $BASE + $fila + $SUFIXO_DRIVER; Driver = $drv }
        Say "  - $fila ($nomes): vai ganhar '$nome' (driver $drv)"
    } else {
        $fazer += @{ Fila = $fila; Nome = $nome; Url = $BASE + $fila + $SUFIXO_FILA }
        Say "  - $fila ($nomes): vai ganhar '$nome'"
    }
}

if ($Simular) { Say '  [simular] nada foi alterado.'; exit 0 }

foreach ($f in $fazer) {
    if (-not (Test-FilaExiste $f.Url)) { Say "  AVISO: a fila $($f.Url.Substring($BASE.Length)) ainda nao existe no PRINTSRV; '$($f.Nome)' fica para depois"; continue }
    $alvo = if ($f.Driver) { @{ Tipo = 'driver'; Url = $f.Url; Driver = $f.Driver } } else { @{ Tipo = 'ipp'; Url = $f.Url; Moderno = $moderno } }
    $ok = & $mod { param($n, $al) New-ImpressoraComoAlvo -Nome $n -Alvo $al -EsperaSegundos 30 } $f.Nome $alvo
    if (-not $ok) { Say "  ERRO: nao consegui criar '$($f.Nome)' ($($f.Url))"; continue }
    try { Set-PrintConfiguration -PrinterName $f.Nome -DuplexingMode TwoSidedLongEdge -ErrorAction Stop } catch { Say "  AVISO: nao ajustei o frente e verso de '$($f.Nome)': $_" }
    Say "  criada: '$($f.Nome)' -> $($f.Url)"
}

# HP Universal colorido (6a coluna 'cor' no mapa): pela porta do PRINTSRV o driver sairia preto e branco.
if (-not $Simular) {
    try {
        $corHp = Invoke-GarantirCorHpUpd -Mapa $mapa -Impressoras @(Get-Printer -ErrorAction Stop)
        foreach ($n in $corHp.Corrigidas) { Say "  '$n': driver HP Universal marcado como colorido" }
        foreach ($e in $corHp.Erros) { Say "  AVISO: HP Universal nao marcado como colorido: $e" }
    } catch { Say "  AVISO: conferencia de cor do HP Universal nao feita: $_" }
}

Say ''
Say 'Impressoras Frente e Verso neste PC:'
Get-Printer | Where-Object { (Get-UrlDaImpressora $_) -like "*$SUFIXO_FILA" -or ([string]$_.Name).EndsWith($SUFIXO_NOME, [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object {
    $d = try { (Get-PrintConfiguration -PrinterName $_.Name -ErrorAction Stop).DuplexingMode } catch { '?' }
    Say ("  {0}  ->  {1}  ({2})" -f $_.Name, (Get-UrlDaImpressora $_), $d)
}
