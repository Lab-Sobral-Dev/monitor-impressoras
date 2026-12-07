# printsrv

Código do servidor de impressão PRINTSRV (container Docker em 192.86.221.216, pasta `~/printserver` do usuário `suporte`). O servidor é apenas destino: a fonte da verdade é este repositório.

## Arquivos

- `Dockerfile` - imagem do container (CUPS/Samba e dependências).
- `docker-compose.yml` - definição do serviço e volumes.
- `supervisord.conf` - processos executados dentro do container.
- `smb.conf` - configuração do Samba.
- `krb5.conf` - configuração do Kerberos.
- `pagelog_api.py` - API de log de páginas (autenticada por `PAGELOG_API_TOKEN`).
- `backend-pagecount.py` - backend CUPS que conta páginas.
- `.env.example` - modelo do `.env`. O `.env` real nunca entra no git (está no `.gitignore`).

## Implantação

1. Copiar os arquivos alterados com `scp` para `~/printserver` no servidor (sem sobrescrever o `.env` de lá).
2. No servidor, rodar `sudo docker compose up -d --build`.

Os comandos com sudo ficam com a TI.
