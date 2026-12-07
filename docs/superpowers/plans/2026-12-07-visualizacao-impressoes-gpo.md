# Visualização de impressões — parte 3 (GPO nos PCs) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fazer as impressoras dos PCs do domínio passarem pelo PRINTSRV, com o mesmo nome, o driver Microsoft IPP Class e contingência automática, distribuído por GPO em ondas.

**Architecture:** Um módulo PowerShell com a lógica pura (`PrintsrvGpo.psm1`, testado com Pester 3.4) e dois scripts finos que mexem no Windows: `printsrv-gpo.ps1`, com os modos Inventario, Trocar e Desfazer, e `printsrv-contingencia.ps1`, que roda a cada 5 min. A troca apaga a impressora e a recria com o mesmo nome, via `printui /if`. É o único jeito que funcionou no teste de 07/12. Antes de apagar, o script grava backup e as impressoras padrão de cada usuário. A GPO (Preferências → Tarefa agendada, como SYSTEM) chama o script a partir do NETLOGON.

**Tech Stack:** Windows PowerShell 5.1, Pester 3.4.0 (que já vem no Windows), módulos PrintManagement e ScheduledTasks, `rundll32 printui.dll`.

**Spec:** `docs/superpowers/specs/2026-12-07-visualizacao-impressoes-design.md`, seções "3. PCs (GPO)", "Defesa 2", "LGPD" e "Ordem de construção". As partes 1 e 2 já estão implantadas (`docs/superpowers/plans/2026-12-07-visualizacao-impressoes-printsrv.md`; a tabela "Descobertas" desse plano tem os modelos e os IPs).

## Global Constraints

- Arquivos em `gpo/` na raiz do repo. `.gitattributes` ganha `gpo/** text eol=crlf`. Os `.ps1`/`.psm1` ficam **só em ASCII**, sem acentos nem em comentários e mensagens: o PowerShell 5.1 lê UTF-8 sem BOM como ANSI. Os `.md` ficam em UTF-8 normal.
- **Nunca apagar uma impressora sem antes gravar o backup dela.** Grava em `C:\ProgramData\PrintsrvGpo\backup.json`, com nome, driver, porta, IP e fila, e uma entrada já gravada nunca é sobrescrita. Se a recriação falhar, recria na hora com o driver e a porta antigos.
- Impressora com trabalho na fila (`Get-PrintJob` > 0) não é mexida nessa passada. Fica para a próxima.
- Fila no PRINTSRV: `http://192.86.221.216:631/printers/<fila>`. Comando de recriação, exatamente:
  `rundll32 printui.dll,PrintUIEntry /if /b "<nome>" /r "<url>" /m "Microsoft IPP Class Driver" /z /u`
- Mapa: `gpo/mapa.csv`, com separador `;` e cabeçalho `ip;fila;direta`. `direta` é a URL de contingência e fica vazia quando não há. Linhas:
  - `192.86.221.97;almoxarifado;http://192.86.221.97:631/ipp/print`
  - `192.86.221.20;contabilidade;`
  - `192.86.221.32;financeiro;http://192.86.221.32:631/ipp/print`
  - `192.86.221.210;fisico-quimico;http://192.86.221.210:631/ipp/print`
  - `192.86.221.61;logistica;http://192.86.221.61:631/ipp/print`
  - `192.86.221.180;manutencao;http://192.86.221.180:631/ipp/print`
  - `192.86.221.77;pcp-compras;http://192.86.221.77:631/ipp/print`
  - `192.86.221.98;producao;http://192.86.221.98:631/ipp/print`
  - `192.86.221.13;rh;http://192.86.221.13:631/ipp/print`
  - `192.86.221.8;recepcao;https://192.86.221.8:631/ipp/print`
  - `192.86.221.99;qualidade;http://192.86.221.99:631/ipp/print`
  - `192.86.221.130;ti-marketing;http://192.86.221.130:631/ipp/print`

  A Tarefa 4 valida cada `direta` e esvazia as que não responderem.
- Pasta local `C:\ProgramData\PrintsrvGpo\`, com `backup.json`, `estado.json` (contingência), `log.txt` (só cresce, até 1 MB; depois é renomeado para `log.old.txt`), cópias de `PrintsrvGpo.psm1`, `printsrv-contingencia.ps1` e `mapa.csv`.
- Log de eventos: `Application`, origem `PrintsrvGpo`. Ids: 100 inventário, 200 troca ok, 201 troca adiada (fila com trabalho), 290 falha, 300 desfeito, 400 entrou em contingência, 401 voltou ao PRINTSRV.
- Relatório (opcional, parâmetro `-Relatorio <pasta UNC>`): `<pasta>\<COMPUTERNAME>.csv`, reescrito a cada execução, em UTF-8 com BOM, separador `;`. Cabeçalho `data;computador;impressora;driver;porta;tipo_porta;ip;fila;acao;motivo`.
- Nada roda com `-Modo Trocar` fora do PC da TI até o usuário pedir. A ida para todos depende da aprovação da LGPD pela direção ou pelo RH.
- Testes: `powershell.exe -NoProfile -Command "Invoke-Pester -Path gpo/tests -EnableExit"` na raiz do repo. Sintaxe do Pester 3.4: `Should Be`, `Should BeExactly`, `Should Throw`.
- Testes manuais no PC da TI só com impressoras descartáveis `ZZ teste gpo*`, apontadas para a porta TCP/IP `192.86.221.130` que já existe. Usa-se `-SomenteNomes 'ZZ teste gpo*'`, para nunca tocar nas impressoras do usuário, e no fim tudo `ZZ*` é apagado. Não imprimir nada nesses testes.
- Commits terminam com `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Branch `melhorias`, sem push.

## Review Focus

1. Usuário imprimindo na hora da troca → a impressora com trabalho é pulada e o evento 201 é registrado. Coberto na Tarefa 2 pela função `Test-PodeMexer`.
2. A impressora trocada era a padrão do usuário logado → ela continua padrão depois de recriada. Coberto na Tarefa 2: funções puras do valor `Device` e teste manual.
3. O script roda de novo, a cada hora → nada é recriado duas vezes e o backup original não é sobrescrito. Coberto na Tarefa 1 (`ja-no-printsrv`) e na Tarefa 2 (`Merge-Backup`).
4. Porta TCP/IP com nome em vez de IP (ex.: `c00000F31EB7`) → o nome é resolvido para IP e a impressora é trocada se o IP estiver no mapa; se não resolver, é ignorada com motivo. Coberto na Tarefa 1.
5. O PRINTSRV oscila (cai e volta) → a contingência só muda depois de 2 checagens iguais seguidas, sem ficar recriando a cada 5 min. Coberto na Tarefa 3 pela máquina de estados.

---

### Tarefa 1: módulo de decisão e mapa

**Files:**
- Create: `gpo/PrintsrvGpo.psm1`, `gpo/mapa.csv`, `gpo/tests/PrintsrvGpo.Tests.ps1`
- Modify: `.gitattributes`

**Interfaces:**
- Produz:
  - `Import-PrintsrvMapa -Caminho <string>` → hashtable `ip -> @{Fila; Direta}`.
  - `Get-DecisaoImpressora -Nome <string> -Porta <string> -Monitor <string> -HostPorta <string> -Mapa <hashtable> -Resolver <scriptblock>` → `@{Acao; Motivo; Ip; Fila; UrlPrintsrv; UrlDireta}`.
  - `$PRINTSRV_BASE = 'http://192.86.221.216:631/printers/'`.

- [ ] **Passo 1: testes que falham.** Em `PrintsrvGpo.Tests.ps1`, `Describe 'Get-DecisaoImpressora'`, com o mapa do `mapa.csv` real e um `-Resolver { param($n) if ($n -eq 'c00000F31EB7') { '192.86.221.130' } else { $null } }`:
  - `Monitor 'TCPMON.DLL'`, `HostPorta '192.86.221.13'` → `Acao 'trocar'`, `Fila 'rh'`, `UrlPrintsrv 'http://192.86.221.216:631/printers/rh'`, `UrlDireta 'http://192.86.221.13:631/ipp/print'`.
  - `HostPorta 'c00000F31EB7'` → `trocar`, `ti-marketing`.
  - `HostPorta 'nao-existe'` → `ignorar`, com `Motivo` contendo `nao resolve`.
  - `HostPorta '192.86.221.92'` → `ignorar`, `Motivo 'ip fora do mapa'`.
  - `Monitor 'Internet Port'`, `Porta 'http://192.86.221.216:631/printers/rh'` → `ja-no-printsrv`, `Fila 'rh'`.
  - `Monitor 'Internet Port'`, `Porta 'http://192.86.221.13:631/ipp/print'` → `em-contingencia`, `Fila 'rh'`.
  - `Monitor 'WSD Port Monitor'` → `ignorar`, com `Motivo` contendo `WSD Port Monitor`. O mesmo vale para `Canon MFNP Port`, `EpsonNet Print Port` e `Local Monitor`.
  - Contabilidade (`192.86.221.20`) → `trocar` com `UrlDireta ''`.
  - `Import-PrintsrvMapa` em arquivo com linha vazia e linha com espaços → ignora a vazia e apara os espaços. Arquivo sem cabeçalho `ip;fila;direta` → `Should Throw`.
- [ ] **Passo 2:** rodar o Pester e ver falhar.
- [ ] **Passo 3: implementar.** `Get-DecisaoImpressora` não chama nada do sistema: o DNS entra só pelo `-Resolver`. Um host que já é IPv4 (`^\d{1,3}(\.\d{1,3}){3}$`) não passa pelo resolver. O resolver padrão, usado pelos scripts, é `[System.Net.Dns]::GetHostAddresses` filtrado para IPv4, com `try/catch` → `$null`. Criar o `mapa.csv` com as linhas das Global Constraints e acrescentar `gpo/** text eol=crlf` ao `.gitattributes`.
- [ ] **Passo 4:** Pester passa.
- [ ] **Passo 5:** commit `feat(gpo): modulo de decisao e mapa das impressoras`.

### Tarefa 2: script de troca (Inventario / Trocar / Desfazer)

**Files:**
- Create: `gpo/printsrv-gpo.ps1`
- Modify: `gpo/PrintsrvGpo.psm1`, `gpo/tests/PrintsrvGpo.Tests.ps1`

**Interfaces:**
- Consome: a Tarefa 1.
- Produz:
  - `printsrv-gpo.ps1 -Modo Inventario|Trocar|Desfazer [-Relatorio <UNC>] [-SomenteNomes <wildcard>='*'] [-Pasta 'C:\ProgramData\PrintsrvGpo']`.
  - No módulo, funções puras:
    - `Merge-Backup -Atual <array> -Novo <hashtable>` → array. Não troca uma entrada que já tem o mesmo `Nome`.
    - `Test-PodeMexer -Trabalhos <int>` → bool.
    - `Get-NomeDoDevice -Valor 'TESTE captura,winspool,Ne22:'` → `'TESTE captura'`. Usa o último `,winspool,`, para nomes com vírgula.
    - `Format-LinhaRelatorio` → string no formato do cabeçalho.
  - `backup.json`: array de `@{Nome; Driver; Porta; Ip; Fila; Data}`.

- [ ] **Passo 1: testes que falham** para as quatro funções puras:
  - `Merge-Backup` com entrada repetida mantém a `Data` antiga.
  - `Test-PodeMexer 0` → `$true`; `Test-PodeMexer 2` → `$false`.
  - `Get-NomeDoDevice 'a,b,winspool,Ne01:'` → `'a,b'`.
  - Linha do relatório com `;` no nome da impressora → o campo vai entre aspas duplas.
- [ ] **Passo 2:** Pester falha. **Passo 3:** implementar.
- [ ] **Passo 4: script.**
  - **Para todos os modos:**
    - Cria a pasta.
    - Cria a origem de eventos, se faltar.
    - Copia `PrintsrvGpo.psm1`, `printsrv-contingencia.ps1` e `mapa.csv` da pasta do próprio script (`$PSScriptRoot`) para a pasta local. Se a cópia falhar, usa a cópia local já existente; se não houver nenhuma, sai com o evento 290.
    - Lê as impressoras locais (`Get-Printer` com `Type -eq 'Local'`, filtradas por `-SomenteNomes`) e calcula a decisão de cada uma (`Get-PrinterPort` dá `PortMonitor` e `PrinterHostAddress`).
    - Grava o relatório, se houver `-Relatorio`, e o log.
  - **Inventario:** só relata. Evento 100 com o resumo: quantas trocar, quantas ignorar e por quê.
  - **Trocar**, para cada `trocar` com `Test-PodeMexer`:
    1. Garante o driver, com `Add-PrinterDriver 'Microsoft IPP Class Driver'` se faltar.
    2. Grava o backup em disco antes de qualquer outra coisa.
    3. Lê `Device` em `Registry::HKEY_USERS\S-1-5-21-*\Software\Microsoft\Windows NT\CurrentVersion\Windows` e guarda os SIDs cuja padrão é essa impressora.
    4. `Remove-Printer`.
    5. Roda o `printui /if`.
    6. Espera até 15 s a impressora existir com a porta nova.
    7. Se não existir, roda `Add-Printer -Name -DriverName <antigo> -PortName <antiga>` e grava o evento 290.
    8. Para cada SID guardado, grava `Device = '<nome>,winspool,Ne00:'`.
    9. Grava o evento 200.
    
    No fim, registra a tarefa `PrintsrvGpo-Contingencia` (SYSTEM, a cada 5 min, `powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\PrintsrvGpo\printsrv-contingencia.ps1`), se ainda não existir.
  - **Desfazer:** para cada entrada do backup cuja impressora está em `ja-no-printsrv` ou `em-contingencia` (com o mesmo cuidado de fila vazia e padrão), recria com `Add-PrinterPort -Name <porta> -PrinterHostAddress <ip>` se a porta antiga não existir mais, e depois `Add-Printer` com o driver e a porta antigos. Evento 300. Remove a tarefa de contingência e mantém o `backup.json`.
- [ ] **Passo 5: teste manual no PC da TI**, como admin, só com impressoras `ZZ`:
  1. Criar `ZZ teste gpo 1` com o driver `Canon Generic Plus UFR II V240` e a porta `192.86.221.130`.
  2. Marcar `ZZ teste gpo 1` como padrão do usuário atual, guardando antes a padrão atual para devolver no fim.
  3. Rodar `-Modo Inventario -SomenteNomes 'ZZ teste gpo*'` → o relatório local diz `trocar`/`ti-marketing`.
  4. Rodar `-Modo Trocar` com o mesmo filtro → a porta passa a `http://192.86.221.216:631/printers/ti-marketing`, o driver passa a IPP Class, a impressora continua padrão e o evento 200 é gravado.
  5. Rodar `Trocar` de novo → nada muda (`ja-no-printsrv`) e o backup não muda.
  6. Rodar `Desfazer` → volta a Canon UFR II na porta `192.86.221.130`.
  7. Apagar `ZZ*` e a tarefa de contingência, e devolver a impressora padrão original.
  
  Anotar a saída no relatório da tarefa.
- [ ] **Passo 6:** commit `feat(gpo): script de troca com inventario, backup e desfazer`.

### Tarefa 3: contingência

**Files:**
- Create: `gpo/printsrv-contingencia.ps1`
- Modify: `gpo/PrintsrvGpo.psm1`, `gpo/tests/PrintsrvGpo.Tests.ps1`

**Interfaces:**
- Consome: as Tarefas 1 e 2 (`backup.json`, `mapa.csv`, a mesma rotina de recriação; extrair `Invoke-RecriarImpressora -Nome -Url -DriverAntigo -PortaAntiga` para o módulo e usá-la nos dois scripts).
- Produz: `Get-PassoContingencia -Estado @{Modo='normal'|'contingencia'; Falhas=0; Sucessos=0} -Respondeu <bool>` → `@{Estado=<novo>; Acao='nada'|'ir-direto'|'voltar'}`. Também `printsrv-contingencia.ps1 [-HostPrintsrv '192.86.221.216'] [-Porta 631] [-Pasta ...]`.

- [ ] **Passo 1: testes que falham:**
  - Em `normal`, uma falha → `nada` e `Falhas 1`; duas seguidas → `ir-direto` e `Modo contingencia`.
  - Falha, sucesso, falha → `nada`: o sucesso zera as falhas.
  - Em `contingencia`, dois sucessos → `voltar` e `normal`.
  - Em `contingencia`, uma falha → `nada`.
- [ ] **Passo 2:** falha. **Passo 3:** implementar.
- [ ] **Passo 4: script.**
  - Testa a conexão TCP com `HostPrintsrv:Porta` (`System.Net.Sockets.TcpClient`, `ConnectAsync` com espera de 3 s), lê e grava `estado.json` e aplica o passo.
  - **`ir-direto`:** para cada impressora gerenciada (decisão `ja-no-printsrv`) com `UrlDireta` não vazia e fila vazia, recria apontando para a `UrlDireta` e grava o evento 400. Uma impressora pulada (com trabalho) fica marcada em `estado.json` como pendente e é tentada a cada passada enquanto o modo for `contingencia`.
  - **`voltar`:** o mesmo para as que estão em `em-contingencia` → `UrlPrintsrv`, com o evento 401.
  - Tudo vai para o log.
- [ ] **Passo 5: teste manual.**
  1. Com `ZZ teste gpo 1` trocada como na Tarefa 2, rodar `printsrv-contingencia.ps1 -HostPrintsrv 192.0.2.1` duas vezes → a impressora vai para `http://192.86.221.130:631/ipp/print`.
  2. Rodar sem `-HostPrintsrv` duas vezes → volta para o PRINTSRV.
  3. `Desfazer` e apagar `ZZ*`.
  
  Atenção: a tarefa agendada, se registrada, também roda nesse meio tempo. Desabilitar com `Disable-ScheduledTask` durante o teste.
- [ ] **Passo 6:** commit `feat(gpo): contingencia direta quando o PRINTSRV cai`.

### Tarefa 4: validar o IPP direto de cada impressora

**Files:**
- Create: `gpo/testar-ipp-direto.ps1`
- Modify: `gpo/mapa.csv` (esvaziar `direta` das que falharem), `docs/superpowers/specs/2026-12-07-visualizacao-impressoes-design.md` (lista das impressoras sem contingência)

- [ ] **Passo 1:** escrever `testar-ipp-direto.ps1 [-Mapa gpo/mapa.csv]`.
  - Para cada `direta` não vazia, envia por POST (`Invoke-WebRequest`, `Content-Type application/ipp`, timeout 5 s) uma requisição IPP 2.0 `Get-Printer-Attributes` (operação `0x000B`) com `attributes-charset utf-8`, `attributes-natural-language en` e `printer-uri` igual à URL com o esquema trocado para `ipp`/`ipps`.
  - Para `https` com certificado próprio, aceita o certificado só nesse script (`ServerCertificateValidationCallback`) e anota isso no resultado.
  - Imprime `fila;url;ok|falhou;status-code IPP;detalhe`. Não imprime nada no papel.
- [ ] **Passo 2:** rodar no PC da TI e colar a saída no relatório. O almoxarifado (.97) pode estar desligado: nesse caso fica `falhou (sem resposta)` e a `direta` é mantida, com uma nota.
- [ ] **Passo 3: o Windows aceita `https` na porta Internet?** Criar `ZZ teste gpo https` com `printui /if /r 'https://192.86.221.8:631/ipp/print'`, ver se é criada e apagar. Se não for criada, esvaziar a `direta` da recepção.
- [ ] **Passo 4:** atualizar o mapa e a spec ("Antes de ir para todos": quais ficam sem contingência). Commit `chore(gpo): valida IPP direto das impressoras`.

### Tarefa 5: passo a passo da GPO e inventário no PC da TI

**Files:**
- Create: `gpo/LEIA-ME.md`

- [ ] **Passo 1:** escrever o `LEIA-ME.md` em pt-BR, para o usuário seguir no controlador de domínio:
  1. Copiar `gpo\PrintsrvGpo.psm1`, `printsrv-gpo.ps1`, `printsrv-contingencia.ps1` e `mapa.csv` para `\\labsobralnet.ind\NETLOGON\printsrv\`.
  2. Criar a pasta oculta de relatórios (ex.: `\\<servidor de arquivos>\PrintsrvRelatorio$`). No compartilhamento e no NTFS, dar a "Computadores do domínio" permissão de Modificar e à TI permissão de Leitura.
  3. Criar os grupos de computadores `PRINTSRV-Inventario`, `PRINTSRV-Troca-Piloto` e `PRINTSRV-Troca`.
  4. No GPMC, criar a GPO `PRINTSRV - impressoras` e ligá-la à OU dos computadores.
     - Em Configuração do Computador → Preferências → Configurações do Painel de Controle → Tarefas Agendadas → Nova → Tarefa Agendada (Windows 7 ou superior):
       - executar como `NT AUTHORITY\SYSTEM`, "Executar com privilégios mais altos";
       - gatilhos "Na inicialização" e "Diariamente, repetir a cada 1 hora";
       - ação `powershell.exe` com argumentos `-NoProfile -ExecutionPolicy Bypass -File \\labsobralnet.ind\NETLOGON\printsrv\printsrv-gpo.ps1 -Modo Inventario -Relatorio \\...\PrintsrvRelatorio$`;
       - na aba Comum, "Direcionamento no nível de item" para o grupo `PRINTSRV-Inventario`.
     - Uma segunda tarefa igual, com `-Modo Trocar` e direcionada aos grupos de troca.
  5. Forçar a aplicação com `gpupdate /force` no PC e conferir em `taskschd.msc`.
  6. Como conferir: o relatório central, `C:\ProgramData\PrintsrvGpo\log.txt` e o Visualizador de Eventos (Application, origem PrintsrvGpo).
  7. Como voltar atrás: trocar o `-Modo` da tarefa para `Desfazer` e rodar `gpupdate /force`.
  8. Avisos:
     - só usar o grupo `PRINTSRV-Troca` depois da aprovação da LGPD;
     - ajustes feitos na impressora pelo usuário, como frente e verso, se perdem;
     - a impressora que o usuário escolheu como padrão continua padrão.
- [ ] **Passo 2:** rodar `printsrv-gpo.ps1 -Modo Inventario` (sem filtro, sem `-Relatorio`) como admin no PC da TI, que não muda nada, e colar o relatório local no relatório da tarefa. Isso mostra o que a troca faria nas impressoras reais desse PC.
- [ ] **Passo 3:** commit `docs(gpo): passo a passo da GPO`.

### Tarefa 6: implantação com o usuário (sem código)

Feita pelo controlador com o usuário, cada passo só depois do "pode" dele:

1. O usuário aplica a GPO de inventário em alguns PCs, ou em todos. Lemos juntos os CSVs e decidimos o que fazer com as impressoras ignoradas: WSD, MFNP, IPs fora do mapa, a .92 e a .177.
2. `Trocar` no PC da TI. Impressão de teste em uma impressora trocada e conferência no Tinta Branca ou na API.
3. O usuário escolhe o setor piloto e o coloca em `PRINTSRV-Troca-Piloto`. Acompanhamos uma semana.
4. Depois da aprovação da LGPD: `PRINTSRV-Troca` para todos.
5. Atualizar a memória do projeto e a spec com o que foi aprendido.
