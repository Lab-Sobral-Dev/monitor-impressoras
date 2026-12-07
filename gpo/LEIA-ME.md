# GPO PRINTSRV - impressoras dos PCs

Aponta as impressoras de rede dos PCs do domínio para as filas do PRINTSRV (CUPS, 192.86.221.216), **mantendo o nome** da impressora, com contingência automática se o PRINTSRV cair. Quem executa: a TI, no controlador de domínio.

## Antes de qualquer onda

- **Antivírus (BluePex Business Security).** Durante o desenvolvimento ele apagou um script PowerShell que fazia POSTs HTTP. Antes de qualquer onda, cadastre exclusões no console do BluePex (central) para:
  - `\\labsobralnet.ind\NETLOGON\printsrv\`
  - `C:\ProgramData\PrintsrvGpo\`

  Em **um PC** confira que os arquivos sobrevivem a uma execução: `C:\ProgramData\PrintsrvGpo\log.txt` cresce e os arquivos continuam lá.
- **Verificação elevada no PC da TI, antes do piloto** (o teste de desenvolvimento não rodou como administrador). Em um PowerShell **como administrador**:
  ```
  powershell -ExecutionPolicy Bypass -File <caminho>\printsrv-gpo.ps1 -Modo Inventario
  ```
  Confira no Visualizador de Eventos → Application → origem `PrintsrvGpo`, evento **100**. Depois da primeira troca (`-Modo Trocar`), confira que a tarefa existe e roda como SYSTEM: `Get-ScheduledTask PrintsrvGpo-Contingencia`.
- **LGPD:** o grupo `PRINTSRV-Troca` (todos os PCs) só entra depois da aprovação da LGPD. Inventário e piloto podem ir antes.

## Passo a passo

1. **Copiar os arquivos** `gpo\PrintsrvGpo.psm1`, `printsrv-gpo.ps1`, `printsrv-contingencia.ps1` e `mapa.csv` para `\\labsobralnet.ind\NETLOGON\printsrv\`. **Não** copiar a pasta `tests`.
2. **Criar a pasta oculta de relatórios**, por exemplo `\\<servidor de arquivos>\PrintsrvRelatorio$`. No compartilhamento e no NTFS: "Computadores do domínio" com **Modificar**; TI com **Leitura**.
3. **Criar os grupos de computadores** `PRINTSRV-Inventario`, `PRINTSRV-Troca-Piloto` e `PRINTSRV-Troca`.
4. **No GPMC**, criar a GPO `PRINTSRV - impressoras` e ligá-la à OU dos computadores. Em Configuração do Computador → Preferências → Configurações do Painel de Controle → Tarefas Agendadas → Nova → Tarefa Agendada (Windows 7 ou superior):
   - executar como `NT AUTHORITY\SYSTEM`, com "Executar com privilégios mais altos";
   - gatilhos "Na inicialização" e "Diariamente, repetir a cada 1 hora";
   - ação `powershell.exe`, argumentos:
     `-NoProfile -ExecutionPolicy Bypass -File \\labsobralnet.ind\NETLOGON\printsrv\printsrv-gpo.ps1 -Modo Inventario -Relatorio \\<servidor de arquivos>\PrintsrvRelatorio$`
   - aba Comum → "Direcionamento no nível de item" → grupo `PRINTSRV-Inventario`.
   - **Segunda tarefa igual**, com `-Modo Trocar`, direcionada a `PRINTSRV-Troca-Piloto` (e depois também a `PRINTSRV-Troca`).
5. **Aplicar:** `gpupdate /force` no PC e conferir a tarefa em `taskschd.msc`.
6. **Conferir:** o relatório central (`<PC>.csv` na pasta de relatórios), `C:\ProgramData\PrintsrvGpo\log.txt` e o Visualizador de Eventos (Application, origem `PrintsrvGpo`).
7. **Voltar atrás:** trocar o `-Modo` da tarefa para `Desfazer` e rodar `gpupdate /force`. O estado anterior vem do `backup.json` local.

## O que o script faz e não faz

- O script copia módulo, mapa e contingência para `C:\ProgramData\PrintsrvGpo\` e usa essa cópia local se a rede falhar.
- Impressoras com trabalhos na fila não são mexidas naquela passada (evento 201); entram na próxima.
- Cópias do Windows com nome "(Copiar n)" aparecem no relatório como `copia duplicada` e são ignoradas.
- Só impressoras TCP/IP/IPP com IP presente no `mapa.csv` são trocadas; as demais (WSD, USB, Canon MFNP, Epson etc.) ficam como estão e o motivo vai no relatório.

## Contingência (PRINTSRV fora do ar)

Depois da primeira troca o PC ganha a tarefa `PrintsrvGpo-Contingencia` (SYSTEM, a cada 5 minutos). Ela testa a porta 631 do PRINTSRV; com falhas seguidas aponta as impressoras direto para o equipamento (URL direta do `mapa.csv`) e, quando o PRINTSRV volta, devolve.

- **Sem contingência:** contabilidade (192.86.221.20, sem IPP) e recepção (192.86.221.8, só IPPS; o Windows não cria porta de Internet https). Se o PRINTSRV cair, essas duas ficam sem imprimir.
- **Na queda real:** trabalhos parados na fila local são **cancelados** ao passar para o modo direto (não imprimiriam de qualquer jeito). O evento 290 lista documento e usuário para reimprimir.
- **Na volta:** nada é cancelado. Se o equipamento mostra trabalhos na fila, a impressora continua direta (sem captura) e o evento 290 é registrado de hora em hora, depois de cerca de 1 hora.

## O que o usuário perde

- Preferências por impressora (frente e verso padrão etc.) e configurações de compartilhamento da impressora.
- A impressora **padrão** de cada usuário logado é preservada.

## Monitoramento: eventos (Application, origem PrintsrvGpo)

| Id | Significado |
|----|-------------|
| 100 | Inventário: resumo (quantas impressoras, trocar/ignorar e motivos) |
| 200 | Impressora trocada para o PRINTSRV |
| 201 | Troca/desfazer adiado (fila com trabalhos ou Windows não removeu) |
| 290 | Erro ou aviso: falha, impressora ausente, trabalhos cancelados, impressora direta sem captura |
| 300 | Impressora desfeita (voltou ao driver e porta antigos) |
| 400 | Contingência: impressora apontada direto para o equipamento |
| 401 | Impressora devolvida ao PRINTSRV |

Eventos 290 com "IMPRESSORA AUSENTE" pedem ação manual: recriar com os dados do `backup.json` ou rodar `-Modo Desfazer`.
