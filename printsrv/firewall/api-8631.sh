#!/usr/bin/env bash
# Porta 8631 do PRINTSRV (API do page_log e do conteúdo das impressões): só o
# Tinta Branca (.214) pode acessar pela rede. O ufw não vale para porta publicada
# pelo Docker, por isso a regra fica na cadeia DOCKER-USER.
# O Zabbix local (.216) e o healthcheck do contêiner não passam por essa cadeia.
#
# Uso: api-8631.sh aplicar | remover | ver      (como root)
set -euo pipefail
PERMITIDO="${PERMITIDO:-192.86.221.214}"
PORTA="${PORTA:-8631}"
INTERFACES="${INTERFACES:-eno1 tailscale0}"
IPT="${IPT:-iptables}"

regra() { # $1 = interface
  echo "-i $1 -p tcp -m conntrack --ctorigdstport $PORTA --ctdir ORIGINAL ! -s $PERMITIDO -m comment --comment printsrv-api-$PORTA -j DROP"
}

case "${1:-ver}" in
  aplicar)
    for i in $INTERFACES; do
      # -C confere se já existe: rodar de novo não duplica
      $IPT -C DOCKER-USER $(regra "$i") 2>/dev/null || $IPT -I DOCKER-USER $(regra "$i")
    done ;;
  remover)
    for i in $INTERFACES; do
      while $IPT -C DOCKER-USER $(regra "$i") 2>/dev/null; do $IPT -D DOCKER-USER $(regra "$i"); done
    done ;;
  ver)
    $IPT -S DOCKER-USER | grep "printsrv-api-$PORTA" || echo "nenhuma regra da porta $PORTA" ;;
  *) echo "uso: $0 aplicar|remover|ver" >&2; exit 2 ;;
esac
