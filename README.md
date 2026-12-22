# Tinta Branca

Sistema web de cadastro e monitoramento das impressoras da rede: situação, níveis de tinta e toner por SNMP, estoque de suprimentos, notificações do Zabbix, relatórios e auditoria de impressão.

> **Este repositório é público.** Nada de senha, token, banco, conteúdo de impressão ou detalhe de falha de segurança em arquivo, commit, issue ou PR.

## Partes do projeto

| Pasta | O que é | Onde roda |
|---|---|---|
| `backend/` | API Express 5 (Node 24) e banco SQLite | Docker no `.214` |
| `frontend/public/` | Telas em HTML, CSS e JS puros, servidas pelo backend | junto do backend |
| `printsrv/` | Servidor de impressão: CUPS, Samba, captura e API na porta 8631 (ver `printsrv/README.md`) | Docker no `.216` |
| `gpo/` | Scripts que apontam as impressoras dos PCs para o PRINTSRV (ver `gpo/LEIA-ME.md`) | GPO do domínio |
| `zabbix/` | Template, scripts e documentação do monitoramento (ver `zabbix/README.md`) | Zabbix no `.216` |
| `backup/` | Backup do banco e dos volumes, com teste de restauração (ver `backup/LEIA-ME.md`) | nos dois servidores, quando instalado |
| `docs/` | Projetos, planos e propostas de visual | |

Dentro de `backend/`: `server.js` (rotas, coletas), `lib/` (banco, preparação e migrações, sessões, SSO, validação, datas, leitura SNMP, histórico, Zabbix, impressões), `scripts/` (manutenção) e `tests/` (Jest).

## Acesso

A entrada é **somente pelo Gestão** (SSO do Protocolo de Acoplamento). Não há tela de login, usuário padrão nem senha: quem abre o endereço direto é levado ao Gestão.

- O Gestão manda um token assinado com `DOCKING_SECRET_MONITOR_IMPRESSORAS`, de uso único. Sem essa variável, ninguém entra.
- Quem entra pela primeira vez ganha uma conta de Operador, que só vê a tela de impressoras. Mais acesso é dado por um administrador na tela Usuários; só administradores cadastram contas.
- As sessões ficam na memória do servidor: duram até 8 h, caem com 2 h sem uso e terminam quando o servidor reinicia.

## Rodar no PC

Requisitos: Node.js 24 e npm.

```powershell
cd backend
npm ci
Copy-Item .env.example .env
npm start
```

No `.env`, troque `DATABASE_PATH` para `./banco.db` e defina um valor qualquer de teste em `DOCKING_SECRET_MONITOR_IMPRESSORAS`. O servidor responde em `http://localhost:3000`; como a entrada é pelo Gestão, para abrir as telas é preciso um token assinado com o mesmo segredo (ver `backend/tests/sso.js`). `GET /api/saude` responde sem login.

## Configuração

Todas as variáveis estão comentadas em `backend/.env.example`. As principais:

| Variável | Para que serve |
|---|---|
| `DATABASE_PATH` | Arquivo do SQLite (Docker: `/data/banco.db`) |
| `ALLOWED_ORIGIN` | Domínio de onde as telas são servidas |
| `DOCKING_SECRET_MONITOR_IMPRESSORAS` | Segredo compartilhado com o Gestão |
| `GESTAO_URL_TINTA_BRANCA` | Para onde vai quem abre o sistema direto |
| `FAIXAS_IMPRESSORAS` | Redes aceitas no cadastro e na descoberta de impressoras |
| `PAGELOG_API_URL`, `PAGELOG_API_TOKEN` | API do PRINTSRV (auditoria e conteúdo das impressões) |
| `ZABBIX_URL`, `ZABBIX_TOKEN` | Aba Notificações (somente leitura) |
| `EXPEDIENTE`, `FUSO_HORARIO_HORAS` | Horário usado nos relatórios de disponibilidade |

### Visualização de impressões (Relatórios → Auditoria de impressão → Conteúdo das impressões)

Mostra o conteúdo das impressões capturadas pelo PRINTSRV, por setor e por pessoa, com visualizador de PDF/JPG. Variáveis:

- `PAGELOG_API_URL` / `PAGELOG_API_TOKEN`: endpoint e token do PRINTSRV. Sem eles a coleta fica desativada. As mesmas variáveis PAGELOG também alimentam a auditoria de impressão já existente.
- `IMPRESSOES_DIR`: pasta dos arquivos capturados. Padrão: `impressoes` ao lado do banco (Docker: `/data/impressoes`, dentro do volume `db_data`). Os arquivos são apagados após 90 dias. No Docker, não defina `IMPRESSOES_DIR`: a pasta precisa ficar dentro do volume `/data`, senão os arquivos se perdem ao recriar o contêiner.
- `IMPRESSOES_LIBERADORES`: logins (separados por vírgula, sem diferenciar maiúsculas) que podem conceder a marca de ver impressões mesmo sem tê-la. Na primeira liberação, coloque aqui os logins da TI; depois, quem já vê as impressões libera os demais pela tela de Usuários.

Requisitos e acesso:

- O conteúdo só aparece para impressões que passam pelo PRINTSRV (ver `printsrv/README.md` e `gpo/LEIA-ME.md`). Períodos em que ele estava fora do ar não têm conteúdo.
- Fica em Relatórios → Auditoria de impressão, no seletor "Conteúdo das impressões" (o outro, "Registros", é a tabela de auditoria de sempre). Precisa da permissão de Relatórios e da marca própria. O seletor só aparece para quem tem a marca: marque "Ver o conteúdo das impressões (somente TI)" em Usuários → Editar permissões. O perfil Administrador não concede isso automaticamente. Só quem já tem a marca (ou está em `IMPRESSOES_LIBERADORES`) pode concedê-la ou retirá-la; cada alteração é registrada no log. Ao retirar, as sessões do usuário são encerradas na hora; ao conceder, vale no próximo login. A lista mostra no máximo as 500 impressões mais recentes do filtro.
- Guardar conteúdo de impressão é tratamento de dado pessoal (LGPD). Antes de liberar para mais pessoas, a gestão deve aprovar e os funcionários devem ser informados.

## Docker

```bash
APP_COMMIT=$(git rev-parse --short HEAD) docker compose up -d --build
```

O contêiner atende só em `http://127.0.0.1:3001`, atrás do proxy do servidor. O banco e o conteúdo das impressões ficam no volume `db_data` (`/data`).

**Antes de atualizar a produção, faça um backup** (`backup/LEIA-ME.md`): a primeira subida pode converter dados do banco, e voltar de versão exige restaurá-lo. Não copie só o `banco.db` com o sistema no ar, porque os dados recentes ficam no `banco.db-wal`.

## Testes

```bash
# Backend
cd backend && npm ci && npm test

# PRINTSRV (precisa de Python 3.12 e Pillow) e scripts shell
python -m unittest discover -s printsrv/tests
for t in printsrv/tests/test_*.sh backup/tests/test_*.sh; do bash "$t"; done
```

```powershell
# GPO: Windows PowerShell 5.1 com Pester 3.4.0 (o Pester 5 não aceita a sintaxe destes testes)
Import-Module Pester -RequiredVersion 3.4.0
Invoke-Pester gpo\tests
.\gpo\tests\conferir-sintaxe.ps1
```

Sem Ghostscript instalado, alguns testes do PRINTSRV são pulados. O GitHub Actions (`.github/workflows/testes.yml`) roda tudo isso e monta a imagem do Tinta Branca a cada push.

## Telas

- `admin.html`: Impressoras, em lista e ficha (níveis, previsão, estoque, alertas, histórico).
- `notificacoes.html`: alertas do Zabbix para as impressoras.
- `dispositivos.html` e `cadastrar.html`: cadastro das impressoras.
- `estoque.html`: suprimentos.
- `relatorios.html`: ficha técnica, páginas, consumo, trocas de toner, disponibilidade, estoque e auditoria de impressão.
- `usuarios.html`: contas e permissões.
- `sessao.html`: aviso de sessão encerrada, com o link do Gestão.
- `index.html`, `dashboard.html`, `tinta.html`, `monitor.html`, `impressoes.html`: endereços antigos, que redirecionam.

## Rotas da API

Todas exigem sessão, menos `/api/saude` e `/api/auth/sso`.

| Rota | Métodos |
|---|---|
| `/api/saude` | GET (ver `docs/monitoramento-externo.md`) |
| `/api/auth/sso`, `/api/auth/verify` | GET |
| `/api/auth/logout` | POST |
| `/api/dashboard` | GET |
| `/api/impressoras`, `/api/impressoras/:id` | GET, POST, PUT, DELETE |
| `/api/impressoras/:id/imprimir` | POST |
| `/api/descobrir?ip=` | GET |
| `/api/estoque`, `/api/estoque/:id` | GET, POST, DELETE |
| `/api/estoque/modelos` | GET |
| `/api/estoque/ajuste`, `/api/estoque/zerar` | POST |
| `/api/usuarios`, `/api/usuarios/:id` | GET, POST, PUT, DELETE |
| `/api/notificacoes`, `/api/notificacoes/lidas` | GET, POST |
| `/api/impressoes`, `/api/impressoes/setores`, `/api/impressoes/:id/arquivo/:n` | GET |
| `/api/relatorios/...` | GET: `impressoras`, `paginas/:id`, `tinta/:id`, `disponibilidade`, `estoque`, `auditoria`, `impressoes-setor`; GET e POST: `trocas-toner` |
