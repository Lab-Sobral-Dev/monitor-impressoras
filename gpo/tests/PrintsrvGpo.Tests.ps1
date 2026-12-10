Import-Module "$PSScriptRoot\..\PrintsrvGpo.psm1" -Force

$mapaReal = Import-PrintsrvMapa -Caminho "$PSScriptRoot\..\mapa.csv"
# Os testes antigos descrevem o modo IPP: com o mapa real em modo driver, eles continuam valendo no modo ipp.
$mapaModoReal = @{}; foreach ($k in $mapaReal.Keys) { $mapaModoReal[$k] = $mapaReal[$k].Modo; $mapaReal[$k].Modo = 'ipp' }
$resolver = { param($n) if ($n -eq 'c00000F31EB7') { '192.86.221.130' } else { $null } }

function Decidir($monitor, $hostPorta, $porta) {
    Get-DecisaoImpressora -Nome 'Impressora X' -Porta $porta -Monitor $monitor -HostPorta $hostPorta -Mapa $mapaReal -Resolver $resolver
}

Describe 'Get-DecisaoImpressora' {
    It 'troca TCP/IP por IP no mapa' {
        $d = Decidir 'TCPMON.DLL' '192.86.221.13' '192.86.221.13'
        $d.Acao | Should Be 'trocar'
        $d.Fila | Should Be 'rh'
        $d.Ip | Should Be '192.86.221.13'
        $d.UrlPrintsrv | Should Be 'http://192.86.221.216:631/printers/rh'
        $d.UrlDireta | Should Be 'http://192.86.221.13:631/ipp/print'
    }
    It 'aceita Standard TCP/IP Port como TCP' {
        (Decidir 'Standard TCP/IP Port' '192.86.221.13' 'x').Acao | Should Be 'trocar'
    }
    It 'resolve nome de host para IP' {
        $d = Decidir 'TCPMON.DLL' 'c00000F31EB7' 'c00000F31EB7'
        $d.Acao | Should Be 'trocar'
        $d.Fila | Should Be 'ti-marketing'
        $d.Ip | Should Be '192.86.221.130'
    }
    It 'ignora host que nao resolve' {
        $d = Decidir 'TCPMON.DLL' 'nao-existe' 'nao-existe'
        $d.Acao | Should Be 'ignorar'
        $d.Motivo | Should Match 'nao resolve'
    }
    It 'ignora IP fora do mapa' {
        $d = Decidir 'TCPMON.DLL' '192.86.221.92' '192.86.221.92'
        $d.Acao | Should Be 'ignorar'
        $d.Motivo | Should Be 'ip fora do mapa'
    }
    It 'reconhece fila ja no PRINTSRV' {
        $d = Decidir 'Internet Port' '' 'http://192.86.221.216:631/printers/rh'
        $d.Acao | Should Be 'ja-no-printsrv'
        $d.Fila | Should Be 'rh'
        $d.Ip | Should Be '192.86.221.13'
    }
    It 'reconhece contingencia (URL direta)' {
        $d = Decidir 'Internet Port' '' 'http://192.86.221.13:631/ipp/print'
        $d.Acao | Should Be 'em-contingencia'
        $d.Fila | Should Be 'rh'
    }
    It 'compara URL direta sem diferenciar maiusculas' {
        (Decidir 'Internet Port' '' 'HTTP://192.86.221.13:631/IPP/PRINT').Acao | Should Be 'em-contingencia'
    }
    It 'ignora Internet Port fora do mapa' {
        $d = Decidir 'Internet Port' '' 'http://outro:631/ipp/print'
        $d.Acao | Should Be 'ignorar'
        $d.Motivo | Should Be 'url fora do mapa'
    }
    It 'ignora fila desconhecida no PRINTSRV' {
        (Decidir 'Internet Port' '' 'http://192.86.221.216:631/printers/xyz').Acao | Should Be 'ignorar'
    }
    It 'ignora monitor Local Monitor' {
        $d = Decidir 'Local Monitor' '' 'x'
        $d.Acao | Should Be 'ignorar'
        $d.Motivo | Should Match 'Local Monitor'
    }
    foreach ($m in 'WSD Port Monitor', 'Canon MFNP Port', 'EpsonNet Print Port') {
        It "troca $m com o IP lido da porta" {
            $d = Decidir $m '192.86.221.130' 'x'
            $d.Acao | Should Be 'trocar'
            $d.Fila | Should Be 'ti-marketing'
            $d.Ip | Should Be '192.86.221.130'
        }
        It "ignora $m sem IP lido da porta (sem consultar o DNS)" {
            $d = Decidir $m 'c00000F31EB7' 'x'
            $d.Acao | Should Be 'ignorar'
            $d.Motivo | Should Be 'ip da porta nao encontrado'
        }
        It "ignora $m fora do mapa" {
            (Decidir $m '192.86.221.92' 'x').Motivo | Should Be 'ip fora do mapa'
        }
    }
    It 'usa o motivo da leitura da porta quando o IP nao foi confirmado' {
        $d = Get-DecisaoImpressora -Nome 'X' -Porta 'CNMFNP_1' -Monitor 'Canon MFNP Port' -HostPorta '' -Mapa $mapaReal -MotivoEndereco 'equipamento nao respondeu'
        $d.Acao | Should Be 'ignorar'
        $d.Motivo | Should Be 'equipamento nao respondeu'
    }
    It 'ignora fax pelo driver, mesmo em TCP/IP no mapa' {
        $d = Get-DecisaoImpressora -Nome 'Canon MF650C Series' -Driver 'Canon Generic FAX Driver (FAX)' -Porta '192.86.221.130' -Monitor 'TCPMON.DLL' -HostPorta '192.86.221.130' -Mapa $mapaReal
        $d.Acao | Should Be 'ignorar'
        $d.Motivo | Should Be 'fax'
    }
    It 'ignora fax pelo nome' {
        (Get-DecisaoImpressora -Nome 'EPSON WF-C5810 Series (FAX)' -Driver 'Outro' -Porta 'x' -Monitor 'EpsonNet Print Port' -HostPorta '192.86.221.8' -Mapa $mapaReal).Motivo | Should Be 'fax'
        (Get-DecisaoImpressora -Nome 'Envio PC-FAX' -Porta 'x' -Monitor 'TCPMON.DLL' -HostPorta '192.86.221.13' -Mapa $mapaReal).Motivo | Should Be 'fax'
    }
    It 'nao confunde palavra que contem fax' {
        (Get-DecisaoImpressora -Nome 'Fairfax' -Driver 'Faxineira' -Porta 'x' -Monitor 'TCPMON.DLL' -HostPorta '192.86.221.13' -Mapa $mapaReal).Acao | Should Be 'trocar'
    }
    It 'contabilidade troca sem URL direta' {
        $d = Decidir 'TCPMON.DLL' '192.86.221.20' '192.86.221.20'
        $d.Acao | Should Be 'trocar'
        $d.UrlDireta | Should Be ''
    }
    It 'sempre devolve as seis chaves' {
        $d = Decidir 'Local Monitor' '' 'x'
        foreach ($k in 'Acao', 'Motivo', 'Ip', 'Fila', 'UrlPrintsrv', 'UrlDireta') {
            $d.ContainsKey($k) | Should Be $true
        }
        $d.Fila | Should Be ''
    }
}

Describe 'Import-PrintsrvMapa' {
    It 'ignora linha vazia e apara espacos' {
        $f = Join-Path $TestDrive 'm1.csv'
        [System.IO.File]::WriteAllText($f, "ip;fila;direta`r`n`r`n 1.2.3.4 ; abc ; http://x/y `r`n   `r`n")
        $m = Import-PrintsrvMapa -Caminho $f
        $m.Count | Should Be 1
        $m['1.2.3.4'].Fila | Should Be 'abc'
        $m['1.2.3.4'].Direta | Should Be 'http://x/y'
    }
    It 'falha sem cabecalho ip;fila;direta' {
        $f = Join-Path $TestDrive 'm2.csv'
        [System.IO.File]::WriteAllText($f, "1.2.3.4;abc;http://x/y`r`n")
        { Import-PrintsrvMapa -Caminho $f } | Should Throw
    }
    It 'le o mapa real com 13 impressoras' {
        $mapaReal.Count | Should Be 13
        $mapaReal['192.86.221.20'].Direta | Should Be ''
    }
}

Describe 'Resolve-HostIPv4' {
    It 'devolve o proprio IP para um IPv4 literal' {
        Resolve-HostIPv4 '127.0.0.1' | Should Be '127.0.0.1'
    }
}

Describe 'Get-DecisaoImpressora (endurecimento)' {
    It 'usa so o primeiro valor do resolver' {
        $r = { param($n) '192.86.221.13', '192.86.221.8' }
        $d = Get-DecisaoImpressora -Nome 'X' -Porta 'h' -Monitor 'TCPMON.DLL' -HostPorta 'h' -Mapa $mapaReal -Resolver $r
        $d.Acao | Should Be 'trocar'
        $d.Ip | Should Be '192.86.221.13'
    }
    It 'URL do PRINTSRV sem nome de fila nao e ja-no-printsrv' {
        (Decidir 'Internet Port' '' 'http://192.86.221.216:631/printers/').Acao | Should Be 'ignorar'
    }
}

Describe 'Merge-Backup' {
    It 'acrescenta entrada nova' {
        $atual = @(@{ Nome = 'A'; Data = '2026-01-01' })
        $r = @(Merge-Backup -Atual $atual -Novo @{ Nome = 'B'; Data = '2026-02-02' })
        $r.Count | Should Be 2
        $r[1].Nome | Should Be 'B'
    }
    It 'mantem a Data antiga quando o Nome se repete' {
        $atual = @(@{ Nome = 'A'; Driver = 'velho'; Data = '2026-01-01' })
        $r = @(Merge-Backup -Atual $atual -Novo @{ Nome = 'A'; Driver = 'novo'; Data = '2026-02-02' })
        $r.Count | Should Be 1
        $r[0].Data | Should Be '2026-01-01'
        $r[0].Driver | Should Be 'velho'
    }
    It 'aceita backup vazio ou nulo' {
        @(Merge-Backup -Atual $null -Novo @{ Nome = 'A' }).Count | Should Be 1
        @(Merge-Backup -Atual @() -Novo @{ Nome = 'A' }).Count | Should Be 1
    }
}

Describe 'Test-PodeMexer' {
    It 'libera sem trabalhos' { Test-PodeMexer 0 | Should Be $true }
    It 'bloqueia com trabalhos' { Test-PodeMexer 2 | Should Be $false }
}

Describe 'Get-NomeDoDevice' {
    It 'extrai o nome' { Get-NomeDoDevice 'TESTE captura,winspool,Ne22:' | Should Be 'TESTE captura' }
    It 'usa o ultimo winspool para nomes com virgula' { Get-NomeDoDevice 'a,b,winspool,Ne01:' | Should Be 'a,b' }
    It 'devolve vazio sem winspool' { Get-NomeDoDevice 'xyz' | Should Be '' }
}

Describe 'Format-LinhaRelatorio' {
    It 'monta a linha na ordem do cabecalho' {
        $l = Format-LinhaRelatorio -Data '2026-12-07 10:00:00' -Computador 'PC1' -Impressora 'Imp' -Driver 'D' -Porta 'P' -TipoPorta 'TCPMON.DLL' -Ip '1.2.3.4' -Fila 'rh' -Acao 'trocar' -Motivo ''
        $l | Should Be '2026-12-07 10:00:00;PC1;Imp;D;P;TCPMON.DLL;1.2.3.4;rh;trocar;'
    }
    It 'poe entre aspas o campo com ponto e virgula' {
        $l = Format-LinhaRelatorio -Data 'd' -Computador 'PC1' -Impressora 'a;b' -Driver 'D' -Porta 'P' -TipoPorta 'T' -Ip '' -Fila '' -Acao 'ignorar' -Motivo 'm'
        $l | Should Be 'd;PC1;"a;b";D;P;T;;;ignorar;m'
    }
    It 'duplica aspas dentro do campo' {
        $l = Format-LinhaRelatorio -Data 'd' -Computador 'c' -Impressora 'a"b' -Driver '' -Porta '' -TipoPorta '' -Ip '' -Fila '' -Acao '' -Motivo ''
        $l | Should Be 'd;c;"a""b";;;;;;;'
    }
}

Describe 'Test-DeviceEhImpressora' {
    It 'reconhece o formato winspool' { Test-DeviceEhImpressora -Valor 'A b,winspool,Ne01:' -Nome 'a B' | Should Be $true }
    It 'reconhece o formato antigo driver,porta' { Test-DeviceEhImpressora -Valor 'ZZ x,Canon UFR,192.1.1.1' -Nome 'ZZ x' | Should Be $true }
    It 'nao confunde nomes diferentes' { Test-DeviceEhImpressora -Valor 'A,b,winspool,Ne01:' -Nome 'A' | Should Be $false }
    It 'nao confunde prefixo' { Test-DeviceEhImpressora -Valor 'ZZ xy,Canon,1.1.1.1' -Nome 'ZZ x' | Should Be $false }
}

Describe 'Test-PodeMexer (fila ilegivel)' {
    It 'trata -1 (fila ilegivel) como ocupada' { Test-PodeMexer -1 | Should Be $false }
}

Describe 'Invoke-RecriarImpressora (com mocks)' {
    $url = 'http://192.86.221.216:631/printers/rh'
    $drv = 'Canon Generic Plus UFR II V240'
    $porta = '192.86.221.13'

    function Set-Cenario($ippFunciona, $voltaFunciona) {
        $global:T = @{ Ipp = $false; Add = $false; IppOk = $ippFunciona; VoltaOk = $voltaFunciona; Remocoes = 0 }
    }

    # Windows sem IPP moderno (Windows 10): porta de internet antiga via printui
    Mock -ModuleName PrintsrvGpo Test-IppModernoDisponivel { $false }
    Mock -ModuleName PrintsrvGpo Remove-Printer { $global:T.Remocoes++ ; $global:T.Ipp = $false; $global:T.Add = $false }
    Mock -ModuleName PrintsrvGpo Start-Process { if ($global:T.IppOk) { $global:T.Ipp = $true }; [pscustomobject]@{ HasExited = $true } }
    Mock -ModuleName PrintsrvGpo Get-PrinterPort { [pscustomobject]@{ Name = $porta } }
    Mock -ModuleName PrintsrvGpo Add-PrinterPort { }
    Mock -ModuleName PrintsrvGpo Add-Printer { if ($global:T.VoltaOk) { $global:T.Add = $true } }
    Mock -ModuleName PrintsrvGpo Get-Printer {
        if ($global:T.Ipp) { return [pscustomobject]@{ Name = 'ZZ'; PortName = 'http://192.86.221.216:631/printers/rh'; DriverName = 'Microsoft IPP Class Driver' } }
        if ($global:T.Add) { return [pscustomobject]@{ Name = 'ZZ'; PortName = '192.86.221.13'; DriverName = 'Canon Generic Plus UFR II V240' } }
        return $null
    }

    It "devolve 'ok' quando a impressora aparece na URL nova" {
        Set-Cenario $true $true
        Invoke-RecriarImpressora -Nome 'ZZ' -Url $url -DriverAntigo $drv -PortaAntiga $porta -IpAntigo $porta -EsperaSegundos 1 | Should Be 'ok'
        Assert-MockCalled -ModuleName PrintsrvGpo Add-Printer -Times 0
    }
    It "devolve 'revertido' quando so a volta ao driver/porta antigos funciona" {
        Set-Cenario $false $true
        Invoke-RecriarImpressora -Nome 'ZZ' -Url $url -DriverAntigo $drv -PortaAntiga $porta -IpAntigo $porta -EsperaSegundos 1 | Should Be 'revertido'
        Assert-MockCalled -ModuleName PrintsrvGpo Add-Printer -Times 1
    }
    It "devolve 'ausente' quando nada funciona" {
        Set-Cenario $false $false
        Invoke-RecriarImpressora -Nome 'ZZ' -Url $url -DriverAntigo $drv -PortaAntiga $porta -IpAntigo $porta -EsperaSegundos 1 | Should Be 'ausente'
    }
    It 'Invoke-DesfazerImpressora: ok com driver e porta do backup' {
        Set-Cenario $true $true
        Invoke-DesfazerImpressora -Nome 'ZZ' -Driver $drv -Porta $porta -Ip $porta -UrlAtual $url -EsperaSegundos 1 | Should Be 'ok'
    }
    It "Invoke-DesfazerImpressora: 'revertido' volta para a URL atual" {
        Set-Cenario $true $false
        Invoke-DesfazerImpressora -Nome 'ZZ' -Driver $drv -Porta $porta -Ip $porta -UrlAtual $url -EsperaSegundos 1 | Should Be 'revertido'
    }
}

Describe 'Test-BackupDesfazivel (com mocks)' {
    Mock -ModuleName PrintsrvGpo Get-PrinterDriver { [pscustomobject]@{ Name = 'D' } }
    Mock -ModuleName PrintsrvGpo Get-PrinterPort { [pscustomobject]@{ Name = 'P' } }
    It 'aceita entrada completa' {
        Test-BackupDesfazivel @{ Driver = 'D'; Porta = 'P'; Ip = '1.2.3.4' } | Should Be ''
    }
    It 'recusa campos vazios' {
        Test-BackupDesfazivel @{ Driver = ''; Porta = 'P'; Ip = '1.2.3.4' } | Should Match 'driver vazio'
        Test-BackupDesfazivel @{ Driver = 'D'; Porta = ''; Ip = '1.2.3.4' } | Should Match 'porta vazia'
        Test-BackupDesfazivel @{ Driver = 'D'; Porta = 'P'; Ip = '' } | Should Match 'ip vazio'
    }
    It 'recusa driver nao instalado' {
        Mock -ModuleName PrintsrvGpo Get-PrinterDriver { $null }
        Test-BackupDesfazivel @{ Driver = 'D'; Porta = 'P'; Ip = '1.2.3.4' } | Should Match 'nao esta instalado'
    }
    It 'recusa porta inexistente com ip invalido' {
        Mock -ModuleName PrintsrvGpo Get-PrinterDriver { [pscustomobject]@{ Name = 'D' } }
        Mock -ModuleName PrintsrvGpo Get-PrinterPort { $null }
        Test-BackupDesfazivel @{ Driver = 'D'; Porta = 'P'; Ip = 'abc' } | Should Match 'nao existe'
    }
}

Describe 'Test-RestamNoPrintsrv' {
    It 'e true se alguma impressora ainda esta no PRINTSRV' { Test-RestamNoPrintsrv -Acoes 'ignorar', 'ja-no-printsrv' | Should Be $true }
    It 'e true em contingencia' { Test-RestamNoPrintsrv -Acoes @('em-contingencia') | Should Be $true }
    It 'porta ilegivel (incerta) conta como restante' { Test-RestamNoPrintsrv -Acoes 'ignorar', 'incerta' | Should Be $true }
    It 'e false quando nenhuma esta' { Test-RestamNoPrintsrv -Acoes 'ignorar', 'trocar' | Should Be $false }
    It 'e false para lista vazia' { Test-RestamNoPrintsrv -Acoes @() | Should Be $false }
}

Describe 'Get-PassoContingencia' {
    function Novo($modo, $f, $s) { @{ Modo = $modo; Falhas = $f; Sucessos = $s } }
    It 'em normal, uma falha nao faz nada e conta 1' {
        $r = Get-PassoContingencia -Estado (Novo 'normal' 0 0) -Respondeu $false
        $r.Acao | Should Be 'nada'
        $r.Estado.Falhas | Should Be 1
        $r.Estado.Modo | Should Be 'normal'
    }
    It 'em normal, duas falhas seguidas vao direto' {
        $r = Get-PassoContingencia -Estado (Novo 'normal' 1 0) -Respondeu $false
        $r.Acao | Should Be 'ir-direto'
        $r.Estado.Modo | Should Be 'contingencia'
    }
    It 'falha, sucesso, falha: o sucesso zera as falhas' {
        $e = Novo 'normal' 0 0
        $r = Get-PassoContingencia -Estado $e -Respondeu $false
        $r = Get-PassoContingencia -Estado $r.Estado -Respondeu $true
        $r.Estado.Falhas | Should Be 0
        $r = Get-PassoContingencia -Estado $r.Estado -Respondeu $false
        $r.Acao | Should Be 'nada'
        $r.Estado.Modo | Should Be 'normal'
    }
    It 'em contingencia, dois sucessos voltam' {
        $r = Get-PassoContingencia -Estado (Novo 'contingencia' 0 0) -Respondeu $true
        $r.Acao | Should Be 'nada'
        $r = Get-PassoContingencia -Estado $r.Estado -Respondeu $true
        $r.Acao | Should Be 'voltar'
        $r.Estado.Modo | Should Be 'normal'
    }
    It 'em contingencia, uma falha nao faz nada e zera os sucessos' {
        $r = Get-PassoContingencia -Estado (Novo 'contingencia' 0 1) -Respondeu $false
        $r.Acao | Should Be 'nada'
        $r.Estado.Sucessos | Should Be 0
        $r.Estado.Modo | Should Be 'contingencia'
    }
    It 'nao altera o estado recebido' {
        $e = Novo 'normal' 0 0
        $null = Get-PassoContingencia -Estado $e -Respondeu $false
        $e.Falhas | Should Be 0
    }
}

Describe 'Read-EstadoContingencia / Save-EstadoContingencia' {
    $dir = Join-Path $env:TEMP ('pgpo-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    $arq = Join-Path $dir 'estado.json'
    It 'arquivo ausente: comeca normal' {
        $e = Read-EstadoContingencia -Caminho $arq
        $e.Modo | Should Be 'normal'; $e.Falhas | Should Be 0; $e.Sucessos | Should Be 0
        @($e.Pendentes).Count | Should Be 0
    }
    It 'grava e le de volta, sem deixar temporario' {
        Save-EstadoContingencia -Caminho $arq -Estado @{ Modo = 'contingencia'; Falhas = 2; Sucessos = 1; Pendentes = @('A', 'B') }
        (Test-Path "$arq.tmp") | Should Be $false
        $e = Read-EstadoContingencia -Caminho $arq
        $e.Modo | Should Be 'contingencia'; $e.Falhas | Should Be 2; $e.Sucessos | Should Be 1
        @($e.Pendentes).Count | Should Be 2
    }
    It 'um unico pendente continua lista' {
        Save-EstadoContingencia -Caminho $arq -Estado @{ Modo = 'normal'; Falhas = 0; Sucessos = 0; Pendentes = @('A') }
        @((Read-EstadoContingencia -Caminho $arq).Pendentes).Count | Should Be 1
    }
    It 'arquivo corrompido: comeca normal (falha segura)' {
        [System.IO.File]::WriteAllText($arq, '{ isto nao e json')
        $e = Read-EstadoContingencia -Caminho $arq
        $e.Modo | Should Be 'normal'
        $e.Falhas | Should Be 0
    }
    It 'modo desconhecido: comeca normal' {
        [System.IO.File]::WriteAllText($arq, '{"Modo":"xyz","Falhas":5}')
        (Read-EstadoContingencia -Caminho $arq).Modo | Should Be 'normal'
    }
    Remove-Item -LiteralPath $dir -Recurse -Force
}

Describe 'Test-PortaTcp' {
    It 'devolve false para destino que nao responde, sem travar' {
        $t = Get-Date
        Test-PortaTcp -Servidor '127.0.0.1' -Porta 1 -TimeoutMs 1000 | Should Be $false
        ((Get-Date) - $t).TotalSeconds -lt 5 | Should Be $true
    }
    It 'devolve true para porta aberta' {
        $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        $l.Start()
        try { Test-PortaTcp -Servidor '127.0.0.1' -Porta ($l.LocalEndpoint.Port) -TimeoutMs 3000 | Should Be $true }
        finally { $l.Stop() }
    }
}

Describe 'Write-LogRotativo' {
    It 'grava e rotaciona acima de 1 MB' {
        $dir = Join-Path $env:TEMP ('pgpo-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $arq = Join-Path $dir 'log.txt'
        Write-LogRotativo -Arquivo $arq -Rotulo 'T' -Msg 'ola'
        (Get-Content -LiteralPath $arq) | Should Match '\[T\] ola'
        [System.IO.File]::WriteAllText($arq, ('x' * (1MB + 10)))
        Write-LogRotativo -Arquivo $arq -Rotulo 'T' -Msg 'depois'
        (Test-Path (Join-Path $dir 'log.old.txt')) | Should Be $true
        @(Get-Content -LiteralPath $arq).Count | Should Be 1
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
}

Describe 'Invoke-TrocaComVolta: remocao nao confirmada' {
    Mock -ModuleName PrintsrvGpo Remove-Printer { throw 'falha ao remover' }
    Mock -ModuleName PrintsrvGpo Get-CimInstance { New-CimInstance -ClassName Win32_Printer -Namespace root/cimv2 -ClientOnly -Property @{ Name = 'ZZ' } }
    Mock -ModuleName PrintsrvGpo Remove-CimInstance { }
    Mock -ModuleName PrintsrvGpo Start-Process { [pscustomobject]@{ HasExited = $true } }
    Mock -ModuleName PrintsrvGpo Add-Printer { }
    Mock -ModuleName PrintsrvGpo Add-PrinterPort { }
    Mock -ModuleName PrintsrvGpo Get-PrinterPort { $null }
    Mock -ModuleName PrintsrvGpo Get-Printer { [pscustomobject]@{ Name = 'ZZ'; PortName = 'x'; DriverName = 'y' } }
    It "devolve 'mantido' e nao cria nada (printui nunca chamado)" {
        $r = Invoke-TrocaComVolta -Nome 'ZZ' -Alvo @{ Tipo = 'ipp'; Url = 'http://a/b' } -Volta @{ Tipo = 'porta'; Driver = 'D'; Porta = 'P'; Ip = '1.1.1.1' } -EsperaSegundos 1 -EsperaRemocaoSegundos 1
        $r | Should Be 'mantido'
        Assert-MockCalled -ModuleName PrintsrvGpo Start-Process -Times 0
        Assert-MockCalled -ModuleName PrintsrvGpo Add-Printer -Times 0
        Assert-MockCalled -ModuleName PrintsrvGpo Remove-Printer -Times 1 -Exactly
        Assert-MockCalled -ModuleName PrintsrvGpo Remove-CimInstance -Times 1 -Exactly
    }
}

Describe 'Invoke-TrocaComVolta: Remove-Printer falha e o WMI antigo remove' {
    # visto na MF650C: porta IPP direta com trabalhos do equipamento listados -> Remove-Printer da 0x8007000d
    $global:W = @{ Existe = $true; Ipp = $false; Filtro = '' }
    Mock -ModuleName PrintsrvGpo Remove-Printer { throw 'HRESULT 0x8007000d' }
    Mock -ModuleName PrintsrvGpo Get-CimInstance { $global:W.Filtro = $Filter; New-CimInstance -ClassName Win32_Printer -Namespace root/cimv2 -ClientOnly -Property @{ Name = 'x' } }
    Mock -ModuleName PrintsrvGpo Remove-CimInstance { $global:W.Existe = $false }
    Mock -ModuleName PrintsrvGpo Start-Process { $global:W.Ipp = $true; [pscustomobject]@{ HasExited = $true } }
    Mock -ModuleName PrintsrvGpo Get-Printer {
        if ($global:W.Ipp) { return [pscustomobject]@{ Name = "ZZ d'Agua"; PortName = 'http://a/b'; DriverName = 'Microsoft IPP Class Driver' } }
        if ($global:W.Existe) { return [pscustomobject]@{ Name = "ZZ d'Agua"; PortName = 'http://direta/ipp/print'; DriverName = 'Microsoft IPP Class Driver' } }
        return $null
    }
    It "remove pelo Win32_Printer e cria o alvo ('ok')" {
        $r = Invoke-TrocaComVolta -Nome "ZZ d'Agua" -Alvo @{ Tipo = 'ipp'; Url = 'http://a/b' } -Volta @{ Tipo = 'ipp'; Url = 'http://direta/ipp/print' } -EsperaSegundos 1 -EsperaRemocaoSegundos 1
        $r | Should Be 'ok'
        Assert-MockCalled -ModuleName PrintsrvGpo Remove-CimInstance -Times 1 -Exactly
    }
    It 'escapa o apostrofo no filtro WQL' {
        $global:W.Filtro | Should Be "Name='ZZ d\'Agua'"
    }
}

Describe 'Invoke-TrocaComVolta: sobra da tentativa nao sai' {
    $global:Fase = @{ Criou = $false }
    Mock -ModuleName PrintsrvGpo Remove-Printer { }
    Mock -ModuleName PrintsrvGpo Start-Process { $global:Fase.Criou = $true; [pscustomobject]@{ HasExited = $true } }
    Mock -ModuleName PrintsrvGpo Add-Printer { }
    Mock -ModuleName PrintsrvGpo Add-PrinterPort { }
    Mock -ModuleName PrintsrvGpo Get-PrinterPort { $null }
    Mock -ModuleName PrintsrvGpo Get-Printer {
        if (-not $global:Fase.Criou) { return $null }
        return [pscustomobject]@{ Name = 'ZZ'; PortName = 'outra'; DriverName = 'y' }
    }
    It "devolve 'mantido' antes de criar a volta" {
        $r = Invoke-TrocaComVolta -Nome 'ZZ' -Alvo @{ Tipo = 'ipp'; Url = 'http://a/b' } -Volta @{ Tipo = 'porta'; Driver = 'D'; Porta = 'P'; Ip = '1.1.1.1' } -EsperaSegundos 1 -EsperaRemocaoSegundos 1
        $r | Should Be 'mantido'
        Assert-MockCalled -ModuleName PrintsrvGpo Add-Printer -Times 0
        Assert-MockCalled -ModuleName PrintsrvGpo Start-Process -Times 1 -Exactly
    }
}

Describe 'Get-DecisaoImpressora: copia duplicada' {
    It 'ignora (Copiar n) com motivo explicito' {
        $d = Get-DecisaoImpressora -Nome 'TESTE captura (Copiar 1)' -Porta 'http://192.86.221.216:631/printers/ti-marketing' -Monitor 'Internet Port' -HostPorta '' -Mapa $mapaReal
        $d.Acao | Should Be 'ignorar'
        $d.Motivo | Should Be 'copia duplicada'
    }
    It 'ignora (Copy n)' {
        (Get-DecisaoImpressora -Nome 'X (Copy 12)' -Porta '192.86.221.13' -Monitor 'TCPMON.DLL' -HostPorta '192.86.221.13' -Mapa $mapaReal).Motivo | Should Be 'copia duplicada'
    }
    It 'nao confunde nome normal' {
        (Get-DecisaoImpressora -Nome 'Copiar 1 sala' -Porta '192.86.221.13' -Monitor 'TCPMON.DLL' -HostPorta '192.86.221.13' -Mapa $mapaReal).Acao | Should Be 'trocar'
    }
}

Describe 'retentativas da contingencia' {
    $agora = [datetime]'2026-12-07 12:00:00'
    It 'tenta sempre ate 12 falhas' { Test-PodeTentarDeNovo -Falhas 11 -Ultima '2026-12-07 11:59:00' -Agora $agora | Should Be $true }
    It 'com 12 falhas, so apos 1 hora' {
        Test-PodeTentarDeNovo -Falhas 12 -Ultima '2026-12-07 11:30:00' -Agora $agora | Should Be $false
        Test-PodeTentarDeNovo -Falhas 12 -Ultima '2026-12-07 10:59:00' -Agora $agora | Should Be $true
    }
    It 'aviso de fila ocupada: so apos 12 passadas e uma vez por hora' {
        Test-DeveAvisarSemCaptura -Ocupadas 11 -Aviso '' -Agora $agora | Should Be $false
        Test-DeveAvisarSemCaptura -Ocupadas 12 -Aviso '' -Agora $agora | Should Be $true
        Test-DeveAvisarSemCaptura -Ocupadas 13 -Aviso '2026-12-07 11:30:00' -Agora $agora | Should Be $false
        Test-DeveAvisarSemCaptura -Ocupadas 20 -Aviso '2026-12-07 10:30:00' -Agora $agora | Should Be $true
    }
    It 'contadores sobrevivem a gravacao no estado.json' {
        $dir = Join-Path $env:TEMP ('pgpo-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $arq = Join-Path $dir 'estado.json'
        Save-EstadoContingencia -Caminho $arq -Estado @{ Modo = 'normal'; Falhas = 0; Sucessos = 0; Pendentes = @('A'); Contadores = @{ A = @{ Falhas = 3; Ocupadas = 7; Ultima = '2026-12-07 11:00:00'; Aviso = '' } } }
        $e = Read-EstadoContingencia -Caminho $arq
        $e.Contadores['A'].Falhas | Should Be 3
        $e.Contadores['A'].Ocupadas | Should Be 7
        $e.Contadores['A'].Ultima | Should Be '2026-12-07 11:00:00'
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
}

Describe 'Get-ImpressorasARecuperar' {
    $bk = @(
        [pscustomobject]@{ Nome = 'A'; Driver = 'D'; Porta = 'P'; Ip = '1.1.1.1' },
        [pscustomobject]@{ Nome = 'B'; Driver = 'D'; Porta = 'P'; Ip = '1.1.1.1' },
        [pscustomobject]@{ Nome = 'C'; Driver = 'D'; Porta = 'P'; Ip = '1.1.1.1' },
        [pscustomobject]@{ Nome = 'ZZ teste gpo 1'; Driver = 'D'; Porta = 'P'; Ip = '1.1.1.1' },
        [pscustomobject]@{ Nome = 'E'; Driver = ''; Porta = 'P'; Ip = '1.1.1.1' }
    )
    It 'devolve so as do backup que nao existem' {
        $r = @(Get-ImpressorasARecuperar -Backup $bk -Existentes @('a', 'C', 'ZZ teste gpo 1'))
        $r.Count | Should Be 1
        $r[0].Nome | Should Be 'B'
    }
    It 'nao recria quando existe a copia (Copiar n) / (Copy n)' {
        $r = @(Get-ImpressorasARecuperar -Backup $bk -Existentes @('A', 'B (Copiar 1)', 'C (Copy 2)', 'ZZ teste gpo 1'))
        $r.Count | Should Be 0
    }
    It 'respeita o filtro -SomenteNomes' {
        $r = @(Get-ImpressorasARecuperar -Backup $bk -Existentes @('Outra') -Filtro 'ZZ teste gpo*')
        $r.Count | Should Be 1
        $r[0].Nome | Should Be 'ZZ teste gpo 1'
    }
    It 'ignora entrada sem driver ou porta' {
        @(Get-ImpressorasARecuperar -Backup $bk -Existentes @('Outra') -Filtro 'E').Count | Should Be 0
    }
    It 'lista de existentes vazia nunca recupera nada (spooler fora / leitura falhou)' {
        @(Get-ImpressorasARecuperar -Backup $bk -Existentes @()).Count | Should Be 0
    }
    It 'backup vazio' {
        @(Get-ImpressorasARecuperar -Backup @() -Existentes @('X')).Count | Should Be 0
    }
}

Describe 'Invoke-TrocaComVolta: reserva do backup' {
    $global:R = @{ Add = $false }
    Mock -ModuleName PrintsrvGpo Remove-Printer { $global:R.Add = $false }
    # printui nunca cria (PRINTSRV e equipamento fora)
    Mock -ModuleName PrintsrvGpo Start-Process { [pscustomobject]@{ HasExited = $true } }
    Mock -ModuleName PrintsrvGpo Get-PrinterPort { [pscustomobject]@{ Name = 'P' } }
    Mock -ModuleName PrintsrvGpo Add-PrinterPort { }
    Mock -ModuleName PrintsrvGpo Add-Printer { $global:R.Add = $true }
    Mock -ModuleName PrintsrvGpo Get-Printer {
        if ($global:R.Add) { return [pscustomobject]@{ Name = 'ZZ'; PortName = 'P'; DriverName = 'D' } }
        return $null
    }
    It "alvo e volta ipp falham: recria pelo backup e devolve 'reserva'" {
        $global:R.Add = $false
        $r = Invoke-TrocaComVolta -Nome 'ZZ' -Alvo @{ Tipo = 'ipp'; Url = 'http://a/b' } -Volta @{ Tipo = 'ipp'; Url = 'http://c/d' } `
            -Reserva @{ Tipo = 'porta'; Driver = 'D'; Porta = 'P'; Ip = '1.1.1.1' } -EsperaSegundos 1 -EsperaRemocaoSegundos 1
        $r | Should Be 'reserva'
        Assert-MockCalled -ModuleName PrintsrvGpo Start-Process -Times 2 -Exactly
        Assert-MockCalled -ModuleName PrintsrvGpo Add-Printer -Times 1 -Exactly
    }
    It "sem reserva continua 'ausente'" {
        $global:R.Add = $false
        $r = Invoke-TrocaComVolta -Nome 'ZZ' -Alvo @{ Tipo = 'ipp'; Url = 'http://a/b' } -Volta @{ Tipo = 'ipp'; Url = 'http://c/d' } -EsperaSegundos 1 -EsperaRemocaoSegundos 1
        $r | Should Be 'ausente'
    }
}

Describe 'Invoke-RecuperarDoBackup (com mocks)' {
    $global:K = @{ Add = $false; PortaCriada = $false }
    Mock -ModuleName PrintsrvGpo Get-PrinterPort { $null }
    Mock -ModuleName PrintsrvGpo Add-PrinterPort { $global:K.PortaCriada = $true }
    Mock -ModuleName PrintsrvGpo Add-Printer { $global:K.Add = $true }
    Mock -ModuleName PrintsrvGpo Get-Printer { if ($global:K.Add) { [pscustomobject]@{ Name = 'ZZ'; PortName = 'P'; DriverName = 'D' } } }
    It 'cria a porta que falta e a impressora com driver e porta do backup' {
        Invoke-RecuperarDoBackup -Entrada ([pscustomobject]@{ Nome = 'ZZ'; Driver = 'D'; Porta = 'P'; Ip = '1.1.1.1' }) -EsperaSegundos 1 | Should Be $true
        $global:K.PortaCriada | Should Be $true
        Assert-MockCalled -ModuleName PrintsrvGpo Add-Printer -Times 1 -Exactly -ParameterFilter { $Name -eq 'ZZ' -and $DriverName -eq 'D' -and $PortName -eq 'P' }
    }
}

Describe 'New-ImpressoraComoAlvo: printui' {
    It 'usa /q e mata o printui que passa do limite' {
        InModuleScope PrintsrvGpo {
            $global:P = @{ Morto = $false; Args = '' }
            Mock Start-Process {
                $global:P.Args = $ArgumentList
                $o = [pscustomobject]@{ HasExited = $false }
                $o | Add-Member -MemberType ScriptMethod -Name Kill -Value { $global:P.Morto = $true }
                $o
            }
            Mock Get-Printer { $null }
            New-ImpressoraComoAlvo -Nome 'ZZ' -Alvo @{ Tipo = 'ipp'; Url = 'http://a/b' } -EsperaSegundos 1 -LimitePrintuiSegundos 1 | Should Be $false
            $global:P.Morto | Should Be $true
            $global:P.Args | Should Match ' /q$'
        }
    }
}

Describe 'Get-HostPortaDaUrl' {
    It 'extrai host e porta' {
        $r = Get-HostPortaDaUrl 'http://192.86.221.13:631/ipp/print'
        $r.Host | Should Be '192.86.221.13'; $r.Porta | Should Be 631
    }
    It 'porta padrao do esquema' { (Get-HostPortaDaUrl 'http://x/ipp').Porta | Should Be 80 }
    It 'URL invalida devolve nulo' { Get-HostPortaDaUrl 'nao e url' | Should Be $null }
}

Describe 'Test-PodeTentarDeNovo com limite e intervalo' {
    $agora = [datetime]'2026-12-07 12:00:00'
    It 'troca horaria: 3 falhas e depois uma vez por dia' {
        Test-PodeTentarDeNovo -Falhas 2 -Ultima '2026-12-07 11:00:00' -Agora $agora -Limite 3 -IntervaloMinutos 1440 | Should Be $true
        Test-PodeTentarDeNovo -Falhas 3 -Ultima '2026-12-07 11:00:00' -Agora $agora -Limite 3 -IntervaloMinutos 1440 | Should Be $false
        Test-PodeTentarDeNovo -Falhas 3 -Ultima '2026-12-06 11:59:00' -Agora $agora -Limite 3 -IntervaloMinutos 1440 | Should Be $true
    }
}

Describe 'Get-MotivoAdiarTrocar' {
    It 'libera com PRINTSRV respondendo e modo normal' { Get-MotivoAdiarTrocar -PrintsrvResponde $true -ModoContingencia 'normal' | Should Be '' }
    It 'adia com PRINTSRV fora' { Get-MotivoAdiarTrocar -PrintsrvResponde $false -ModoContingencia 'normal' | Should Match 'PRINTSRV fora' }
    It 'adia em contingencia' { Get-MotivoAdiarTrocar -PrintsrvResponde $true -ModoContingencia 'contingencia' | Should Match 'contingencia' }
}

Describe 'Read-EstadoTrocar / Save-EstadoTrocar' {
    $dir = Join-Path $env:TEMP ('pgpo-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    $arq = Join-Path $dir 'trocar-estado.json'
    It 'ausente ou corrompido: vazio' {
        (Read-EstadoTrocar -Caminho $arq).Count | Should Be 0
        [System.IO.File]::WriteAllText($arq, '{ x')
        (Read-EstadoTrocar -Caminho $arq).Count | Should Be 0
    }
    It 'grava e le os contadores, sem temporario' {
        Save-EstadoTrocar -Caminho $arq -Contadores @{ 'ZZ a' = @{ Falhas = 2; Ultima = '2026-12-07 10:00:00' } }
        (Test-Path "$arq.tmp") | Should Be $false
        $e = Read-EstadoTrocar -Caminho $arq
        $e['ZZ a'].Falhas | Should Be 2
        $e['ZZ a'].Ultima | Should Be '2026-12-07 10:00:00'
    }
    Remove-Item -LiteralPath $dir -Recurse -Force
}

Describe 'Read-BackupPrintsrv' {
    $dir = Join-Path $env:TEMP ('pgpo-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    $arq = Join-Path $dir 'backup.json'
    It 'ausente: lista vazia' { @(Read-BackupPrintsrv -Caminho $arq).Count | Should Be 0 }
    It 'le uma unica entrada como lista' {
        [System.IO.File]::WriteAllText($arq, '[{"Nome":"A","Driver":"D","Porta":"P","Ip":"1.1.1.1"}]')
        $b = @(Read-BackupPrintsrv -Caminho $arq)
        $b.Count | Should Be 1; $b[0].Driver | Should Be 'D'
    }
    It 'ilegivel: lanca erro' {
        [System.IO.File]::WriteAllText($arq, '[{ x')
        { Read-BackupPrintsrv -Caminho $arq } | Should Throw
    }
    Remove-Item -LiteralPath $dir -Recurse -Force
}

Describe 'Test-AclEndurecida' {
    $full = [System.Security.AccessControl.FileSystemRights]::FullControl
    $oici = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    function Regra($sid, $dir, $her, $tipo = 'Allow') { [pscustomobject]@{ Sid = $sid; Direitos = $dir; Heranca = $her; Tipo = $tipo } }
    $boa = [pscustomobject]@{ DonoSid = 'S-1-5-32-544'; Protegida = $true; Regras = @((Regra 'S-1-5-18' $full $oici), (Regra 'S-1-5-32-544' $full $oici)) }
    It 'aceita a ACL endurecida' { Test-AclEndurecida -Resumo $boa | Should Be $true }
    It 'aceita dono SYSTEM' {
        $r = [pscustomobject]@{ DonoSid = 'S-1-5-18'; Protegida = $true; Regras = $boa.Regras }
        Test-AclEndurecida -Resumo $r | Should Be $true
    }
    It 'aceita a forma dividida (FullControl na pasta + GENERIC_ALL herdavel)' {
        $ga = [Enum]::ToObject([System.Security.AccessControl.FileSystemRights], 268435456)
        $r = [pscustomobject]@{ DonoSid = 'S-1-5-32-544'; Protegida = $true; Regras = @(
            (Regra 'S-1-5-18' $full 'None'), (Regra 'S-1-5-18' $ga $oici), (Regra 'S-1-5-32-544' $full 'None'), (Regra 'S-1-5-32-544' $ga $oici)) }
        Test-AclEndurecida -Resumo $r | Should Be $true
    }
    It 'recusa dono usuario' {
        $r = [pscustomobject]@{ DonoSid = 'S-1-5-21-1-2-3-1001'; Protegida = $true; Regras = $boa.Regras }
        Test-AclEndurecida -Resumo $r | Should Be $false
    }
    It 'recusa heranca ativa' {
        $r = [pscustomobject]@{ DonoSid = 'S-1-5-32-544'; Protegida = $false; Regras = $boa.Regras }
        Test-AclEndurecida -Resumo $r | Should Be $false
    }
    It 'recusa ACE extra (Users)' {
        $r = [pscustomobject]@{ DonoSid = 'S-1-5-32-544'; Protegida = $true; Regras = @($boa.Regras) + @(Regra 'S-1-5-32-545' ([System.Security.AccessControl.FileSystemRights]::ReadAndExecute) $oici) }
        Test-AclEndurecida -Resumo $r | Should Be $false
    }
    It 'recusa quando falta o Full do SYSTEM' {
        $r = [pscustomobject]@{ DonoSid = 'S-1-5-32-544'; Protegida = $true; Regras = @(Regra 'S-1-5-32-544' $full $oici) }
        Test-AclEndurecida -Resumo $r | Should Be $false
    }
    It 'recusa nulo' { Test-AclEndurecida -Resumo $null | Should Be $false }
    It 'pasta temporaria comum (ACL herdada) nao e endurecida' {
        $dir = Join-Path $env:TEMP ('pgpo-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            $res = Get-AclResumo -Caminho $dir
            $res.DonoSid | Should Match '^S-1-'
            Test-AclEndurecida -Resumo $res | Should Be $false
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force }
    }
}

Describe 'Wait-FilaVazia' {
    It 'devolve true quando a fila esvazia' {
        $global:W = 0
        Mock -ModuleName PrintsrvGpo Get-PrintJob { $global:W++; if ($global:W -lt 3) { @([pscustomobject]@{ Id = 1 }) } else { @() } }
        Wait-FilaVazia -Nome 'ZZ' -EsperaSegundos 10 | Should Be $true
    }
    It 'devolve false quando nao esvazia no prazo' {
        Mock -ModuleName PrintsrvGpo Get-PrintJob { @([pscustomobject]@{ Id = 1 }) }
        Wait-FilaVazia -Nome 'ZZ' -EsperaSegundos 1 | Should Be $false
    }
}

Describe 'Test-TrabalhoNoPc' {
    It 'trabalho do spooler do PC (tipo de dados e data de envio) conta' {
        Test-TrabalhoNoPc ([pscustomobject]@{ Datatype = 'RAW'; SubmittedTime = (Get-Date) }) | Should Be $true
    }
    It 'trabalho do equipamento ainda ativo (com data, sem tipo) nao conta' {
        # visto na MF650C: 13 document Error 08/12/2026 09:13:54, Datatype vazio
        Test-TrabalhoNoPc ([pscustomobject]@{ Datatype = ''; SubmittedTime = (Get-Date); DocumentName = 'document' }) | Should Be $false
    }
    It 'trabalho da fila do equipamento (sem tipo nem data) nao conta' {
        Test-TrabalhoNoPc ([pscustomobject]@{ Datatype = ''; SubmittedTime = $null; DocumentName = 'document' }) | Should Be $false
    }
    It 'data minima nao conta' {
        Test-TrabalhoNoPc ([pscustomobject]@{ Datatype = $null; SubmittedTime = [datetime]::MinValue }) | Should Be $false
    }
}

Describe 'Get-QtdTrabalhosNoPc' {
    It 'ignora os trabalhos da fila do equipamento' {
        Mock -ModuleName PrintsrvGpo Get-PrintJob {
            [pscustomobject]@{ Id = 5; Datatype = ''; SubmittedTime = $null }
            [pscustomobject]@{ Id = 9; Datatype = ''; SubmittedTime = $null }
            [pscustomobject]@{ Id = 13; Datatype = ''; SubmittedTime = (Get-Date) }
            [pscustomobject]@{ Id = 2; Datatype = 'NT EMF 1.008'; SubmittedTime = (Get-Date) }
        }
        Get-QtdTrabalhosNoPc 'ZZ' | Should Be 1
    }
    It 'so trabalhos do equipamento: zero' {
        Mock -ModuleName PrintsrvGpo Get-PrintJob { [pscustomobject]@{ Id = 5; Datatype = ''; SubmittedTime = $null } }
        Get-QtdTrabalhosNoPc 'ZZ' | Should Be 0
    }
    It 'fila vazia: zero' {
        Mock -ModuleName PrintsrvGpo Get-PrintJob { }
        Get-QtdTrabalhosNoPc 'ZZ' | Should Be 0
    }
    It 'fila ilegivel: -1' {
        Mock -ModuleName PrintsrvGpo Get-PrintJob { throw 'spooler fora' }
        Get-QtdTrabalhosNoPc 'ZZ' | Should Be -1
    }
}

Describe 'Test-PortaPodeSerGerenciada' {
    It 'porta de internet pode ser do PRINTSRV ou contingencia' {
        Test-PortaPodeSerGerenciada 'http://192.86.221.216:631/printers/rh' | Should Be $true
        Test-PortaPodeSerGerenciada 'HTTP://192.86.221.13:631/ipp/print' | Should Be $true
    }
    It 'porta WSD (visto: Canon GX7000 series-2 com porta sumida) nao e gerenciada' {
        Test-PortaPodeSerGerenciada 'WSD-2a413126-0d86-4b1c-941a-c26dd9bd5578' | Should Be $false
    }
    It 'porta TCP/IP ou vazia nao e gerenciada' {
        Test-PortaPodeSerGerenciada '192.86.221.13' | Should Be $false
        Test-PortaPodeSerGerenciada '' | Should Be $false
    }
}

Describe 'ConvertFrom-EnderecoMfnp' {
    It 'converte o numero com sinal do registro' { ConvertFrom-EnderecoMfnp -2099423552 | Should Be '192.86.221.130' }
    It 'converte o numero sem sinal' { ConvertFrom-EnderecoMfnp 2195543744 | Should Be '192.86.221.130' }
    It 'converte numero positivo' { ConvertFrom-EnderecoMfnp 1675450048 | Should Be '192.86.221.99' }
    It 'zero ou vazio da vazio' {
        ConvertFrom-EnderecoMfnp 0 | Should Be ''
        ConvertFrom-EnderecoMfnp $null | Should Be ''
        ConvertFrom-EnderecoMfnp 'abc' | Should Be ''
    }
}

Describe 'Test-MacIgual' {
    It 'ignora separadores e maiusculas' {
        Test-MacIgual '6C-F2-D8-1A-69-C0' '6cf2d81a69c0' | Should Be $true
        Test-MacIgual 'A4D73C7800A1' 'a4:d7:3c:78:00:a1' | Should Be $true
    }
    It 'diferentes ou vazios nao conferem' {
        Test-MacIgual '6C-F2-D8-1A-69-C0' '6C-F2-D8-1A-C6-7E' | Should Be $false
        Test-MacIgual '' '' | Should Be $false
        Test-MacIgual '6C-F2-D8-1A-69-C0' $null | Should Be $false
    }
}

Describe 'Get-EnderecoDaPorta' {
    $ips = @('192.86.221.130', '192.86.221.99')
    It 'TCP/IP usa o endereco da porta' {
        (Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'p' -Monitor 'TCPMON.DLL' -HostTcp 'h1' -IpsDoMapa $ips).Host | Should Be 'h1'
    }
    It 'Internet Port e outros nao tem endereco' {
        $e = Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'p' -Monitor 'Local Monitor' -HostTcp 'h1' -IpsDoMapa $ips
        $e.Host | Should Be ''
        $e.Motivo | Should Be ''
    }
    Context 'Canon MFNP' {
        Mock Get-RegistroPorta -ModuleName PrintsrvGpo { [pscustomobject]@{ TargetAddress = -2099423552; TargetMAC = '6C-F2-D8-1A-69-C0' } }
        It 'usa o IP quando o MAC confere' {
            Mock Get-MacNoIp -ModuleName PrintsrvGpo { '6C-F2-D8-1A-69-C0' }
            $e = Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'CNMFNP_1' -Monitor 'Canon MFNP Port' -IpsDoMapa $ips
            $e.Host | Should Be '192.86.221.130'
            $e.Motivo | Should Be ''
        }
        It 'recusa quando o IP agora e de outro equipamento' {
            Mock Get-MacNoIp -ModuleName PrintsrvGpo { '11-22-33-44-55-66' }
            $e = Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'CNMFNP_1' -Monitor 'Canon MFNP Port' -IpsDoMapa $ips
            $e.Host | Should Be ''
            $e.Motivo | Should Match 'outro equipamento'
        }
        It 'recusa quando o equipamento nao responde' {
            Mock Get-MacNoIp -ModuleName PrintsrvGpo { '' }
            $e = Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'CNMFNP_1' -Monitor 'Canon MFNP Port' -IpsDoMapa $ips
            $e.Host | Should Be ''
            $e.Motivo | Should Match 'nao respondeu'
        }
        It 'IP fora do mapa nao precisa confirmar MAC' {
            Mock Get-MacNoIp -ModuleName PrintsrvGpo { throw 'nao devia chamar' }
            $e = Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'CNMFNP_1' -Monitor 'Canon MFNP Port' -IpsDoMapa @('192.86.221.13')
            $e.Host | Should Be '192.86.221.130'
        }
    }
    Context 'EpsonNet' {
        Mock Get-RegistroPorta -ModuleName PrintsrvGpo { [pscustomobject]@{ IpAddress = '192.86.221.99'; MacAddress = '6CF2D81AC67E' } }
        Mock Get-MacNoIp -ModuleName PrintsrvGpo { '6C-F2-D8-1A-C6-7E' }
        It 'le IP e MAC do registro' {
            (Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'EP1' -Monitor 'EpsonNet Print Port' -IpsDoMapa $ips).Host | Should Be '192.86.221.99'
        }
    }
    Context 'porta sem registro' {
        Mock Get-RegistroPorta -ModuleName PrintsrvGpo { $null }
        It 'devolve motivo' {
            $e = Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'CNMFNP_1' -Monitor 'Canon MFNP Port' -IpsDoMapa $ips
            $e.Host | Should Be ''
            $e.Motivo | Should Be 'ip da porta nao encontrado'
        }
    }
    Context 'EpsonNet sem IP no registro, IP no nome da porta' {
        Mock Get-RegistroPorta -ModuleName PrintsrvGpo { [pscustomobject]@{ IpAddress = ''; MacAddress = '' } }
        It 'usa o IP do nome quando o equipamento responde' {
            Mock Get-MacNoIp -ModuleName PrintsrvGpo { '64-EB-8C-AD-9A-2B' }
            $e = Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome '192.86.221.99:WF-C5790 SERIES' -Monitor 'EpsonNet Print Port' -IpsDoMapa $ips
            $e.Host | Should Be '192.86.221.99'
            $e.Motivo | Should Be ''
        }
        It 'nao troca se o IP do mapa nao responde' {
            Mock Get-MacNoIp -ModuleName PrintsrvGpo { '' }
            $e = Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome '192.86.221.99:WF-C5790 SERIES' -Monitor 'EpsonNet Print Port' -IpsDoMapa $ips
            $e.Host | Should Be ''
            $e.Motivo | Should Match 'nao respondeu'
        }
        It 'IP fora do mapa: devolve o IP (decisao ignora depois)' {
            Mock Get-MacNoIp -ModuleName PrintsrvGpo { '' }
            (Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome '192.86.221.96:WF-C5790 SERIES' -Monitor 'EpsonNet Print Port' -IpsDoMapa $ips).Host | Should Be '192.86.221.96'
        }
        It 'nome sem IP: motivo' {
            (Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'EP7800A1:WF-C5810 SERIES' -Monitor 'EpsonNet Print Port' -IpsDoMapa $ips).Motivo | Should Be 'ip da porta nao encontrado'
        }
        It 'so vale para EpsonNet' {
            Mock Get-RegistroPorta -ModuleName PrintsrvGpo { $null }
            (Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome '192.86.221.99:X' -Monitor 'Canon MFNP Port' -IpsDoMapa $ips).Motivo | Should Be 'ip da porta nao encontrado'
        }
    }
    Context 'WSD' {
        It 'usa o IP do dispositivo presente' {
            Mock Get-IpWsdDaImpressora -ModuleName PrintsrvGpo { '192.86.221.99' }
            (Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'WSD-1' -Monitor 'WSD Port Monitor' -IpsDoMapa $ips).Host | Should Be '192.86.221.99'
        }
        It 'dispositivo ausente: motivo' {
            Mock Get-IpWsdDaImpressora -ModuleName PrintsrvGpo { '' }
            $e = Get-EnderecoDaPorta -NomeImpressora 'a' -PortaNome 'WSD-1' -Monitor 'WSD Port Monitor' -IpsDoMapa $ips
            $e.Host | Should Be ''
            $e.Motivo | Should Match 'WSD'
        }
    }
}

Describe 'Get-CandidatosMac' {
    It 'acha MAC completo no fim do UUID e no nome' {
        $c = Get-CandidatosMac @('URN:UUID:6D4FF0CE-6B11-11D8-8020-6CF2D81AC67E/URI:X', 'GX7000 series _542368CBA633')
        $c -contains '6CF2D81AC67E' | Should Be $true
        $c -contains '542368CBA633' | Should Be $true
    }
    It 'acha o final do MAC entre parenteses e MAC com separador' {
        $c = Get-CandidatosMac @('Canon MF650C Series (1a:69:c0)', 'mac a4-d7-3c-78-00-a1')
        $c -contains '1A69C0' | Should Be $true
        $c -contains 'A4D73C7800A1' | Should Be $true
    }
    It 'ignora zeros e texto sem MAC' {
        @(Get-CandidatosMac @('000000000000', 'Microsoft Print to PDF', '')).Count | Should Be 0
    }
}

Describe 'Test-MacNosCandidatos' {
    It 'confere MAC completo ou pelo final' {
        Test-MacNosCandidatos '6C-F2-D8-1A-69-C0' @('6CF2D81A69C0') | Should Be $true
        Test-MacNosCandidatos '6C-F2-D8-1A-69-C0' @('1A69C0') | Should Be $true
    }
    It 'nao confere MAC diferente, vazio ou zerado' {
        Test-MacNosCandidatos '6C-F2-D8-1A-C6-7E' @('1A69C0', '6CF2D81A69C0') | Should Be $false
        Test-MacNosCandidatos '' @('1A69C0') | Should Be $false
        Test-MacNosCandidatos '00-00-00-00-00-00' @('000000') | Should Be $false
        Test-MacNosCandidatos '6C-F2-D8-1A-69-C0' @() | Should Be $false
    }
}

Describe 'Get-IpWsdDaImpressora' {
    It 'dispositivo presente: usa o IP dele sem conferir MAC' {
        Mock Get-DispositivosWsd -ModuleName PrintsrvGpo { @(@{ Status = 'OK'; Ips = @('192.86.221.99'); Textos = @('x') }) }
        Mock Get-MacNoIp -ModuleName PrintsrvGpo { throw 'nao devia chamar' }
        Get-IpWsdDaImpressora -NomeImpressora 'a' | Should Be '192.86.221.99'
    }
    It 'ausente: usa o ultimo IP se o MAC que responde bate com o nome' {
        Mock Get-DispositivosWsd -ModuleName PrintsrvGpo { @(@{ Status = 'Unknown'; Ips = @('192.86.221.130'); Textos = @('MF650C Series') }) }
        Mock Get-MacNoIp -ModuleName PrintsrvGpo { '6C-F2-D8-1A-69-C0' }
        Get-IpWsdDaImpressora -NomeImpressora 'Canon MF650C Series (1a:69:c0)' | Should Be '192.86.221.130'
    }
    It 'ausente: recusa se o MAC nao bate' {
        Mock Get-DispositivosWsd -ModuleName PrintsrvGpo { @(@{ Status = 'Unknown'; Ips = @('192.86.221.130'); Textos = @('GX7000 series _542368CBA633') }) }
        Mock Get-MacNoIp -ModuleName PrintsrvGpo { '6C-F2-D8-1A-69-C0' }
        Get-IpWsdDaImpressora -NomeImpressora 'Canon GX7000' | Should Be ''
    }
    It 'ausente sem MAC conhecido: recusa sem pingar' {
        Mock Get-DispositivosWsd -ModuleName PrintsrvGpo { @(@{ Status = 'Unknown'; Ips = @('192.86.221.130'); Textos = @('Impressora') }) }
        Mock Get-MacNoIp -ModuleName PrintsrvGpo { throw 'nao devia chamar' }
        Get-IpWsdDaImpressora -NomeImpressora 'Impressora' | Should Be ''
    }
    It 'ausente que nao responde: recusa' {
        Mock Get-DispositivosWsd -ModuleName PrintsrvGpo { @(@{ Status = 'Unknown'; Ips = @('192.86.221.111'); Textos = @('GX7000 series _542368CBA633') }) }
        Mock Get-MacNoIp -ModuleName PrintsrvGpo { '' }
        Get-IpWsdDaImpressora -NomeImpressora 'Canon GX7000' | Should Be ''
    }
    It 'sem dispositivo: vazio' {
        Mock Get-DispositivosWsd -ModuleName PrintsrvGpo { @() }
        Get-IpWsdDaImpressora -NomeImpressora 'a' | Should Be ''
    }
}

Describe 'Get-PortaLogica' {
    It 'porta IPP moderna vira Internet Port com a URL do dispositivo' {
        Mock Get-UrlIppModerno -ModuleName PrintsrvGpo { 'http://192.86.221.216:631/printers/rh' }
        $r = Get-PortaLogica -PortaNome 'WSD-48fa' -Monitor 'WSD Port Monitor'
        $r.Porta | Should Be 'http://192.86.221.216:631/printers/rh'
        $r.Monitor | Should Be 'Internet Port'
        $r.Moderno | Should Be $true
    }
    It 'IPP moderno direto no equipamento (nao PRINTSRV) fica como WSD' {
        Mock Get-UrlIppModerno -ModuleName PrintsrvGpo { 'http://192.86.221.97:631/ipp/print' }
        $r = Get-PortaLogica -PortaNome 'WSD-9' -Monitor 'WSD Port Monitor'
        $r.Porta | Should Be 'WSD-9'; $r.Monitor | Should Be 'WSD Port Monitor'; $r.Moderno | Should Be $false
    }
    It 'WSD comum (sem URL IPP) fica como esta' {
        Mock Get-UrlIppModerno -ModuleName PrintsrvGpo { '' }
        $r = Get-PortaLogica -PortaNome 'WSD-48fa' -Monitor 'WSD Port Monitor'
        $r.Porta | Should Be 'WSD-48fa'; $r.Monitor | Should Be 'WSD Port Monitor'; $r.Moderno | Should Be $false
    }
    It 'outros monitores nao consultam o dispositivo' {
        Mock Get-UrlIppModerno -ModuleName PrintsrvGpo { throw 'nao devia chamar' }
        $r = Get-PortaLogica -PortaNome 'http://x/printers/rh' -Monitor 'Internet Port'
        $r.Porta | Should Be 'http://x/printers/rh'; $r.Moderno | Should Be $false
    }
}

Describe 'Test-ImpressoraComoAlvo (ipp moderno)' {
    $url = 'http://192.86.221.216:631/printers/rh'
    It 'alvo moderno exige a URL no dispositivo IPP' {
        Mock Get-Printer -ModuleName PrintsrvGpo { [pscustomobject]@{ Name = 'a'; PortName = 'WSD-1'; DriverName = 'Microsoft IPP Class Driver' } }
        Mock Get-UrlIppModerno -ModuleName PrintsrvGpo { 'http://192.86.221.216:631/printers/rh' }
        Test-ImpressoraComoAlvo -Nome 'a' -Alvo @{ Tipo = 'ipp'; Url = $url; Moderno = $true } | Should Be $true
    }
    It 'alvo moderno nao aceita a porta antiga com a mesma URL' {
        Mock Get-Printer -ModuleName PrintsrvGpo { [pscustomobject]@{ Name = 'a'; PortName = 'http://192.86.221.216:631/printers/rh' } }
        Mock Get-UrlIppModerno -ModuleName PrintsrvGpo { '' }
        Test-ImpressoraComoAlvo -Nome 'a' -Alvo @{ Tipo = 'ipp'; Url = $url; Moderno = $true } | Should Be $false
    }
    It 'alvo antigo exige a porta com a URL' {
        Mock Get-Printer -ModuleName PrintsrvGpo { [pscustomobject]@{ Name = 'a'; PortName = 'WSD-1' } }
        Mock Get-UrlIppModerno -ModuleName PrintsrvGpo { 'http://192.86.221.216:631/printers/rh' }
        Test-ImpressoraComoAlvo -Nome 'a' -Alvo @{ Tipo = 'ipp'; Url = $url; Moderno = $false } | Should Be $false
    }
    It 'sem preferencia aceita qualquer um dos dois' {
        Mock Get-Printer -ModuleName PrintsrvGpo { [pscustomobject]@{ Name = 'a'; PortName = 'WSD-1' } }
        Mock Get-UrlIppModerno -ModuleName PrintsrvGpo { 'http://192.86.221.216:631/printers/rh' }
        Test-ImpressoraComoAlvo -Nome 'a' -Alvo @{ Tipo = 'ipp'; Url = $url } | Should Be $true
    }
}

Describe 'Test-DeveAtualizarParaModerno' {
    It 'no PRINTSRV pela porta antiga, com IPP moderno disponivel: atualiza' {
        Test-DeveAtualizarParaModerno -Acao 'ja-no-printsrv' -Moderno $false -Disponivel $true | Should Be $true
    }
    It 'ja moderna, sem suporte, ou fora do PRINTSRV: nao atualiza' {
        Test-DeveAtualizarParaModerno -Acao 'ja-no-printsrv' -Moderno $true -Disponivel $true | Should Be $false
        Test-DeveAtualizarParaModerno -Acao 'ja-no-printsrv' -Moderno $false -Disponivel $false | Should Be $false
        Test-DeveAtualizarParaModerno -Acao 'em-contingencia' -Moderno $false -Disponivel $true | Should Be $false
        Test-DeveAtualizarParaModerno -Acao 'trocar' -Moderno $false -Disponivel $true | Should Be $false
    }
}

Describe 'Test-PortaPodeSerGerenciada (IPP moderno)' {
    It 'porta WSD com IPP PortId e gerenciada' {
        Mock Test-PortaIppModerna -ModuleName PrintsrvGpo { $true }
        Test-PortaPodeSerGerenciada 'WSD-48fa' | Should Be $true
    }
    It 'porta WSD comum nao e' {
        Mock Test-PortaIppModerna -ModuleName PrintsrvGpo { $false }
        Test-PortaPodeSerGerenciada 'WSD-48fa' | Should Be $false
    }
}

Describe 'Recriacao pelo IPP moderno (com mocks)' {
    $url = 'http://192.86.221.216:631/printers/rh'
    Mock -ModuleName PrintsrvGpo Test-IppModernoDisponivel { $true }
    Mock -ModuleName PrintsrvGpo Remove-Printer { $global:M.Existe = $false; $global:M.Moderna = $false }
    Mock -ModuleName PrintsrvGpo Start-Process { if ($global:M.AntigaOk) { $global:M.Existe = $true; $global:M.Moderna = $false }; [pscustomobject]@{ HasExited = $true } }
    Mock -ModuleName PrintsrvGpo Add-Printer { if ($IppURL -and $global:M.ModernaOk) { $global:M.Existe = $true; $global:M.Moderna = $true } }
    Mock -ModuleName PrintsrvGpo Get-Printer {
        if (-not $global:M.Existe) { return $null }
        if ($global:M.Moderna) { return [pscustomobject]@{ Name = 'ZZ'; PortName = 'WSD-1'; DriverName = 'Microsoft IPP Class Driver' } }
        return [pscustomobject]@{ Name = 'ZZ'; PortName = 'http://192.86.221.216:631/printers/rh'; DriverName = 'Microsoft IPP Class Driver' }
    }
    Mock -ModuleName PrintsrvGpo Get-UrlIppModerno { if ($PortaNome -eq 'WSD-1') { 'http://192.86.221.216:631/printers/rh' } else { '' } }

    It 'troca nova usa Add-Printer -IppURL' {
        $global:M = @{ Existe = $true; Moderna = $false; ModernaOk = $true; AntigaOk = $true }
        Invoke-RecriarImpressora -Nome 'ZZ' -Url $url -DriverAntigo 'D' -PortaAntiga '1.2.3.4' -IpAntigo '1.2.3.4' -EsperaSegundos 1 -EsperaModernoSegundos 1 | Should Be 'ok'
        Assert-MockCalled -ModuleName PrintsrvGpo Add-Printer -Times 1 -ParameterFilter { $IppURL -eq 'http://192.86.221.216:631/printers/rh' }
        $global:M.Moderna | Should Be $true
    }
    It 'troca nova: se o moderno falha, fica no PRINTSRV pela porta antiga (nao volta a original)' {
        $global:M = @{ Existe = $true; Moderna = $false; ModernaOk = $false; AntigaOk = $true }
        Invoke-RecriarImpressora -Nome 'ZZ' -Url $url -DriverAntigo 'D' -PortaAntiga 'WSD-9' -IpAntigo '1.2.3.4' -EsperaSegundos 1 -EsperaModernoSegundos 1 | Should Be 'ok'
        $global:M.Existe | Should Be $true
        $global:M.Moderna | Should Be $false
    }
    It 'atualizar: porta antiga vira IPP moderno' {
        $global:M = @{ Existe = $true; Moderna = $false; ModernaOk = $true; AntigaOk = $true }
        Invoke-AtualizarParaModerno -Nome 'ZZ' -Url $url -EsperaSegundos 1 | Should Be 'ok'
        $global:M.Moderna | Should Be $true
    }
    It 'atualizar: se o moderno falha, volta a porta antiga' {
        $global:M = @{ Existe = $true; Moderna = $false; ModernaOk = $false; AntigaOk = $true }
        Invoke-AtualizarParaModerno -Nome 'ZZ' -Url $url -EsperaSegundos 1 | Should Be 'revertido'
        $global:M.Existe | Should Be $true
        $global:M.Moderna | Should Be $false
    }
}

Describe 'Segunda impressora na mesma fila (IPP moderno)' {
    $url = 'http://192.86.221.216:631/printers/qualidade'
    Mock -ModuleName PrintsrvGpo Test-IppModernoDisponivel { $true }
    Mock -ModuleName PrintsrvGpo Get-UrlIppModerno { if ($PortaNome -eq 'WSD-1') { 'http://192.86.221.216:631/printers/qualidade' } else { '' } }
    Mock -ModuleName PrintsrvGpo Remove-Printer { $global:S.B = $null }
    Mock -ModuleName PrintsrvGpo Start-Process { [pscustomobject]@{ HasExited = $true } }
    Mock -ModuleName PrintsrvGpo Add-Printer { if ($PortName -eq 'WSD-1') { $global:S.B = 'WSD-1' } }
    Mock -ModuleName PrintsrvGpo Get-Printer {
        $l = @([pscustomobject]@{ Name = 'A'; PortName = 'WSD-1'; DriverName = 'Microsoft IPP Class Driver' })
        if ($global:S.B) { $l += [pscustomobject]@{ Name = 'B'; PortName = $global:S.B; DriverName = 'Microsoft IPP Class Driver' } }
        if ($Name) { return @($l | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1 }
        return $l
    }
    It 'acha a porta moderna ja usada pela fila' {
        $global:S = @{ B = $null }
        Get-PortaIppModernaDaUrl -Url $url -Exceto 'B' | Should Be 'WSD-1'
        Get-PortaIppModernaDaUrl -Url $url -Exceto 'A' | Should Be ''
    }
    It 'cria a segunda compartilhando a porta, sem -IppURL' {
        $global:S = @{ B = $null }
        InModuleScope PrintsrvGpo { New-ImpressoraComoAlvo -Nome 'B' -Alvo @{ Tipo = 'ipp'; Url = 'http://192.86.221.216:631/printers/qualidade'; Moderno = $true } -EsperaSegundos 1 } | Should Be $true
        Assert-MockCalled -ModuleName PrintsrvGpo Add-Printer -Times 1 -ParameterFilter { $PortName -eq 'WSD-1' -and $DriverName -eq 'Microsoft IPP Class Driver' }
        Assert-MockCalled -ModuleName PrintsrvGpo Add-Printer -Times 0 -ParameterFilter { $IppURL }
    }
}

Describe 'Impressora criada com o nome da fila (orfa)' {
    $url = 'http://192.86.221.216:631/printers/qualidade'
    Mock -ModuleName PrintsrvGpo Get-UrlIppModerno { if ($PortaNome -eq 'WSD-1') { 'http://192.86.221.216:631/printers/qualidade' } else { '' } }
    Mock -ModuleName PrintsrvGpo Rename-Printer { $global:O.Nome = $NewName }
    Mock -ModuleName PrintsrvGpo Add-Printer { }
    Mock -ModuleName PrintsrvGpo Get-Printer {
        $l = @([pscustomobject]@{ Name = $global:O.Nome; PortName = $global:O.Porta; DriverName = 'Microsoft IPP Class Driver' })
        if ($Name) { return @($l | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1 }
        return $l
    }
    It 'acha a orfa no IPP moderno da mesma URL' {
        $global:O = @{ Nome = 'qualidade'; Porta = 'WSD-1' }
        Get-ImpressoraOrfaDaFila -Url $url -Exceto 'Canon DT' | Should Be 'qualidade'
    }
    It 'ignora impressora com nome de fila fora do IPP moderno' {
        $global:O = @{ Nome = 'qualidade'; Porta = 'IP_1.2.3.4' }
        Get-ImpressoraOrfaDaFila -Url $url -Exceto 'Canon DT' | Should Be ''
        Invoke-AdotarOrfa -Nome 'Canon DT' -Url $url | Should Be $false
        Assert-MockCalled -ModuleName PrintsrvGpo Rename-Printer -Times 0
    }
    It 'adota: renomeia para o nome antigo' {
        $global:O = @{ Nome = 'qualidade'; Porta = 'WSD-1' }
        Invoke-AdotarOrfa -Nome 'Canon DT' -Url $url | Should Be $true
        $global:O.Nome | Should Be 'Canon DT'
    }
    It 'na troca, adota a orfa em vez de criar outra' {
        $global:O = @{ Nome = 'qualidade'; Porta = 'WSD-1' }
        InModuleScope PrintsrvGpo { New-ImpressoraComoAlvo -Nome 'Canon DT' -Alvo @{ Tipo = 'ipp'; Url = 'http://192.86.221.216:631/printers/qualidade'; Moderno = $true } -EsperaSegundos 1 } | Should Be $true
        Assert-MockCalled -ModuleName PrintsrvGpo Add-Printer -Times 0
        $global:O.Nome | Should Be 'Canon DT'
    }
}

Describe 'Copia com nome de fila ao lado da impressora de sempre' {
    Mock -ModuleName PrintsrvGpo Get-UrlIppModerno { if ($PortaNome -eq 'WSD-1') { 'http://192.86.221.216:631/printers/qualidade' } elseif ($PortaNome -eq 'WSD-2') { 'http://192.86.221.216:631/printers/rh' } else { '' } }
    It 'acha a copia que divide a porta com outra' {
        Mock -ModuleName PrintsrvGpo Get-Printer { @(
            [pscustomobject]@{ Name = 'qualidade'; PortName = 'WSD-1' },
            [pscustomobject]@{ Name = 'Canon DT'; PortName = 'WSD-1' },
            [pscustomobject]@{ Name = 'rh'; PortName = 'WSD-2' }) }
        $r = @(Get-OrfasDuplicadas)
        $r.Count | Should Be 1
        $r[0].Orfa | Should Be 'qualidade'
        $r[0].Outra | Should Be 'Canon DT'
    }
    It 'copia sozinha na porta nao e duplicada' {
        Mock -ModuleName PrintsrvGpo Get-Printer { @([pscustomobject]@{ Name = 'rh'; PortName = 'WSD-2' }) }
        @(Get-OrfasDuplicadas).Count | Should Be 0
    }
}


# ---------------------------------------------------------------------------------------------
# Modo driver (driver original no PC, porta de internet na fila <fila>-driver do PRINTSRV)
# ---------------------------------------------------------------------------------------------
function New-MapaDriver {
    $f = Join-Path $TestDrive 'mapa-driver.csv'
    [System.IO.File]::WriteAllText($f, ("ip;fila;direta;modo;drivers`n" +
        "192.86.221.99;qualidade;http://192.86.221.99:631/ipp/print;driver;Canon Generic Plus UFR II V240|Canon Generic Plus UFR II V300`n" +
        "192.86.221.177;validacao;http://192.86.221.177:631/ipp/print;ipp;`n"))
    return (Import-PrintsrvMapa -Caminho $f)
}
$BASE = 'http://192.86.221.216:631/printers/'

Describe 'Import-PrintsrvMapa (modo e drivers)' {
    It 'le modo e lista de drivers aceitos' {
        $m = New-MapaDriver
        $m['192.86.221.99'].Modo | Should Be 'driver'
        @($m['192.86.221.99'].Drivers).Count | Should Be 2
        $m['192.86.221.99'].Drivers[1] | Should Be 'Canon Generic Plus UFR II V300'
        $m['192.86.221.177'].Modo | Should Be 'ipp'
        @($m['192.86.221.177'].Drivers).Count | Should Be 0
    }
    It 'cabecalho antigo vira modo ipp sem drivers' {
        $f = Join-Path $TestDrive 'antigo.csv'
        [System.IO.File]::WriteAllText($f, "ip;fila;direta`n192.86.221.13;rh;http://192.86.221.13:631/ipp/print`n")
        $m = Import-PrintsrvMapa -Caminho $f
        $m['192.86.221.13'].Modo | Should Be 'ipp'
        @($m['192.86.221.13'].Drivers).Count | Should Be 0
    }
    It 'modo desconhecido e erro' {
        $f = Join-Path $TestDrive 'ruim.csv'
        [System.IO.File]::WriteAllText($f, "ip;fila;direta;modo;drivers`n192.86.221.13;rh;;driverx;`n")
        { Import-PrintsrvMapa -Caminho $f } | Should Throw
    }
    It 'mapa real: Validacao fica ipp e as outras 12 em modo driver com drivers' {
        $mapaModoReal['192.86.221.177'] | Should Be 'ipp'
        @($mapaModoReal.Values | Where-Object { $_ -eq 'driver' }).Count | Should Be 12
        foreach ($k in $mapaReal.Keys) { if ($k -ne '192.86.221.177') { @($mapaReal[$k].Drivers).Count | Should BeGreaterThan 0 } }
    }
}

Describe 'Get-DecisaoImpressora (modo driver)' {
    $m = New-MapaDriver
    function DecidirD($porta, $monitor = 'Internet Port', $hostPorta = '', $nome = 'Qualidade') {
        Get-DecisaoImpressora -Nome $nome -Porta $porta -Monitor $monitor -HostPorta $hostPorta -Mapa $m
    }
    It 'fila normal no PRINTSRV pelo IPP passa para o driver' {
        $d = DecidirD ($BASE + 'qualidade')
        $d.Acao | Should Be 'para-driver'
        $d.Modo | Should Be 'driver'
        $d.UrlDriver | Should Be ($BASE + 'qualidade-driver')
        $d.FrenteVerso | Should Be $false
        $d.Ip | Should Be '192.86.221.99'
    }
    It 'fila frente e verso passa para o driver marcada como frente e verso' {
        $d = DecidirD ($BASE + 'qualidade-frente-verso') -nome 'Qualidade - Frente e Verso'
        $d.Acao | Should Be 'para-driver'
        $d.FrenteVerso | Should Be $true
        $d.UrlDriver | Should Be ($BASE + 'qualidade-driver')
    }
    It 'ja na fila -driver fica' {
        (DecidirD ($BASE + 'qualidade-driver')).Acao | Should Be 'ja-no-driver'
    }
    It 'TCP/IP no IP do mapa: trocar em modo driver' {
        $d = DecidirD '192.86.221.99' 'Standard TCP/IP Port' '192.86.221.99'
        $d.Acao | Should Be 'trocar'
        $d.Modo | Should Be 'driver'
    }
    It 'TCP/IP de impressora que a contingencia mandou direto (porta PRINTSRV-DIRETA-): em-contingencia' {
        $d = DecidirD 'PRINTSRV-DIRETA-192.86.221.99' 'Standard TCP/IP Port' '192.86.221.99'
        $d.Acao | Should Be 'em-contingencia'
        $d.UrlDriver | Should Be ($BASE + 'qualidade-driver')
    }
    It 'modo ipp: fila normal continua ja-no-printsrv' {
        $d = Get-DecisaoImpressora -Nome 'V' -Porta ($BASE + 'validacao') -Monitor 'Internet Port' -Mapa $m
        $d.Acao | Should Be 'ja-no-printsrv'
        $d.Modo | Should Be 'ipp'
    }
    It 'modo ipp: fila frente e verso nao e jogada na fila principal' {
        $d = Get-DecisaoImpressora -Nome 'V - Frente e Verso' -Porta ($BASE + 'validacao-frente-verso') -Monitor 'Internet Port' -Mapa $m
        $d.Acao | Should Be 'ignorar'
        $d.Motivo | Should Be 'frente e verso (fila propria)'
    }
    It 'modo ipp com impressora na fila -driver: volta para o ipp (desfazer pelo mapa)' {
        $d = Get-DecisaoImpressora -Nome 'V' -Porta ($BASE + 'validacao-driver') -Monitor 'Internet Port' -Mapa $m
        $d.Acao | Should Be 'para-ipp'
        $d.UrlPrintsrv | Should Be ($BASE + 'validacao')
    }
    It 'modo ipp, frente e verso na fila -driver: volta para a fila frente e verso' {
        $d = Get-DecisaoImpressora -Nome 'V - Frente e Verso' -Porta ($BASE + 'validacao-driver') -Monitor 'Internet Port' -Mapa $m
        $d.Acao | Should Be 'para-ipp'
        $d.FrenteVerso | Should Be $true
        $d.UrlPrintsrv | Should Be ($BASE + 'validacao-frente-verso')
    }
    It 'fax continua ignorado no modo driver' {
        (Get-DecisaoImpressora -Nome 'Canon FAX' -Porta ($BASE + 'qualidade') -Monitor 'Internet Port' -Mapa $m).Acao | Should Be 'ignorar'
    }
}

Describe 'Get-DriverOriginal' {
    $aceitos = @('Canon Generic Plus UFR II V240', 'Canon Generic Plus UFR II V300')
    $inst = @('Microsoft IPP Class Driver', 'Canon Generic Plus UFR II V300', 'Kyocera X')
    It 'usa o driver do backup quando esta instalado' {
        $bk = @([pscustomobject]@{ Nome = 'Qualidade'; Driver = 'Kyocera X' })
        Get-DriverOriginal -Nome 'Qualidade' -DriverAtual 'Microsoft IPP Class Driver' -Backup $bk -Aceitos $aceitos -Instalados $inst | Should Be 'Kyocera X'
    }
    It 'backup com driver que nao esta instalado: primeiro aceito instalado' {
        $bk = @([pscustomobject]@{ Nome = 'Qualidade'; Driver = 'Canon Generic Plus UFR II V240' })
        Get-DriverOriginal -Nome 'Qualidade' -DriverAtual 'Microsoft IPP Class Driver' -Backup $bk -Aceitos $aceitos -Instalados $inst | Should Be 'Canon Generic Plus UFR II V300'
    }
    It 'driver atual que nao e o IPP Class (TCP/IP original) fica' {
        Get-DriverOriginal -Nome 'Q' -DriverAtual 'Kyocera X' -Backup @() -Aceitos $aceitos -Instalados $inst | Should Be 'Kyocera X'
    }
    It 'frente e verso usa o backup da impressora normal' {
        $bk = @([pscustomobject]@{ Nome = 'Qualidade'; Driver = 'Kyocera X' })
        Get-DriverOriginal -Nome 'Qualidade - Frente e Verso' -DriverAtual 'Microsoft IPP Class Driver' -Backup $bk -Aceitos @() -Instalados $inst | Should Be 'Kyocera X'
    }
    It 'sem nada: vazio' {
        Get-DriverOriginal -Nome 'Q' -DriverAtual 'Microsoft IPP Class Driver' -Backup @() -Aceitos @('Outro') -Instalados $inst | Should Be ''
    }
}


Describe 'Test-ImpressoraComoAlvo (alvo driver)' {
    Mock -ModuleName PrintsrvGpo Get-Printer { [pscustomobject]@{ Name = 'Q'; PortName = 'http://192.86.221.216:631/printers/qualidade-driver'; DriverName = 'Canon Generic Plus UFR II V240' } }
    It 'confere porta = URL e o driver' {
        Test-ImpressoraComoAlvo -Nome 'Q' -Alvo @{ Tipo = 'driver'; Url = 'http://192.86.221.216:631/printers/qualidade-driver'; Driver = 'Canon Generic Plus UFR II V240' } | Should Be $true
    }
    It 'driver diferente nao conta' {
        Test-ImpressoraComoAlvo -Nome 'Q' -Alvo @{ Tipo = 'driver'; Url = 'http://192.86.221.216:631/printers/qualidade-driver'; Driver = 'Microsoft IPP Class Driver' } | Should Be $false
    }
}

Describe 'Invoke-ParaDriver' {
    $url = 'http://192.86.221.216:631/printers/qualidade-driver'
    $drv = 'Canon Generic Plus UFR II V240'
    Mock -ModuleName PrintsrvGpo Remove-Printer { $global:PD.Existe = $null }
    Mock -ModuleName PrintsrvGpo Get-Printer { $global:PD.Existe }
    Mock -ModuleName PrintsrvGpo Test-IppModernoDisponivel { $false }
    Mock -ModuleName PrintsrvGpo Start-Process {
        $global:PD.Chamadas += ,([string]$ArgumentList)
        if ($global:PD.DriverOk -and [string]$ArgumentList -match '/m "Canon') { $global:PD.Existe = [pscustomobject]@{ Name = 'Q'; PortName = $url; DriverName = $drv } }
        if ([string]$ArgumentList -match '/m "Microsoft IPP Class Driver"') { $global:PD.Existe = [pscustomobject]@{ Name = 'Q'; PortName = 'http://192.86.221.216:631/printers/qualidade'; DriverName = 'Microsoft IPP Class Driver' } }
        [pscustomobject]@{ HasExited = $true }
    }
    It "cria com printui, a URL -driver e o driver original: 'ok'" {
        $global:PD = @{ Existe = [pscustomobject]@{ Name = 'Q'; PortName = 'x'; DriverName = 'y' }; DriverOk = $true; Chamadas = @() }
        Invoke-ParaDriver -Nome 'Q' -Url $url -Driver $drv -Volta @{ Tipo = 'ipp'; Url = 'http://192.86.221.216:631/printers/qualidade'; Moderno = $false } -EsperaSegundos 1 | Should Be 'ok'
        $global:PD.Chamadas[0] | Should Match ([regex]::Escape('/r "' + $url + '" /m "' + $drv + '"'))
    }
    It "falhando, recria a porta anterior: 'revertido'" {
        $global:PD = @{ Existe = [pscustomobject]@{ Name = 'Q'; PortName = 'x'; DriverName = 'y' }; DriverOk = $false; Chamadas = @() }
        Invoke-ParaDriver -Nome 'Q' -Url $url -Driver $drv -Volta @{ Tipo = 'ipp'; Url = 'http://192.86.221.216:631/printers/qualidade'; Moderno = $false } -EsperaSegundos 1 | Should Be 'revertido'
        $global:PD.Existe.DriverName | Should Be 'Microsoft IPP Class Driver'
    }
}

Describe 'Get-AlvosContingencia' {
    $m = New-MapaDriver
    $dDrv = Get-DecisaoImpressora -Nome 'Q' -Porta ($BASE + 'qualidade-driver') -Monitor 'Internet Port' -Mapa $m
    It 'modo driver, ida: porta TCP/IP RAW PRINTSRV-DIRETA-<ip> com o mesmo driver' {
        $a = Get-AlvosContingencia -Decisao $dDrv -Ida $true -Driver 'Canon Generic Plus UFR II V240' -PortaAtual ($BASE + 'qualidade-driver') -PortaUrl ($BASE + 'qualidade-driver') -Moderno $false -IppModerno $true
        $a.Alvo.Tipo | Should Be 'porta'
        $a.Alvo.Porta | Should Be 'PRINTSRV-DIRETA-192.86.221.99'
        $a.Alvo.Ip | Should Be '192.86.221.99'
        $a.Alvo.Driver | Should Be 'Canon Generic Plus UFR II V240'
        $a.Volta.Tipo | Should Be 'driver'
        $a.Volta.Url | Should Be ($BASE + 'qualidade-driver')
        $a.Host | Should Be '192.86.221.99'
        $a.PortaTcp | Should Be 9100
    }
    It 'modo driver, volta: fila -driver com o mesmo driver; se falhar, a porta direta' {
        $dCont = Get-DecisaoImpressora -Nome 'Q' -Porta 'PRINTSRV-DIRETA-192.86.221.99' -Monitor 'Standard TCP/IP Port' -HostPorta '192.86.221.99' -Mapa $m
        $a = Get-AlvosContingencia -Decisao $dCont -Ida $false -Driver 'Canon Generic Plus UFR II V240' -PortaAtual 'PRINTSRV-DIRETA-192.86.221.99' -PortaUrl 'PRINTSRV-DIRETA-192.86.221.99' -Moderno $false -IppModerno $true
        $a.Alvo.Tipo | Should Be 'driver'
        $a.Alvo.Url | Should Be ($BASE + 'qualidade-driver')
        $a.Alvo.Driver | Should Be 'Canon Generic Plus UFR II V240'
        $a.Volta.Tipo | Should Be 'porta'
        $a.Volta.Porta | Should Be 'PRINTSRV-DIRETA-192.86.221.99'
    }
    It 'modo ipp: igual a antes (URL direta na ida, PRINTSRV moderno na volta)' {
        $dIpp = Get-DecisaoImpressora -Nome 'V' -Porta ($BASE + 'validacao') -Monitor 'Internet Port' -Mapa $m
        $ida = Get-AlvosContingencia -Decisao $dIpp -Ida $true -Driver 'Microsoft IPP Class Driver' -PortaAtual 'x' -PortaUrl ($BASE + 'validacao') -Moderno $true -IppModerno $true
        $ida.Alvo.Tipo | Should Be 'ipp'
        $ida.Alvo.Url | Should Be 'http://192.86.221.177:631/ipp/print'
        $ida.Alvo.Moderno | Should Be $false
        $ida.Volta.Url | Should Be ($BASE + 'validacao')
        $ida.Volta.Moderno | Should Be $true
        $volta = Get-AlvosContingencia -Decisao $dIpp -Ida $false -Driver 'Microsoft IPP Class Driver' -PortaAtual 'x' -PortaUrl 'http://192.86.221.177:631/ipp/print' -Moderno $false -IppModerno $true
        $volta.Alvo.Url | Should Be ($BASE + 'validacao')
        $volta.Alvo.Moderno | Should Be $true
    }
}

Describe 'Test-RestamNoPrintsrv (modo driver)' {
    It 'ja-no-driver conta como no PRINTSRV' { Test-RestamNoPrintsrv -Acoes @('ignorar', 'ja-no-driver') | Should Be $true }
    It 'para-driver tambem' { Test-RestamNoPrintsrv -Acoes @('para-driver') | Should Be $true }
}

Describe 'Invoke-DesfazerImpressora (volta informada)' {
    Mock -ModuleName PrintsrvGpo Remove-Printer { $global:DZ = $null }
    Mock -ModuleName PrintsrvGpo Get-Printer { $global:DZ }
    Mock -ModuleName PrintsrvGpo Get-PrinterPort { $null }
    Mock -ModuleName PrintsrvGpo Add-PrinterPort { }
    Mock -ModuleName PrintsrvGpo Add-Printer { }
    Mock -ModuleName PrintsrvGpo Start-Process {
        if ([string]$ArgumentList -match '/m "Canon') { $global:DZ = [pscustomobject]@{ Name = 'Q'; PortName = 'http://192.86.221.216:631/printers/qualidade-driver'; DriverName = 'Canon Generic Plus UFR II V240' } }
        [pscustomobject]@{ HasExited = $true }
    }
    It "backup falhando, volta para a fila -driver com o driver original: 'revertido'" {
        $global:DZ = [pscustomobject]@{ Name = 'Q'; PortName = 'x'; DriverName = 'y' }
        $volta = @{ Tipo = 'driver'; Url = 'http://192.86.221.216:631/printers/qualidade-driver'; Driver = 'Canon Generic Plus UFR II V240' }
        Invoke-DesfazerImpressora -Nome 'Q' -Driver 'Canon Generic Plus UFR II V240' -Porta '192.86.221.99' -Ip '192.86.221.99' -UrlAtual 'x' -Volta $volta -EsperaSegundos 1 | Should Be 'revertido'
    }
}


Describe 'Get-PlanoSetor' {
    function Imp($nome, $driver, $porta, $monitor, $ip) { [pscustomobject]@{ Nome = $nome; Driver = $driver; Porta = $porta; Monitor = $monitor; Ip = $ip } }
    $canon = @('Canon GX7000 series (Manutenção)', 'Canon GX7000 (Manutenção) - Frente e Verso')
    $lista = @(
        (Imp 'Canon GX7000 series (Manutenção)' 'Canon GX7000 series' 'http://192.86.221.216:631/printers/manutencao-driver' 'Internet Port' '192.86.221.180'),
        (Imp 'Canon GX7000 (Manutenção) - Frente e Verso' 'Canon GX7000 series' 'http://192.86.221.216:631/printers/manutencao-driver' 'Internet Port' '192.86.221.180'),
        (Imp 'Microsoft Print to PDF' 'Microsoft Print To PDF' 'PORTPROMPT:' 'Local Monitor' ''),
        (Imp 'RustDesk Printer' 'RustDesk v4 Printer Driver' 'RustDesk Printer' 'Local Monitor' ''),
        (Imp 'Argox O4-250 PPLA' 'Argox O4-250 PPLA' 'USB001' 'Dynamic Print Monitor' ''),
        (Imp 'Fax' 'Microsoft Shared Fax Driver' 'SHRFAX:' 'Microsoft Shared Fax Monitor' ''),
        (Imp 'Canon GX7000 series FAX' 'Canon GX7000 series FAX' 'WSD-1' 'WSD Port Monitor' ''),
        (Imp 'MF650C Series' 'Microsoft IPP Class Driver' 'WSD-2' 'IPP moderno' '192.86.221.130'),
        (Imp 'Canon GX7000 series' 'Canon GX7000 series' 'WSD-3' 'WSD Port Monitor' ''),
        (Imp 'Canon GX7000 Frente' 'Canon GX7000 series' '192.86.221.180' 'TCPMON.DLL' '192.86.221.180'),
        (Imp 'EPSON WF-C5790 Series (FAX)' 'EPSON WF-C5790 Series (FAX)' 'EP1' 'EpsonNet Print Port' '')
    )
    $plano = Get-PlanoSetor -Impressoras $lista -IpSetor '192.86.221.180' -Canonicas $canon -DriversSetor @('Canon GX7000 series')
    function Acao($n) { ($plano | Where-Object { $_.Nome -eq $n }).Acao }
    function Para($n) { ($plano | Where-Object { $_.Nome -eq $n }).PadraoPara }
    It 'mantem as impressoras do setor' { Acao 'Canon GX7000 series (Manutenção)' | Should Be 'manter'; Acao 'Canon GX7000 (Manutenção) - Frente e Verso' | Should Be 'manter' }
    It 'mantem virtuais, USB e o fax do Windows' {
        Acao 'Microsoft Print to PDF' | Should Be 'manter'; Acao 'RustDesk Printer' | Should Be 'manter'
        Acao 'Argox O4-250 PPLA' | Should Be 'manter'; Acao 'Fax' | Should Be 'manter'
    }
    It 'mantem o fax do equipamento do setor (mesmo modelo)' { Acao 'Canon GX7000 series FAX' | Should Be 'manter' }
    It 'remove fax de outro equipamento' { Acao 'EPSON WF-C5790 Series (FAX)' | Should Be 'remover' }
    It 'remove impressora de outro setor e manda o padrao para a do setor' {
        Acao 'MF650C Series' | Should Be 'remover'
        Para 'MF650C Series' | Should Be 'Canon GX7000 series (Manutenção)'
    }
    It 'remove copia do equipamento do setor; nome com frente vai para a Frente e Verso' {
        Acao 'Canon GX7000 Frente' | Should Be 'remover'
        Para 'Canon GX7000 Frente' | Should Be 'Canon GX7000 (Manutenção) - Frente e Verso'
    }
    It 'remove copia sem IP confirmado' { Acao 'Canon GX7000 series' | Should Be 'remover' }
    It 'sem nenhuma canonica no PC nao remove nada' {
        $p2 = Get-PlanoSetor -Impressoras @($lista | Select-Object -Skip 2) -IpSetor '192.86.221.180' -Canonicas $canon -DriversSetor @('Canon GX7000 series')
        @($p2 | Where-Object { $_.Acao -eq 'remover' }).Count | Should Be 0
    }
}


Describe 'Get-PlanoSetor (fax com driver generico)' {
    It 'fax do mesmo modelo da canonica fica, mesmo com driver generico e sem IP' {
        $l = @(
            [pscustomobject]@{ Nome = 'Canon MF650C Series UFR II'; Driver = 'Canon Generic Plus UFR II V240'; Porta = 'http://192.86.221.216:631/printers/ti-marketing-driver'; Monitor = 'Internet Port'; Ip = '192.86.221.130' },
            [pscustomobject]@{ Nome = 'Canon MF650C Series Fax'; Driver = 'Canon Generic FAX Driver (FAX)'; Porta = 'CNMFNP_1'; Monitor = 'Canon MFNP Port'; Ip = '' },
            [pscustomobject]@{ Nome = 'Canon GX2000 series FAX'; Driver = 'Canon GX2000 series FAX'; Porta = 'c1_FAX'; Monitor = 'TCPMON.DLL'; Ip = '' }
        )
        $pl = Get-PlanoSetor -Impressoras $l -IpSetor '192.86.221.130' -Canonicas @('Canon MF650C Series UFR II') -DriversSetor @('Canon Generic Plus UFR II V240')
        ($pl | Where-Object Nome -eq 'Canon MF650C Series Fax').Acao | Should Be 'manter'
        ($pl | Where-Object Nome -eq 'Canon GX2000 series FAX').Acao | Should Be 'remover'
    }
}
