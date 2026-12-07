# Visualização de impressões — design

Data: 07/12/2026 · Branch: `melhorias`

## Por quê

A TI precisa ver **o conteúdo** do que cada pessoa imprime, e não só quem imprimiu e quantas páginas (isso a aba "Auditoria de Impressão" dos Relatórios já mostra). A visualização fica no Tinta Branca, separada por setor e por pessoa, com cada impressão aberta como PDF ou, quando não der, como JPG.

## Metas

- Cada trabalho impresso nas impressoras de rede fica guardado e pode ser aberto no Tinta Branca como PDF, ou como imagem JPG por página quando o PDF não for possível.
- Uma aba nova, **"Visualização de impressões"**, lista os setores. Dentro de cada setor aparecem as pessoas e, para cada pessoa, as impressões com data/hora, documento, páginas e o arquivo.
- Para quem imprime, nada muda no dia a dia: a impressora continua com o mesmo nome no PC.

## Fora do escopo

- Impressoras USB. Elas não passam pela rede.
- Bloquear ou cobrar impressões (cotas). A ferramenta só registra o que foi impresso.
- Cadastro de pessoas por setor. O setor é o da impressora (ver Decisões).
- Impressões feitas antes desta mudança, porque elas não foram guardadas.

## O que tornaria isto um fracasso

- As pessoas deixarem de conseguir imprimir, ou terem que procurar uma impressora com outro nome.
- O conteúdo das impressões ficar visível para quem não é da TI.
- O disco do servidor lotar com os arquivos.

## Restrições

- **Hoje quase tudo vai direto ao IP da impressora.** No PC da TI, só a fila `PIXMA130` passa pelo PRINTSRV. Para capturar o conteúdo, todas as impressoras precisam passar por ele.
- **Os drivers dos fabricantes não servem.** O UFR II da Canon e o driver da Epson geram formatos fechados, que não dá para converter. Por isso, os PCs vão usar o **Microsoft IPP Class Driver**, que envia PDF ou PWG-raster.
- Os PCs estão no domínio, então a troca pode ser distribuída por **GPO**.
- **Como o PRINTSRV é hoje** (lido no servidor em 07/12/2026): é um contêiner Docker `printserver` em `suporte@192.86.221.216:~/printserver`, com `Dockerfile`, `docker-compose.yml`, `pagelog_api.py`, `backend-pagecount.py`, `smb.conf` e `supervisord.conf`.
  - Imagem Ubuntu 24.04 com CUPS, mais Samba ligado ao AD (LABSOBRALNET), mais a API do log na porta 8631. Os volumes são `printserver_cups_logs`, `printserver_cups_config` e `printserver_samba_state`.
  - Hoje existe **uma fila só**, a `PIXMA130`. Ela é raw, compartilhada por SMB, e usa o backend próprio `pagecount://ip:porta`. Esse backend repassa os bytes para a 9100 e mede as páginas por SNMP, gravando em `job_pages.log`.
  - O contêiner **não tem** cups-filters, ghostscript nem poppler.
  - O SSH funciona com chave para o usuário `suporte`. O `sudo` pede senha, e o Docker só funciona com sudo, então reconstruir e reiniciar o contêiner exige o usuário.
- O Tinta Branca roda em Docker, com o volume `db_data` montado em `/data`.
- Entra no Tinta Branca só quem passou pela permissão `ti.monitoramento.read` do Gestão. Quem entra sem cadastro prévio vira **admin**.

## Abordagens consideradas

| | Como | Prós | Contras |
|---|---|---|---|
| **A (escolhida)** | Todas as filas dos PCs passam pelo PRINTSRV, com driver IPP genérico. O CUPS guarda uma cópia e a converte em PDF/JPG. | Funciona em todas as marcas. Reaproveita o PRINTSRV e a integração que já existe. A configuração fica num lugar só. | Se o PRINTSRV cair, ninguém imprime. Os usuários perdem as telas próprias dos fabricantes. |
| B | Um agente em cada PC lê o arquivo de spool do Windows e o envia. | A impressão não muda. | É preciso manter um agente em todos os PCs. Com muitos drivers, o spool já sai na linguagem da impressora, e aí não dá para converter. |
| C | Servidor de impressão Windows. | Ferramenta conhecida. | Tem os mesmos problemas de formato do B e exige um servidor novo. |

O usuário escolheu o **A** e aceitou trocar para o driver genérico **em todas** as impressoras.

## Decisões

**Do usuário:**
- Abordagem A, via PRINTSRV.
- Driver genérico (Microsoft IPP Class Driver) em todas as impressoras.
- **O nome da impressora no PC não muda.** A GPO troca só a porta e o driver da impressora que já existe.
- PDF quando possível, JPG quando não.
- Separar por setor e, dentro do setor, por pessoa.

**Do Claude** (o usuário pode corrigir):
- **Setor = setor da impressora usada.** É a coluna `localizacao` de `impressoras`. A ligação entre a fila e a impressora é feita pelo **IP de destino da fila**: o PRINTSRV informa o IP, tirado do `device-uri`, em cada trabalho, e o Tinta Branca procura `impressoras.ip`. Assim, quando uma fila muda de nome, a ligação não quebra. Não há cadastro de pessoas por setor. A "pessoa" é o login do Windows que chega no CUPS como `requesting-user-name`. Ainda é preciso confirmar no servidor se ele chega sem o domínio; se vier `DOMINIO\usuario`, o Tinta Branca remove o domínio.
- **Retenção de 90 dias.** Uma limpeza diária apaga os arquivos e os registros mais antigos.
- **Permissão própria `ver_impressoes`.** Ela **não** entra junto com o perfil admin: precisa ser marcada de propósito em Usuários, porque quem entra pelo SSO vira admin automaticamente.
- **Os arquivos ficam no Tinta Branca.** O Tinta Branca baixa cada arquivo do PRINTSRV e o guarda em `/data/impressoes/AAAA/MM/<id>.pdf` (ou `<id>-pN.jpg`). Depois que o Tinta Branca confirma a cópia, o PRINTSRV pode apagar a dele.

## Como funciona

### 1. PRINTSRV (.216): captura e conversão

- Uma fila CUPS por impressora, com o mesmo nome que os PCs usam. Cada fila é **IPP Everywhere/driverless** (`lpadmin -m everywhere`) e passa a usar um backend próprio, `captura`, que envolve o backend `ipp` padrão: o device-uri fica `captura:ipp://<ip>/ipp/print`, ou `captura:socket://<ip>:9100` para impressoras sem IPP.
- **Onde a cópia é feita:** no backend `captura`, seguindo o modelo do `pagecount` que já existe. Antes de repassar o trabalho ao backend real, ele copia o **documento original enviado pelo PC**, que fica no spool do CUPS em `/var/spool/cups/d<job, 5 dígitos>-001`, para `/var/spool/captura/`. O backend roda como root (0700), como o `pagecount`, então consegue ler o spool. A cópia fica protegida por `try` e **nunca** impede a impressão. O formato que chega do driver IPP do Windows é PDF ou PWG-raster; isso ainda precisa ser confirmado na primeira impressão de teste.
- A contagem de páginas por SNMP do `pagecount` passa para dentro do `captura`, para a aba de Auditoria continuar funcionando.
- `Dockerfile`: entram `cups-filters`, `ghostscript` e `poppler-utils`; `/var/spool/captura` vira um volume novo, `printserver_captura`.
- Conversão:
  - **PDF:** guardado como está.
  - **PWG-raster/URF:** convertido para PDF (cups-filters `rastertopdf`/ghostscript). Se falhar, vira JPG, uma imagem por página.
  - Se nada funcionar, o registro fica sem arquivo e o Tinta Branca mostra "conteúdo indisponível".
- O serviço da porta 8631 ganha duas rotas:
  - `GET /api/conteudos?since_id=N`: lista os trabalhos novos com `job_id`, fila, IP de destino, usuário, host, documento, páginas, data/hora, tipo (`pdf`/`jpg`) e quantidade de arquivos.
  - `GET /api/conteudos/<job_id>/<n>`: devolve o arquivo.
  - `DELETE /api/conteudos/<job_id>`: o Tinta Branca chama depois de guardar a cópia.
- **Cada impressão é guardada uma vez só.** A cópia acontece antes de o CUPS repassar o trabalho à impressora. Ela não pode atrasar nem impedir a impressão: se a cópia falhar, a impressão sai mesmo assim e o erro vai para o log.

### 2. Tinta Branca

- **Coleta:** junto com `coletarImpressoes`, a cada 5 minutos. Ela busca os conteúdos novos, baixa os arquivos para `/data/impressoes/...`, grava na tabela nova `impressoes_conteudo` e confirma com `DELETE`.
  - Colunas: `id`, `job_id`, `fila`, `ip_destino`, `usuario`, `hostname_origem`, `documento`, `paginas`, `tipo`, `arquivos` (JSON com os caminhos) e `impresso_em`.
  - Unicidade: `(fila, job_id, impresso_em)`. O CUPS reinicia a contagem de `job_id` quando é reinstalado.
- **API** (todas exigem a permissão `ver_impressoes`):
  - `GET /api/impressoes/setores?dias=7|30|90`: lista setor → pessoas → total de impressões.
  - `GET /api/impressoes?setor=&usuario=&dias=&busca=`: lista as impressões.
  - `GET /api/impressoes/<id>/arquivo/<n>`: entrega o PDF/JPG com `Content-Disposition: inline`. O caminho é montado pelo servidor, nunca a partir do que vem na requisição.
- **Limpeza diária:** apaga os arquivos e as linhas com mais de 90 dias.
- **Tela** `impressoes.html`, no padrão lista-detalhe (`lista-detalhe.css`) das Impressoras e das Notificações:

```
Visualização de impressões        [últimos 7 dias ▾] [buscar pessoa/documento]
┌ Setores ─────────┐┌ RH › maria.silva ──────────────────────────────────┐
│ RH           32  ││ 07/12 09:14  Contrato_admissao.docx  3 pág  [PDF]  │
│  · maria.silva 18││ 07/12 08:50  Escala dezembro.xlsx    1 pág  [PDF]  │
│  · joao.souza  14││ 06/12 16:02  (sem nome)              2 pág  [JPG]  │
│ Financeiro   21  │├─────────────────────────────────────────────────────┤
│  · ...           ││  [ PDF no visualizador do navegador / JPG com ◀ ▶ ] │
└──────────────────┘└─────────────────────────────────────────────────────┘
```

  - A aba entra no menu do topo, só para quem tem `ver_impressoes`.
  - As filas que não estão ligadas a nenhuma impressora cadastrada aparecem no grupo "Sem setor".

### 3. PCs (GPO)

- **Teste no PC da TI (07/12):** o Windows não deixa trocar só a porta de uma impressora para uma porta IPP (`Set-Printer`, WMI e `printui /Xs` recusam). O que funciona é **apagar e recriar a impressora com o mesmo nome**: `rundll32 printui.dll,PrintUIEntry /if /b "<nome>" /r "http://192.86.221.216:631/printers/<fila>" /m "Microsoft IPP Class Driver" /z /u`. O nome continua o mesmo para o usuário; perdem-se só preferências feitas na impressora (ex.: frente e verso padrão).
- **Quais impressoras trocar:** o script olha o destino da porta de cada impressora local. Porta TCP/IP com IP (ou nome que resolve para IP) de uma impressora do mapa → troca. Qualquer outra (IP fora do mapa, WSD, porta Canon MFNP, EpsonNet, USB) fica como está e vai para o relatório.
- **Antes de apagar:** grava backup (nome, driver, porta) em `C:\ProgramData\PrintsrvGpo\backup.json`, anota a impressora padrão de cada usuário com sessão aberta e devolve depois. Impressora com trabalho na fila não é mexida nessa passada.
- **Modos do script:** `Inventario` (só relata, não muda nada), `Trocar` e `Desfazer` (recria com o driver e a porta do backup).
- **Entrega:** tarefa agendada por GPO (Preferências), como SYSTEM, na inicialização e a cada hora; sem reiniciar o PC. Os scripts e o mapa ficam em `\labsobralnet.ind\NETLOGON\printsrv\`; o script copia o que precisa para `C:\ProgramData\PrintsrvGpo\`.
- **Relatório central:** cada PC grava `<computador>.csv` numa pasta compartilhada oculta criada pela TI (Computadores do domínio com permissão de modificar). Sem a pasta, fica só o log local e o log de eventos.
- **Implantação em ondas:** inventário em todos → troca no PC da TI → setor piloto → todos (filtro de segurança da GPO por grupo de computadores).

## Continuar imprimindo se o PRINTSRV cair

O usuário pediu (07/12) que uma queda do PRINTSRV não pare a impressão, mesmo se a TI não estiver presente. Há duas defesas, e as duas fazem parte do projeto.

### Defesa 1: o PRINTSRV se recupera sozinho (no .216)

- **Já existe:** `restart: unless-stopped`, que faz o contêiner voltar quando o servidor reinicia, e o supervisord, que reinicia o cupsd, o smbd, o winbindd e a API quando um deles morre.
- **Novo: `healthcheck` no `docker-compose.yml`** a cada 30 s. Ele confere se o CUPS responde (`lpstat -r`/HTTP na porta 631) e se o Samba responde (`smbclient -L localhost -N` ou porta 445).
- **Novo: vigia no host.** É um timer systemd (`printsrv-vigia.timer`, a cada 1 min) que roda `docker inspect`. Se o contêiner estiver `unhealthy` ou parado, ele faz `docker restart printserver` e grava o ocorrido no syslog. Tem um limite de 3 reinícios por hora; depois disso, só alerta, para não ficar num laço.
- **Novo: alerta no Zabbix.** Ele checa as portas 631, 445 e 8631 do .216. Se ficarem fora por mais de 5 min, vai um e-mail pela ação de alertas que já existe ("Impressoras - alertas"). Também vai um e-mail quando o servidor volta.

### Defesa 2: contingência nos PCs (imprime direto)

- Uma tarefa agendada, criada pela mesma GPO, roda o script `printsrv-contingencia.ps1` a cada 5 min, como SYSTEM.
  - **Se o PRINTSRV não responder** na porta 631 em 2 checagens seguidas (cerca de 10 min), o script **recria** cada impressora gerenciada apontando para o IPP **direto da impressora** (`http://<ip>:631/ipp/print`, ou o caminho IPP de cada modelo). O nome e o driver (IPP Class) ficam iguais. Impressora com trabalho na fila espera a próxima passada.
  - **Quando o PRINTSRV voltar** e responder 2 vezes seguidas, o script recria apontando de novo para o PRINTSRV.
  - A tarefa é registrada pelo próprio script de troca e removida pelo `Desfazer`.
  - O mapa impressora → IP direto vem do mesmo arquivo de mapa usado pela GPO.
  - O estado (normal ou contingência) fica num arquivo local, e cada troca vai para o log de eventos do Windows.
- **Antes de ir para todos:** confirmar, em cada modelo, que a impressão IPP direta com o driver IPP Class funciona. As impressoras que não aceitarem ficam sem contingência e são listadas no design final.
- **Resultado (07/12):** `Get-Printer-Attributes` direto respondeu OK nas 11 impressoras com IPP (consulta feita do .216). Ficam **sem contingência**: contabilidade (.20, sem IPP) e recepção (.8, só IPPS: o Windows não cria a porta Internet com `https://192.86.221.8:631/ipp/print`).
- **Ponto fraco aceito:** impressões feitas em contingência **não são capturadas**. O PRINTSRV registra as janelas de queda, vindas do vigia e do Zabbix, e a aba "Visualização de impressões" mostra o aviso "PRINTSRV fora de HH:MM a HH:MM — impressões desse período não foram capturadas".

### Manutenção do .216

O servidor está com reinicialização pendente e 106 atualizações. Isso deve ser agendado fora do expediente, **depois** que as duas defesas estiverem ativas.

## LGPD

Guardar o conteúdo do que é impresso é tratamento de dados pessoais. Antes de ligar para todos, a direção ou o RH devem aprovar, e os funcionários devem ser avisados. Isso não bloqueia o desenvolvimento, mas bloqueia a ida para todos.

## Pendências

- Os arquivos do PRINTSRV não estão em nenhum repositório git, só na pasta do servidor. Antes de mexer, fazer um backup da pasta (`printserver.bak.AAAAMMDD`) e colocar a pasta sob git.
- Os comandos com `sudo` (build e restart do contêiner, `lpadmin` via `docker exec`) são rodados pelo usuário, ou ele informa a senha do sudo num momento em que decidir.
- Confirmar, na primeira impressão de teste, o formato que chega do driver IPP do Windows (PDF ou PWG) e o nome de usuário que chega (com ou sem o domínio).
- Hoje há **um contêiner só** para todas as filas. Uma queda dele é coberta pela seção "Continuar imprimindo se o PRINTSRV cair".

## Fica a critério de quem constrói

- Como copiar o trabalho no CUPS (`PreserveJobFiles` + leitura do spool, ou backend/filtro "tee"), conforme o que existir no .216.
- A qualidade/DPI do JPG.
- A paginação da lista.

## Ordem de construção

1. **Tinta Branca** (dá para fazer já): tabela, permissão, coleta (com um PRINTSRV falso nos testes), API, limpeza e tela, testados com PDFs/JPGs de exemplo.
2. **PRINTSRV**: backup e git da pasta, defesa 1 (healthcheck, vigia e alerta no Zabbix), filas driverless, captura, conversão e rotas.
3. **GPO**: o script de troca, o script de contingência (defesa 2), o teste de IPP direto em cada modelo, o teste no PC da TI, o piloto e depois todos.
