#!/usr/bin/env bash
# Cria/atualiza as filas CUPS do filas.conf com o backend de captura.
# Uso: filas.sh [arquivo]   (FILAS_DRY=1 só imprime os comandos)
# Idempotente: rodar de novo recria/atualiza as mesmas filas.
set -u

CONF="${1:-$(dirname "$0")/filas.conf}"
DRY="${FILAS_DRY:-0}"
ok=0
falhou=0

# Executa (ou só imprime, no modo seco). Saída de erro vai para $ERRO.
executar() {
  if [ "$DRY" = "1" ]; then
    echo "$*"
    return 0
  fi
  ERRO="$("$@" 2>&1)"
}

# URI atual da fila no CUPS (vazio se a fila não existe).
uri_atual() {
  local saida
  saida="$(lpstat -v "$1" 2>/dev/null)" || return 0
  case "$saida" in "device for $1: "*) printf '%s' "${saida#"device for $1: "}" ;; esac
}

# Desfaz uma fila que falhou no meio: nunca deixa fila imprimindo sem captura.
# Fila nova: apaga. Fila que já existia: volta a URI anterior.
# Se nem isso der certo, para a fila e recusa trabalhos.
desfazer() {
  local fila="$1" anterior="$2"
  [ "$DRY" = "1" ] && return 0
  if [ -z "$anterior" ]; then
    lpadmin -x "$fila" >/dev/null 2>&1 && { echo "  $fila: fila criada pela metade foi removida"; return 0; }
  else
    lpadmin -p "$fila" -v "$anterior" >/dev/null 2>&1 && { echo "  $fila: URI anterior restaurada ($anterior)"; return 0; }
  fi
  cupsdisable "$fila" >/dev/null 2>&1
  cupsreject "$fila" >/dev/null 2>&1
  echo "  AVISO $fila: não consegui desfazer; fila parada e recusando trabalhos"
}

# Remove espaços no início e no fim.
aparar() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  printf '%s' "${v%"${v##*[![:space:]]}"}"
}

if [ ! -r "$CONF" ]; then
  echo "FALHOU: não consegui ler $CONF"
  echo "OK 0 / FALHOU 1"
  exit 1
fi

executar cupsctl --remote-any --share-printers 'ServerAlias=*' ||
  echo "AVISO: cupsctl falhou: $ERRO"

# O cupsctl reinicia o cupsd: espera voltar antes do primeiro lpadmin.
if [ "$DRY" != "1" ]; then
  for _ in $(seq 1 15); do
    lpstat -r >/dev/null 2>&1 && break
    sleep "${FILAS_ESPERA:-1}"
  done
fi

while IFS= read -r linha || [ -n "$linha" ]; do
  linha="${linha%$'\r'}"
  case "$linha" in ''|\#*|[[:space:]]*\#*) continue ;; esac
  [ -z "${linha//[[:space:]]/}" ] && continue

  IFS=';' read -r fila uri modelo extra <<< "$linha"
  fila="$(aparar "$fila")"; uri="$(aparar "$uri")"; modelo="$(aparar "$modelo")"
  if [ -z "${fila:-}" ] || [ -z "${uri:-}" ] || [ -z "${modelo:-}" ] || [ -n "${extra:-}" ]; then
    echo "FALHOU ${fila:-?}: linha inválida (esperado fila;uri;modelo): $linha"
    falhou=$((falhou + 1))
    continue
  fi

  ERRO=""
  anterior=""
  [ "$DRY" != "1" ] && anterior="$(uri_atual "$fila")"
  if ! executar lpadmin -p "$fila" -E -v "$uri" -m "$modelo" -o printer-is-shared=true -o printer-error-policy=retry-job; then
    echo "FALHOU $fila: lpadmin (driver/impressora): $ERRO"
    desfazer "$fila" "$anterior"
    falhou=$((falhou + 1))
    continue
  fi
  if ! executar lpadmin -p "$fila" -v "captura:$uri"; then
    echo "FALHOU $fila: lpadmin (captura): $ERRO"
    desfazer "$fila" "$anterior"
    falhou=$((falhou + 1))
    continue
  fi
  if ! executar cupsenable "$fila"; then
    echo "FALHOU $fila: cupsenable: $ERRO"
    desfazer "$fila" "$anterior"
    falhou=$((falhou + 1))
    continue
  fi
  if ! executar cupsaccept "$fila"; then
    echo "FALHOU $fila: cupsaccept: $ERRO"
    desfazer "$fila" "$anterior"
    falhou=$((falhou + 1))
    continue
  fi
  ok=$((ok + 1))
done < "$CONF"

echo "OK $ok / FALHOU $falhou"
[ "$falhou" -eq 0 ]
