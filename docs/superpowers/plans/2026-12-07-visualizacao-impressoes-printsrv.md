# Visualização de impressões — parte 2 (PRINTSRV) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** O PRINTSRV (.216) guarda uma cópia de cada impressão que passa por ele, converte para PDF (ou JPG), entrega ao Tinta Branca pelas rotas `/api/conteudos`, e se recupera sozinho quando cai.

**Architecture:** Uma fila CUPS driverless por impressora, com o backend `captura` na frente do backend real. O backend só copia o documento do spool e segue para a impressora. Um processo separado, `captura_worker`, converte e grava em `/var/spool/captura/prontos/`. A API da porta 8631 lista, entrega e apaga. A recuperação tem três partes: healthcheck no compose, vigia systemd no host e alerta no Zabbix.

**Tech Stack:** Python 3.12 (biblioteca padrão + Pillow), CUPS 2.4 + cups-filters (Ubuntu 24.04, em Docker), bash, systemd, Zabbix 7.2 API.

**Spec:** `docs/superpowers/specs/2026-12-07-visualizacao-impressoes-design.md` (seções "1. PRINTSRV", "Continuar imprimindo se o PRINTSRV cair", "Pendências"). Parte 1 (Tinta Branca) já pronta: `docs/superpowers/plans/2026-12-07-visualizacao-impressoes-tinta-branca.md`.

## Global Constraints

- Código do PRINTSRV passa a morar neste repositório, em `printsrv/`. O servidor `suporte@192.86.221.216:~/printserver` é só destino de cópia. `printsrv/.env` nunca entra no git (só `printsrv/.env.example`).
- **A impressão nunca pode falhar por causa da captura.** Qualquer erro na cópia vira `WARNING:` no stderr do backend e a impressão segue.
- Contrato com o Tinta Branca (já implementado na parte 1, não mudar):
  - `GET /api/conteudos` → `200 {"itens":[{"id":"<string>","job_id":123,"fila":"rh","ip_destino":"192.86.221.13","usuario":"maria.silva","hostname":"PC-RH-01","documento":"Contrato.docx","paginas":3,"impresso_em":"2026-12-07T12:14:00Z","tipo":"pdf","arquivos":1}]}`, no máximo 50, mais antigos primeiro. `"tipo":null,"arquivos":0` quando não deu para converter.
  - `GET /api/conteudos/<id>/<n>` → bytes, `n` começa em 1, `Content-Type` `application/pdf` ou `image/jpeg`.
  - `DELETE /api/conteudos/<id>` → `204`.
  - Todas exigem o cabeçalho `X-API-Key` igual a `PAGELOG_API_TOKEN` (senão 401), como as rotas que já existem.
  - `tipo` sempre `"pdf"`, `"jpg"` ou `null`, em minúsculas. `impresso_em` sempre ISO UTC com `Z`. `job_id` sempre inteiro.
- `id` de captura: `<epoch em ms, 13 dígitos>-<job_id>`, validado por `^\d{13}-\d+$` em toda rota (bloqueia `..`).
- Pastas (raiz `CAPTURA_DIR`, padrão `/var/spool/captura`): `novos/<id>/`, `prontos/<id>/`, `tmp/`. Escrita sempre em `tmp/` e depois `os.rename` (nunca um item pela metade em `novos/` ou `prontos/`).
- `novos/<id>/meta.json`: `{"id","job_id","fila","ip_destino","usuario","documento","copias","impresso_em"}` e os arquivos `doc-001`, `doc-002`…
- `prontos/<id>/meta.json`: os mesmos campos mais `"hostname"` (string, pode ser `""`), `"paginas"` (int ou null), `"tipo"`, `"arquivos"` (int). Arquivos `1.pdf`, ou `1.jpg`, `2.jpg`…
- Comandos com `sudo` (build, restart, `docker exec`, instalar o vigia) são **rodados pelo usuário**. O plano diz exatamente o que ele roda.
- Testes Python: `python -m unittest discover -s printsrv/tests -v` na raiz do repo (Windows, Python 3.12 + Pillow já instalados). Testes bash: Git Bash.
- Comentários e mensagens em pt-BR. Commits terminam com `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Branch `melhorias`, sem push.

## Descobertas no servidor (07/12, base das decisões)

| Fila | IP | Modelo | IPP | Aceita PDF | URI real |
|---|---|---|---|---|---|
| almoxarifado | .97 | Kyocera M2040dn | sim | sim | `ipp://192.86.221.97/ipp/print` |
| contabilidade | .20 | Kyocera M2040dn | **não** (só 9100) | — | `socket://192.86.221.20:9100` |
| financeiro | .32 | HP 4103 | sim | sim | `ipp://192.86.221.32/ipp/print` |
| fisico-quimico | .210 | Canon GX7010 | sim | **não** | `ipp://192.86.221.210/ipp/print` |
| logistica | .61 | HP E42540 | sim | sim | `ipp://192.86.221.61/ipp/print` |
| manutencao | .180 | Canon GX7010 | sim | **não** | `ipp://192.86.221.180/ipp/print` |
| pcp-compras | .77 | HP 4103 | sim | sim | `ipp://192.86.221.77/ipp/print` |
| producao | .98 | Brother DCP-T820DW | sim | **não** | `ipp://192.86.221.98/ipp/print` |
| rh | .13 | Canon GX7010 | sim | **não** | `ipp://192.86.221.13/ipp/print` |
| recepcao | .8 | Epson WF-C5790 | só IPPS (426) | — | `ipps://192.86.221.8/ipp/print` |
| qualidade | .99 | Canon MF654Cdw | sim | sim | `ipp://192.86.221.99/ipp/print` |
| ti-marketing | .130 | Canon MF654Cdw | sim | sim | `ipp://192.86.221.130/ipp/print` |
| (diretoria) | .111 | Canon GX7010 | sem ping | — | fica fora até responder |
| (microbiologico) | .156 | HP 4103 | sem ping | — | fica fora até responder |

- `/etc/cups` é o volume `printserver_cups_config`: mudanças no `cupsd.conf` feitas no Dockerfile **não** chegam ao contêiner que já existe. Por isso a configuração do CUPS e as filas vão para o script `filas.sh`, rodado com `docker exec`.
- A ação do Zabbix "Impressoras - alertas" (id 21) dispara para triggers do template id 10819 (condição tipo 13). O Zabbix roda no próprio .216, então **se o servidor inteiro cair, não há alerta**. O alerta cobre queda do contêiner ou dos serviços.

**Decisões do Claude neste plano** (o usuário pode corrigir):
- Nomes das filas CUPS em ASCII simples (tabela acima), e não o nome que aparece no Windows. A GPO (parte 3) mantém o nome do Windows e só aponta a porta para `http://192.86.221.216:631/printers/<fila>`.
- O backend só copia. A conversão fica no `captura_worker`, para não atrasar a impressão.
- Formatos convertidos: PDF/PCLm (guardado como PDF), PWG-raster (vira PDF de imagens; se falhar, JPG por página) e JPEG. URF e PostScript ficam como "conteúdo indisponível", porque o driver IPP do Windows não usa esses formatos.
- As imagens são reduzidas para 150 dpi, e o JPG sai com qualidade 85.
- Páginas: vêm de `job-impressions-completed` do CUPS; se o valor for 0 ou faltar, usa as páginas contadas na conversão.
- O SNMP do `pagecount` continua só na fila `PIXMA130`. As filas novas têm páginas no `page_log`, porque os filtros do CUPS contam.
- Retenção no PRINTSRV: `prontos/` com mais de 30 dias e `novos/` com mais de 1 dia são apagados. Um item listado 12 vezes sem `DELETE` (cerca de 1 h) vai para o fim da fila, para não travar os outros.
- `/api/conteudos` responde `503` quando o CUPS não aceita conexão na 631. Assim o Tinta Branca registra a queda mesmo com a API de pé.

## Review Focus

1. Um documento com um caractere estranho no nome, ou um usuário `DOMINIO\nome`, precisa chegar intacto ao `meta.json`, em UTF-8.
2. Spool sem `d<job>-001` (fila raw, job por stdin): a impressão continua e nenhuma captura vazia é criada.
3. PWG com mais de uma página e com linhas repetidas (byte de repetição > 0): todas as páginas saem, cada uma com a altura certa.
4. O worker é reiniciado no meio de uma conversão: nada fica pela metade em `prontos/`, e o item é refeito.
5. `DELETE` ou `GET` com id `../x` ou `1-1/../../etc`: responde 404 e nunca toca em arquivo fora de `prontos/`.

---

### Task 1: Trazer o PRINTSRV para o git e fazer backup

**Files:**
- Create: `printsrv/Dockerfile`, `printsrv/docker-compose.yml`, `printsrv/supervisord.conf`, `printsrv/smb.conf`, `printsrv/krb5.conf`, `printsrv/pagelog_api.py`, `printsrv/backend-pagecount.py` (cópia fiel do servidor), `printsrv/.env.example`, `printsrv/README.md`
- Modify: `.gitignore` (+ `printsrv/.env`)

**Interfaces:** Produces: a pasta `printsrv/` igual ao servidor em 07/12, base para os diffs das próximas tarefas.

- [ ] **Step 1: Backup no servidor** (sem sudo): `ssh -i C:/Users/vsantos/.ssh/id_ed25519 suporte@192.86.221.216 'tar czf ~/printserver.bak.20261207.tgz -C ~ printserver && chmod 600 ~/printserver.bak.20261207.tgz && ls -la ~/printserver.bak.20261207.tgz'`. Esperado: o arquivo existe com mais de 0 bytes.
- [ ] **Step 2: Copiar** os 7 arquivos com `scp` para `printsrv/`, **sem** o `.env`. `printsrv/.env.example` fica com uma linha só: `PAGELOG_API_TOKEN=troque-por-um-token-longo`.
- [ ] **Step 3: `printsrv/README.md`**: o que é cada arquivo, como implantar (copiar com `scp` para `~/printserver`, depois `sudo docker compose up -d --build`) e que o servidor é só destino. Os comandos de sudo ficam com a TI.
- [ ] **Step 4: Conferir** que `git status` não mostra `.env` e que `diff` entre os arquivos locais e os do servidor (`ssh ... cat`) sai vazio.
- [ ] **Step 5: Commit** `printsrv: arquivos atuais do servidor .216 sob git`

### Task 2: Backend `captura`

**Files:**
- Create: `printsrv/backend-captura.py`, `printsrv/tests/test_backend_captura.py`

**Interfaces:**
- Produces: `main(argv: list[str], env: dict, spool_dir: str = '/var/spool/cups', captura_dir: str = '/var/spool/captura', backend_dir: str = '/usr/lib/cups/backend', executar=os.execve, agora=time.time) -> int` e `capturar(job_id: int, argv: list[str], env: dict, spool_dir, captura_dir, agora) -> str | None` (devolve o id criado ou None).
- O arquivo é carregado nos testes com `importlib.util.spec_from_file_location` (o nome tem hífen).

- [ ] **Step 1: Testes que falham** (pastas temporárias e `executar` falso que só registra os argumentos):
  - `test_descoberta_sem_argumentos`: `main(['captura'], {})` devolve 0 e não chama `executar`.
  - `test_copia_documento_e_repassa`: o spool tem `d00042-001` com `b'%PDF-1.7 x'`. `env={'DEVICE_URI':'captura:ipp://192.86.221.13/ipp/print','PRINTER':'rh'}`, `argv=['captura:ipp://...','42','maria.silva','Contrato.docx','2','']`. Resultado: existe `novos/<id>/doc-001` com os mesmos bytes; o `meta.json` tem `job_id 42`, `fila 'rh'`, `ip_destino '192.86.221.13'`, `usuario 'maria.silva'`, `documento 'Contrato.docx'`, `copias 2` e `impresso_em` igual a `agora` em ISO com `Z`. O `executar` recebeu `('<backend_dir>/ipp', ['ipp://192.86.221.13/ipp/print','42','maria.silva','Contrato.docx','2',''], env com DEVICE_URI='ipp://192.86.221.13/ipp/print')`.
  - `test_varios_documentos`: `d00042-001` e `-002` viram `doc-001` e `doc-002`.
  - `test_socket_e_ipps`: `captura:socket://192.86.221.20:9100` executa `<backend_dir>/socket` com `ip_destino` `192.86.221.20`; `captura:ipps://192.86.221.8/ipp/print` executa `<backend_dir>/ipps`.
  - `test_sem_spool_nao_cria_captura_e_imprime` (Review Focus 2): sem `d00042-001`, `novos/` fica vazio, o stderr contém `WARNING:` e o `executar` é chamado.
  - `test_erro_na_copia_nao_impede_impressao`: `captura_dir` aponta para um **arquivo**, não pasta. O `executar` é chamado e não sobra nada em `tmp/`.
  - `test_nome_e_usuario_utf8` (Review Focus 1): documento `Relatório ção.pdf` e usuário `LABSOBRALNET\joão` chegam iguais no `meta.json` (lido como UTF-8).
  - `test_uri_invalida`: `DEVICE_URI='ipp://x'` (sem `captura:`) ou o esquema `lpd` devolvem 1 com `ERROR:` no stderr, sem `executar`.
- [ ] **Step 2: Rodar e ver falhar.** `python -m unittest printsrv.tests.test_backend_captura -v` (ou `discover`). Esperado: FAIL/ERROR.
- [ ] **Step 3: Implementar.** Esquemas permitidos: `ipp`, `ipps` e `socket`. O id é `f"{int(agora()*1000):013d}-{job_id}"`. A cópia vai para `tmp/<id>` e depois `os.rename` para `novos/<id>`. Toda a captura fica dentro de `try/except Exception`. O `main` real termina com `executar(...)`, que nos testes devolve; nesse caso `main` devolve 0. Bloco `if __name__ == '__main__': sys.exit(main(sys.argv, dict(os.environ)))`.
- [ ] **Step 4: Rodar e ver passar.**
- [ ] **Step 5: Commit** `printsrv: backend captura copia o documento e segue para a impressora`

### Task 3: Conversão para PDF/JPG

**Files:**
- Create: `printsrv/captura_conversao.py`, `printsrv/tests/test_conversao.py`

**Interfaces:**
- Produces:
  - `detectar_formato(cabecalho: bytes) -> str | None`: `'pdf'` para `%PDF` (PCLm também começa assim), `'pwg'` para `RaS2`, `'jpeg'` para `\xff\xd8\xff`, e `None` no resto.
  - `ler_pwg(caminho: str) -> Iterator[tuple[PIL.Image.Image, int]]`: imagem e dpi de cada página.
  - `reduzir(img, dpi: int) -> tuple[PIL.Image.Image, int]`: reduz para 150 dpi quando `dpi > 150`.
  - `converter(documento: str, destino: str) -> dict`: devolve `{"tipo": 'pdf'|'jpg'|None, "arquivos": int, "paginas_contadas": int|None}`.
- Regras do PWG (PWG 5102.4): o cabeçalho de página tem 1796 bytes, big-endian, depois de `RaS2`. Offsets: `HWResolution` em 276, `cupsWidth` em 372, `cupsHeight` em 376, `cupsBitsPerColor` em 384, `cupsBitsPerPixel` em 388, `cupsBytesPerLine` em 392, `cupsColorSpace` em 400.
  - **Linha:** um byte `r` (a linha se repete `r+1` vezes). Depois, até completar a linha, um byte de controle `c`:
    - `0..127`: o próximo pixel se repete `c+1` vezes;
    - `129..255`: vêm `257-c` pixels literais;
    - `128`: o resto da linha é branco.
  - **Pixel:** tem `max(1, bitsPerPixel//8)` bytes.
  - **Espaço de cor:**
    - 18 (sGray) e 0 (W), com 8 bits → `'L'`;
    - 19 (sRGB), 20 (AdobeRGB) e 1 (RGB), com 24 bits → `'RGB'`;
    - 3 (K), com 8 bits → `'L'` invertido;
    - 6 (CMYK), com 32 bits → `'CMYK'`;
    - o resto gera `ValueError`.
  - **Branco:** `0xFF` em L e RGB; `0x00` em K e CMYK.

- [ ] **Step 1: Testes que falham.** Os testes montam PWG com um codificador mínimo próprio, em `tests/pwg_util.py`.
  - `test_detecta_formatos`: `%PDF-1.7` → pdf, `RaS2` → pwg, JPEG → jpeg, `UNIRAST` → None, `b''` → None.
  - `test_pdf_copiado`: um PDF de 2 páginas (feito com Pillow) gera `1.pdf` com os mesmos bytes, `tipo 'pdf'`, `arquivos 1`, `paginas_contadas 2`.
  - `test_pwg_gray_duas_paginas_vira_pdf` (Review Focus 3): 2 páginas de 40×30 em sGray a 8 bits, usando repetição de linha (`r=29` numa linha) e os 3 tipos de controle. Resultado: `1.pdf` existe, `tipo 'pdf'`, `paginas_contadas 2`. As imagens de `ler_pwg` têm 40×30 e o pixel (0,0) da página 2 tem o valor codificado.
  - `test_pwg_rgb`: 1 página sRGB de 24 bits com pixel (255,0,0); `ler_pwg` devolve `'RGB'` com esse pixel.
  - `test_pwg_k_invertido`: K a 8 bits com valor 255 vira 0 em `'L'`.
  - `test_reduz_para_150dpi`: `reduzir(img_600x600, 600)` devolve uma imagem de 150×150 e `150`; `reduzir(img_100x100, 100)` devolve a mesma imagem e `100` (nunca aumenta).
  - `test_pdf_falha_vira_jpg`: com `Image.Image.save` falhando só para PDF (patch), saem `1.jpg` e `2.jpg`, com `tipo 'jpg'` e `arquivos 2`.
  - `test_jpeg_copiado`: `1.jpg`, `tipo 'jpg'`, `arquivos 1`, `paginas_contadas 1`.
  - `test_desconhecido_ou_corrompido`: um URF ou um PWG truncado no meio dá `tipo None`, `arquivos 0`, e não sobra arquivo em `destino`.
- [ ] **Step 2: Rodar e ver falhar.**
- [ ] **Step 3: Implementar.**
  - Pillow `save(..., 'PDF', save_all=True, append_images=..., resolution=150)`.
  - JPG com `quality=85`.
  - Páginas de PDF contadas por `re.findall(rb'/Type\s*/Page(?![a-z])', dados)`.
  - Qualquer exceção apaga o que foi escrito em `destino` e devolve `tipo None`.
- [ ] **Step 4: Rodar e ver passar.**
- [ ] **Step 5: Commit** `printsrv: converte PDF, PWG-raster e JPEG para PDF/JPG`

### Task 4: Worker da captura

**Files:**
- Create: `printsrv/captura_ipp.py`, `printsrv/captura_worker.py`, `printsrv/tests/test_worker.py`

**Interfaces:**
- Consumes: `converter(...)` da Task 3; a pasta `novos/<id>/` da Task 2.
- Produces:
  - `captura_ipp.consultar_job(job_id: int, host='127.0.0.1', porta=631) -> dict | None`. Faz `Get-Job-Attributes` (operação `0x0009`, `printer-uri` `ipp://localhost/`, `job-id`) e devolve `{"estado": int, "paginas": int|None, "hostname": str|None}`, tirados de `job-state`, `job-impressions-completed` e `job-originating-host-name`. Devolve `None` em erro ou job inexistente.
  - `captura_worker.processar(captura_dir: str, id: str, consultar_job, agora: float) -> str`: devolve `'pronto'`, `'aguardando'` ou `'descartado'`.
  - `captura_worker.limpar(captura_dir: str, agora: float) -> int`.
  - `captura_worker.rodar(captura_dir, intervalo=5)`, o laço infinito.
- Regras de `processar`:
  - estado 3, 4, 5 ou 6 → `'aguardando'`. Mas se a captura tiver mais de 30 min (pela parte em ms do id), segue como pronto.
  - estado 7 (cancelado) → apaga `novos/<id>` e devolve `'descartado'`.
  - estado 8, 9 ou `None` → converte `doc-001` em `tmp/<id>`, grava o `meta.json` completo e faz `rename` para `prontos/<id>`, depois apaga `novos/<id>`.
  - Se `prontos/<id>` já existir (o worker caiu depois do rename), só apaga `novos/<id>`.
  - `paginas` = `paginas` do job se for maior que 0; senão `paginas_contadas`; senão `null`.
  - Erro inesperado na conversão → pronto com `tipo null` (nunca trava a fila).
- Regras de `limpar`: apaga `prontos/*` com mais de 30 dias, `novos/*` com mais de 1 dia e `tmp/*` com mais de 1 hora. Devolve quantos apagou.

- [ ] **Step 1: Testes que falham** (`consultar_job` falso; `converter` real com um PDF pequeno):
  - `test_job_concluido_vira_pronto`: estado 9, 3 páginas, hostname `PC-RH-01`. O `prontos/<id>/meta.json` tem `paginas 3`, `hostname 'PC-RH-01'`, `tipo 'pdf'`, `arquivos 1`, mais os campos de `novos`; `novos/<id>` sumiu.
  - `test_job_em_andamento_aguarda`, e `test_em_andamento_ha_31_min_segue`.
  - `test_cancelado_descarta`.
  - `test_sem_resposta_do_cups_segue_com_paginas_contadas`: `None` → `paginas` = páginas do PDF, `hostname ''`.
  - `test_reinicio_no_meio` (Review Focus 4): sobra `tmp/<id>` de uma rodada anterior e `novos/<id>` intacto → `processar` termina certo e `tmp/<id>` é refeito. Com `prontos/<id>` e `novos/<id>` ao mesmo tempo, só `novos` é apagado.
  - `test_limpar_respeita_prazos`: itens com 31 e 29 dias, `novos` com 25 h e 23 h → apaga só os vencidos.
  - `test_consultar_job_ipp`: um servidor HTTP local de teste responde a um `Get-Job-Attributes` com bytes IPP montados no teste. `consultar_job` devolve os 3 campos. Uma resposta 404 → `None`.
- [ ] **Step 2: Rodar e ver falhar.**
- [ ] **Step 3: Implementar.**
  - O cliente IPP mínimo usa a biblioteca padrão (`struct`, `http.client`), via POST em `/jobs/` com `Content-Type: application/ipp`.
  - O `rodar` processa `novos/` em ordem de id, chama `limpar` a cada 10 min e registra cada falha com `print(..., file=sys.stderr)`, sem sair do laço.
- [ ] **Step 4: Rodar e ver passar.**
- [ ] **Step 5: Commit** `printsrv: worker converte as capturas e guarda as prontas`

### Task 5: Rotas `/api/conteudos`

**Files:**
- Create: `printsrv/captura_armazem.py`, `printsrv/tests/test_api_conteudos.py`
- Modify: `printsrv/pagelog_api.py`

**Interfaces:**
- Produces:
  - `captura_armazem.listar(captura_dir, limite=50) -> list[dict]`. Itens no formato do contrato; incrementa o arquivo `prontos/<id>/listado` (número em texto). A ordem é `(vezes >= 12, id)`.
  - `arquivo(captura_dir, id, n) -> tuple[str, str] | None`, com caminho e content-type.
  - `apagar(captura_dir, id) -> bool`.
  - `cups_ok(host='127.0.0.1', porta=631, timeout=2) -> bool`.
- `pagelog_api.py`:
  - ganha `do_DELETE`;
  - `CAPTURA_DIR` vem do ambiente, padrão `/var/spool/captura`;
  - o `Handler` vira testável: `Handler.captura_dir` e `Handler.cups_ok` são atributos de classe que os testes trocam;
  - as rotas antigas não mudam.

- [ ] **Step 1: Testes que falham.** `ThreadingHTTPServer` na porta 0, com `API_TOKEN` trocado no módulo.
  - `test_sem_token_401` em GET e DELETE.
  - `test_lista_no_formato_do_contrato`: 2 prontos → `itens` em ordem de id, com todas as 11 chaves; `tipo` minúsculo; `job_id` int.
  - `test_limite_50`: 60 prontos → 50.
  - `test_item_listado_12_vezes_vai_para_o_fim`.
  - `test_baixa_pdf_e_jpg`: `/api/conteudos/<id>/1` traz os bytes e o content-type certo; `n=3` com 2 arquivos → 404.
  - `test_ids_maliciosos_404` (Review Focus 5): `../x`, `1-1%2F..%2F..`, `abc`, `1765000000000-1/../../etc/passwd` em GET e DELETE → 404, e um arquivo-isca fora de `prontos/` continua existindo.
  - `test_delete_apaga_e_some_da_lista`: 204; o segundo DELETE dá 404.
  - `test_cups_fora_503`: com `cups_ok` devolvendo False, `GET /api/conteudos` dá 503 `{"erro":"cups fora"}`.
  - `test_rotas_antigas_intactas`: `/api/pagelog` continua devolvendo `{"lines":...,"total_lines":...}`.
- [ ] **Step 2: Rodar e ver falhar.**
- [ ] **Step 3: Implementar.** Validar o id com `^\d{13}-\d+$` e `n` com `^\d+$` antes de montar qualquer caminho. Responder sempre com `Content-Length`.
- [ ] **Step 4: Rodar e ver passar.**
- [ ] **Step 5: Commit** `printsrv: rotas /api/conteudos para o Tinta Branca`

### Task 6: Imagem, filas e healthcheck

**Files:**
- Modify: `printsrv/Dockerfile`, `printsrv/docker-compose.yml`, `printsrv/supervisord.conf`
- Create: `printsrv/filas.conf`, `printsrv/filas.sh`, `printsrv/tests/test_filas.sh`

**Interfaces:**
- `filas.conf`: uma linha por fila, `fila;uri_real;modelo`, com `#` para comentário. As linhas são as 12 da tabela de descobertas. `modelo` é `everywhere`, exceto `contabilidade`, que usa `drv:///sample.drv/generic.ppd` (PostScript genérico, Kyocera KPDL). `.111` e `.156` entram como linhas comentadas.
- `filas.sh [arquivo]`, rodado dentro do contêiner:
  - primeiro `cupsctl --remote-any --share-printers ServerAlias=*`;
  - para cada linha: `lpadmin -p <fila> -E -v <uri_real> -m <modelo> -o printer-is-shared=true`, depois `lpadmin -p <fila> -v captura:<uri_real>`, `cupsenable <fila>` e `cupsaccept <fila>`;
  - se a impressora não responder, mostra `FALHOU <fila>` e segue para a próxima;
  - no fim, mostra `OK n / FALHOU m`;
  - com `FILAS_DRY=1`, só imprime os comandos.
- **Dockerfile:**
  - acrescenta `cups-filters ghostscript poppler-utils python3-pil`;
  - copia `backend-captura.py` para `/usr/lib/cups/backend/captura` (root, `0700`);
  - copia `captura_*.py` e o `pagelog_api.py` para `/opt/`, e `filas.sh`/`filas.conf` para `/opt/printsrv/`.
- **supervisord:** `[program:captura_worker]` com `command=/usr/bin/python3 /opt/captura_worker.py`, `autorestart=true` e os logs no stdout, como os outros.
- **compose:**
  - volume `printserver_captura:/var/spool/captura`;
  - `healthcheck`: `test: ["CMD", "bash", "-c", "lpstat -r | grep -q 'is running' && echo > /dev/tcp/127.0.0.1/445 && echo > /dev/tcp/127.0.0.1/8631"]`, `interval: 30s`, `timeout: 10s`, `retries: 3`, `start_period: 60s`.

- [ ] **Step 1: Teste que falha.** `printsrv/tests/test_filas.sh`, em bash, com `lpadmin`, `cupsctl`, `cupsenable` e `cupsaccept` falsos num `PATH` temporário. Os falsos registram as chamadas, e o `lpadmin` falha para um URI com `192.0.2.1`. Confere:
  - a ordem das chamadas na fila `rh`;
  - `captura:socket://192.86.221.20:9100` na `contabilidade`;
  - que a falha não para o script;
  - que a saída final é `OK 2 / FALHOU 1` com um `filas.conf` de teste de 3 linhas.
- [ ] **Step 2: Rodar e ver falhar.** `bash printsrv/tests/test_filas.sh`
- [ ] **Step 3: Implementar.**
- [ ] **Step 4: Rodar e ver passar.** Rodar também `python -m unittest discover -s printsrv/tests` e conferir a sintaxe com `docker compose config` só se houver Docker local. Se não houver, conferir o YAML com `python -c "import yaml"` só se PyYAML existir; senão, pular e anotar no relatório.
- [ ] **Step 5: Commit** `printsrv: filas driverless com captura, worker e healthcheck`

### Task 7: Vigia no host

**Files:**
- Create: `printsrv/vigia/printsrv-vigia.sh`, `printsrv/vigia/printsrv-vigia.service`, `printsrv/vigia/printsrv-vigia.timer`, `printsrv/vigia/instalar.sh`, `printsrv/tests/test_vigia.sh`

**Interfaces:**
- `printsrv-vigia.sh` usa estas variáveis, com os padrões:
  - `DOCKER=docker`;
  - `CONTEINER=printserver`;
  - `ESTADO=/var/lib/printsrv-vigia/reinicios`;
  - `LOGGER="logger -t printsrv-vigia"`;
  - `AGORA=$(date +%s)`.
- Regras:
  1. Lê `$DOCKER inspect -f '{{.State.Running}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' $CONTEINER`.
  2. Se o resultado for `true healthy`, `true starting` ou `true ` (sem healthcheck), sai com 0 sem fazer nada.
  3. Senão, conta as linhas de `$ESTADO` com menos de 3600 s.
  4. Se forem menos de 3: roda `$DOCKER restart $CONTEINER` (ou `start`, se estiver parado), acrescenta `$AGORA` ao `$ESTADO` e registra no log `reiniciado (<motivo>)`.
  5. Se forem 3 ou mais: registra no log `limite de 3 reinícios/h atingido, não reiniciei (<motivo>)` e sai com 1.
- `.timer`: `OnBootSec=2min`, `OnUnitActiveSec=1min`.
- `.service`: `Type=oneshot`, `ExecStart=/usr/local/sbin/printsrv-vigia.sh`.
- `instalar.sh`, rodado pelo usuário com sudo: copia os arquivos, faz `systemctl daemon-reload` e `systemctl enable --now printsrv-vigia.timer`.

- [ ] **Step 1: Teste que falha** (`docker` e `logger` falsos):
  - saudável → nenhum restart;
  - `unhealthy` → restart e 1 linha no estado;
  - parado (`false`) → `start`;
  - 3 reinícios nos últimos 3600 s → não reinicia, registra "limite" e sai com 1;
  - reinícios com mais de 1 h não contam.
- [ ] **Step 2: Rodar e ver falhar.** `bash printsrv/tests/test_vigia.sh`
- [ ] **Step 3: Implementar.**
- [ ] **Step 4: Rodar e ver passar.**
- [ ] **Step 5: Commit** `printsrv: vigia reinicia o contêiner quando fica unhealthy`

### Task 8: Alerta no Zabbix

**Files:**
- Create: `printsrv/zabbix/configurar_alertas.py`, `printsrv/tests/test_zabbix_alertas.py`

**Interfaces:**
- `planejar(api) -> list[tuple[str, dict]]`: diz as chamadas que faltam. `api(method, params) -> result` é injetado.
- `aplicar(api, chamadas)`.
- CLI: `python printsrv/zabbix/configurar_alertas.py [--aplicar]`. Lê `ZABBIX_URL` e `ZABBIX_TOKEN` do ambiente. Sem `--aplicar`, só mostra o plano.
- O que o script garante (idempotente: o que já existe não é criado de novo):
  - **Template** `PRINTSRV - servicos`, no grupo de templates `Templates`.
  - **3 itens** do tipo simple check (`type 3`) a cada `1m`: `net.tcp.service[tcp,192.86.221.216,631]`, `...,445]` e `...,8631]`.
  - **3 triggers**, severidade 4 (High), com `max(/PRINTSRV - servicos/net.tcp.service[tcp,192.86.221.216,631],5m)=0`. Os nomes são:
    - `PRINTSRV: CUPS (631) fora há 5 min`;
    - `PRINTSRV: Samba (445) fora há 5 min`;
    - `PRINTSRV: API (8631) fora há 5 min`.
  - **Host** `PRINTSRV`, no grupo `Infra nao-Windows (ICMP)` (id 27), com interface agente `192.86.221.216:10050` e o template ligado.
  - **Ação 21**: acrescenta a condição `{conditiontype:13, operator:0, value:<id do template novo>}`. Mantém `evaltype 0`, para que as condições de template fiquem em "OU", e não mexe nas operações.

- [ ] **Step 1: Testes que falham** (`api` falso em memória):
  - num Zabbix vazio, o plano cria template, itens, triggers, host e a condição;
  - numa segunda rodada sobre o resultado, o plano sai vazio;
  - a condição já existente da ação 21 (template 10819) continua no `action.update`.
- [ ] **Step 2: Rodar e ver falhar.**
- [ ] **Step 3: Implementar** (`urllib.request`, `Authorization: Bearer`).
- [ ] **Step 4: Rodar e ver passar.**
- [ ] **Step 5: Commit** `printsrv: alerta no Zabbix quando o PRINTSRV cai`
- [ ] **Step 6: Aplicar** (controlador, depois da revisão):
  1. rodar sem `--aplicar` e guardar a saída;
  2. guardar `action.get` da ação 21 antes da mudança;
  3. rodar com `--aplicar`;
  4. rodar de novo: o plano tem que sair vazio.

### Task 9: Implantação e primeira impressão de teste (controlador + usuário)

Sem código novo, salvo correções que a impressão de teste mostrar.

- [ ] **Step 1: Copiar** `printsrv/*` para `~/printserver/` com `scp`, sem `.env`, `tests/` e `zabbix/`.
- [ ] **Step 2: O usuário roda no .216:**
  - `sudo docker cp printserver:/etc/cups ~/cups-config.bak.20261207` (backup das filas atuais);
  - `cd ~/printserver && sudo docker compose up -d --build`;
  - `sudo docker exec printserver /opt/printsrv/filas.sh /opt/printsrv/filas.conf`;
  - `sudo bash vigia/instalar.sh`.

  Esperado:
  - `OK 12 / FALHOU 0`;
  - `docker ps` mostra o contêiner como `healthy` em até 2 min;
  - `systemctl list-timers` mostra `printsrv-vigia.timer`;
  - a fila `PIXMA130` continua funcionando.
- [ ] **Step 3: Conferir** por SSH: `curl -s -H "X-API-Key: <token do .env>" http://127.0.0.1:8631/api/conteudos` dá `{"itens":[]}`, e `lpstat -v` (via o usuário) mostra `captura:` em todas as filas.
- [ ] **Step 4: Impressão de teste no PC da TI.**
  - O usuário adiciona uma impressora `Teste PRINTSRV` com a porta `http://192.86.221.216:631/printers/ti-marketing` e o driver Microsoft IPP Class Driver, e imprime uma página do Bloco de Notas.
  - Conferir que a página saiu na .130 e que `/api/conteudos` traz 1 item.
  - Anotar no spec: o formato que chegou (PDF ou PWG), o `usuario` (com ou sem domínio), o `hostname` e as `paginas`.
- [ ] **Step 5: Ponta a ponta no Tinta Branca local.**
  - Subir o lançador local com `PAGELOG_API_URL=http://192.86.221.216:8631` e o token (lido do `.env` do servidor, nunca impresso).
  - Esperar a coleta: a impressão aparece na aba Impressões, no setor TI/Marketing, e o PDF abre.
  - O item some do PRINTSRV (DELETE).
  - A Auditoria mostra a impressão com páginas.
- [ ] **Step 6: Teste de queda.**
  - O usuário roda `sudo docker stop printserver`.
  - Em até 2 min o vigia o liga de novo (`journalctl -t printsrv-vigia`).
  - Em até ~6 min chega o e-mail do Zabbix, e depois o de volta.
- [ ] **Step 7: Atualizar o spec** (seção "Pendências") com o que foi confirmado e commitar `docs: resultados da implantação do PRINTSRV`. O teste de cada modelo e a GPO ficam para a parte 3.
