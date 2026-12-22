#!/usr/bin/env bash
# Backup do banco SQLite (cópia consistente, com o sistema no ar) e dos volumes do Docker,
# com cópia para fora do servidor e retenção. Configuração: backup.conf.example. Ver LEIA-ME.md.
#
# Uso (como root): backup.sh fazer             cria, confere, copia para fora e limpa os antigos
#                  backup.sh testar [pasta]    ensaia a restauração do último backup (não toca em produção)
#                  backup.sh listar
set -euo pipefail
umask 077
AQUI="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="${CONF:-/etc/tinta-branca-backup.conf}"
FORMATO='^20[0-9]{2}-[0-9]{2}-[0-9]{2}_[0-9]{6}$'
OPCOES_SSH=(-o BatchMode=yes -o ConnectTimeout=20)

log()  { echo "$(date '+%F %T') $*"; }
erro() { log "ERRO: $*" >&2; exit 1; }

[ -r "$CONF" ] || erro "configuração não encontrada: $CONF"
# shellcheck disable=SC1090
. "$CONF"
: "${NOME:?}" "${PASTA:?}"
CONTEINER_BANCO="${CONTEINER_BANCO:-}"; VOLUME_BANCO="${VOLUME_BANCO:-}"; VOLUMES="${VOLUMES:-}"
EXCLUIR="${EXCLUIR:-}"; DESTINO="${DESTINO:-}"
RETENCAO_DIAS="${RETENCAO_DIAS:-30}"; MANTER_MINIMO="${MANTER_MINIMO:-7}"

PARCIAL=""; COPIA_NO_VOLUME=""
limpar() {
  [ -z "$COPIA_NO_VOLUME" ] || rm -f -- "$COPIA_NO_VOLUME" "$COPIA_NO_VOLUME-journal"
  [ -z "$PARCIAL" ] || rm -rf -- "$PARCIAL"
}
trap limpar EXIT

pasta_do_volume() {
  local p; p="$(docker volume inspect -f '{{.Mountpoint}}' "$1")" || return 1
  [ -d "$p" ] && echo "$p"
}

# ---- destino externo: "usuario@servidor:/pasta" (ssh) ou uma pasta montada ----
por_ssh()     { [[ "$DESTINO" == *@*:/* ]]; }
fora_listar() { if por_ssh; then ssh "${OPCOES_SSH[@]}" "${DESTINO%%:*}" "ls -1 '${DESTINO#*:}'"; else ls -1 "$DESTINO"; fi; }
fora_rodar()  { if por_ssh; then ssh "${OPCOES_SSH[@]}" "${DESTINO%%:*}" "cd '${DESTINO#*:}' && $1"; else (cd "$DESTINO" && bash -c "$1"); fi; }
fora_enviar() { if por_ssh; then scp "${OPCOES_SSH[@]}" -rpq "$1" "$DESTINO/$2"; else cp -r "$1" "$DESTINO/$2"; fi; }

conferir_destino() {
  [ -n "$DESTINO" ] || erro "DESTINO vazio: o backup precisa sair do servidor"
  por_ssh && return 0
  # Compartilhamento desmontado viraria uma cópia no próprio servidor
  mountpoint -q "$DESTINO" || erro "$DESTINO não está montado"
}

# Lê nomes na entrada e devolve os que podem ser apagados: só os que têm nome de backup,
# passaram da retenção e não estão entre os MANTER_MINIMO mais novos.
vencidos() {
  local limite; limite="$(date -d "-$RETENCAO_DIAS days" +%F_%H%M%S)"
  { grep -E "$FORMATO" || true; } | LC_ALL=C sort -r | tail -n "+$((MANTER_MINIMO + 1))" |
    while read -r n; do if [[ "$n" < "$limite" ]]; then echo "$n"; fi; done
}

fazer() {
  conferir_destino
  mkdir -p "$PASTA"; chmod 700 "$PASTA"
  local nome v origem rc x
  nome="$(date +%F_%H%M%S)"
  while [ -e "$PASTA/$nome" ]; do sleep 1; nome="$(date +%F_%H%M%S)"; done
  PARCIAL="$PASTA/.parcial-$nome"
  mkdir "$PARCIAL"

  if [ -n "$CONTEINER_BANCO" ]; then
    origem="$(pasta_do_volume "$VOLUME_BANCO")" || erro "volume do banco não encontrado: $VOLUME_BANCO"
    COPIA_NO_VOLUME="$origem/backup-tmp-$$.db"
    docker exec -i "$CONTEINER_BANCO" node - copiar "/data/backup-tmp-$$.db" < "$AQUI/banco.js" > "$PARCIAL/contagens.json" \
      || erro "a cópia do banco falhou"
    gzip -c "$COPIA_NO_VOLUME" > "$PARCIAL/banco.db.gz"
    rm -f -- "$COPIA_NO_VOLUME"; COPIA_NO_VOLUME=""
  fi

  # O banco vivo fica de fora: copiado com o sistema no ar, sai inconsistente
  local fora=(--exclude='./banco.db' --exclude='./banco.db-*' --exclude='./backup-tmp-*')
  for x in $EXCLUIR; do fora+=(--exclude="$x"); done
  for v in $VOLUMES; do
    origem="$(pasta_do_volume "$v")" || erro "volume não encontrado: $v (ver docker volume ls)"
    rc=0; tar -C "$origem" "${fora[@]}" -czf "$PARCIAL/vol-$v.tar.gz" . || rc=$?
    [ "$rc" -le 1 ] || erro "tar do volume $v falhou (rc=$rc)"   # 1 = arquivo mudou durante a leitura
  done

  (cd "$PARCIAL" && sha256sum -- * > .soma && mv .soma SHA256SUMS)
  mv "$PARCIAL" "$PASTA/$nome"; PARCIAL=""
  testar "$nome"

  fora_enviar "$PASTA/$nome" ".parcial-$nome" || erro "a cópia para $DESTINO falhou (o backup local $nome ficou)"
  fora_rodar "cd '.parcial-$nome' && sha256sum -c --quiet SHA256SUMS && cd .. && mv '.parcial-$nome' '$nome'" \
    || erro "a cópia em $DESTINO não confere (o backup local $nome ficou)"

  # Só limpa depois de existir backup novo, testado e copiado para fora
  local velhos n
  velhos="$(ls -1 "$PASTA" | vencidos)"
  for n in $velhos; do rm -rf -- "${PASTA:?}/$n"; log "apagado (local): $n"; done
  velhos="$(fora_listar | vencidos)"
  for n in $velhos; do fora_rodar "rm -rf -- './$n'"; log "apagado (fora): $n"; done
  log "OK $NOME $nome $(du -sh "$PASTA/$nome" | cut -f1) copiado para $DESTINO"
}

testar() {
  local nome="${1:-}" p tmp imagem f
  [ -n "$nome" ] || nome="$(ls -1 "$PASTA" | grep -E "$FORMATO" | LC_ALL=C sort | tail -1)" || erro "nenhum backup em $PASTA"
  p="$PASTA/$nome"
  [ -f "$p/SHA256SUMS" ] || erro "backup não encontrado: $p"
  (cd "$p" && sha256sum -c --quiet SHA256SUMS) || erro "$nome: arquivo corrompido"
  for f in "$p"/vol-*.tar.gz; do
    [ ! -e "$f" ] || tar -tzf "$f" > /dev/null || erro "$nome: $(basename "$f") não abre"
  done
  if [ -f "$p/banco.db.gz" ]; then
    tmp="$(mktemp -d)"; PARCIAL="$tmp"
    gunzip -c "$p/banco.db.gz" > "$tmp/banco.db"; cp "$p/contagens.json" "$tmp/"
    imagem="$(docker inspect -f '{{.Image}}' "$CONTEINER_BANCO")" || erro "contêiner não encontrado: $CONTEINER_BANCO"
    docker run --rm -i --network none --user 0 -v "$tmp:/t:ro" "$imagem" \
      node - conferir /t/banco.db /t/contagens.json < "$AQUI/banco.js" || erro "$nome: o banco não passou no teste"
    rm -rf -- "$tmp"; PARCIAL=""
  fi
  log "teste de restauração OK: $nome"
}

case "${1:-}" in
  fazer)  fazer ;;
  testar) testar "${2:-}" ;;
  listar) echo "local ($PASTA):"; ls -1 "$PASTA" | grep -E "$FORMATO" || true
          echo "fora ($DESTINO):"; fora_listar | grep -E "$FORMATO" || true ;;
  *) echo "uso: $0 fazer | testar [pasta] | listar" >&2; exit 2 ;;
esac
