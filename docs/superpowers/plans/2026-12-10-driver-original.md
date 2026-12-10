# Driver original pelo PRINTSRV — Plano de implementação

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Os PCs imprimem com o driver original do fabricante numa porta de internet `http://192.86.221.216:631/printers/<fila>-driver`; o PRINTSRV repassa cru para a impressora (9100) e continua registrando usuário, PC, páginas e (PCL/PS) conteúdo.

**Architecture:** PRINTSRV ganha filas raw `<fila>-driver` com `captura:pagecount://<ip>:9100`; o backend `pagecount` conta páginas pelo documento (PCL/PS) ou pelo SNMP. A GPO ganha o modo `driver` por linha do `mapa.csv`: recria cada impressora com o driver original e a porta `-driver`; a contingência usa porta TCP/IP RAW `<ip>:9100`.

**Tech Stack:** CUPS 2.4.7 (Ubuntu 24.04, contêiner `printserver` no .216), Python 3, Ghostscript 10.02.1, GhostPCL `gpcl6` (a instalar); PowerShell 5.1 + Pester; Node/Jest (Tinta Branca).

**Spec:** `docs/superpowers/specs/2026-12-10-driver-original-design.md`

## Global Constraints

- Filas novas: `<fila>-driver` para almoxarifado .97, contabilidade .20, financeiro .32, fisico-quimico .210, logistica .61, manutencao .180, pcp-compras .77, producao .98, rh .13, recepcao .8, qualidade .99, ti-marketing .130. Validação .177 fica `ipp`.
- URI das filas novas: `captura:pagecount://<ip>:9100`, fila raw, `printer-error-policy=retry-job`, `printer-op-policy=printsrv`, compartilhada.
- Filas atuais (IPP e `-frente-verso`) não são removidas nem alteradas.
- Base da URL no PC: `http://192.86.221.216:631/printers/` (constante `$PRINTSRV_BASE`).
- Nunca deixar o PC sem a impressora; manter o nome; preservar a padrão dos usuários; fax nunca muda.
- Volta: `modo=ipp` no `mapa.csv` faz o PC voltar ao modo de hoje.
- Textos e mensagens em português do Brasil; scripts `.ps1` em UTF-8 com BOM; `mapa.csv` com LF.
- PCs Windows 10 e 11.

## Review Focus

- Driver original ausente no PC (impressora nasceu IPP, sem backup): não mexer, relatar `sem driver original`.
- Documento em formato desconhecido (UFR II, IVEC, ESC/P-R da Epson): imprime normalmente, sem conteúdo, contagem pelo SNMP.
- Contagem que demora (documento enorme): impressão não pode esperar mais que o limite; cai para o SNMP.
- PC em contingência (porta TCP/IP `<ip>:9100` com o driver original) não pode ser confundido com "impressora ainda não trocada" na volta.
- "Frente e Verso" na fila `-frente-verso` vira `-driver` com `TwoSidedLongEdge`; a normal com `OneSided`.

---

### Task 1: Contagem de páginas pelo documento (PRINTSRV)

**Files:**
- Create: `printsrv/captura_contagem.py`
- Modify: `printsrv/backend-pagecount.py`, `printsrv/backend-captura.py` (`ESQUEMAS`), `printsrv/Dockerfile` (copiar o módulo para `/opt/`)
- Test: `printsrv/tests/test_contagem.py`, `printsrv/tests/test_backend_captura.py`

**Interfaces:**
- Produces: `detectar_linguagem(cabecalho: bytes) -> str | None` (`'pcl'`, `'pclxl'`, `'ps'`, `'pdf'` ou `None`); `contar_paginas(caminho: str, tempo_maximo: int = 20) -> int | None`.

- [ ] **Step 1: Testes que falham**

```python
def test_pjl_pclxl():
    assert detectar_linguagem(b'\x1b%-12345X@PJL JOB\r\n@PJL ENTER LANGUAGE=PCLXL\r\n') == 'pclxl'
def test_pjl_postscript():
    assert detectar_linguagem(b'\x1b%-12345X@PJL\r\n@PJL ENTER LANGUAGE = POSTSCRIPT\r\n') == 'ps'
def test_ps_puro():
    assert detectar_linguagem(b'%!PS-Adobe-3.0\n') == 'ps'
def test_pcl5():
    assert detectar_linguagem(b'\x1bE\x1b&l0O') == 'pcl'
def test_desconhecido():
    assert detectar_linguagem(b'\x00\x01UFR') is None
def test_conta_ps_de_duas_paginas(tmp_path):   # gera PS de 2 páginas no teste
    assert contar_paginas(str(ps_duas_paginas(tmp_path))) == 2
def test_formato_desconhecido_nao_conta(tmp_path):
    assert contar_paginas(str(arquivo(tmp_path, b'\x00\x01UFR' * 100))) is None
def test_tempo_esgotado_devolve_none(tmp_path, monkeypatch):  # executável lento simulado
    assert contar_paginas(str(ps_duas_paginas(tmp_path)), tempo_maximo=0) is None
```
E em `test_backend_captura.py`: `captura:pagecount://192.86.221.99:9100` é aceito e executa `<backend_dir>/pagecount`.

- [ ] **Step 2:** `python3 -m pytest printsrv/tests/test_contagem.py printsrv/tests/test_backend_captura.py -q` → FAIL (módulo inexistente / esquema recusado).
- [ ] **Step 3: Implementar.** Ler os primeiros 4 KiB; PJL: procurar `ENTER LANGUAGE *= *(\w+)` (PCLXL→pclxl, PCL→pcl, POSTSCRIPT→ps, PDF→pdf); sem PJL: `%!`→ps, `%PDF`→pdf, `ESC E` ou `ESC &`/`ESC *`→pcl, `) HP-PCL XL`→pclxl. Contar com `-sDEVICE=bbox -dNOPAUSE -dBATCH -dSAFER -q`, contando linhas `%%BoundingBox` no stderr: `gs` para ps/pdf, `gpcl6` para pcl/pclxl (se `shutil.which('gpcl6')` for None → `None`). `subprocess.run(..., timeout=tempo_maximo)`; qualquer erro → `None`. `ESQUEMAS` passa a incluir `'pagecount'`.
- [ ] **Step 4: pagecount usa a contagem.** Antes de enviar: `n = contar_paginas(arquivo)` (arquivo = argv[6] ou stdin salvo em temporário, como hoje). Depois de enviar: se `n`, gravar `n * copias` no `job_pages.log` (mesmo formato de linha de hoje); senão, diferença do SNMP como hoje. Teste: com `contar_paginas` simulado devolvendo 3 e cópias 2, a linha gravada tem `6`.
- [ ] **Step 5:** pytest → PASS.
- [ ] **Step 6: Commit** `printsrv: pagecount conta páginas pelo documento (PCL/PS) e captura aceita pagecount`

### Task 2: Conteúdo de PCL/PS para a Auditoria

**Files:**
- Modify: `printsrv/captura_conversao.py` (`converter`), `printsrv/Dockerfile`
- Test: `printsrv/tests/test_conversao.py`

**Interfaces:**
- Consumes: `detectar_linguagem`, `contar_paginas` (Task 1).
- Produces: `converter(documento, destino)` passa a devolver `{'tipo': 'pdf', 'arquivos': 1, 'paginas_contadas': n}` também para ps/pcl/pclxl.

- [ ] **Step 1: Testes que falham:** `test_postscript_vira_pdf` (PS de 2 páginas → `1.pdf` existe, `paginas_contadas == 2`); `test_pcl_sem_gpcl6_nao_converte` (com `shutil.which` simulado → `tipo is None`, nada escrito em `destino`); `test_linguagem_desconhecida_nao_converte`.
- [ ] **Step 2:** pytest → FAIL.
- [ ] **Step 3: Implementar.** Quando `detectar_formato` der `None`, usar `detectar_linguagem`; ps/pdf→`gs`, pcl/pclxl→`gpcl6`, `-sDEVICE=pdfwrite -dNOPAUSE -dBATCH -dSAFER -o <destino>/1.pdf`, `timeout=120`; respeitar `PAGINAS_MAXIMAS` (contar antes; acima do limite → tipo None com `paginas_contadas`). Erro → apagar o que escreveu (padrão atual).
- [ ] **Step 4: Dockerfile:** instalar o `gpcl6` do release oficial da Artifex (GhostPDL, Linux x86_64, versão fixa + `sha256sum -c`) em `/usr/local/bin/gpcl6`. Sem acesso ao download, a imagem sobe sem `gpcl6` (PCL fica só com contagem SNMP).
- [ ] **Step 5:** pytest → PASS. **Commit** `printsrv: conteúdo de PCL e PostScript na Auditoria`

### Task 3: Filas raw `-driver` no filas.sh / filas.conf

**Files:**
- Modify: `printsrv/filas.sh`, `printsrv/filas.conf`
- Test: `printsrv/tests/test_filas.sh`

**Interfaces:**
- Produces: modelo `raw` no `filas.conf`: `lpadmin -p <fila> -E -v <uri> -o printer-is-shared=true -o printer-error-policy=retry-job -o printer-op-policy=printsrv` **sem `-m`**; depois `-v captura:<uri>`; sem passo de cor.

- [ ] **Step 1: Casos que falham** em `test_filas.sh`: linha `qualidade-driver;pagecount://192.86.221.99:9100;raw` → `lpadmin` chamado sem `-m`, URI final `captura:pagecount://192.86.221.99:9100`, sem chamada de cor; modelo `raw` com opções continua aceito.
- [ ] **Step 2:** `bash printsrv/tests/test_filas.sh` → FAIL. **Step 3:** implementar. **Step 4:** → `TODOS OK`.
- [ ] **Step 5:** acrescentar ao `filas.conf` um bloco comentado "Driver original (10/12/2026)" com as 12 linhas `<fila>-driver;pagecount://<ip>:9100;raw` (lista em Global Constraints).
- [ ] **Step 6: Commit** `printsrv: filas raw -driver para o driver original`

### Task 4: Implantar no PRINTSRV e testar cada fila

**Files:** nenhum no repo (operação no .216; registrar no `printsrv/README.md` a receita usada).

- [ ] **Step 1:** backup no .216: `docker exec printserver tar czf /tmp/cups-antes-driver.tgz /etc/cups /usr/lib/cups/backend /opt` e copiar para `~/printserver/backup-20261210/`.
- [ ] **Step 2:** `docker cp` de `captura_contagem.py`, `captura_conversao.py` (→ `/opt/`), `backend-pagecount.py` (→ `/usr/lib/cups/backend/pagecount`, 0700 root), `backend-captura.py` (→ `/usr/lib/cups/backend/captura`), `filas.sh` e `filas.conf` (→ `/opt/printsrv/`); instalar o `gpcl6` no contêiner com o mesmo procedimento do Dockerfile; copiar os arquivos também para `~/printserver/`.
- [ ] **Step 3:** criar só as filas novas: conf temporário com as 12 linhas → `docker exec -u root printserver bash /opt/printsrv/filas.sh /tmp/driver.conf`. Esperado: `OK 12 / FALHOU 0`.
- [ ] **Step 4:** em cada fila, `lp -d <fila>-driver` de um PostScript de 1 página com o título "Teste driver original". Esperado: folha sai; `job_pages.log` com `1`; captura com `1.pdf`. Pedir ao usuário para confirmar as folhas, se ninguém estiver perto das impressoras, imprimir só na `ti-marketing-driver`.
- [ ] **Step 5: Commit** do README.

### Task 5: Tinta Branca junta `-driver` no setor

**Files:** Modify `backend/lib/impressoes-setor.js` (`setorDaFila`); Test `backend/tests/impressoes-setor.test.js`

- [ ] **Step 1: Teste que falha:** `setorDaFila('qualidade-driver') === 'Qualidade'`; `setorDaFila('manutencao-driver') === 'Manutenção'`.
- [ ] **Step 2:** `npx jest tests/impressoes-setor.test.js` → FAIL. **Step 3:** regex de sufixo `/-(frente-verso|driver)$/`. **Step 4:** → PASS (suíte toda verde).
- [ ] **Step 5: Commit** `auditoria: filas -driver entram no setor`

### Task 6: GPO — mapa com modo e drivers aceitos, decisão do modo driver

**Files:**
- Modify: `gpo/mapa.csv`, `gpo/PrintsrvGpo.psm1` (`Import-PrintsrvMapa`, `Get-DecisaoImpressora`), new function `Get-DriverOriginal`
- Test: `gpo/tests/PrintsrvGpo.Tests.ps1`

**Interfaces:**
- Produces:
  - `mapa.csv` cabeçalho `ip;fila;direta;modo;drivers` (`modo` = `ipp`|`driver`; `drivers` = nomes aceitos separados por `|`). `Import-PrintsrvMapa` aceita também o cabeçalho antigo (`modo=ipp`, `drivers` vazio). Entrada: `@{ Fila; Direta; Modo; Drivers = [string[]] }`.
  - `Get-DecisaoImpressora` devolve também `Modo`, `UrlDriver` (`$PRINTSRV_BASE + Fila + '-driver'`), `FrenteVerso` (`[bool]`) e as ações novas: `para-driver` (está no PRINTSRV pelo IPP — fila, `-frente-verso` ou moderno — e o mapa diz `driver`), `ja-no-driver` (porta de internet em `<fila>-driver`), `em-contingencia` também para porta TCP/IP `<ip>`:9100 quando a impressora está em `estado.json.Pendentes` (parâmetro novo `-Pendentes [string[]]`).
  - `Get-DriverOriginal -Nome [string] -DriverAtual [string] -Backup [object[]] -Aceitos [string[]] -Instalados [string[]] -> [string]` (`''` = sem driver original).
- Lista `drivers` do mapa: levantar dos `backup.json` (`\\<PC>\C$\ProgramData\PrintsrvGpo`) e dos CSV em `\\LABSRV05\PrintsrvRelatorio$` (coluna driver das impressoras ainda não trocadas), por IP.

- [ ] **Step 1: Testes que falham** (Describe por comportamento):
  - mapa novo e antigo carregam; linha `192.86.221.99;qualidade;http://192.86.221.99:631/ipp/print;driver;Canon Generic Plus UFR II|Canon MF650C Series UFRII LT` → `Modo='driver'`, 2 drivers.
  - porta de internet `.../printers/qualidade` com mapa `driver` → `para-driver`, `UrlDriver='http://192.86.221.216:631/printers/qualidade-driver'`, `FrenteVerso=$false`; `.../qualidade-frente-verso` → `para-driver`, `FrenteVerso=$true`; `.../qualidade-driver` → `ja-no-driver`.
  - mesma porta com mapa `ipp` → `ja-no-printsrv` (comportamento de hoje inalterado); `.../qualidade-frente-verso` com mapa `ipp` → `ignorar` motivo `fila fora do mapa principal` (corrige o bug de juntar na fila principal).
  - TCP/IP `192.86.221.99` com nome em `-Pendentes` → `em-contingencia`; sem estar em Pendentes → `trocar` com `Modo='driver'`.
  - Validação .177 (`ipp`) segue as regras de hoje.
  - `Get-DriverOriginal`: backup com driver instalado → ele; backup com driver não instalado e atual = 'Microsoft IPP Class Driver' → primeiro de `Aceitos` que está em `Instalados`; nada disso → `''`; driver atual não-IPP-Class (TCP/IP original) → o atual.
- [ ] **Step 2:** rodar Pester → FAIL. Pester: o PC tem só 3.4; pedir ao usuário autorização para `Install-Module Pester -Scope CurrentUser -MinimumVersion 5 -Force` (PSGallery) antes; sem autorização, rodar no LABTI09.
- [ ] **Step 3:** implementar. **Step 4:** Pester → PASS (suíte toda).
- [ ] **Step 5: Commit** `gpo: mapa com modo driver e decisão do driver original`

### Task 7: GPO — trocar, contingência e scripts manuais no modo driver

**Files:**
- Modify: `gpo/PrintsrvGpo.psm1` (`New-ImpressoraComoAlvo`, `Test-ImpressoraComoAlvo`: alvo `@{ Tipo='driver'; Url; Driver }` = `printui /if /b <nome> /r <url> /m <driver> /z /u /q`), `gpo/printsrv-gpo.ps1` (Trocar), `gpo/printsrv-contingencia.ps1`, `gpo/manutencao-impressoras.ps1`, `gpo/impressoras-frente-verso.ps1`, `gpo/LEIA-ME.md`
- Test: `gpo/tests/PrintsrvGpo.Tests.ps1`

**Interfaces:**
- Consumes: Task 6.
- Produces: `Invoke-ParaDriver -Nome -Url -Driver -FrenteVerso -VoltaUrl -> 'ok'|'revertido'|'mantido'|'ausente'` (usa `Invoke-TrocaComVolta`; volta = como estava; reserva = backup original quando houver).

- [ ] **Step 1: Testes que falham:** `Test-ImpressoraComoAlvo` com alvo `driver` confere porta = URL e driver; `Invoke-ParaDriver` com criação simulada falhando devolve `revertido` e recria a porta anterior; passo de contingência no modo driver gera alvo `@{ Tipo='porta'; Driver=<atual>; Porta='<ip>_9100'; Ip=<ip> }` e, na volta, `@{ Tipo='driver'; Url=UrlDriver; Driver=<atual> }`.
- [ ] **Step 2:** Pester → FAIL. **Step 3:** implementar:
  - Trocar: ações `trocar` (mapa `driver`) e `para-driver` → `Get-DriverOriginal`; `''` → ação `sem-driver-original` no relatório, sem mexer; senão backup (como hoje) + `Invoke-ParaDriver`; depois `Set-PrintConfiguration -DuplexingMode` (`TwoSidedLongEdge` se `FrenteVerso`, senão `OneSided`) e `Set-PadraoDosSids`. Evento 203 "trocada para driver original".
  - Contingência: impressoras `ja-no-driver` vão para TCP/IP RAW `<ip>:9100` com o mesmo driver (nome em `Pendentes`); na volta, para `UrlDriver`.
  - `manutencao-impressoras.ps1` e `impressoras-frente-verso.ps1`: criar com o driver original (via `Get-DriverOriginal`) na URL `-driver`; sem driver → mensagem clara e não cria.
  - LEIA-ME: seção "Modo driver" (como voltar: `modo=ipp`).
- [ ] **Step 4:** Pester → PASS. **Step 5: Commit** `gpo: troca, contingência e scripts no modo driver original`

### Task 8: Piloto no LABTI09 e publicação para todos

**Files:** `gpo/mapa.csv` (modo `driver` nas 12 linhas), NETLOGON.

- [ ] **Step 1:** pedir ao usuário para rodar no LABTI09 (admin), um comando por vez: copiar os arquivos novos para uma pasta local e `powershell -ExecutionPolicy Bypass -File <pasta>\printsrv-gpo.ps1 -Modo Trocar` com o mapa novo. Esperado: eventos 203; `Get-Printer` mostra driver original e porta `.../ti-marketing-driver`; folha de teste sai e aparece no Tinta Branca com usuário e páginas.
- [ ] **Step 2:** testar a contingência no LABTI09 (parar o acesso ao .216 não é possível; simular com `-Servidor` inválido no script de contingência, se existir o parâmetro, ou pular e registrar).
- [ ] **Step 3:** com o OK do usuário, publicar em `\\LABSRV05\NETLOGON\printsrv` (caminho UNC montado com `[char]92`), conferindo hash de cada arquivo depois de copiar. Não editar o XML da GPO.
- [ ] **Step 4:** no dia seguinte (ou após 1 h): ler os CSV em `\\LABSRV05\PrintsrvRelatorio$`, contar `trocado`/`sem-driver-original`/`falha` por setor e relatar ao usuário.
- [ ] **Step 5: Commit** do `mapa.csv`; push e merge na master só com o OK do usuário.
