# GPO PRINTSRV - impressoras dos PCs

Aponta as impressoras dos PCs do domínio para as filas do PRINTSRV (CUPS, 192.86.221.216), **mantendo o nome** da impressora, com contingência automática se o PRINTSRV cair. Quem executa: a TI, no controlador de domínio.

## Antes de qualquer onda

- **Antivírus (BluePex Business Security).** Durante o desenvolvimento ele apagou um script PowerShell que fazia POSTs HTTP. Antes de qualquer onda, cadastre exclusões no console do BluePex (central) para:
  - `\\labsobralnet.ind\NETLOGON\printsrv\`
  - `C:\ProgramData\PrintsrvGpo\`

  Em **um PC** confira que os arquivos sobrevivem a uma execução: `C:\ProgramData\PrintsrvGpo\log.txt` cresce e os arquivos continuam lá.
- **Verificação elevada no PC da TI, antes do piloto** (o teste de desenvolvimento não rodou como administrador). Em um PowerShell **como administrador**:
  ```
  powershell -ExecutionPolicy Bypass -File <caminho>\printsrv-gpo.ps1 -Modo Inventario
  ```
  Confira no Visualizador de Eventos → Application → origem `PrintsrvGpo`, evento **100**. Depois da primeira troca, confira que a tarefa existe e roda como SYSTEM: `Get-ScheduledTask PrintsrvGpo-Contingencia`.
  - Cuidado: `-Modo Trocar` **sem** `-SomenteNomes` no PC da TI troca **todas** as impressoras elegíveis dele. Para teste manual use `-SomenteNomes 'nome*'`.
- **Roteiro como SYSTEM (obrigatório antes do piloto da TI).** O desenvolvimento não rodou como SYSTEM; o comportamento do `printui` na sessão 0 e a proteção da pasta só são verificáveis assim. No PC da TI, como administrador:
  1. Crie uma impressora descartável em porta TCP/IP de um IP do mapa, por exemplo `Add-Printer -Name 'ZZ teste gpo 1' -DriverName '<driver instalado>' -PortName '192.86.221.130'`. Com outro usuário logado no PC (sessão de teste), torne-a a impressora padrão **dele**.
  2. Rode como SYSTEM, com `psexec -s` (Sysinternals) ou com uma tarefa agendada temporária que roda como SYSTEM:
     ```
     psexec -s powershell.exe -NoProfile -ExecutionPolicy Bypass -File <caminho>\printsrv-gpo.ps1 -Modo Trocar -SomenteNomes 'ZZ teste gpo*'
     ```
  3. Confira: a impressora foi recriada no PRINTSRV (o `printui` funcionou na sessão 0, sem janela presa: `Get-Process rundll32` não mostra processo sobrando); a padrão do outro usuário continua sendo `ZZ teste gpo 1`; a tarefa `PrintsrvGpo-Contingencia` foi registrada (`Get-ScheduledTask PrintsrvGpo-Contingencia | Select -Expand Triggers` mostra repetição de 5 minutos; `Settings` com `MultipleInstances IgnoreNew` e limite de 10 minutos); eventos **100/200** no Visualizador de Eventos.
  4. Pasta protegida: `icacls C:\ProgramData\PrintsrvGpo` deve mostrar **só** `NT AUTHORITY\SYSTEM:(OI)(CI)(F)` e `BUILTIN\Administradores:(OI)(CI)(F)`, sem herança, dono Administradores. Um usuário comum **não** consegue abrir o `log.txt`.
  5. Falha simulada: rode como SYSTEM `-Modo Trocar -SomenteNomes 'ZZ teste gpo*' -HostPrintsrv 192.0.2.1` com outra impressora ZZ em TCP/IP: deve sair evento **201** ("PRINTSRV fora; troca adiada") e a impressora fica intacta. Depois rode `printsrv-contingencia.ps1 -HostPrintsrv 192.0.2.1 -SomenteNomes 'ZZ teste gpo*'` duas vezes como SYSTEM: com o equipamento respondendo, a ZZ vai para a URL direta; sem resposta, fica pendente e **não** é apagada. Em nenhum caso pode sobrar `rundll32` ou janela.
  6. Política de execução: `Get-ExecutionPolicy -List`. Se `MachinePolicy` for `AllSigned` (ou `RemoteSigned` com o NETLOGON tratado como Internet), ela **vence** o `-ExecutionPolicy Bypass` da tarefa e o script não roda: ajuste a GPO de política de execução antes do piloto.
  7. Limpeza: `-Modo Desfazer -SomenteNomes 'ZZ teste gpo*'` como SYSTEM, remova as impressoras ZZ, a tarefa `PrintsrvGpo-Contingencia` (se não houver impressora real trocada) e restaure a padrão do outro usuário. Depois, como administrador, **apague as entradas `ZZ teste gpo*` do `C:\ProgramData\PrintsrvGpobackup.json` e do `trocar-estado.json`** (senão a recuperação recria as ZZ na próxima execução) e confira que o `estado.json` está em `normal` (o passo 5 pode tê-lo deixado em `contingencia`; se estiver, apague o `estado.json`).
- **LGPD e aprovações:**
  - O grupo `PRINTSRV-Troca` (todos os PCs) só entra depois da aprovação da LGPD.
  - O piloto fora da TI também exige a aprovação da diretoria/RH e aviso aos usuários do setor.
  - Só o piloto dentro da TI e o Inventário podem ir antes.

## Passo a passo

1. **Copiar os arquivos** `gpo\PrintsrvGpo.psm1`, `printsrv-gpo.ps1`, `printsrv-contingencia.ps1` e `mapa.csv` para `\\labsobralnet.ind\NETLOGON\printsrv\`. **Não** copiar a pasta `tests`. Copie de um **checkout novo** do repositório (`git clone` ou `git checkout` recente), para que os arquivos venham com fim de linha CRLF (`.gitattributes`).
2. **Criar a pasta oculta de relatórios**, por exemplo `\\<servidor de arquivos>\PrintsrvRelatorio$`. No compartilhamento e no NTFS: "Computadores do domínio" com **Modificar**; TI com **Leitura**.
3. **Criar os grupos de computadores** `PRINTSRV-Inventario`, `PRINTSRV-Troca-Piloto` e `PRINTSRV-Troca`.
4. **Criar a GPO** `PRINTSRV - impressoras` no GPMC. **Crie sem ligar** (ou ligue com o link *desabilitado*) à OU dos computadores; só habilite o link depois do passo 5.
5. **Criar as duas tarefas** em Configuração do Computador → Preferências → Configurações do Painel de Controle → Tarefas Agendadas → Nova → Tarefa Agendada (Windows 7 ou superior). **Monte a de Troca do zero; não copie a de Inventário** (a cópia herda o direcionamento errado). Os nomes **não** podem colidir com a tarefa que o script registra localmente (`PrintsrvGpo-Contingencia`):

   | | Tarefa 1 | Tarefa 2 |
   |---|---|---|
   | Nome | `PRINTSRV GPO - Inventario` | `PRINTSRV GPO - Troca` |
   | Ação do script | `-Modo Inventario -Relatorio \\<servidor de arquivos>\PrintsrvRelatorio$` | `-Modo Trocar -Relatorio \\<servidor de arquivos>\PrintsrvRelatorio$` |
   | Direcionamento (aba Comum → "Direcionamento no nível de item" → Novo item → **Grupo de segurança**, "O computador está no grupo") | somente `PRINTSRV-Inventario` | `PRINTSRV-Troca-Piloto` **OU** `PRINTSRV-Troca` (dois itens ligados por OU) |

   Configurações comuns às duas:
   - Ação do GPP: **Substituir**, com **"Remover este item quando não for mais aplicado"** marcado (aba Comum; o GPMC exige a ação Substituir para essa opção). Assim a tarefa some do PC que sai do grupo.
   - Executar como `NT AUTHORITY\SYSTEM`, com "Executar com privilégios mais altos".
   - Gatilhos "Na inicialização" e "Diariamente", repetir a cada 1 hora, duração **Indefinidamente**.
   - Ação: programa `powershell.exe`, argumentos `-NoProfile -ExecutionPolicy Bypass -File \\labsobralnet.ind\NETLOGON\printsrv\printsrv-gpo.ps1 <modo e relatório da tabela>`.
   - Configurações: **"Não iniciar uma nova instância"**; **desmarcar** "Iniciar somente se estiver em corrente alternada" e "Parar se passar para bateria".
6. **Verificar o direcionamento antes de habilitar o link** (e antes de cada promoção de grupo): em um PC **que não é membro** do grupo de troca, a tarefa `PRINTSRV GPO - Troca` **não pode existir** (`Get-ScheduledTask 'PRINTSRV GPO - Troca'` ou `taskschd.msc`). Só então habilite o link da GPO.
   - Incluir um PC em um grupo só vale depois de **reiniciar o PC** (ou `klist -li 0x3e7 purge` como administrador, seguido de `gpupdate /force`).
   - As tarefas do GPP só aparecem no próximo ciclo de atualização da política.
7. **Aplicar:** `gpupdate /force` no PC e conferir em `taskschd.msc`. O `gpupdate` só atualiza a **definição** da tarefa; a execução acontece no próximo gatilho ou ao clicar em "Executar" no `taskschd.msc`.
8. **Promover:** o piloto começa só com `PRINTSRV-Troca-Piloto`. Depois da aprovação, a mesma tarefa de Troca passa a valer também para `PRINTSRV-Troca` (o item de direcionamento já existe). **Tirar um PC de um grupo não reverte nada**: as impressoras trocadas continuam no PRINTSRV, e a tarefa do GPP é **removida** do PC (por causa do "Remover este item…"), então nenhum `Desfazer` vai rodar nele depois. Para tirar um PC: **primeiro** rode o `Desfazer` nele (passo 10) e confira o evento 300; **só depois** tire o PC do grupo. A tarefa local `PrintsrvGpo-Contingencia` **não** é do GPP: ela continua no PC até um `Desfazer` que não deixe nenhuma impressora no PRINTSRV.
9. **Conferir:** o relatório central (`<PC>.csv` na pasta de relatórios), `C:\ProgramData\PrintsrvGpo\log.txt` e o Visualizador de Eventos (Application, origem `PrintsrvGpo`).
10. **Voltar atrás:** na tarefa `PRINTSRV GPO - Troca`, trocar o `-Modo` para `Desfazer` e esperar o gatilho (ou `gpupdate /force` e "Executar"). O estado anterior vem do `backup.json` local do PC. O `Desfazer` reverte as impressoras que estão no PRINTSRV (ou em contingência) e recria, com o driver e a porta originais, as do backup que tinham sumido.
11. **Conferir que não existe item de GPP "Impressoras"** (Configuração do Computador ou do Usuário → Preferências → Configurações do Painel de Controle → Impressoras) criando estas mesmas impressoras TCP/IP com o mesmo nome. Se existir, a cada atualização da política ele recriaria a impressora TCP/IP e a Troca a devolveria ao PRINTSRV, em ciclo. Desative esse item para os PCs dos grupos de troca.

## O que o script faz e não faz

- Copia módulo, mapa e contingência para `C:\ProgramData\PrintsrvGpo\`. A cópia local é usada **só pela tarefa de contingência** (a cada 5 minutos, sem depender da rede). A tarefa do GPP roda o `.ps1` direto do NETLOGON: sem rede, ela não roda.
- **Pasta protegida.** A cada execução como SYSTEM/administrador, `C:\ProgramData\PrintsrvGpo\` fica só com SYSTEM e Administradores (controle total, sem herança, dono Administradores): usuários não leem o `log.txt` (nomes de documentos e usuários, LGPD) nem podem plantar arquivos que o SYSTEM executa. Se a pasta existir **sem** essa proteção (criada por um usuário, por exemplo), ela é renomeada para `PrintsrvGpo.nao-confiavel-<data>`, uma pasta nova é criada e os arquivos são copiados de novo do NETLOGON (evento 290; confira e apague a pasta renomeada). A contingência se recusa a carregar o módulo de uma pasta sem essa proteção (evento 290, sai sem fazer nada).
- **PRINTSRV fora:** o `Trocar` testa a porta 631 do PRINTSRV antes de tudo; se não responder, ou se a contingência estiver ativa, não troca nada naquela execução (evento 201 "PRINTSRV fora; troca adiada").
- **Troca que falha e volta ao estado antigo** (evento 290): tenta de novo nas 2 execuções seguintes; depois de 3 falhas seguidas, só uma tentativa por dia (`trocar-estado.json`).
- **Impressora que sumiu:** toda execução de `Trocar`/`Desfazer` e da contingência recria, com o driver e a porta originais, as impressoras do `backup.json` que não existem mais (evento 290 "recriada a partir do backup"). Para **apagar de vez** uma impressora trocada, apague também a entrada dela no `backup.json`, senão ela volta. O `Inventario` não altera nada.
- **`backup.json` guarda o original da primeira troca para sempre** (nunca é sobrescrito). Se a TI mudar o driver ou o IP de uma impressora depois de um `Desfazer`, apague a entrada dela do `backup.json` (como administrador) **antes** da próxima `Trocar`; senão um `Desfazer` ou uma recuperação futura recria com os dados antigos.
- Só uma execução por vez no PC (mutex `Global\PrintsrvGpo`): se outra estiver rodando, registra "outra execucao em andamento" no log e sai.
- Só são trocadas impressoras **locais** (`Type Local`) cujo equipamento está no `mapa.csv`, nestas portas:
  - **Standard TCP/IP**: IP, ou nome de host que resolve para um IP.
  - **Canon MFNP** e **EpsonNet** (instaladas pelo instalador do fabricante): o IP vem do registro da porta. Como essas portas acompanham o equipamento pelo MAC, o IP guardado pode estar velho: a troca só acontece se o MAC de quem responde hoje naquele IP for o da porta. Se não responder ou for outro equipamento, fica `ignorar` com o motivo e tenta na próxima hora.
  - **WSD** (descoberta automática na rede): o IP vem do dispositivo descoberto. Se o Windows marca o dispositivo como ausente (acontece com o aparelho ligado), usa o último IP conhecido **só** se o MAC de quem responde nesse IP bater com o MAC que aparece no nome ou no identificador do dispositivo (ex.: `_542368CBA633`, `...-6CF2D81AC67E`, `(1a:69:c0)`). Sem essa confirmação: `dispositivo WSD fora da rede agora (ip nao confirmado)`, e tenta na próxima hora.
- **Fax nunca é trocado** (nome ou driver com a palavra "fax"), em qualquer porta: o envio de fax sairia impresso.
- Porta Internet (IPP) de fora do PRINTSRV, USB e outros monitores **não** são trocados. Impressoras de conexão (`\\servidor\fila`) estão fora do escopo.
- No `Desfazer`, a impressora volta com o driver e a porta originais. Se a porta original (ex.: WSD) tiver sumido, ela é recriada como porta TCP/IP com o mesmo nome e o IP do backup.
- Impressoras com trabalhos na fila não são mexidas naquela passada (evento 201); entram na próxima.
- Cópias do Windows com nome "(Copiar n)" aparecem no relatório como `copia duplicada` e são ignoradas.
- A tarefa `PrintsrvGpo-Contingencia` (SYSTEM, a cada 5 minutos, por 10 anos a partir do registro; não inicia nova instância se a anterior ainda roda; limite de 10 minutos; roda na bateria) é registrada **no fim de toda execução de Trocar**, se ainda não existir.

## Contingência (PRINTSRV fora do ar)

A tarefa testa a porta 631 do PRINTSRV. Com **2 falhas seguidas** (cerca de 5 a 10 minutos) aponta as impressoras direto para o equipamento (URL direta do `mapa.csv`); com **2 sucessos seguidos** devolve ao PRINTSRV.

- **Sem contingência:** contabilidade (192.86.221.20, sem IPP) e recepção (192.86.221.8, só IPPS; o Windows não cria porta de Internet https). Se o PRINTSRV cair, essas duas ficam sem imprimir.
- **Na queda real:** antes de mexer, a tarefa testa se o **equipamento** responde (host e porta da URL direta); se não responder (equipamento desligado, PC fora da rede), a impressora fica pendente e **não é removida**. Trabalhos parados na fila local são **cancelados** ao passar para o modo direto (não imprimiriam de qualquer jeito); a remoção espera até 30 s a fila esvaziar. O evento 290 lista documento e usuário para reimprimir.
- Se a troca para a URL direta **e** a volta falharem, a impressora é recriada com o driver e a porta originais do `backup.json` (evento 290); a troca horária devolve ao PRINTSRV quando ele responder.
- **Na volta:** só com o PRINTSRV respondendo naquela passada. Nada é cancelado. Os trabalhos que o Windows mostra **do equipamento** (numa porta IPP ele lista a fila da própria impressora, com trabalhos de outras pessoas, sem tipo de dados) são ignorados: já estão no equipamento e imprimem normalmente. Só trabalhos **ainda no PC** seguram a volta; nesse caso a impressora continua direta (**as impressões não ficam registradas no PRINTSRV**) e o evento 290 é registrado de hora em hora, depois de cerca de 1 hora. O `Desfazer` segue a mesma regra.
- **Em contingência**, o `Get-PrintJob` da impressora pode mostrar trabalhos com estado **Error** mesmo quando a folha sai: é o jeito como o equipamento informa o estado ao Windows (visto na MF650C). Confira se a folha saiu antes de investigar.

## O que o usuário perde

- Preferências por impressora (frente e verso padrão etc.) e configurações de compartilhamento da impressora.
- A impressora **padrão** é preservada **somente para usuários logados** no momento da troca; quem está deslogado pode precisar escolher de novo.
- As abas próprias do fabricante (Canon, HP, Epson): o driver passa a ser o genérico do Windows (IPP Class).

### IPP moderno (Windows 11) x porta antiga (Windows 10)

- **Windows com `Add-Printer -IppURL` (Windows 11):** a impressora é criada pelo IPP moderno (porta `WSD-...` com descrição "IPP Port"; a URL do PRINTSRV fica no dispositivo `SWD\IPP\<Printer UUID>`). O driver genérico recebe as opções do equipamento: frente e verso, cor/cinza/preto, bandeja, tipo de papel, qualidade, várias páginas por folha. O relatório mostra `tipo_porta` = `IPP moderno`.
- **Sem esse recurso (Windows 10):** porta de internet antiga (`http://...`); nas Propriedades aparece praticamente só **Orientação**.
- Impressora já no PRINTSRV pela porta antiga num Windows 11: a troca horária a **recria pelo IPP moderno** (evento 202). Se falhar, volta à porta antiga (continua no PRINTSRV); depois de 3 falhas, uma tentativa por dia.
- O IPP moderno manda o conteúdo em outra conexão (Create-Job + Send-Document): as filas do PRINTSRV usam a política `printsrv` do `filas.sh`, que aceita isso sem login. Sem ela o trabalho fica preso em "job-incoming".
- O usuário chega como `LABSOBRALNET\usuario`; o Tinta Branca tira o domínio.

## Monitoramento: eventos (Application, origem PrintsrvGpo)

| Id | Significado |
|----|-------------|
| 100 | Inventário: resumo (quantas impressoras, trocar/ignorar e motivos) |
| 200 | Impressora trocada para o PRINTSRV |
| 202 | Impressora recriada pelo IPP moderno (opções do equipamento no driver) |
| 201 | Troca/desfazer adiado (fila com trabalhos, Windows não removeu, PRINTSRV fora ou contingência ativa) |
| 290 | Erro ou aviso: falha, impressora ausente, recriada a partir do backup, trabalhos cancelados, impressora direta, pasta sem proteção |
| 203 | Impressora trocada para o driver original na fila `<fila>-driver` |
| 204 | Driver HP Universal marcado como colorido (impressora com `cor` no mapa) |
| 300 | Impressora desfeita (voltou ao driver e porta antigos) |
| 400 | Contingência: impressora apontada direto para o equipamento |
| 401 | Impressora devolvida ao PRINTSRV |

## Evento 290 "IMPRESSORA AUSENTE"

A próxima execução (`Trocar`/`Desfazer` ou a contingência, a cada 5 minutos) tenta recriar sozinha a partir do `backup.json` (evento 290 "recriada a partir do backup"). Se continuar falhando (driver desinstalado, por exemplo), recriar à mão, como administrador, com os dados da entrada da impressora em `C:\ProgramData\PrintsrvGpo\backup.json` (campos `Nome`, `Driver`, `Porta`, `Ip`):

```powershell
# porta TCP/IP (se não existir)
Add-PrinterPort -Name '<Porta>' -PrinterHostAddress '<Ip>'
# impressora com o mesmo nome
Add-Printer -Name '<Nome>' -DriverName '<Driver>' -PortName '<Porta>'
```

Se o driver não estiver instalado, instale-o antes (`Add-PrinterDriver -Name '<Driver>'`).


## Modo driver (driver original), 10/12/2026

O SAP (e outros programas) só imprimem direito com o driver do fabricante. No modo driver o PC usa esse driver e
manda o trabalho para a fila crua `http://192.86.221.216:631/printers/<fila>-driver`; o PRINTSRV só repassa para a
porta 9100 da impressora e conta as páginas (usuário, PC e páginas continuam no Tinta Branca).

- **Onde liga:** coluna `modo` do `mapa.csv` (`driver` ou `ipp`); a coluna `drivers` lista os drivers aceitos,
  separados por `|`. A Validação (.177) fica em `ipp` (não tem porta 9100).
- **Qual driver:** o do `backup.json` (o original daquela impressora), senão o atual se não for o IPP Class,
  senão o primeiro da coluna `drivers` instalado no PC. Sem nenhum: ação `sem-driver-original` no relatório e a
  impressora fica como está (instalar o driver e esperar a próxima hora).
- **Frente e Verso:** a `<nome> - Frente e Verso` vai para a mesma fila `-driver`, com frente e verso como padrão;
  as outras com só frente.
- **Contingência:** PRINTSRV fora → a impressora vai para uma porta TCP/IP RAW `PRINTSRV-DIRETA-<ip>` (9100), com o
  mesmo driver; quando o PRINTSRV volta, para a fila `-driver`. O nome da porta é o que marca a contingência.
- **Como voltar ao IPP:** trocar `driver` por `ipp` no `mapa.csv` da impressora; a troca horária leva de volta para
  a fila normal (ou a `-frente-verso`), com o IPP Class (ação `para-ipp`).
- **HP Universal colorido (6ª coluna `cor`):** pela porta do PRINTSRV o HP Universal Printing PCL 6 não consegue
  perguntar ao equipamento o que ele é e o trata como monocromático (tudo sai preto e branco). Com `cor` na 6ª coluna
  do mapa (ex.: a HP E57540 da Qualidade, .114), a troca horária, a contingência e o `impressoras-frente-verso.ps1`
  gravam nos dados do driver dessa impressora que ela é colorida (`MystIsColorDevice`, `MystBIDIIsColorDevice`,
  `printColor`), pelo spooler, sem reiniciá-lo (evento 204). Só vale para o driver HP Universal nas filas dessa
  impressora; as outras não são tocadas. A coluna é opcional e versões antigas do script a ignoram.
- **Scripts manuais:** `impressoras-frente-verso.ps1` e `manutencao-impressoras.ps1` seguem o modo do mapa e criam
  com o driver original na fila `-driver`; sem o driver instalado, avisam e não criam.
