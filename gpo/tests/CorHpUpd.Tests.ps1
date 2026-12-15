Import-Module "$PSScriptRoot\..\PrintsrvGpo.psm1" -Force

$mapaReal = Import-PrintsrvMapa -Caminho "$PSScriptRoot\..\mapa.csv"
$URL = 'http://192.86.221.216:631/printers/'

function Novo-MapaTemp([string[]]$Linhas) {
    $arq = Join-Path $env:TEMP ('mapa-cor-' + [guid]::NewGuid().ToString('N') + '.csv')
    [IO.File]::WriteAllLines($arq, [string[]](@('ip;fila;direta;modo;drivers') + $Linhas))
    return $arq
}

Describe 'mapa: 6a coluna de opcoes' {
    It 'mapa real: so a HP da Qualidade (.114) e marcada como colorida' {
        $mapaReal['192.86.221.114'].Cor | Should Be $true
        $mapaReal['192.86.221.114'].Fila | Should Be 'qualidade-hp'
        @($mapaReal.Keys | Where-Object { $mapaReal[$_].Cor }).Count | Should Be 1
    }
    It 'sem a 6a coluna: nao colorida' {
        $mapaReal['192.86.221.99'].Cor | Should Be $false
    }
    It 'aceita a coluna vazia e maiusculas' {
        $arq = Novo-MapaTemp @('1.1.1.1;a;;driver;X;', '1.1.1.2;b;;driver;X; COR ')
        try {
            $m = Import-PrintsrvMapa -Caminho $arq
            $m['1.1.1.1'].Cor | Should Be $false
            $m['1.1.1.2'].Cor | Should Be $true
        } finally { Remove-Item $arq }
    }
    It 'recusa opcao desconhecida' {
        $arq = Novo-MapaTemp @('1.1.1.1;a;;driver;X;colorida')
        try { { Import-PrintsrvMapa -Caminho $arq } | Should Throw "opcao 'colorida'" } finally { Remove-Item $arq }
    }
}

Describe 'Test-PrecisaCorHpUpd' {
    $col = @(Get-FilasColoridas -Mapa $mapaReal)
    It 'HP Universal na fila -driver da HP: sim' {
        Test-PrecisaCorHpUpd -Driver 'HP Universal Printing PCL 6' -Porta ($URL + 'qualidade-hp-driver') -Coloridas $col | Should Be $true
    }
    It 'tambem na fila normal, na frente e verso e na contingencia direta' {
        Test-PrecisaCorHpUpd -Driver 'HP Universal Printing PCL 6' -Porta ($URL + 'qualidade-hp') -Coloridas $col | Should Be $true
        Test-PrecisaCorHpUpd -Driver 'HP Universal Printing PCL 6' -Porta ($URL + 'qualidade-hp-frente-verso') -Coloridas $col | Should Be $true
        Test-PrecisaCorHpUpd -Driver 'HP Universal Printing PCL 6' -Porta 'PRINTSRV-DIRETA-192.86.221.114' -Coloridas $col | Should Be $true
    }
    It 'fila de outra impressora (a MF654 da qualidade): nao' {
        Test-PrecisaCorHpUpd -Driver 'HP Universal Printing PCL 6' -Porta ($URL + 'qualidade-driver') -Coloridas $col | Should Be $false
        Test-PrecisaCorHpUpd -Driver 'HP Universal Printing PCL 6' -Porta ($URL + 'qualidade-hp-xyz') -Coloridas $col | Should Be $false
    }
    It 'outro driver na fila da HP: nao' {
        Test-PrecisaCorHpUpd -Driver 'Microsoft IPP Class Driver' -Porta ($URL + 'qualidade-hp') -Coloridas $col | Should Be $false
        Test-PrecisaCorHpUpd -Driver '' -Porta ($URL + 'qualidade-hp') -Coloridas $col | Should Be $false
    }
    It 'sem impressora colorida no mapa: nao' {
        Test-PrecisaCorHpUpd -Driver 'HP Universal Printing PCL 6' -Porta ($URL + 'qualidade-hp-driver') -Coloridas @() | Should Be $false
    }
}

Describe 'Invoke-GarantirCorHpUpd' {
    $hp = [pscustomobject]@{ Name = 'HP E57540 Qualidade'; DriverName = 'HP Universal Printing PCL 6'; PortName = $URL + 'qualidade-hp-driver' }
    $mf = [pscustomobject]@{ Name = 'Canon MF654'; DriverName = 'Canon Generic Plus UFR II V240'; PortName = $URL + 'qualidade-driver' }

    It 'grava os tres valores quando a HP esta como monocromatica' {
        $global:Gravados = @()
        Mock -ModuleName PrintsrvGpo Get-DadoDoDriver { ,([byte[]](0, 0, 0, 0)) }
        Mock -ModuleName PrintsrvGpo Set-DadoDoDriver { $global:Gravados += "$Nome|$Valor|$Tipo|$(($Dados) -join ',')" }
        $r = Invoke-GarantirCorHpUpd -Mapa $mapaReal -Impressoras @($hp, $mf)
        @($r.Corrigidas) | Should Be @('HP E57540 Qualidade')
        $r.Erros.Count | Should Be 0
        $global:Gravados.Count | Should Be 3
        $global:Gravados -contains 'HP E57540 Qualidade|MystIsColorDevice|4|1,0,0,0' | Should Be $true
        $global:Gravados -contains 'HP E57540 Qualidade|MystBIDIIsColorDevice|4|1,0,0,0' | Should Be $true
        $global:Gravados -contains 'HP E57540 Qualidade|printColor|3|1' | Should Be $true
    }
    It 'valor ausente tambem conta como monocromatica' {
        Mock -ModuleName PrintsrvGpo Get-DadoDoDriver { $null }
        Mock -ModuleName PrintsrvGpo Set-DadoDoDriver { }
        @((Invoke-GarantirCorHpUpd -Mapa $mapaReal -Impressoras @($hp)).Corrigidas).Count | Should Be 1
    }
    It 'ja colorida: nao grava nada' {
        Mock -ModuleName PrintsrvGpo Get-DadoDoDriver { ,([byte[]](1, 0, 0, 0)) }
        Mock -ModuleName PrintsrvGpo Set-DadoDoDriver { throw 'nao devia gravar' }
        $r = Invoke-GarantirCorHpUpd -Mapa $mapaReal -Impressoras @($hp)
        $r.Corrigidas.Count | Should Be 0
        $r.Erros.Count | Should Be 0
    }
    It 'erro numa impressora vira aviso e nao interrompe' {
        Mock -ModuleName PrintsrvGpo Get-DadoDoDriver { throw 'acesso negado' }
        $r = Invoke-GarantirCorHpUpd -Mapa $mapaReal -Impressoras @($hp)
        $r.Corrigidas.Count | Should Be 0
        $r.Erros[0] | Should Match 'HP E57540 Qualidade: .*acesso negado'
    }
    It 'impressora de fora (outra fila ou outro driver): nem le' {
        Mock -ModuleName PrintsrvGpo Get-DadoDoDriver { throw 'nao devia ler' }
        $r = Invoke-GarantirCorHpUpd -Mapa $mapaReal -Impressoras @($mf, $null)
        $r.Corrigidas.Count | Should Be 0
        $r.Erros.Count | Should Be 0
    }
}

Describe 'Get-DadoDoDriver (spooler de verdade)' {
    $pdf = Get-Printer -Name 'Microsoft Print to PDF' -ErrorAction SilentlyContinue
    It 'valor que nao existe: $null' -Skip:(-not $pdf) {
        Get-DadoDoDriver -Nome 'Microsoft Print to PDF' -Valor 'PrintsrvValorQueNaoExiste' | Should BeNullOrEmpty
    }
    It 'impressora que nao existe: erro' {
        { Get-DadoDoDriver -Nome 'Impressora Que Nao Existe 123' -Valor 'x' } | Should Throw
    }
}

Describe 'scripts chamam a marcacao de cor' {
    foreach ($s in 'printsrv-gpo.ps1', 'printsrv-contingencia.ps1', 'impressoras-frente-verso.ps1') {
        It "$s chama Invoke-GarantirCorHpUpd" {
            (Get-Content "$PSScriptRoot\..\$s" -Raw) -match 'Invoke-GarantirCorHpUpd -Mapa \$mapa' | Should Be $true
        }
    }
}
