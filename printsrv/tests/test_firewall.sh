#!/usr/bin/env bash
# Testa o api-8631.sh com iptables/ip6tables falsos (um arquivo de regras por cadeia).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FALHAS=0
cat > "$TMP/iptables" <<'FAKE'
#!/usr/bin/env bash
# Cadeia só existe se o arquivo existir, como no iptables de verdade
[ "$1" = "-w" ] && shift 2
op="$1"; cadeia="$2"; shift 2; r="$*"
ESTADO="$0.$cadeia"
[ -f "$ESTADO" ] || { echo "No chain/target/match by that name." >&2; exit 1; }
case "$op" in
  -C) grep -qxF -- "$r" "$ESTADO" ;;
  -I) echo "$r" >> "$ESTADO" ;;
  -D) grep -vxF -- "$r" "$ESTADO" > "$ESTADO.n"; mv "$ESTADO.n" "$ESTADO" ;;
  -S) sed "s/^/-A $cadeia /" "$ESTADO" ;;
esac
FAKE
chmod +x "$TMP/iptables"; cp "$TMP/iptables" "$TMP/ip6tables"
limpa() { rm -f "$TMP"/*.DOCKER-USER "$TMP"/*.INPUT; : > "$TMP/iptables.DOCKER-USER"; : > "$TMP/iptables.INPUT"; : > "$TMP/ip6tables.INPUT"; }
roda() { IPT="$TMP/iptables" IPT6="${IPT6-$TMP/ip6tables}" bash "$DIR/firewall/api-8631.sh" "$@"; }
confere() { if [ "$1" = "$2" ]; then echo "ok - $3"; else echo "FALHOU - $3 (esperado $2, veio $1)"; FALHAS=$((FALHAS+1)); fi; }
linhas() { wc -l < "$TMP/$1" | tr -d ' '; }

limpa
roda aplicar; roda aplicar
confere "$(linhas iptables.DOCKER-USER)" 2 "aplicar duas vezes não duplica (uma regra por interface)"
confere "$(grep -c -- '! -s 192.86.221.214' "$TMP/iptables.DOCKER-USER")" 2 "libera só o .214"
confere "$(grep -c -- '--ctorigdstport 8631' "$TMP/iptables.DOCKER-USER")" 2 "porta original 8631"
# IPv6: a porta publicada chega pelo docker-proxy, no próprio servidor (INPUT)
confere "$(linhas ip6tables.INPUT)" 2 "IPv6: uma regra por interface no INPUT, sem duplicar"
confere "$(grep -c -- '--dport 8631 .*-j DROP' "$TMP/ip6tables.INPUT")" 2 "IPv6: bloqueia a porta 8631"
confere "$(grep -c -- '-s ' "$TMP/ip6tables.INPUT")" 0 "IPv6: sem exceção de origem (o .214 usa IPv4)"
confere "$(grep -c -- '-i lo' "$TMP/ip6tables.INPUT")" 0 "IPv6: não mexe no acesso local"
confere "$(linhas iptables.INPUT)" 0 "IPv4: não mexe no INPUT"
confere "$(roda ver | grep -c printsrv-api-8631)" 4 "ver mostra as regras IPv4 e IPv6"
roda remover
confere "$(linhas iptables.DOCKER-USER)$(linhas ip6tables.INPUT)" 00 "remover tira tudo"

# Docker com rede IPv6: também passa pela cadeia DOCKER-USER do ip6tables
limpa; : > "$TMP/ip6tables.DOCKER-USER"
roda aplicar
confere "$(linhas ip6tables.DOCKER-USER)" 2 "IPv6: cobre também a DOCKER-USER, se existir"
confere "$(grep -c -- '! -s' "$TMP/ip6tables.DOCKER-USER")" 0 "IPv6: DOCKER-USER sem o endereço IPv4"
roda remover
confere "$(linhas ip6tables.DOCKER-USER)" 0 "IPv6: remover limpa a DOCKER-USER"

# Servidor sem ip6tables: o IPv4 vale, com aviso
limpa
saida="$(IPT6=nao-existe-ip6 roda aplicar 2>&1)"; rc=$?
confere "$rc $(linhas iptables.DOCKER-USER)" "0 2" "sem ip6tables aplica o IPv4"
echo "$saida" | grep -q "IPv6"; confere $? 0 "sem ip6tables avisa que o IPv6 ficou de fora"

# Docker ainda não criou a cadeia: falha (o systemd tenta de novo), não finge que aplicou
limpa; rm "$TMP/iptables.DOCKER-USER"
roda aplicar 2>/dev/null; confere $? 1 "sem a cadeia DOCKER-USER sai com erro"
confere "$(roda ver | grep -c nenhuma)" 1 "ver sem regras diz que não há nenhuma"
roda invalido 2>/dev/null; confere $? 2 "argumento inválido sai com 2"

# Serviço: sobe de novo junto com o Docker, e parar o Docker não abre a porta
S="$DIR/firewall/printsrv-firewall.service"
confere "$(grep -c '^PartOf=docker.service' "$S")" 1 "serviço reinicia com o Docker"
confere "$(grep -c '^WantedBy=.*docker.service' "$S")" 1 "serviço sobe sempre que o Docker sobe"
confere "$(grep -c '^ExecStop=' "$S")" 0 "parar o serviço não remove as regras"
confere "$(grep -c '^Restart=on-failure' "$S")" 1 "tenta de novo se a cadeia ainda não existe"

[ "$FALHAS" -eq 0 ] && echo "TODOS OK" || { echo "$FALHAS falha(s)"; exit 1; }
