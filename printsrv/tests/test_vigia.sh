#!/usr/bin/env bash
# Teste do printsrv-vigia.sh com docker e logger falsos.
set -u
AQUI="$(cd "$(dirname "$0")" && pwd)"
VIGIA="$AQUI/../vigia/printsrv-vigia.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CHAMADAS="$TMP/docker.log"
LOGMSG="$TMP/logger.log"

# docker falso: inspect devolve $FAKE_INSPECT (ou falha se FAKE_INSPECT_RC != 0); o resto é registrado
cat > "$TMP/docker" <<EOS
#!/usr/bin/env bash
if [ "\$1" = "inspect" ]; then
  [ "\${FAKE_INSPECT_RC:-0}" -ne 0 ] && { echo "Error: No such object: printserver" >&2; exit "\$FAKE_INSPECT_RC"; }
  printf '%s\n' "\$FAKE_INSPECT"; exit 0
fi
echo "docker \$*" >> "$CHAMADAS"
exit "\${FAKE_ACAO_RC:-0}"
EOS
cat > "$TMP/logger" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$LOGMSG"
EOS
chmod +x "$TMP/docker" "$TMP/logger"

FALHAS=0
confere() {
  if [ "$2" != "$3" ]; then
    echo "FALHA: $1"; echo "  esperado: $2"; echo "  atual:    $3"; FALHAS=$((FALHAS+1))
  else
    echo "ok: $1"
  fi
}

AGORA=1800000000
roda() { # inspect [rc_inspect]; usa $ESTADO; devolve código de saída
  : > "$CHAMADAS"; : > "$LOGMSG"
  FAKE_INSPECT="$1" FAKE_INSPECT_RC="${2:-0}" FAKE_ACAO_RC="${3:-0}" DOCKER="$TMP/docker" LOGGER="$TMP/logger -t x" \
    ESTADO="$ESTADO" AGORA="$AGORA" bash "$VIGIA"
  echo $?
}
linhas() { [ -f "$ESTADO" ] && wc -l < "$ESTADO" | tr -d ' ' || echo 0; }

ESTADO="$TMP/sub/dir/reinicios"

# saudável / starting / sem healthcheck: nada a fazer
for s in "true healthy" "true starting" "true "; do
  confere "'$s' sai 0" "0" "$(roda "$s")"
  confere "'$s' não chama docker" "" "$(cat "$CHAMADAS")"
done

# unhealthy: restart e 1 linha
confere "unhealthy sai 0" "0" "$(roda "true unhealthy")"
confere "unhealthy faz restart" "docker restart printserver" "$(cat "$CHAMADAS")"
confere "unhealthy grava 1 linha" "1" "$(linhas)"
confere "unhealthy grava AGORA" "$AGORA" "$(cat "$ESTADO")"
case "$(cat "$LOGMSG")" in *"reiniciado ("*) echo "ok: log reiniciado";; *) echo "FALHA: log reiniciado"; FALHAS=$((FALHAS+1));; esac

# parado: start
rm -f "$ESTADO"
confere "parado sai 0" "0" "$(roda "false ")"
confere "parado faz start" "docker start printserver" "$(cat "$CHAMADAS")"

# contêiner inexistente: exit 1, sem contar
rm -f "$ESTADO"
confere "inexistente sai 1" "1" "$(roda "" 1)"
confere "inexistente não chama docker" "" "$(cat "$CHAMADAS")"
confere "inexistente não grava estado" "0" "$(linhas)"
case "$(cat "$LOGMSG")" in *"inspect falhou (printserver): Error: No such object"*) echo "ok: log inspect falhou";; *) echo "FALHA: log inspect falhou"; FALHAS=$((FALHAS+1));; esac

# 3 reinícios na última hora: limite
printf '%s\n' $((AGORA-100)) $((AGORA-1000)) $((AGORA-3000)) > "$ESTADO"
confere "limite sai 1" "1" "$(roda "true unhealthy")"
confere "limite não reinicia" "" "$(cat "$CHAMADAS")"
case "$(cat "$LOGMSG")" in *"limite de 3 reinícios/h atingido, não reiniciei ("*) echo "ok: log limite";; *) echo "FALHA: log limite"; FALHAS=$((FALHAS+1));; esac
confere "limite não altera estado" "3" "$(linhas)"

# reinícios antigos (> 1 h) não contam e são podados
printf '%s\n' $((AGORA-4000)) $((AGORA-5000)) $((AGORA-90000)) $((AGORA-100)) > "$ESTADO"
confere "antigos não contam: sai 0" "0" "$(roda "true unhealthy")"
confere "antigos: restart feito" "docker restart printserver" "$(cat "$CHAMADAS")"
confere "poda > 1 dia, mantém demais + novo" "4" "$(linhas)"

# restart falha (rc 3): conta a tentativa, registra rc e propaga o código
rm -f "$ESTADO"
confere "restart rc=3 sai 3" "3" "$(roda "true unhealthy" 0 3)"
confere "restart rc=3 conta tentativa" "1" "$(linhas)"
case "$(cat "$LOGMSG")" in *"rc=3"*) echo "ok: log rc=3";; *) echo "FALHA: log rc=3"; FALHAS=$((FALHAS+1));; esac

if [ "$FALHAS" -eq 0 ]; then echo "TODOS OK"; else echo "$FALHAS falha(s)"; exit 1; fi
