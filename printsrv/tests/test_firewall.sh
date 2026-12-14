#!/usr/bin/env bash
# Testa o api-8631.sh com um iptables falso (registra as chamadas, simula -C).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FALHAS=0
cat > "$TMP/iptables" <<'FAKE'
#!/usr/bin/env bash
ESTADO="$(dirname "$0")/regras"; touch "$ESTADO"
op="$1"; shift; cadeia="$1"; shift; r="$*"
case "$op" in
  -C) grep -qxF -- "$r" "$ESTADO" ;;
  -I) echo "$r" >> "$ESTADO" ;;
  -D) grep -vxF -- "$r" "$ESTADO" > "$ESTADO.n"; mv "$ESTADO.n" "$ESTADO" ;;
  -S) sed 's/^/-A DOCKER-USER /' "$ESTADO" ;;
esac
FAKE
chmod +x "$TMP/iptables"
roda() { IPT="$TMP/iptables" bash "$DIR/firewall/api-8631.sh" "$@"; }
confere() { if [ "$1" = "$2" ]; then echo "ok - $3"; else echo "FALHOU - $3 (esperado $2, veio $1)"; FALHAS=$((FALHAS+1)); fi; }

roda aplicar; roda aplicar
confere "$(wc -l < "$TMP/regras")" 2 "aplicar duas vezes não duplica (uma regra por interface)"
confere "$(grep -c -- '! -s 192.86.221.214' "$TMP/regras")" 2 "libera só o .214"
confere "$(grep -c -- '--ctorigdstport 8631' "$TMP/regras")" 2 "porta original 8631"
roda ver | grep -q printsrv-api-8631; confere $? 0 "ver mostra as regras"
roda remover
confere "$(wc -l < "$TMP/regras")" 0 "remover tira tudo"
roda invalido 2>/dev/null; confere $? 2 "argumento inválido sai com 2"

[ "$FALHAS" -eq 0 ] && echo "TODOS OK" || { echo "$FALHAS falha(s)"; exit 1; }
