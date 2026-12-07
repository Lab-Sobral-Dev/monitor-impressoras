#!/usr/bin/env bash
# Instala o vigia do printserver. Uso: sudo bash instalar.sh
set -eu
# ATENÇÃO: para parar o contêiner de propósito (manutenção), rode antes
#   sudo systemctl stop printsrv-vigia.timer
# senão o vigia sobe o contêiner de novo em até 1 minuto.
if [ "$(id -u)" -ne 0 ]; then
  echo "Rode como root: sudo bash $0" >&2
  exit 1
fi
AQUI="$(cd "$(dirname "$0")" && pwd)"
install -m 0755 "$AQUI/printsrv-vigia.sh" /usr/local/sbin/printsrv-vigia.sh
install -m 0644 "$AQUI/printsrv-vigia.service" /etc/systemd/system/printsrv-vigia.service
install -m 0644 "$AQUI/printsrv-vigia.timer" /etc/systemd/system/printsrv-vigia.timer
mkdir -p /var/lib/printsrv-vigia
systemctl daemon-reload
systemctl enable --now printsrv-vigia.timer
systemctl list-timers printsrv-vigia.timer
