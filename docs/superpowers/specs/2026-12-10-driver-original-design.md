# Driver original nos PCs, passando pelo PRINTSRV (opção 3 / A)

Data: 10/12/2026 · Decidido com o usuário (TI) nesta data.

## Por que

O SAP Business One roda fora (Ativy, `b1.ativy.com:13058`, TSplus). O usuário acredita que o SAP só imprime bem
com o driver original de cada impressora; hoje os PCs usam o "Microsoft IPP Class Driver" apontando para o
PRINTSRV. Ele quer voltar ao **driver original** em **todos os setores de uma vez**, sem perder o que o Tinta
Branca mostra hoje: quem imprimiu, de qual PC, onde, quantas páginas e, quando possível, o conteúdo.

Observação registrada: a falha do SAP de 10/12 a partir das 14:44 (PDF da Universal Printer não chega nos PCs)
é do lado da Ativy e não depende do driver; o erro antigo do LABMANUT03 (EMF de ~270 MB, impressão
"redirected") existe desde agosto, com o driver original. O usuário decidiu seguir assim mesmo.

## Objetivos

- Todo PC da OU Workstations imprime com o driver original do fabricante.
- O trabalho continua passando pelo PRINTSRV, que registra usuário, PC, impressora, documento e páginas.
- Conteúdo (PDF na Auditoria) para HP, Kyocera e Epson (PCL / PostScript).
- Contingência: PRINTSRV fora do ar → o PC imprime direto na impressora, com o mesmo driver.
- Funciona em Windows 10 e 11.

## Fora do escopo

- Conteúdo das Canon (GX7000/GX7010/MF650C): UFR II / IVEC não são convertíveis. Só contagem.
- Canon GX6000 da Validação (.177): não tem porta 9100 nem 515; continua no modo de hoje (IPP).
- Distribuir pacotes de driver para PCs que não têm o driver original (ver "Sem driver original").
- Mudar o SAP/TSplus da Ativy.

## Não pode acontecer

- Um PC ficar sem a impressora (apagada e não recriada).
- Mudar a impressora padrão dos usuários.
- Fax ser trocado (regra de hoje continua).
- Perder o caminho de volta para o modo atual (IPP) enquanto a mudança não estiver comprovada.

## Abordagens consideradas

- **A (escolhida): porta de internet do Windows → fila crua nova no PRINTSRV.** Driver original no PC, porta
  `http://192.86.221.216:631/printers/<fila>-driver`. Mesmo tipo de porta que a GPO já cria no Win10 (comprovada);
  o Windows envia o usuário pelo IPP. As filas atuais continuam, então voltar é trocar a porta de novo.
- B: porta LPR → `cups-lpd` no contêiner. Mais um serviço para manter; usuário menos confiável. Sem ganho.
- C: porta crua 9100 no PRINTSRV. Perde o usuário. Descartada.

## Como funciona

### PRINTSRV (contêiner `printserver` no .216)

- Uma fila nova por impressora com porta 9100: `<fila>-driver` (ex.: `qualidade-driver`), **raw** (sem PPD,
  CUPS não converte), `device-uri = captura:pagecount://<ip>:9100`. Política `printsrv`, ErrorPolicy retry-job,
  como as outras. Declaradas no `filas.conf` (modelo `raw`) e criadas pelo `filas.sh`.
  Lista: almoxarifado .97, contabilidade .20, financeiro .32, fisico-quimico .210, logistica .61,
  manutencao .180, pcp-compras .77, producao .98, rh .13, recepcao .8, qualidade .99, ti-marketing .130.
- Não há fila "-driver-frente-verso": com driver original o frente e verso é feito pelo driver no PC, então as
  duas impressoras do PC (normal e Frente e Verso) usam a mesma fila `-driver`.
- `backend-captura.py` passa a aceitar o esquema `pagecount` (hoje: ipp, ipps, socket).
- Contagem: `backend-pagecount.py` (SNMP antes/depois) grava `job_pages.log`, que o Tinta Branca já usa
  por cima do `page_log`. Quando a conversão em PDF der certo (HP/Kyocera/Epson), o número de páginas do PDF
  vezes as cópias vale mais que o SNMP (que erra se alguém tirar cópia no mesmo minuto).
- Conversão para a Auditoria: `captura_conversao.py` ganha PCL/PCL XL (GhostPCL `gpcl6`, a instalar na imagem)
  e PostScript (Ghostscript, já instalado). Detectar pelo cabeçalho (`%-12345X@PJL`, `%!PS`, ESC E).
  Formato não reconhecido (UFR II, IVEC): sem conteúdo, sem erro; só a contagem.
- Filas atuais (IPP Everywhere e as `-frente-verso`) continuam como estão.

### GPO (PrintsrvGpo.psm1 / printsrv-gpo.ps1 / printsrv-contingencia.ps1)

- Novo alvo "driver original" substitui o IPP para as impressoras do mapa que têm fila `-driver`
  (nova coluna no `mapa.csv`, ex. `modo=driver`; .177 fica `ipp`).
- Para cada impressora do mapa no PC (inclusive as que já estão no PRINTSRV pelo IPP e as "Frente e Verso"):
  1. Escolher o driver original: a entrada do `backup.json` daquela impressora; senão, um driver já instalado
     no PC do mesmo modelo (lista de nomes aceitos por IP no mapa, ex. `Canon GX7000 series`, `HP Universal
     Printing PCL 6`, `Kyocera ...`); senão, **não mexe** e reporta `sem driver original`.
  2. Recriar com o mesmo nome, driver original e porta de internet `.../printers/<fila>-driver`
     (`printui /if /r <url> /m <driver>`, padrão já usado), com o caminho de volta de hoje (Invoke-TrocaComVolta).
  3. Preservar padrão dos usuários e, na "Frente e Verso", `Set-PrintConfiguration -DuplexingMode TwoSidedLongEdge`.
- Contingência: em vez da URL IPP direta, porta Standard TCP/IP RAW `<ip>:9100` com o mesmo driver; ao voltar,
  porta de internet `-driver` de novo. Corrige junto o bug atual: impressora numa fila fora do mapa principal
  (`-frente-verso`, `-driver`) não pode ser jogada na fila principal.
- Relatório CSV ganha a coluna/valor do modo (`driver`, `ipp`, `sem driver original`).
- Scripts manuais (`manutencao-impressoras.ps1`, `impressoras-frente-verso.ps1`) passam a criar com driver original.

### Tinta Branca

- `setorDaFila`: tirar também o sufixo `-driver` (e `-driver-frente-verso` se surgir).
- Nada mais muda: `page_log` + `job_pages.log` já são coletados a cada minuto.

## Implantação (decisão do usuário: todos de uma vez)

- Filas `-driver` criadas e testadas no PRINTSRV (folha de teste em cada uma) antes de tocar na GPO.
- Teste em um PC (LABTI09) com a GPO nova antes de publicar no NETLOGON; depois publicar para todos no mesmo dia.
- Primeira execução nos PCs: na próxima rodada horária da tarefa ou no boot (não editar o XML da GPO no meio do dia,
  ver nota de 09/12: a tarefa só re-registra quando a GPO muda).
- Volta: o modo `ipp` continua no código; trocar o `mapa.csv` de `driver` para `ipp` devolve os PCs ao modo de hoje.

## Deixado para quem constrói

- Lista exata de nomes de driver aceitos por modelo (levantar dos `backup.json` e relatórios CSV em
  `\\LABSRV05\PrintsrvRelatorio$`).
- Como o worker de captura grava a contagem do PDF de forma que vença a do SNMP no Tinta Branca.
- Testes Pester (rodam no Pester 3.4 deste PC ou no LABTI09) e testes do `filas.sh`/captura.

## Sem driver original

PCs cuja impressora nasceu IPP (sem backup) e não têm driver do modelo continuam no IPP e aparecem no relatório
como `sem driver original`. Depois de ver quantos são, decidir com o usuário se vale distribuir pacotes de driver
(pasta na rede + `pnputil`).
