# Visualização de impressões (parte 1: Tinta Branca) — plano de implementação

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** criar no Tinta Branca a aba "Visualização de impressões". Ela busca no PRINTSRV o conteúdo de cada impressão (PDF/JPG), guarda por 90 dias e mostra tudo por setor e por pessoa, só para quem tem a permissão própria.

**Architecture:** um módulo novo, `backend/lib/impressoes-conteudo.js`, cuida da coleta (lista → baixa → grava → confirma), da limpeza e do registro de quedas do PRINTSRV. O `server.js` só liga esse módulo ao banco, às rotas e aos timers. A tela `impressoes.html` segue o padrão lista-detalhe das Notificações. Os arquivos ficam em disco (`IMPRESSOES_DIR`); o banco guarda só os metadados.

**Tech Stack:** Node 24, Express 5, sqlite3, Jest + supertest. Frontend em HTML/JS puro, como o resto do projeto.

**Spec:** `docs/superpowers/specs/2026-12-07-visualizacao-impressoes-design.md`

Partes 2 (PRINTSRV) e 3 (GPO) ganham planos próprios. Este plano entrega uma parte que funciona sozinha e é testada com um PRINTSRV simulado.

## Global Constraints

- Branch `melhorias`. **Não** fazer merge no master (o usuário sobe para o Gestão).
- Textos da tela em português do Brasil, no tom das telas existentes.
- Retenção: **90 dias**.
- Filtro de período: `dias` ∈ {7, 30, 90}, padrão 7.
- A permissão `ver_impressoes` **não** vem do perfil admin. Ela só vale marcada explicitamente no usuário.
- Mesmo token e mesma URL do PRINTSRV já usados: `PAGELOG_API_URL` (ex.: `http://192.86.221.216:8631`) e `PAGELOG_API_TOKEN`, no cabeçalho `X-API-Key`.
- Pasta dos arquivos: `IMPRESSOES_DIR`. Padrão: `path.join(path.dirname(DATABASE_PATH), 'impressoes')`; no Docker fica `/data/impressoes`.
- Limite por arquivo baixado: **100 MB**. Acima disso, o trabalho é registrado sem arquivo.
- O nome de usuário é normalizado: tira o `DOMINIO\` ou o `@dominio` e fica em minúsculas.
- O antivírus desta máquina apaga scripts `.ps1`/`.js` soltos depois de executados. Testes rodam com `npm test`; harness local só via `node -` (heredoc).

## Contrato com o PRINTSRV (a parte 2 implementa)

Todas as rotas exigem `X-API-Key`.

| Rota | Resposta |
|---|---|
| `GET /api/conteudos` | `200 {"itens":[{"id":"<string única>","job_id":123,"fila":"rh","ip_destino":"192.86.221.130","usuario":"LABSOBRALNET\\maria.silva","hostname":"PC-RH-01","documento":"Contrato.docx","paginas":3,"impresso_em":"2026-12-07T12:14:00Z","tipo":"pdf","arquivos":1}]}`, no máximo 50 itens, os mais antigos primeiro. Pode vir `"tipo":null,"arquivos":0` quando a conversão falhou. |
| `GET /api/conteudos/<id>/<n>` | bytes do arquivo `n` (começa em 1). `Content-Type` `application/pdf` ou `image/jpeg`. |
| `DELETE /api/conteudos/<id>` | `204`. Depois disso, o item some da lista. |

## Review Focus

1. **Admin sem a marca `ver_impressoes`** chama `/api/impressoes*` → **403**. A aba não aparece no menu para ele.
2. **`/api/impressoes/:id/arquivo/:n` com `n` fora do intervalo, não numérico ou com `../`** → 404. O caminho é montado só com o que está no banco.
3. **O download falha no meio** (conexão cai, status ≠ 200, arquivo > 100 MB): nenhuma linha fica sem arquivo por erro de rede, nenhum `DELETE` é enviado e o item é tentado de novo no próximo ciclo. Arquivo parcial é apagado.
4. **O mesmo item é entregue duas vezes** (o `DELETE` anterior falhou): ele não é duplicado. A unicidade `(fila, job_id, impresso_em)` vale e o `DELETE` é reenviado.
5. **Nome de documento ou de usuário com HTML** (`<img onerror>`) aparece como texto na tela. Tudo passa por `esc()`.

---

### Task 1: Permissão `ver_impressoes`

**Files:**
- Modify: `backend/server.js`: migração em `usuarios` (perto da linha 374), `gerarTokenAdmin` (~196), resposta do `/api/auth/sso` (~990), `PUT /api/usuarios/:id` (~1052), `GET /api/usuarios` (~1023)
- Modify: `frontend/public/admin-auth.js`: `podeVerImpressoes()`, item no `MENU` e em `montarTopo`
- Modify: `frontend/public/usuarios.html`: checkbox no modal de acesso
- Test: `backend/tests/impressoes-permissao.test.js`

**Interfaces:**
- Produces:
  - coluna `usuarios.ver_impressoes INTEGER DEFAULT 0`;
  - entrada do token com `ver_impressoes: boolean`;
  - sessão SSO (`ic_token`) com `ver_impressoes: boolean`;
  - middleware `exigirVerImpressoes(req, res, next)` em `server.js` (401 sem token, 403 sem a marca);
  - `PUT /api/usuarios/:id` aceita `{ ver_impressoes: true|false }`;
  - `GET /api/usuarios` devolve `ver_impressoes`;
  - no front, `podeVerImpressoes(): boolean`.

- [ ] **Step 1: Escrever os testes que falham.** Em `impressoes-permissao.test.js`, montar um app de teste (`express()`) com `exigirVerImpressoes` (exportado do `server.js`) em `GET /teste`. As rotas reais só chegam na Task 4.
  - `test('admin via SSO sem a marca recebe 403')`: entra com `entrarViaSSO(app, 'admin.sem')` e espera 403 em `/teste` com o token dele.
  - `test('marca ligada pelo PUT libera depois de novo login')`: um admin dá `PUT /api/usuarios/<id do outro>` com `{ ver_impressoes: true }`; o outro entra de novo e recebe 200; a sessão tem `ver_impressoes === true`.
  - `test('PUT com perfil admin não liga a marca sozinho')`: `PUT {perfil:'admin'}` → `GET /api/usuarios` mostra `ver_impressoes: false`.
  - `test('sem token recebe 401')`.
- [ ] **Step 2: Rodar e ver falhar.** `cd backend && npx jest tests/impressoes-permissao.test.js`. Esperado: FAIL (`exigirVerImpressoes` não exportado).
- [ ] **Step 3: Implementar.**
  - Migração: `ALTER TABLE usuarios ADD COLUMN ver_impressoes INTEGER DEFAULT 0`, no mesmo estilo das outras (callback que ignora o erro).
  - `gerarTokenAdmin` grava `ver_impressoes: !!user.ver_impressoes`.
  - A sessão SSO inclui `ver_impressoes`.
  - `exigirVerImpressoes` = `verificarTokenAdmin` + `req.adminUser.ver_impressoes === true`, senão `403 {erro:'Acesso negado para esta função.'}`. Exportar no `module.exports`.
  - `PUT` com `ver_impressoes !== undefined` grava `ver_impressoes = ?` com `ver_impressoes ? 1 : 0`.
- [ ] **Step 4: Rodar e ver passar.** Mesmo comando. Esperado: PASS. Depois, `npm test` inteiro sem quebrar nada.
- [ ] **Step 5: Frontend.**
  - `admin-auth.js`: `function podeVerImpressoes() { const t = getToken(); return !!(t && t.ver_impressoes); }`.
  - Novo item `['Impressões', 'impressoes.html', '__ver_impressoes', []]` no `MENU`, depois de "Relatórios". No `filter` do `montarTopo`, quando `perm === '__ver_impressoes'`, usar `podeVerImpressoes()` em vez de `hasPermission`.
  - `usuarios.html`: no modal "Editar permissões", logo abaixo do editor, um checkbox separado, `id="acessoVerImpressoes"`, rótulo **"Ver o conteúdo das impressões (somente TI)"**. Ele é preenchido com `u.ver_impressoes` e enviado em `salvarAcessos()` como `ver_impressoes`.
- [ ] **Step 6: Commit.** `feat: permissão própria para ver o conteúdo das impressões`

### Task 2: Coleta do conteúdo e registro de quedas

**Files:**
- Create: `backend/lib/impressoes-conteudo.js`
- Modify: `backend/server.js`: tabelas no `dbReady`, `IMPRESSOES_DIR`, chamada no timer de 5 min junto com `coletarImpressoes` (~1586)
- Test: `backend/tests/impressoes-coleta.test.js`

**Interfaces:**
- Produces:
  - Tabela `impressoes_conteudo(id INTEGER PK, origem_id TEXT, job_id INTEGER, fila TEXT, ip_destino TEXT, usuario TEXT, hostname_origem TEXT, documento TEXT, paginas INTEGER, tipo TEXT, arquivos TEXT /* JSON: ["2026/12/15.pdf"] relativos a IMPRESSOES_DIR */, impresso_em TEXT, UNIQUE(fila, job_id, impresso_em))`, com índice em `impresso_em`.
  - Tabela `printsrv_quedas(id INTEGER PK, inicio TEXT NOT NULL, fim TEXT)`.
  - `normalizarUsuario(bruto: string): string`.
  - `async coletarConteudos({ executar, consultarTodos, baseUrl, token, dir, fetchImpl = fetch, agora = () => new Date() }): Promise<{ gravados: number, falhas: number, alcancavel: boolean }>`.
  - `async registrarAlcance({ executar, consultarTodos, alcancavel: boolean, agora: Date })`: abre uma queda (linha com `fim` nulo) na primeira falha e fecha (`fim = agora`) quando volta. Nunca abre duas ao mesmo tempo.

- [ ] **Step 1: Escrever os testes que falham.** Usar um PRINTSRV simulado com `http.createServer` (mesmo padrão de `coletarImpressoes.test.js`), `dir` = `fs.mkdtempSync(os.tmpdir()+'/imp-')` e o `db` em memória do `server.js`.
  - `normaliza 'LABSOBRALNET\\Maria.Silva' e 'maria.silva@labsobralnet.ind' para 'maria.silva'`.
  - `grava PDF e confirma`: 1 item `tipo:'pdf', arquivos:1`. Depois da coleta, a linha existe; `arquivos` = `["2026/12/<id>.pdf"]`, onde `<id>` é o id da linha; o arquivo tem os mesmos bytes; o simulado recebeu `DELETE /api/conteudos/<origem_id>`.
  - `JPG com 2 páginas`: `arquivos` tem 2 caminhos, `<id>-p1.jpg` e `<id>-p2.jpg`.
  - `item sem arquivo (tipo null) grava linha com arquivos [] e confirma`.
  - `download com status 500 não grava linha nem confirma e apaga parcial` (Review Focus 3).
  - `item repetido não duplica e confirma de novo` (Review Focus 4).
  - `arquivo acima de 100 MB`: o simulado manda `Content-Length: 104857601`; a linha é gravada com `arquivos []` e confirmada.
  - `PRINTSRV fora`: com a porta fechada, `alcancavel:false`; depois de `registrarAlcance`, há uma queda aberta. Com o PRINTSRV de volta, a queda é fechada e não abre outra.
- [ ] **Step 2: Rodar e ver falhar.** `npx jest tests/impressoes-coleta.test.js`. Esperado: FAIL (módulo inexistente).
- [ ] **Step 3: Implementar em `lib/impressoes-conteudo.js`.**
  - Primeiro o `INSERT` (para obter o `id`), depois o download para `<dir>/<AAAA>/<MM>/<id>.<ext>.tmp`, depois `rename`, depois o `UPDATE arquivos`, depois o `DELETE` remoto.
  - Se o download falhar: apagar os `.tmp` e a linha recém-inserida, sem `DELETE` remoto.
  - Duplicado (violação do `UNIQUE`): só `DELETE` remoto.
  - Limite de 100 MB pelo `Content-Length` e também contando bytes no stream.
  - Timeout de 30 s por arquivo (`AbortController`).
  - `AAAA/MM` vem de `impresso_em`.
- [ ] **Step 4: Ligar no `server.js`.**
  - Criar as tabelas no `dbReady`.
  - `const IMPRESSOES_DIR = process.env.IMPRESSOES_DIR || path.join(path.dirname(path.resolve(DB_PATH)), 'impressoes')`. Para `:memory:`, os testes passam `IMPRESSOES_DIR`.
  - No timer de 5 min: `coletarConteudos(...)` seguido de `registrarAlcance(...)`. Erros vão para `console.error`, nunca derrubam o processo.
- [ ] **Step 5: Rodar e ver passar.** `npx jest tests/impressoes-coleta.test.js`, depois `npm test`. Esperado: PASS em tudo.
- [ ] **Step 6: Commit.** `feat: coleta o conteúdo das impressões do PRINTSRV`

### Task 3: Limpeza de 90 dias

**Files:**
- Modify: `backend/lib/impressoes-conteudo.js`
- Modify: `backend/server.js`: chamar junto com `limparHistoricoAntigo` no timer diário (~1580)
- Test: `backend/tests/impressoes-coleta.test.js` (mais um `describe`)

**Interfaces:**
- Produces: `async limparConteudosAntigos({ executar, consultarTodos, dir, dias = 90, agora = Date.now() }): Promise<number>` (quantidade de linhas removidas). Apaga os arquivos antes das linhas e também as quedas com `fim` mais antigo que o limite.

- [ ] **Step 1: Escrever o teste que falha.** `test('apaga arquivo e linha com mais de 90 dias e mantém os de 89')`: duas linhas, com `impresso_em` = agora−91d e agora−89d, e arquivos reais no `dir`. Depois da limpeza, sobra 1 linha e só o arquivo de 89 dias existe. O retorno é `1`.
- [ ] **Step 2: Rodar e ver falhar.**
- [ ] **Step 3: Implementar.** Arquivo que já sumiu do disco não é erro (`ENOENT` ignorado).
- [ ] **Step 4: Rodar e ver passar.** `npm test`.
- [ ] **Step 5: Commit.** `feat: impressões guardadas por 90 dias`

### Task 4: API da aba

**Files:**
- Modify: `backend/server.js`: três rotas novas, perto de `/api/relatorios/auditoria`
- Test: `backend/tests/impressoes-api.test.js`

**Interfaces:**
- Consumes: `exigirVerImpressoes` (Task 1), as tabelas da Task 2 e `IMPRESSOES_DIR`.
- Produces:
  - `GET /api/impressoes/setores?dias=` → `[{ setor: string, total: number, pessoas: [{ usuario, total }] }]`.
    - O setor é `impressoras.localizacao` ligado por `impressoras.ip = impressoes_conteudo.ip_destino`. Sem correspondência, o setor é `"Sem setor"`.
    - Setores ordenados por nome, com "Sem setor" por último; pessoas ordenadas por total, decrescente.
  - `GET /api/impressoes?setor=&usuario=&dias=&busca=` → `{ registros: [{ id, usuario, documento, paginas, tipo, arquivos: number, impresso_em, setor, impressora }], quedas: [{ inicio, fim }] }`.
    - `impressora` é o modelo cadastrado ou, se não houver, a `fila`.
    - `busca` faz `LIKE` em `usuario` e em `documento`.
    - Mais recentes primeiro, `LIMIT 500`.
    - `quedas` são as que tocam o período.
  - `GET /api/impressoes/:id/arquivo/:n` → envia o arquivo com `Content-Type` pelo `tipo`, `Content-Disposition: inline` e `Cache-Control: private, no-store`.

- [ ] **Step 1: Escrever os testes que falham.** Usar um usuário com a marca ligada (helper: entrar via SSO e dar `UPDATE usuarios SET ver_impressoes=1` antes de entrar de novo). Inserir as linhas direto no banco, com arquivos no `IMPRESSOES_DIR` temporário.
  - `agrupa por setor da impressora pelo IP e manda desconhecido para "Sem setor"`.
  - `dias=30 inclui item de 20 dias e dias=7 não`.
  - `dias=5 cai no padrão 7`.
  - `busca encontra pelo nome do documento`.
  - `arquivo 1 devolve os bytes com application/pdf`.
  - `arquivo 3 de um item com 1 arquivo → 404`. `n='..%2F..%2Fbanco.db'` → 404. `n='abc'` → 404 (Review Focus 2).
  - `quedas que tocam o período vêm na lista`.
  - `admin sem a marca recebe 403 nas três rotas` (Review Focus 1).
- [ ] **Step 2: Rodar e ver falhar.**
- [ ] **Step 3: Implementar.**
  - `n` precisa casar com `/^\d+$/`. O caminho vem de `JSON.parse(arquivos)[n-1]`, resolvido com `path.resolve(IMPRESSOES_DIR, rel)`, e precisa começar com `IMPRESSOES_DIR + path.sep`; senão, 404.
  - O período usa `datetime('now', ?)` com parâmetro, sem interpolar.
- [ ] **Step 4: Rodar e ver passar.** `npm test`.
- [ ] **Step 5: Commit.** `feat: API da Visualização de impressões`

### Task 5: Tela "Visualização de impressões"

**Files:**
- Create: `frontend/public/impressoes.html`
- Modify: nenhum CSS global. Usar `shared.css`, `admin.css` e `lista-detalhe.css`, mais um `<style>` local, como em `notificacoes.html`.

**Interfaces:**
- Consumes: as rotas da Task 4, mais `podeVerImpressoes()`, `authHeaders()`, `initTheme()` e `setActiveNav()` de `admin-auth.js`.

- [ ] **Step 1: Montar a página.**
  - No topo: `requireAuth()`; se `!podeVerImpressoes()`, `location.replace(firstAllowedPage())`.
  - **Coluna esquerda:** seletor de período (7/30/90), campo de busca, e a lista setor → pessoas com os totais. Clicar numa pessoa filtra; clicar no setor mostra o setor inteiro.
  - **Direita, em cima:** a lista de impressões (data/hora pt-BR, documento, páginas, impressora, selo PDF/JPG ou "conteúdo indisponível").
  - **Direita, embaixo:** o visualizador.
  - **Arquivo:** baixar com `fetch` + `authHeaders()` → `blob` → `URL.createObjectURL`. PDF vai em `<iframe>`; JPG vai em `<img>` com ◀ ▶ entre as páginas. Revogar a URL anterior ao trocar de arquivo. Não dá para usar `src` direto, porque a rota exige o cabeçalho `Authorization`.
  - **Aviso de quedas:** para cada queda do período, no topo, a faixa no estilo `.aviso-topo`: "PRINTSRV fora de DD/MM HH:MM a HH:MM — impressões desse período não foram capturadas" (com `fim` nulo: "PRINTSRV fora desde DD/MM HH:MM…").
  - **Vazio:** "Nenhuma impressão capturada neste período."
  - Todo texto vindo da API passa por `esc()` (Review Focus 5).
- [ ] **Step 2: Conferir no navegador local.**
  - Subir o harness local (`node -` com a moldura `/_local`, igual ao desta sessão) e ligar `ver_impressoes` para o usuário local.
  - Inserir 3 itens de exemplo (2 PDFs e 1 JPG de 2 páginas), em 2 setores, mais 1 queda.
  - Conferir: o menu mostra "Impressões"; os setores e as pessoas aparecem com os totais; o PDF abre; o JPG passa de página; a faixa de queda aparece; um documento com o nome `<b>x</b>` aparece como texto; o tema escuro fica legível.
  - Depois, apagar os dados de exemplo do banco local.
- [ ] **Step 3: Commit.** `feat: tela de Visualização de impressões`

### Task 6: Documentação

**Files:**
- Modify: `README.md`: um item na lista de abas e as variáveis `IMPRESSOES_DIR` e `PAGELOG_API_*`
- Modify: `backend/.env.example`: `IMPRESSOES_DIR` comentado com o padrão

- [ ] **Step 1: Escrever.** README em pt-BR, curto. Dizer que o conteúdo só aparece depois das partes 2 e 3, e que a permissão é marcada em Usuários.
- [ ] **Step 2: Commit.** `docs: Visualização de impressões no README`
