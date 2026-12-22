# printsrv

Código do servidor de impressão PRINTSRV (container Docker em 192.86.221.216, pasta `~/printserver` do usuário `suporte`). O servidor é apenas destino: a fonte da verdade é este repositório.

## Arquivos

- `Dockerfile` - imagem do container (CUPS/Samba e dependências).
- `docker-compose.yml` - definição do serviço e volumes.
- `supervisord.conf` - processos executados dentro do container.
- `smb.conf` - configuração do Samba.
- `krb5.conf` - configuração do Kerberos.
- `pagelog_api.py` - API de log de páginas (autenticada por `PAGELOG_API_TOKEN`, de 32 caracteres ou mais;
  ver `docs/printsrv-tokens.md`).
  `GET /api/filas` lista as filas desativadas (`lpstat -p`, `filas_cups.py`) para o alerta do Zabbix
  (`zabbix/configurar_alerta_filas.py`; ver `docs/monitoramento-externo.md`).
- `backend-pagecount.py` - backend CUPS que conta páginas.
- `backend-captura.py` - backend CUPS `captura`: copia o documento para `novos/` e repassa à impressora (ipp/ipps/socket).
- `captura_armazem.py` - leitura do armazém de capturas (`prontos/`) usada pela API.
- `captura_conversao.py` - converte o documento capturado (PDF, PWG-raster, JPEG, gzip) em PDF/JPG.
- `captura_ipp.py` - cliente IPP mínimo que consulta estado, páginas e host de origem do job.
- `captura_worker.py` - worker: converte `novos/` em `prontos/` e faz a limpeza (idade e espaço).
- `filas.sh` / `filas.conf` - criam/atualizam as filas CUPS com o backend de captura.
- `firewall/` - regras da porta 8631 (ver `firewall/LEIA-ME.md`).
- `vigia/` - vigia systemd que reinicia o contêiner quando fica unhealthy.
- `zabbix/` - `configurar_alertas.py`, alertas do Zabbix para o PRINTSRV.
- `tests/` - testes (`python -m unittest discover -s printsrv/tests`, `test_filas.sh`, `test_vigia.sh`, `test_firewall.sh`).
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

Notas sobre o `cupsctl` do `filas.sh`: `--share-printers` liga o Browsing do CUPS (inofensivo sem avahi); `ServerAlias=*` desliga a checagem do cabeçalho Host, mas o `/admin` continua exigindo acesso local.

Rodar o `filas.sh` de novo abre uma janela de alguns segundos por fila em que as impressões não são capturadas (entre as duas chamadas do `lpadmin`, a fila aponta direto para a impressora). Rodar fora do expediente.

Se uma fila falha no meio (por exemplo, impressora desligada no `lpadmin -m`), o `filas.sh` desfaz: fila nova é removida; fila que já existia volta para a URI anterior. Se nem isso der certo, a fila fica parada e recusando trabalhos (`cupsdisable`/`cupsreject`), para nunca imprimir sem captura. Basta rodar de novo quando a impressora voltar.

## Vigia do contêiner

O vigia (`vigia/instalar.sh`, via sudo) reinicia o `printserver` quando fica unhealthy ou parado (máx. 3 vezes por hora).
Para parar o contêiner de propósito, rode antes `sudo systemctl stop printsrv-vigia.timer`; senão o vigia o sobe de novo em até 1 minuto.

## Checklist da primeira implantação

1. Antes de reconstruir: `lpstat -o` deve estar vazio. Se o vigia já estiver instalado, pare o timer durante o build e religue depois:
   ```
   sudo systemctl stop printsrv-vigia.timer
   sudo systemctl start printsrv-vigia.timer
   ```
2. Espaço em disco bem acima de 1 GiB:
   ```
   df -h /var/lib/docker
   ```
3. Depois do build, rodar os testes no contêiner (a partir de `~/printserver`; o Ubuntu 24.04 traz Pillow 10.2):
   ```
   tar c --exclude=.env --exclude=tests/test_zabbix_alertas.py . | sudo docker exec -i printserver sh -c "rm -rf /tmp/p && mkdir /tmp/p && tar x -C /tmp/p" && sudo docker exec -w /tmp/p printserver python3 -m unittest discover -s tests
   ```
4. Conferir os backends (`captura` deve ser 0700 root e o `ipps` deve existir):
   ```
   sudo docker exec printserver ls -l /usr/lib/cups/backend/captura /usr/lib/cups/backend/ipp /usr/lib/cups/backend/ipps /usr/lib/cups/backend/socket
   ```
5. Drivers e filas: seguir "Implantação das filas" (`lpinfo -m | grep -E 'sample.drv/generic|everywhere'`, depois `FILAS_DRY=1`, depois a execução real).
6. Depois da primeira impressão de teste, ver os primeiros bytes do arquivo d (esperado `%PDF` ou `RaS2`; `1f8b` é gzip, já tratado) e consultar o job (esperado estado 9 e hostname preenchido; com `HostNameLookups Off` é o IP do PC):
   ```
   sudo docker exec printserver sh -c 'xxd /var/spool/cups/d000NN-001 | head -1'
   sudo docker exec printserver python3 -c 'import sys; sys.path.insert(0,"/opt"); import captura_ipp; print(captura_ipp.consultar_job(NN))'
   ```
7. Imprimir um documento com acentos no nome e conferir se `prontos/<id>/meta.json` mostra os acentos corretamente.
8. O `.env` deve ter um `PAGELOG_API_TOKEN` de 32 caracteres ou mais (`openssl rand -hex 32`); senão a API responde 503. Restringir a porta 8631 ao Tinta Branca: `firewall/LEIA-ME.md` (precisa de aprovação).
9. De outro PC, o `/admin` deve ser negado (403):
   ```
   curl -I http://192.86.221.216:631/admin
   ```
10. Teste de falha: parar o cupsd e conferir `/api/conteudos` com 503, contêiner unhealthy em cerca de 90 s, reinício pelo vigia (`journalctl -t printsrv-vigia`) e, após 5 min, alerta do Zabbix na porta 631 e e-mail de recuperação:
    ```
    sudo docker exec printserver supervisorctl stop cupsd
    ```


## Filas `-driver` (driver original no PC), 10/12/2026

- Uma fila crua por impressora (`<fila>-driver;pagecount://<ip>:9100;raw` no `filas.conf`): o PC usa o driver
  do fabricante e a porta `http://192.86.221.216:631/printers/<fila>-driver`; a fila só repassa para a 9100.
- Contagem (`backend-pagecount.py` + `captura_contagem.py`): PCL/PCL XL (GhostPCL `gpcl6`) e PostScript/PDF
  (Ghostscript) contam pelo próprio documento; o resto (UFR II, IVEC, ESC/P-R) pelo contador SNMP, lido em
  segundo plano para a fila não parar.
- Conteúdo para a Auditoria: PCL e PostScript viram PDF (`captura_conversao.py`).
- `gpcl6` 10.08.1 compilado do código-fonte oficial (estágio `gpcl6` do Dockerfile). No contêiner já em uso
  foi instalado assim: `docker build --target gpcl6 -t printsrv-gpcl6:10.08.1 .`, `docker create` + `docker cp`
  de `/usr/local/bin/gpcl6` para o contêiner `printserver`.
- Implantação de 10/12: backup em `~/printserver/backup-20261210/` (tgz de `/etc/cups`, backends e `/opt`),
  arquivos por `docker cp`, `supervisorctl restart captura_worker`, filas criadas com um conf temporário só
  com as linhas `-driver`.
- Testar sem papel: fila temporária `teste-driver;pagecount://127.0.0.1:9199;raw` e um receptor TCP no
  contêiner; conferir `job_pages.log` e `/var/spool/captura/prontos`; depois `lpadmin -x teste-driver`.
