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

# Falsos: registram a chamada; lpadmin falha no -m para 192.0.2.1,
# no captura: para 192.0.2.2 e, se existir $TMP/lpadmin_quebrado, no -x e na restauracao
for cmd in cupsctl cupsenable cupsaccept cupsdisable cupsreject lpstat; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n' "$cmd" "$LOG" > "$TMP/bin/$cmd"
done
cat > "$TMP/bin/lpadmin" <<EOS
#!/usr/bin/env bash
echo "lpadmin \$*" >> "$LOG"
[ -e "$TMP/lpadmin_quebrado" ] && case "\$*" in *-x*|*-v\ captura:ipp://192.0.2.1/velha*) exit 1;; esac
case "\$*" in *192.0.2.1*-m*) echo "lpadmin: impressora nao responde" >&2; exit 1;; esac
case "\$*" in *-v\ captura:*192.0.2.2*) echo "lpadmin: captura falhou" >&2; exit 1;; esac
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
ESPERADO_RH="lpstat -v rh
lpadmin -p rh -E -v ipp://192.86.221.13/ipp/print -m everywhere -o printer-is-shared=true -o printer-error-policy=retry-job
lpadmin -p rh -v captura:ipp://192.86.221.13/ipp/print
cupsenable rh
cupsaccept rh"
confere "ordem das chamadas da fila rh" "$ESPERADO_RH" "$(grep -E ' rh( |$)' "$LOG")"
confere "contabilidade usa captura:socket" "1" "$(grep -c -- '-p contabilidade -v captura:socket://192.86.221.20:9100' "$LOG")"
confere "contabilidade usa PPD generico" "1" "$(grep -c -- '-p contabilidade -E -v socket://192.86.221.20:9100 -m drv:///sample.drv/generic.ppd' "$LOG")"
ESPERADO_MORTA="lpstat -v morta
lpadmin -p morta -E -v ipp://192.0.2.1/ipp/print -m everywhere -o printer-is-shared=true -o printer-error-policy=retry-job
lpadmin -x morta"
confere "fila morta nova e removida apos falha" "$ESPERADO_MORTA" "$(grep -- 'morta' "$LOG")"
confere "saida avisa remocao" "1" "$(printf '%s
' "$SAIDA" | grep -c 'morta: fila criada pela metade foi removida')"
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
confere "espera o cupsd (lpstat 3x antes do lpadmin)" "3" "$(sed -n '/^lpadmin/q;p' "$LOG" | grep -c '^lpstat -r')"

# Sem falhas: codigo 0
printf 'rh;ipp://192.86.221.13/ipp/print;everywhere\n' > "$TMP/ok.conf"
PATH="$TMP/bin:$PATH" bash "$FILAS_SH" "$TMP/ok.conf" >/dev/null 2>&1
confere "codigo de saida 0 sem falhas" "0" "$?"

# Modo seco: nao chama nada
: > "$LOG"
SAIDA3="$(FILAS_DRY=1 PATH="$TMP/bin:$PATH" bash "$FILAS_SH" "$TMP/ok.conf" 2>&1)"
confere "FILAS_DRY nao executa comandos" "0" "$(wc -l < "$LOG" | tr -d ' ')"
confere "FILAS_DRY imprime comandos" "1" "$(printf '%s\n' "$SAIDA3" | grep -c 'lpadmin -p rh -E')"

# Falha no passo da captura em fila nova: remove a fila
printf 'semcap;ipp://192.0.2.2/ipp/print;everywhere
' > "$TMP/semcap.conf"
: > "$LOG"
PATH="$TMP/bin:$PATH" FILAS_ESPERA=0 bash "$FILAS_SH" "$TMP/semcap.conf" >/dev/null 2>&1
confere "falha na captura remove fila nova" "lpadmin -x semcap" "$(grep '^lpadmin' "$LOG" | tail -n1)"

# Fila que ja existia: falha restaura a URI anterior, sem apagar
cat > "$TMP/bin/lpstat" <<EOS
#!/usr/bin/env bash
echo "lpstat \$*" >> "$LOG"
case "\$*" in "-v morta") echo "device for morta: captura:ipp://192.0.2.1/velha";; esac
exit 0
EOS
chmod +x "$TMP/bin/lpstat"
printf 'morta;ipp://192.0.2.1/ipp/print;everywhere
' > "$TMP/morta.conf"
: > "$LOG"
SAIDA5="$(PATH="$TMP/bin:$PATH" FILAS_ESPERA=0 bash "$FILAS_SH" "$TMP/morta.conf" 2>/dev/null)"
confere "fila existente volta a URI anterior" "lpadmin -p morta -v captura:ipp://192.0.2.1/velha" "$(grep '^lpadmin' "$LOG" | tail -n1)"
confere "fila existente nao e apagada" "0" "$(grep -c '^lpadmin -x' "$LOG")"
confere "saida avisa restauracao" "1" "$(printf '%s
' "$SAIDA5" | grep -c 'URI anterior restaurada')"

# Nem restaurar funciona: para a fila e recusa trabalhos
touch "$TMP/lpadmin_quebrado"
: > "$LOG"
SAIDA6="$(PATH="$TMP/bin:$PATH" FILAS_ESPERA=0 bash "$FILAS_SH" "$TMP/morta.conf" 2>/dev/null)"
confere "sem desfazer: cupsdisable e cupsreject" "cupsdisable morta
cupsreject morta" "$(grep -E '^cups(disable|reject)' "$LOG")"
confere "saida avisa fila parada" "1" "$(printf '%s
' "$SAIDA6" | grep -c 'AVISO morta')"
rm -f "$TMP/lpadmin_quebrado"

[ "$FALHAS" -eq 0 ] && echo "TODOS OK" || { echo "$FALHAS falha(s)"; exit 1; }
