#!/usr/bin/env bash
# Testa o backup.sh com um banco SQLite de verdade (em WAL, com o "servidor" gravando)
# e docker/ssh/scp falsos. Precisa de `npm ci` feito em backend/.
# Sem argumento roda as quatro partes ao mesmo tempo, cada uma na sua pasta temporária.
set -u
export LC_ALL=C
if [ $# -eq 0 ]; then
  SAIDAS="$(mktemp -d)"; trap 'rm -rf "$SAIDAS"' EXIT; pids=()
  for p in copia retencao falhas destino; do bash "$0" "$p" > "$SAIDAS/$p" 2>&1 & pids+=($!); done
  rc=0; for x in "${pids[@]}"; do wait "$x" || rc=1; done
  for p in copia retencao falhas destino; do echo "== $p"; cat "$SAIDAS/$p"; done
  [ "$rc" -eq 0 ] && echo "TODOS OK" || echo "HOUVE FALHA"
  exit "$rc"
fi
PARTE="$1"
RAIZ="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
FALHAS=0; ESCRITOR=""
trap '[ -n "$ESCRITOR" ] && kill "$ESCRITOR" 2>/dev/null; wait 2>/dev/null; rm -rf "$TMP"' EXIT
confere() { if [ "$1" = "$2" ]; then echo "ok - $3"; else echo "FALHOU - $3 (esperado '$2', veio '$1')"; FALHAS=$((FALHAS+1)); fi; }

mkdir -p "$TMP/bin" "$TMP/vol/impressoes/7" "$TMP/fora" "$TMP/remoto"
echo conteudo > "$TMP/vol/impressoes/7/1.pdf"

# docker falso: o contêiner "app" enxerga $TMP/vol como /data
cat > "$TMP/bin/docker" <<FAKE
#!/usr/bin/env bash
[ -f "$TMP/docker-fora" ] && { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
case "\$1 \$2" in
  "volume inspect") [ "\${@: -1}" = tb_db_data ] && echo "$TMP/vol" || { echo "no such volume" >&2; exit 1; } ;;
  "inspect -f") echo sha256:imagem ;;
  "exec -i") shift 5; a=("\${@//\/data\//$TMP/vol/}"); cd "$RAIZ/backend" && exec node - "\${a[@]}" ;;
  "run --rm") while [ "\$1" != -v ]; do shift; done; m="\${2%:/t:ro}"; while [ "\$1" != - ]; do shift; done; shift
     a=("\${@//\/t\//\$m/}"); cd "$RAIZ/backend" && exec node - "\${a[@]}" ;;
  *) echo "docker falso: \$*" >&2; exit 9 ;;
esac
FAKE
# ssh/scp falsos: o "outro servidor" é $TMP/remoto
cat > "$TMP/bin/ssh" <<FAKE
#!/usr/bin/env bash
[ -f "$TMP/ssh-fora" ] && exit 255
while [ "\$1" = -o ]; do shift 2; done; shift; exec bash -c "\$*"
FAKE
cat > "$TMP/bin/scp" <<FAKE
#!/usr/bin/env bash
[ -f "$TMP/ssh-fora" ] && exit 255
a=(); while [ \$# -gt 0 ]; do case "\$1" in -o) shift ;; -*) ;; *) a+=("\${1#bkp@outro:}") ;; esac; shift; done
exec cp -r "\${a[@]}"
FAKE
chmod +x "$TMP/bin/"*

cat > "$TMP/cria.js" <<'JS'
// Cria o banco em WAL e continua gravando: é o servidor no ar durante o backup
const sqlite3 = require(process.argv[3] + '/backend/node_modules/sqlite3');
const db = new sqlite3.Database(process.argv[2]);
db.serialize(() => {
  db.run('PRAGMA journal_mode=WAL'); db.run('PRAGMA wal_autocheckpoint=0');
  db.run('CREATE TABLE impressoras (id INTEGER PRIMARY KEY, nome TEXT)');
  for (let i = 0; i < 50; i++) db.run('INSERT INTO impressoras (nome) VALUES (?)', ['imp ' + i]);
  db.run('CREATE TABLE ruido (x)', () => console.log('pronto'));
});
setInterval(() => db.run('INSERT INTO ruido VALUES (1)'), 20);
JS
node "$TMP/cria.js" "$TMP/vol/banco.db" "$RAIZ" > "$TMP/pronto" & ESCRITOR=$!
for _ in $(seq 100); do grep -q pronto "$TMP/pronto" && break; sleep 0.1; done

conf() { cat > "$TMP/conf" <<C
NOME=tinta-branca
PASTA=$TMP/local
CONTEINER_BANCO=app
VOLUME_BANCO=tb_db_data
VOLUMES="tb_db_data"
DESTINO=$1
RETENCAO_DIAS=30
MANTER_MINIMO=3
C
}
roda() { PATH="$TMP/bin:$PATH" CONF="$TMP/conf" bash "$RAIZ/backup/backup.sh" "$@"; }
ultimo() { ls -1 "$TMP/local" | grep -E '^20' | tail -1; }

if [ "$PARTE" = copia ]; then
# 1. Backup com cópia por ssh
conf "bkp@outro:$TMP/remoto"
roda fazer > "$TMP/saida" 2>&1; confere $? 0 "fazer termina bem"; [ "$FALHAS" -gt 0 ] && cat "$TMP/saida"
B="$TMP/local/$(ultimo)"
confere "$(ls "$B" 2>/dev/null | tr '\n' ' ')" "SHA256SUMS banco.db.gz contagens.json vol-tb_db_data.tar.gz " "arquivos do backup"
confere "$(node -p "JSON.parse(require('fs').readFileSync(process.argv[1])).impressoras" "$B/contagens.json" 2>/dev/null)" 50 "leva o que ainda estava só no WAL"
confere "$(tar tzf "$B/vol-tb_db_data.tar.gz" 2>/dev/null | grep -c 'impressoes/7/1.pdf')" 1 "volume leva os arquivos das impressões"
confere "$(tar tzf "$B/vol-tb_db_data.tar.gz" 2>/dev/null | grep -c 'banco.db')" 0 "volume não leva o banco vivo (a cópia boa é a separada)"
confere "$(ls -A "$TMP/vol" | grep -c backup)" 0 "não deixa cópia temporária no volume"
confere "$(ls "$TMP/remoto")" "$(ultimo)" "cópia chegou no outro servidor"
confere "$(ls "$TMP/local" | grep -c parcial)" 0 "sem pasta parcial"

# 2. Teste de restauração
roda testar >/dev/null 2>&1; confere $? 0 "testar aprova um backup bom"
cp -r "$B" "$TMP/guardado"
printf 'x' | dd of="$B/banco.db.gz" bs=1 seek=40 conv=notrunc 2>/dev/null
roda testar >/dev/null 2>&1; confere $? 1 "testar reprova arquivo corrompido"
rm -rf "$B"; cp -r "$TMP/guardado" "$B"
echo '{"impressoras":51}' > "$B/contagens.json"; (cd "$B" && sha256sum banco.db.gz contagens.json vol-*.gz > SHA256SUMS)
roda testar >/dev/null 2>&1; confere $? 1 "testar reprova contagem diferente"
rm -rf "$B"; mv "$TMP/guardado" "$B"

elif [ "$PARTE" = retencao ]; then
# 3. Retenção
conf "bkp@outro:$TMP/remoto"; roda fazer >/dev/null 2>&1
for d in 2020-01-01_020000 2020-01-02_020000; do mkdir -p "$TMP/local/$d" "$TMP/remoto/$d"; done
mkdir -p "$TMP/local/importante" "$TMP/remoto/importante"
roda fazer >/dev/null 2>&1
confere "$(ls "$TMP/local" | grep -c '^2020')" 1 "retenção: guarda no mínimo 3, mesmo antigos"
roda fazer >/dev/null 2>&1; roda fazer >/dev/null 2>&1
confere "$(ls "$TMP/local" | grep -c '^2020')$(ls "$TMP/remoto" | grep -c '^2020')" 00 "retenção: apaga os de mais de 30 dias nos dois lados"
confere "$([ -d "$TMP/local/importante" ] && [ -d "$TMP/remoto/importante" ]; echo $?)" 0 "retenção: não toca em pasta que não é backup"

elif [ "$PARTE" = falhas ]; then
# 4. Falhas aparecem (código de saída) e não apagam nada
conf "bkp@outro:$TMP/remoto"; mkdir -p "$TMP/local/2020-01-01_020000"; antes="$(ls "$TMP/local" | wc -l)"
touch "$TMP/docker-fora"; roda fazer >/dev/null 2>&1; confere $? 1 "sem Docker sai com erro"; rm "$TMP/docker-fora"
confere "$(ls "$TMP/local" | wc -l)" "$antes" "backup que falhou não deixa sobra nem apaga antigos"
touch "$TMP/ssh-fora"; roda fazer >/dev/null 2>&1; confere $? 1 "sem o outro servidor sai com erro"; rm "$TMP/ssh-fora"
confere "$([ -d "$TMP/local/2020-01-01_020000" ]; echo $?)" 0 "cópia externa falhou: não apaga os antigos"
confere "$([ "$(ls "$TMP/local" | wc -l)" -gt "$antes" ]; echo $?)" 0 "cópia externa falhou: o backup local fica"

elif [ "$PARTE" = destino ]; then
# 5. Destino por pasta montada (compartilhamento)
conf "$TMP/fora"
roda fazer >/dev/null 2>&1; confere $? 1 "pasta que não está montada é recusada"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/mountpoint"; chmod +x "$TMP/bin/mountpoint"
roda fazer >/dev/null 2>&1; confere "$? $(ls "$TMP/fora" | wc -l | tr -d ' ')" "0 1" "pasta montada recebe a cópia"
conf ""; roda fazer >/dev/null 2>&1; confere $? 1 "sem destino externo configurado sai com erro"

# 6. Servidor sem banco (PRINTSRV): só volumes
conf "bkp@outro:$TMP/remoto"; sed -i 's/^CONTEINER_BANCO=.*/CONTEINER_BANCO=/' "$TMP/conf"
roda fazer >/dev/null 2>&1; confere $? 0 "sem banco: fazer termina bem"
confere "$(ls "$TMP/local/$(ultimo)" | tr '\n' ' ')" "SHA256SUMS vol-tb_db_data.tar.gz " "sem banco: só o volume"
sed -i 's/^VOLUMES=.*/VOLUMES="nao_existe"/' "$TMP/conf"
roda fazer >/dev/null 2>&1; confere $? 1 "volume com nome errado sai com erro"
roda invalido >/dev/null 2>&1; confere $? 2 "argumento inválido sai com 2"

else echo "parte desconhecida: $PARTE" >&2; exit 2
fi

[ "$FALHAS" -eq 0 ] || { echo "$FALHAS falha(s)"; exit 1; }
