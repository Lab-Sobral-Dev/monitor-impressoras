Import-Module "$PSScriptRoot\..\PrintsrvGpo.psm1" -Force

$mapaReal = Import-PrintsrvMapa -Caminho "$PSScriptRoot\..\mapa.csv"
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
        (Decidir 'Internet Port' '' 'HTTPS://192.86.221.8:631/IPP/PRINT').Acao | Should Be 'em-contingencia'
    }
    It 'ignora Internet Port fora do mapa' {
        $d = Decidir 'Internet Port' '' 'http://outro:631/ipp/print'
        $d.Acao | Should Be 'ignorar'
        $d.Motivo | Should Be 'url fora do mapa'
    }
    It 'ignora fila desconhecida no PRINTSRV' {
        (Decidir 'Internet Port' '' 'http://192.86.221.216:631/printers/xyz').Acao | Should Be 'ignorar'
    }
    foreach ($m in 'WSD Port Monitor', 'Canon MFNP Port', 'EpsonNet Print Port', 'Local Monitor') {
        It "ignora monitor $m" {
            $d = Decidir $m '' 'x'
            $d.Acao | Should Be 'ignorar'
            $d.Motivo | Should Match $m
        }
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
    It 'le o mapa real com 12 impressoras' {
        $mapaReal.Count | Should Be 12
        $mapaReal['192.86.221.20'].Direta | Should Be ''
    }
}
