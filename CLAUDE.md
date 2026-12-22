# Tinta Branca

Monitoramento das impressoras da rede. Visão geral, configuração e rotas: `README.md`.

## Regras

- **O repositório é público.** Nunca versionar senha, token, `.env`, banco ou conteúdo de impressão. Não detalhar falha de segurança em commit, issue, PR ou documento: usar descrição neutra ("endurece validação").
- **Não fazer push, merge para `master` nem deploy sem o Vitor revisar e aprovar.** Commit local não autoriza push. Não instalar nem ativar push automático por hook.
- Trabalhar na branch `melhorias`.
- Não alterar servidores (`.214`, `.216`), Zabbix, GPO/NETLOGON nem firewall: escrever a instrução e deixar o Vitor aplicar.
- Correção começa por um teste que falha. Antes do commit, rodar a suíte completa da área alterada.
- Commits em português, pequenos, um assunto por vez.
- Textos das telas, documentos e comentários em português do Brasil. O nome do sistema é "Tinta Branca".

## Áreas e testes

| Área | Pilha | Testes |
|---|---|---|
| `backend/`, `frontend/public/` | Node 24, Express 5, SQLite (`sqlite3`), HTML/CSS/JS sem build | `cd backend; npm test` |
| `printsrv/`, `zabbix/` | Python 3.12, bash, CUPS/Samba no Docker | `python -m unittest discover -s printsrv/tests` e `bash printsrv/tests/test_*.sh` (um por vez) |
| `gpo/` | Windows PowerShell 5.1 | Pester **3.4.0**: `Invoke-Pester gpo\tests`; sintaxe: `gpo\tests\conferir-sintaxe.ps1` |
| `backup/` | bash, systemd | `bash backup/tests/test_backup.sh` |

## Pontos de atenção

- **Banco**: usar `backend/lib/banco.js`. Dentro de `db.transacao(async t => ...)`, só `t.*`; a conexão é única. Mudança de estrutura entra em `lib/preparar-banco.js`, como migração que roda uma vez.
- **Datas**: gravadas em UTC; conversão e fuso em `lib/datas.js`.
- **Entrada**: só pelo SSO do Gestão (`lib/sso.js`), com sessões na memória (`lib/sessoes.js`). Não criar login próprio nem usuário padrão.
- **Endereço de impressora**: passa sempre por `lib/validacao.js` antes de abrir conexão.
- **Telas**: escapar todo dado vindo da API; não carregar nada de fora (fontes e bibliotecas ficam em `frontend/public`).
- **Fim de linha**: `printsrv/` e `backup/` em LF; `gpo/` em CRLF (`.gitattributes`). Os `.ps1` com acento precisam de BOM para o PowerShell 5.1.
- **PRINTSRV**: a porta 8631 faz parte do healthcheck, e o vigia reinicia o contêiner se ela cair. A API não deve encerrar por erro de configuração.

O submódulo `.agnostic-core/` traz guias genéricos de consulta. Se algum deles contrariar este arquivo (por exemplo, push automático), vale este.
