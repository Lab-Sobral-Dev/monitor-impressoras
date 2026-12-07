#!/usr/bin/env bash
# Teste do filas.sh com cupsctl/lpadmin/cupsenable/cupsaccept falsos.
set -u
AQUI="$(cd "$(dirname "$0")" && pwd)"
FILAS_SH="$AQUI/../filas.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
LOG="$TMP/chamadas.log"
: > "$LOG"

# Falsos: registram a chamada; lpadmin falha para URI com 192.0.2.1
for cmd in cupsctl cupsenable cupsaccept lpstat; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n' "$cmd" "$LOG" > "$TMP/bin/$cmd"
done
cat > "$TMP/bin/lpadmin" <<EOS
#!/usr/bin/env bash
echo "lpadmin \$*" >> "$LOG"
case "\$*" in *192.0.2.1*) echo "lpadmin: impressora nao responde" >&2; exit 1;; esac
exit 0
EOS
chmod +x "$TMP/bin/"*

cat > "$TMP/filas.conf" <<'EOS'
# comentario

rh;ipp://192.86.221.13/ipp/print;everywhere
morta;ipp://192.0.2.1/ipp/print;everywhere
contabilidade;socket://192.86.221.20:9100;drv:///sample.drv/generic.ppd
EOS

FALHAS=0
confere() { # descricao esperado atual
  if [ "$2" != "$3" ]; then
    echo "FALHA: $1"; echo "  esperado: $2"; echo "  atual:    $3"; FALHAS=$((FALHAS+1))
  else
    echo "ok: $1"
  fi
}

SAIDA="$(PATH="$TMP/bin:$PATH" FILAS_ESPERA=0 bash "$FILAS_SH" "$TMP/filas.conf" 2>"$TMP/err")"
CODIGO=$?

confere "cupsctl primeiro" "cupsctl --remote-any --share-printers ServerAlias=*" "$(head -n1 "$LOG")"
ESPERADO_RH="lpadmin -p rh -E -v ipp://192.86.221.13/ipp/print -m everywhere -o printer-is-shared=true -o printer-error-policy=retry-job
lpadmin -p rh -v captura:ipp://192.86.221.13/ipp/print
cupsenable rh
cupsaccept rh"
confere "ordem das chamadas da fila rh" "$ESPERADO_RH" "$(grep -E ' rh( |$)' "$LOG")"
confere "contabilidade usa captura:socket" "1" "$(grep -c -- '-p contabilidade -v captura:socket://192.86.221.20:9100' "$LOG")"
confere "contabilidade usa PPD generico" "1" "$(grep -c -- '-p contabilidade -E -v socket://192.86.221.20:9100 -m drv:///sample.drv/generic.ppd' "$LOG")"
confere "fila morta so tem a primeira chamada" "1" "$(grep -c -- 'morta' "$LOG")"
confere "fila morta nao e habilitada" "0" "$(grep -c -E '^cups(enable|accept) morta' "$LOG")"
confere "ultima linha da saida" "OK 2 / FALHOU 1" "$(printf '%s\n' "$SAIDA" | tail -n1)"
confere "mensagem FALHOU por fila" "1" "$(printf '%s\n' "$SAIDA" | grep -c '^FALHOU morta: ')"
confere "codigo de saida 1 com falha" "1" "$CODIGO"

# Linha com campos faltando
printf 'ruim;so-dois-campos\nrh;ipp://192.86.221.13/ipp/print;everywhere\n' > "$TMP/ruim.conf"
SAIDA2="$(PATH="$TMP/bin:$PATH" bash "$FILAS_SH" "$TMP/ruim.conf" 2>/dev/null)"
confere "linha invalida conta como falha" "OK 1 / FALHOU 1" "$(printf '%s\n' "$SAIDA2" | tail -n1)"

printf 'rh;ipp://192.86.221.13/ipp/print;everywhere
' > "$TMP/ok.conf"
# Espacos ao redor dos campos e comentario com indentacao
printf '   # comentario indentado
  rh ; ipp://192.86.221.13/ipp/print ; everywhere   
' > "$TMP/esp.conf"
: > "$LOG"
SAIDA4="$(PATH="$TMP/bin:$PATH" FILAS_ESPERA=0 bash "$FILAS_SH" "$TMP/esp.conf" 2>/dev/null)"
confere "campos com espacos sao aparados" "OK 1 / FALHOU 0" "$(printf '%s
' "$SAIDA4" | tail -n1)"
confere "fila aparada chamada como rh" "1" "$(grep -c -- '^lpadmin -p rh -E -v ipp://192.86.221.13/ipp/print -m everywhere -o' "$LOG")"

# Espera o cupsd voltar: lpstat falha 2 vezes e depois responde
cat > "$TMP/bin/lpstat" <<EOS
#!/usr/bin/env bash
n=\$(cat "$TMP/n" 2>/dev/null || echo 0); echo \$((n+1)) > "$TMP/n"
echo "lpstat \$*" >> "$LOG"
[ "\$n" -ge 2 ]
EOS
chmod +x "$TMP/bin/lpstat"
: > "$LOG"
PATH="$TMP/bin:$PATH" FILAS_ESPERA=0 bash "$FILAS_SH" "$TMP/ok.conf" >/dev/null 2>&1
confere "espera o cupsd (lpstat 3x antes do lpadmin)" "3" "$(sed -n '/^lpadmin/q;p' "$LOG" | grep -c '^lpstat')"

# Sem falhas: codigo 0
printf 'rh;ipp://192.86.221.13/ipp/print;everywhere\n' > "$TMP/ok.conf"
PATH="$TMP/bin:$PATH" bash "$FILAS_SH" "$TMP/ok.conf" >/dev/null 2>&1
confere "codigo de saida 0 sem falhas" "0" "$?"

# Modo seco: nao chama nada
: > "$LOG"
SAIDA3="$(FILAS_DRY=1 PATH="$TMP/bin:$PATH" bash "$FILAS_SH" "$TMP/ok.conf" 2>&1)"
confere "FILAS_DRY nao executa comandos" "0" "$(wc -l < "$LOG" | tr -d ' ')"
confere "FILAS_DRY imprime comandos" "1" "$(printf '%s\n' "$SAIDA3" | grep -c 'lpadmin -p rh -E')"

[ "$FALHAS" -eq 0 ] && echo "TODOS OK" || { echo "$FALHAS falha(s)"; exit 1; }
