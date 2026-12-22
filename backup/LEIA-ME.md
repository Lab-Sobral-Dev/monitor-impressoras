# Backup do Tinta Branca (.214) e do PRINTSRV (.216)

**Ainda não instalado.** Precisa da aprovação do Vitor, que também decide os pontos marcados com ❓.

O mesmo script serve para os dois servidores; muda só o `/etc/tinta-branca-backup.conf`.

Cada backup é uma pasta `AAAA-MM-DD_HHMMSS`:

| Arquivo | Conteúdo |
|---|---|
| `banco.db.gz` | cópia consistente do SQLite, feita com o sistema no ar (`VACUUM INTO`) |
| `contagens.json` | registros por tabela na hora da cópia; usado no teste de restauração |
| `vol-<volume>.tar.gz` | arquivos do volume, sem o banco vivo |
| `SHA256SUMS` | somas para conferir a cópia |

Todo dia, às 02:30: cria → testa → copia para fora → confere lá → só então apaga os de mais de 30 dias
(nos dois lados, sempre guardando pelo menos os 7 mais novos). Qualquer falha sai com erro e não apaga nada.

> Não copie só o `banco.db` com o sistema no ar: os dados recentes ficam no `banco.db-wal`.

## Decidir antes

- ❓ **Para onde vai a cópia** (`DESTINO`): outro servidor por ssh ou uma pasta de rede montada. Use um destino
  com acesso restrito à TI: o backup tem usuários, histórico de impressão e o conteúdo das impressões.
- ❓ **Conteúdo das impressões** (`/data/impressoes`): o sistema apaga após 90 dias, mas a cópia no backup
  dura mais 30 (LGPD), e o conteúdo inteiro entra em **cada** backup. Veja o tamanho antes:
  `sudo du -sh "$(sudo docker volume inspect -f '{{.Mountpoint}}' <volume>)"/impressoes`.
  Para deixar de fora: `EXCLUIR="./impressoes"`.
- ❓ **Aviso de falha**: hoje o erro fica em `systemctl status` e no `journalctl`. Sugestão: item no Zabbix
  para a unidade `tinta-branca-backup.service` em estado `failed`.

Os arquivos `.env` **não** entram no backup (têm senhas e tokens): guarde-os no cofre de senhas da TI.

## Instalar (em cada servidor)

```bash
sudo install -d -m 0755 /opt/tinta-branca-backup
sudo install -m 0755 backup.sh /opt/tinta-branca-backup/
sudo install -m 0644 banco.js /opt/tinta-branca-backup/
sudo install -m 0600 backup.conf.example /etc/tinta-branca-backup.conf
sudo nano /etc/tinta-branca-backup.conf        # nomes reais: docker ps; docker volume ls
```

Se o destino for por ssh, crie uma chave só para isso (como root) e um usuário comum no outro servidor, dono só da pasta de backup:

```bash
sudo ssh-keygen -t ed25519 -N '' -f /root/.ssh/id_ed25519
sudo ssh usuario@servidor                      # aceitar a identidade do servidor e testar
```

Primeira execução na mão; só ligue o agendamento se ela terminar em `OK`:

```bash
sudo /opt/tinta-branca-backup/backup.sh fazer
sudo /opt/tinta-branca-backup/backup.sh listar
sudo install -m 0644 systemd/tinta-branca-backup.* /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now tinta-branca-backup.timer
systemctl list-timers tinta-branca-backup.timer
```

## Conferir

```bash
systemctl status tinta-branca-backup.service
journalctl -u tinta-branca-backup.service -n 30
sudo /opt/tinta-branca-backup/backup.sh testar            # ensaia o último; ou: testar 2026-12-22_023000
```

O `testar` confere as somas, abre os volumes e carrega o banco num contêiner descartável e sem rede
(integridade e contagens). Não toca em produção.

**Uma vez por mês**, faça o ensaio completo a partir da cópia **de fora**: traga a pasta para uma máquina de
teste, siga "Restaurar" lá e abra o sistema.

## Restaurar o Tinta Branca

Na pasta do projeto, no `.214`. O passo 2 guarda o estado atual, para poder voltar atrás.

```bash
B=/var/backups/tinta-branca/AAAA-MM-DD_HHMMSS
V="$(sudo docker volume inspect -f '{{.Mountpoint}}' monitor-impressoras_db_data)"
(cd "$B" && sudo sha256sum -c SHA256SUMS)                          # 1. conferir
sudo docker compose stop app
sudo cp -a "$V" "/var/backups/antes-de-restaurar-$(date +%F_%H%M)" # 2. guardar o atual
sudo rm -f "$V/banco.db" "$V/banco.db-wal" "$V/banco.db-shm"       # 3. o -wal antigo estragaria o banco restaurado
sudo sh -c "gunzip -c '$B/banco.db.gz' > '$V/banco.db'"
sudo tar -xzf "$B/vol-monitor-impressoras_db_data.tar.gz" -C "$V"  # 4. conteúdo das impressões
sudo chown -R 1000:1000 "$V"
sudo docker compose start app
curl -s http://127.0.0.1:3001/api/saude                            # 5. "banco":{"ok":true}
```

Para voltar a uma **versão antiga do sistema**, restaure também o banco de antes da atualização: a versão nova
converte as datas na primeira subida, e a antiga não lê o banco convertido corretamente.

## Restaurar o PRINTSRV

Com o vigia parado (`sudo systemctl stop printsrv-vigia.timer`) e o contêiner parado, guarde uma cópia de cada
volume, extraia nele o `vol-<volume>.tar.gz` (`sudo tar -xzf ... -C <Mountpoint>`), suba o contêiner e religue o
vigia. Confira com `lpstat -v` e uma impressão de teste.

## Teste do script

`bash backup/tests/test_backup.sh` (precisa de `npm ci` em `backend/`; no Windows leva alguns minutos).
