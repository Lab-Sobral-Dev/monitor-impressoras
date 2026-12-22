# API do PRINTSRV: token e proposta de separação

## Como está

- Um token só (`PAGELOG_API_TOKEN`), usado pelo Tinta Branca (lê e exclui) e pelo Zabbix (lê `/api/filas`).
- Precisa de 32 caracteres ou mais e não pode ser o do `.env.example`. Se não servir, a API sobe, registra
  `token_recusado` e responde **503** a tudo. Ela não encerra de propósito: a porta 8631 faz parte do healthcheck,
  e o vigia reiniciaria o contêiner, parando as impressões.
- Vão para o `docker logs printserver`, uma linha JSON cada: `acesso_negado` (401) e `exclusao` (DELETE), com
  método, caminho, status e IP de origem. O token nunca é registrado.

Gerar um token: `openssl rand -hex 32`. O **mesmo** valor vai no `.env` do PRINTSRV, no `backend/.env` do Tinta
Branca e na macro `{$PRINTSRV.API.TOKEN}` do Zabbix.

**Antes de atualizar o PRINTSRV**, veja o tamanho do token atual, sem mostrá-lo (no `~/printserver`):

```bash
sudo sed -n 's/^PAGELOG_API_TOKEN=//p' .env | tr -d '\n' | wc -c     # precisa dar 32 ou mais
```

Se der menos, troque nos três lugares no mesmo horário; senão a Auditoria para de receber impressões.

## Proposta: separar leitura e exclusão (**não implementada**, espera aprovação)

| Variável | Permite | Quem usa |
|---|---|---|
| `PAGELOG_API_TOKEN` (já existe) | `/api/pagelog`, `/api/jobpages`, `/api/filas` | Tinta Branca e Zabbix |
| `CONTEUDOS_API_TOKEN` (novo) | o de cima + `GET /api/conteudos*` e `DELETE` | só o Tinta Branca |

A divisão é por sistema: cada um fica só com o acesso que usa.

Como ficaria:

1. PRINTSRV aceita os dois. Sem `CONTEUDOS_API_TOKEN` definido, tudo funciona como hoje (nada quebra na troca).
2. Com ele definido, `PAGELOG_API_TOKEN` em `/api/conteudos*` ou `DELETE` responde 403 e vai para o log.
3. Os dois precisam passar na mesma regra de tamanho e ser diferentes entre si.
4. Tinta Branca usa `CONTEUDOS_API_TOKEN` na coleta de conteúdo e na exclusão; se vazio, usa o atual.

Ordem de implantação: PRINTSRV sem a variável → Tinta Branca já com o token novo no `.env` → definir a variável no
PRINTSRV → conferir a Auditoria e o log. Voltar atrás: apagar a variável no PRINTSRV.
