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

## Implantação das filas

Dentro do contêiner (`sudo docker exec printserver ...`):

1. Conferir os drivers disponíveis: `lpinfo -m | grep -E 'sample.drv/generic|everywhere'`.
2. Ver o que será feito, sem executar: `FILAS_DRY=1 /opt/printsrv/filas.sh /opt/printsrv/filas.conf`.
3. Rodar de verdade: `/opt/printsrv/filas.sh /opt/printsrv/filas.conf`. A última linha é `OK n / FALHOU m`.

Rodar o `filas.sh` de novo abre uma janela de alguns segundos por fila em que as impressões não são capturadas (entre as duas chamadas do `lpadmin`, a fila aponta direto para a impressora). Rodar fora do expediente.

## Vigia do contêiner

O vigia (`vigia/instalar.sh`, via sudo) reinicia o `printserver` quando fica unhealthy ou parado (máx. 3 vezes por hora).
Para parar o contêiner de propósito, rode antes `sudo systemctl stop printsrv-vigia.timer`; senão o vigia o sobe de novo em até 1 minuto.
