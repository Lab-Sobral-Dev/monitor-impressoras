#!/usr/bin/env bash
# Teste do filas.sh com cupsctl/lpadmin/lpstat/cupsenable/cupsaccept falsos.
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
for cmd in cupsctl cupsenable cupsaccept cupsdisable cupsreject; do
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
# lpstat como o CUPS real: -r diz que esta rodando; -v de fila inexistente da erro
cat > "$TMP/bin/lpstat" <<EOS
#!/usr/bin/env bash
echo "lpstat \$*" >> "$LOG"
case "\$1" in
  -r) echo "scheduler is running" ;;
  -v) echo "lpstat: Invalid destination name in list \"\$2\"." >&2; exit 1 ;;
esac
exit 0
EOS
cp "$TMP/bin/lpstat" "$TMP/lpstat.padrao"
cp "$TMP/bin/lpadmin" "$TMP/lpadmin.padrao"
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
export FILAS_CUPSD_CONF="$TMP/cupsd.conf"
printf '<Policy default>
</Policy>
' > "$FILAS_CUPSD_CONF"
rodar() { # arquivo.conf -> saida padrao do filas.sh
  PATH="$TMP/bin:$PATH" FILAS_ESPERA=0 bash "$FILAS_SH" "$1" 2>/dev/null
}

SAIDA="$(PATH="$TMP/bin:$PATH" FILAS_ESPERA=0 bash "$FILAS_SH" "$TMP/filas.conf" 2>"$TMP/err")"
CODIGO=$?

confere "cupsctl primeiro" "cupsctl --remote-any --share-printers ServerAlias=*" "$(head -n1 "$LOG")"
ESPERADO_RH="lpstat -v rh
lpadmin -p rh -E -v ipp://192.86.221.13/ipp/print -m everywhere -o printer-is-shared=true -o printer-error-policy=retry-job -o printer-op-policy=printsrv
lpadmin -p rh -v captura:ipp://192.86.221.13/ipp/print
cupsenable rh
cupsaccept rh"
confere "ordem das chamadas da fila rh" "$ESPERADO_RH" "$(grep -E ' rh( |$)' "$LOG")"
confere "espera o cupsd antes de cada fila" "lpstat -r" "$(grep -B1 '^lpstat -v rh' "$LOG" | head -n1)"
confere "contabilidade usa captura:socket" "1" "$(grep -c -- '-p contabilidade -v captura:socket://192.86.221.20:9100' "$LOG")"
confere "contabilidade usa PPD generico" "1" "$(grep -c -- '-p contabilidade -E -v socket://192.86.221.20:9100 -m drv:///sample.drv/generic.ppd' "$LOG")"
ESPERADO_MORTA="lpstat -v morta
lpadmin -p morta -E -v ipp://192.0.2.1/ipp/print -m everywhere -o printer-is-shared=true -o printer-error-policy=retry-job -o printer-op-policy=printsrv
lpadmin -x morta"
confere "fila morta nova e removida apos falha" "$ESPERADO_MORTA" "$(grep -- 'morta' "$LOG")"
confere "saida avisa remocao" "1" "$(printf '%s\n' "$SAIDA" | grep -c 'morta: fila criada pela metade foi removida')"
confere "fila morta nao e habilitada" "0" "$(grep -c -E '^cups(enable|accept) morta' "$LOG")"
confere "ultima linha da saida" "OK 2 / FALHOU 1" "$(printf '%s\n' "$SAIDA" | tail -n1)"
confere "mensagem FALHOU por fila" "1" "$(printf '%s\n' "$SAIDA" | grep -c '^FALHOU morta: ')"
confere "codigo de saida 1 com falha" "1" "$CODIGO"

confere "politica printsrv acrescentada uma vez" "1" "$(grep -c '^<Policy printsrv>' "$FILAS_CUPSD_CONF")"
confere "politica libera Send-Document sem login" "1" "$(sed -n '/^<Policy printsrv>/,/^<\/Policy>/p' "$FILAS_CUPSD_CONF" | grep -c 'Limit Create-Job Print-Job Print-URI Validate-Job Send-Document Send-URI Close-Job')"
confere "politica padrao intacta" "1" "$(grep -c '^<Policy default>' "$FILAS_CUPSD_CONF")"
rodar "$TMP/filas.conf" >/dev/null
confere "politica nao duplica ao rodar de novo" "1" "$(grep -c '^<Policy printsrv>' "$FILAS_CUPSD_CONF")"

# Linha com campos faltando
printf 'ruim;so-dois-campos\nrh;ipp://192.86.221.13/ipp/print;everywhere\n' > "$TMP/ruim.conf"
confere "linha invalida conta como falha" "OK 1 / FALHOU 1" "$(rodar "$TMP/ruim.conf" | tail -n1)"

printf 'rh;ipp://192.86.221.13/ipp/print;everywhere\n' > "$TMP/ok.conf"
# Espacos ao redor dos campos e comentario com indentacao
printf '   # comentario indentado\n  rh ; ipp://192.86.221.13/ipp/print ; everywhere   \n' > "$TMP/esp.conf"
: > "$LOG"
confere "campos com espacos sao aparados" "OK 1 / FALHOU 0" "$(rodar "$TMP/esp.conf" | tail -n1)"
confere "fila aparada chamada como rh" "1" "$(grep -c -- '^lpadmin -p rh -E -v ipp://192.86.221.13/ipp/print -m everywhere -o' "$LOG")"

# Espera o cupsd voltar: lpstat -r diz "not running" 2 vezes e depois responde
cat > "$TMP/bin/lpstat" <<EOS
#!/usr/bin/env bash
echo "lpstat \$*" >> "$LOG"
case "\$1" in -v) echo "lpstat: Invalid destination name" >&2; exit 1 ;; esac
n=\$(cat "$TMP/n" 2>/dev/null || echo 0); echo \$((n+1)) > "$TMP/n"
[ "\$n" -ge 2 ] && echo "scheduler is running" || echo "scheduler is not running"
EOS
: > "$LOG"
rodar "$TMP/ok.conf" >/dev/null
confere "espera o cupsd (3x apos o cupsctl + 1 antes da fila)" "4" "$(sed -n '/^lpstat -v/q;p' "$LOG" | grep -c '^lpstat -r')"
cp "$TMP/lpstat.padrao" "$TMP/bin/lpstat"

# Sem falhas: codigo 0
rodar "$TMP/ok.conf" >/dev/null
confere "codigo de saida 0 sem falhas" "0" "$?"

# Modo seco: nao chama nada
: > "$LOG"
SAIDA3="$(FILAS_DRY=1 PATH="$TMP/bin:$PATH" bash "$FILAS_SH" "$TMP/ok.conf" 2>&1)"
confere "FILAS_DRY nao executa comandos" "0" "$(wc -l < "$LOG" | tr -d ' ')"
confere "FILAS_DRY imprime comandos" "1" "$(printf '%s\n' "$SAIDA3" | grep -c 'lpadmin -p rh -E')"

# Falha no passo da captura em fila nova: remove a fila
printf 'semcap;ipp://192.0.2.2/ipp/print;everywhere\n' > "$TMP/semcap.conf"
: > "$LOG"
rodar "$TMP/semcap.conf" >/dev/null
confere "falha na captura remove fila nova" "lpadmin -x semcap" "$(grep '^lpadmin' "$LOG" | tail -n1)"

# Fila que ja existia: falha restaura a URI anterior, sem apagar
cat > "$TMP/bin/lpstat" <<EOS
#!/usr/bin/env bash
echo "lpstat \$*" >> "$LOG"
case "\$*" in
  -r) echo "scheduler is running" ;;
  "-v morta") echo "device for morta: captura:ipp://192.0.2.1/velha" ;;
esac
exit 0
EOS
printf 'morta;ipp://192.0.2.1/ipp/print;everywhere\n' > "$TMP/morta.conf"
: > "$LOG"
SAIDA5="$(rodar "$TMP/morta.conf")"
confere "fila existente volta a URI anterior" "lpadmin -p morta -v captura:ipp://192.0.2.1/velha" "$(grep '^lpadmin' "$LOG" | tail -n1)"
confere "fila existente nao e apagada" "0" "$(grep -c '^lpadmin -x' "$LOG")"
confere "saida avisa restauracao" "1" "$(printf '%s\n' "$SAIDA5" | grep -c 'URI anterior restaurada')"

# Nem restaurar funciona: para a fila e recusa trabalhos
touch "$TMP/lpadmin_quebrado"
: > "$LOG"
SAIDA6="$(rodar "$TMP/morta.conf")"
confere "sem desfazer: cupsdisable e cupsreject" "cupsdisable morta
cupsreject morta" "$(grep -E '^cups(disable|reject)' "$LOG")"
confere "saida avisa fila parada" "1" "$(printf '%s\n' "$SAIDA6" | grep -c 'AVISO morta: .*fila parada')"

# Nem parar a fila funciona: aviso nao mente e manda conferir
printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/bin/cupsdisable"
SAIDA7="$(rodar "$TMP/morta.conf")"
confere "aviso nao diz parada quando cupsdisable falha" "0" "$(printf '%s\n' "$SAIDA7" | grep -c 'fila parada')"
confere "aviso manda conferir" "1" "$(printf '%s\n' "$SAIDA7" | grep -c 'conferir com lpstat -v morta')"
rm -f "$TMP/lpadmin_quebrado"

# cupsd reiniciando: lpstat -v sem resposta -> pula a fila sem mexer
cat > "$TMP/bin/lpstat" <<EOS
#!/usr/bin/env bash
echo "lpstat \$*" >> "$LOG"
case "\$1" in
  -r) echo "scheduler is running" ;;
  -v) echo "lpstat: Unable to connect to server: Bad file descriptor" >&2; exit 1 ;;
esac
EOS
: > "$LOG"
SAIDA8="$(rodar "$TMP/ok.conf")"
confere "consulta sem resposta nao chama lpadmin" "0" "$(grep -c '^lpadmin' "$LOG")"
confere "consulta sem resposta conta como falha" "OK 0 / FALHOU 1" "$(printf '%s\n' "$SAIDA8" | tail -n1)"
confere "consulta sem resposta explica" "1" "$(printf '%s\n' "$SAIDA8" | grep -c 'nada foi alterado')"
cp "$TMP/lpstat.padrao" "$TMP/bin/lpstat"

# lpadmin sem conexao na 1a tentativa (cupsd reiniciando): espera e repete
cat > "$TMP/bin/lpadmin" <<EOS
#!/usr/bin/env bash
echo "lpadmin \$*" >> "$LOG"
if [ ! -e "$TMP/ja_falhou" ]; then
  touch "$TMP/ja_falhou"
  echo "lpadmin: Unable to connect to server: Bad file descriptor" >&2; exit 1
fi
exit 0
EOS
: > "$LOG"
SAIDA9="$(rodar "$TMP/ok.conf")"
confere "repete lpadmin apos falha de conexao" "OK 1 / FALHOU 0" "$(printf '%s\n' "$SAIDA9" | tail -n1)"
confere "primeiro lpadmin chamado 2x" "2" "$(grep -c '^lpadmin -p rh -E' "$LOG")"
confere "espera o cupsd entre as tentativas" "lpstat -r" "$(grep -A1 '^lpadmin -p rh -E' "$LOG" | sed -n 2p)"
confere "nao remove a fila na repeticao" "0" "$(grep -c '^lpadmin -x' "$LOG")"

# Erro que nao e de conexao: nao repete
cp "$TMP/lpadmin.padrao" "$TMP/bin/lpadmin"
: > "$LOG"
rodar "$TMP/morta.conf" >/dev/null
confere "erro da impressora nao e repetido" "1" "$(grep -c '^lpadmin -p morta -E' "$LOG")"

# 4o campo opcional: opcoes da fila (lpadmin -o), depois da captura e antes do cupsenable
printf 'rh-fv;ipp://192.86.221.13/ipp/print;everywhere;sides-default=two-sided-long-edge print-scaling-default=fit\n' > "$TMP/opc.conf"
: > "$LOG"
SAIDA10="$(rodar "$TMP/opc.conf")"
confere "fila com opcoes fica ok" "OK 1 / FALHOU 0" "$(printf '%s\n' "$SAIDA10" | tail -n1)"
ESPERADO_OPC="lpadmin -p rh-fv -v captura:ipp://192.86.221.13/ipp/print
lpadmin -p rh-fv -o sides-default=two-sided-long-edge -o print-scaling-default=fit
cupsenable rh-fv"
confere "opcoes aplicadas apos a captura" "$ESPERADO_OPC" "$(grep -E '^(lpadmin -p rh-fv -(v captura|o)|cupsenable rh-fv)' "$LOG")"

# Opcao com caractere perigoso: linha invalida, nada chamado
printf 'rh-fv;ipp://192.86.221.13/ipp/print;everywhere;sides-default=x;rm -rf /\n' > "$TMP/opcruim.conf"
printf 'rh-fv;ipp://192.86.221.13/ipp/print;everywhere;sides-default=$(id)\n' > "$TMP/opcruim2.conf"
: > "$LOG"
confere "5 campos e invalido" "OK 0 / FALHOU 1" "$(rodar "$TMP/opcruim.conf" | tail -n1)"
confere "opcao com \$() e invalida" "OK 0 / FALHOU 1" "$(rodar "$TMP/opcruim2.conf" | tail -n1)"
confere "opcao invalida nao chama lpadmin" "0" "$(grep -c '^lpadmin' "$LOG")"

# Falha ao aplicar opcao: desfaz a fila nova
cat > "$TMP/bin/lpadmin" <<EOS
#!/usr/bin/env bash
echo "lpadmin \$*" >> "$LOG"
case "\$*" in *-o\ sides-default*) echo "lpadmin: opcao recusada" >&2; exit 1;; esac
exit 0
EOS
: > "$LOG"
SAIDA11="$(rodar "$TMP/opc.conf")"
confere "falha na opcao conta como falha" "OK 0 / FALHOU 1" "$(printf '%s\n' "$SAIDA11" | tail -n1)"
confere "falha na opcao remove fila nova" "lpadmin -x rh-fv" "$(grep '^lpadmin' "$LOG" | tail -n1)"
confere "falha na opcao nao habilita" "0" "$(grep -c '^cupsenable rh-fv' "$LOG")"
cp "$TMP/lpadmin.padrao" "$TMP/bin/lpadmin"

# Modelo "raw" (driver original no PC): sem -m, captura por cima do pagecount, sem passo de cor
printf 'qualidade-driver;pagecount://192.86.221.99:9100;raw\n' > "$TMP/raw.conf"
: > "$LOG"
SAIDA12="$(rodar "$TMP/raw.conf")"
confere "fila raw fica ok" "OK 1 / FALHOU 0" "$(printf '%s\n' "$SAIDA12" | tail -n1)"
ESPERADO_RAW="lpstat -v qualidade-driver
lpadmin -p qualidade-driver -E -v pagecount://192.86.221.99:9100 -o printer-is-shared=true -o printer-error-policy=retry-job -o printer-op-policy=printsrv
lpadmin -p qualidade-driver -v captura:pagecount://192.86.221.99:9100
cupsenable qualidade-driver
cupsaccept qualidade-driver"
confere "fila raw: chamadas sem -m e com captura:pagecount" "$ESPERADO_RAW" "$(grep -E ' qualidade-driver( |$)' "$LOG")"
confere "fila raw: nenhum -m" "0" "$(grep -c -- '-m ' "$LOG")"

[ "$FALHAS" -eq 0 ] && echo "TODOS OK" || { echo "$FALHAS falha(s)"; exit 1; }
