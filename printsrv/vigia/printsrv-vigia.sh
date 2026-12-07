#!/usr/bin/env bash
# Vigia do contêiner printserver: reinicia quando está parado ou unhealthy,
# no máximo 3 vezes por hora. Roda a cada minuto via systemd timer.
set -u
DOCKER="${DOCKER:-docker}"
CONTEINER="${CONTEINER:-printserver}"
ESTADO="${ESTADO:-/var/lib/printsrv-vigia/reinicios}"
LOGGER="${LOGGER:-logger -t printsrv-vigia}"
AGORA="${AGORA:-$(date +%s)}"

# LOGGER é um comando com argumentos: separa por espaços de propósito (sem eval).
read -r -a LOG_CMD <<< "$LOGGER"
log() { "${LOG_CMD[@]}" "$1"; }

if ! SITUACAO="$("$DOCKER" inspect -f '{{.State.Running}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTEINER" 2>/dev/null)"; then
  log "contêiner não encontrado ($CONTEINER)"
  exit 1
fi

case "$SITUACAO" in
  "true healthy"|"true starting"|"true ") exit 0 ;;
esac

# Conta reinícios na última hora e poda o que tem mais de 1 dia
mkdir -p "$(dirname "$ESTADO")"
RECENTES=0
MANTER=""
if [ -f "$ESTADO" ]; then
  while read -r t; do
    case "$t" in ''|*[!0-9]*) continue ;; esac
    idade=$((AGORA - t))
    [ "$idade" -lt 86400 ] && MANTER="${MANTER}${t}"$'\n'
    [ "$idade" -lt 3600 ] && RECENTES=$((RECENTES + 1))
  done < "$ESTADO"
fi

if [ "$RECENTES" -ge 3 ]; then
  log "limite de 3 reinícios/h atingido, não reiniciei ($SITUACAO)"
  exit 1
fi

case "$SITUACAO" in
  "true "*) ACAO=restart ;;
  *)        ACAO=start ;;
esac
"$DOCKER" "$ACAO" "$CONTEINER"
RC=$?
printf '%s%s\n' "$MANTER" "$AGORA" > "$ESTADO"
log "reiniciado ($SITUACAO, $ACAO rc=$RC)"
exit 0
