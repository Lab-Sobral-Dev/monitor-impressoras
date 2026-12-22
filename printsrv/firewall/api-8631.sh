#!/usr/bin/env bash
# Porta 8631 do PRINTSRV (API do page_log e do conteúdo das impressões): só o
# Tinta Branca (.214) pode acessar pela rede.
#
# IPv4: o ufw não vale para porta publicada pelo Docker (ela é desviada antes do
#   INPUT), por isso a regra fica na cadeia DOCKER-USER.
# IPv6: sem rede IPv6 no Docker, quem atende é o docker-proxy, um processo do próprio
#   servidor: a regra fica no INPUT. Se o Docker tiver rede IPv6, vale também a DOCKER-USER.
#   Ninguém é liberado por IPv6: o Tinta Branca acessa por IPv4.
# O acesso local (Zabbix no .216, healthcheck do contêiner) não passa por essas interfaces.
#
# Uso: api-8631.sh aplicar | remover | ver      (como root)
set -euo pipefail
PERMITIDO="${PERMITIDO:-192.86.221.214}"
PORTA="${PORTA:-8631}"
INTERFACES="${INTERFACES:-eno1 tailscale0}"
IPT="${IPT:-iptables}"
IPT6="${IPT6:-ip6tables}"
MARCA="printsrv-api-$PORTA"

regra4()        { echo "-i $1 -p tcp -m conntrack --ctorigdstport $PORTA --ctdir ORIGINAL ! -s $PERMITIDO -m comment --comment $MARCA -j DROP"; }
regra6_docker() { echo "-i $1 -p tcp -m conntrack --ctorigdstport $PORTA --ctdir ORIGINAL -m comment --comment $MARCA -j DROP"; }
regra6_input()  { echo "-i $1 -p tcp --dport $PORTA -m comment --comment $MARCA -j DROP"; }

tem_cadeia() { "$1" -w 5 -S "$2" >/dev/null 2>&1; }

# -C confere se já existe: rodar de novo não duplica.   $1 = comando, $2 = cadeia, resto = regra
por()   { local c="$1" k="$2"; shift 2; "$c" -w 5 -C "$k" "$@" 2>/dev/null || "$c" -w 5 -I "$k" "$@"; }
tirar() { local c="$1" k="$2"; shift 2; while "$c" -w 5 -C "$k" "$@" 2>/dev/null; do "$c" -w 5 -D "$k" "$@"; done; }

# Chama $1 (por|tirar) para cada regra que cabe neste servidor. A regra vai sem aspas
# de propósito: cada palavra é um argumento.
em_todas() {
  local i
  for i in $INTERFACES; do
    # shellcheck disable=SC2046
    "$1" "$IPT" DOCKER-USER $(regra4 "$i")
    if tem_cadeia "$IPT6" INPUT; then
      # shellcheck disable=SC2046
      "$1" "$IPT6" INPUT $(regra6_input "$i")
    fi
    if tem_cadeia "$IPT6" DOCKER-USER; then
      # shellcheck disable=SC2046
      "$1" "$IPT6" DOCKER-USER $(regra6_docker "$i")
    fi
  done
}

case "${1:-ver}" in
  aplicar)
    if ! tem_cadeia "$IPT" DOCKER-USER; then
      echo "a cadeia DOCKER-USER não existe (o Docker já subiu?); nada aplicado" >&2
      exit 1
    fi
    em_todas por
    tem_cadeia "$IPT6" INPUT || echo "aviso: $IPT6 não disponível; o IPv6 ficou sem regra" >&2 ;;
  remover) em_todas tirar ;;
  ver)
    { "$IPT" -w 5 -S DOCKER-USER | sed 's/^/IPv4 /'
      "$IPT6" -w 5 -S INPUT | sed 's/^/IPv6 /'
      "$IPT6" -w 5 -S DOCKER-USER | sed 's/^/IPv6 /'; } 2>/dev/null | grep -- "$MARCA" || echo "nenhuma regra da porta $PORTA" ;;
  *) echo "uso: $0 aplicar|remover|ver" >&2; exit 2 ;;
esac
