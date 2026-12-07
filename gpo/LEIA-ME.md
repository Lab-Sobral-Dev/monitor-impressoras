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
- **LGPD e aprovações:**
  - O grupo `PRINTSRV-Troca` (todos os PCs) só entra depois da aprovação da LGPD.
  - O piloto fora da TI também exige a aprovação da diretoria/RH e aviso aos usuários do setor.
  - Só o piloto dentro da TI e o Inventário podem ir antes.

## Passo a passo

1. **Copiar os arquivos** `gpo\PrintsrvGpo.psm1`, `printsrv-gpo.ps1`, `printsrv-contingencia.ps1` e `mapa.csv` para `\\labsobralnet.ind\NETLOGON\printsrv\`. **Não** copiar a pasta `tests`.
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
   - Ação do GPP: **Atualizar** (não "Criar").
   - Executar como `NT AUTHORITY\SYSTEM`, com "Executar com privilégios mais altos".
   - Gatilhos "Na inicialização" e "Diariamente", repetir a cada 1 hora, duração **Indefinidamente**.
   - Ação: programa `powershell.exe`, argumentos `-NoProfile -ExecutionPolicy Bypass -File \\labsobralnet.ind\NETLOGON\printsrv\printsrv-gpo.ps1 <modo e relatório da tabela>`.
   - Configurações: **"Não iniciar uma nova instância"**; **desmarcar** "Iniciar somente se estiver em corrente alternada" e "Parar se passar para bateria".
6. **Verificar o direcionamento antes de habilitar o link** (e antes de cada promoção de grupo): em um PC **que não é membro** do grupo de troca, a tarefa `PRINTSRV GPO - Troca` **não pode existir** (`Get-ScheduledTask 'PRINTSRV GPO - Troca'` ou `taskschd.msc`). Só então habilite o link da GPO.
   - Incluir um PC em um grupo só vale depois de **reiniciar o PC** (ou `klist -li 0x3e7 purge` como administrador, seguido de `gpupdate /force`).
   - As tarefas do GPP só aparecem no próximo ciclo de atualização da política.
7. **Aplicar:** `gpupdate /force` no PC e conferir em `taskschd.msc`. O `gpupdate` só atualiza a **definição** da tarefa; a execução acontece no próximo gatilho ou ao clicar em "Executar" no `taskschd.msc`.
8. **Promover:** o piloto começa só com `PRINTSRV-Troca-Piloto`. Depois da aprovação, a mesma tarefa de Troca passa a valer também para `PRINTSRV-Troca` (o item de direcionamento já existe). **Tirar um PC de um grupo não reverte nada**: as impressoras trocadas continuam no PRINTSRV até um `Desfazer` rodar nele.
9. **Conferir:** o relatório central (`<PC>.csv` na pasta de relatórios), `C:\ProgramData\PrintsrvGpo\log.txt` e o Visualizador de Eventos (Application, origem `PrintsrvGpo`).
10. **Voltar atrás:** na tarefa `PRINTSRV GPO - Troca`, trocar o `-Modo` para `Desfazer` e esperar o gatilho (ou `gpupdate /force` e "Executar"). O estado anterior vem do `backup.json` local do PC. O `Desfazer` só reverte impressoras que ainda existem e estão no PRINTSRV.

## O que o script faz e não faz

- Copia módulo, mapa e contingência para `C:\ProgramData\PrintsrvGpo\` e usa essa cópia local se a rede falhar.
- Só uma execução por vez no PC (mutex `Global\PrintsrvGpo`): se outra estiver rodando, registra "outra execucao em andamento" no log e sai.
- Só são trocadas impressoras **locais** (`Type Local`) em porta **Standard TCP/IP** (IP, ou nome de host que resolve para um IP) cujo IP está no `mapa.csv`. Porta Internet (IPP), WSD, Canon MFNP, EpsonNet e USB **não** são trocadas. Impressoras de conexão (`\\servidor\fila`) estão fora do escopo.
- Impressoras com trabalhos na fila não são mexidas naquela passada (evento 201); entram na próxima.
- Cópias do Windows com nome "(Copiar n)" aparecem no relatório como `copia duplicada` e são ignoradas.
- A tarefa `PrintsrvGpo-Contingencia` (SYSTEM, a cada 5 minutos) é registrada **no fim de toda execução de Trocar**.

## Contingência (PRINTSRV fora do ar)

A tarefa testa a porta 631 do PRINTSRV. Com **2 falhas seguidas** (cerca de 5 a 10 minutos) aponta as impressoras direto para o equipamento (URL direta do `mapa.csv`); com **2 sucessos seguidos** devolve ao PRINTSRV.

- **Sem contingência:** contabilidade (192.86.221.20, sem IPP) e recepção (192.86.221.8, só IPPS; o Windows não cria porta de Internet https). Se o PRINTSRV cair, essas duas ficam sem imprimir.
- **Na queda real:** trabalhos parados na fila local são **cancelados** ao passar para o modo direto (não imprimiriam de qualquer jeito). O evento 290 lista documento e usuário para reimprimir.
- **Na volta:** nada é cancelado. Se o equipamento mostra trabalhos, a impressora continua direta (**as impressões não ficam registradas no PRINTSRV**) e o evento 290 é registrado de hora em hora, depois de cerca de 1 hora.

## O que o usuário perde

- Preferências por impressora (frente e verso padrão etc.) e configurações de compartilhamento da impressora.
- A impressora **padrão** é preservada **somente para usuários logados** no momento da troca; quem está deslogado pode precisar escolher de novo.

## Monitoramento: eventos (Application, origem PrintsrvGpo)

| Id | Significado |
|----|-------------|
| 100 | Inventário: resumo (quantas impressoras, trocar/ignorar e motivos) |
| 200 | Impressora trocada para o PRINTSRV |
| 201 | Troca/desfazer adiado (fila com trabalhos ou Windows não removeu) |
| 290 | Erro ou aviso: falha, impressora ausente, trabalhos cancelados, impressora direta |
| 300 | Impressora desfeita (voltou ao driver e porta antigos) |
| 400 | Contingência: impressora apontada direto para o equipamento |
| 401 | Impressora devolvida ao PRINTSRV |

## Evento 290 "IMPRESSORA AUSENTE"

O `-Modo Desfazer` **não** recria impressora que sumiu (ele pula o que não existe). Recriar à mão, como administrador, com os dados da entrada da impressora em `C:\ProgramData\PrintsrvGpo\backup.json` (campos `Nome`, `Driver`, `Porta`, `Ip`):

```powershell
# porta TCP/IP (se não existir)
Add-PrinterPort -Name '<Porta>' -PrinterHostAddress '<Ip>'
# impressora com o mesmo nome
Add-Printer -Name '<Nome>' -DriverName '<Driver>' -PortName '<Porta>'
```

Se o driver não estiver instalado, instale-o antes (`Add-PrinterDriver -Name '<Driver>'`).
