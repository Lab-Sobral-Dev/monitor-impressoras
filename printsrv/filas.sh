#!/usr/bin/env bash
# Cria/atualiza as filas CUPS do filas.conf com o backend de captura.
# Uso: filas.sh [arquivo]   (FILAS_DRY=1 só imprime os comandos)
# Linha do arquivo: fila;uri;modelo[;opcao=valor opcao=valor]  (opções vão para lpadmin -o)
# modelo "raw": fila crua (driver original no PC), sem PPD e sem conversão.
# Idempotente: rodar de novo recria/atualiza as mesmas filas.
set -u

CONF="${1:-$(dirname "$0")/filas.conf}"
DRY="${FILAS_DRY:-0}"
CUPSD_CONF="${FILAS_CUPSD_CONF:-/etc/cups/cupsd.conf}"
PPD_DIR="${FILAS_PPD_DIR:-/etc/cups/ppd}"
ok=0
falhou=0

# Espera o cupsd responder ("scheduler is running").
esperar_cups() {
  for _ in $(seq 1 15); do
    lpstat -r 2>/dev/null | grep -q 'scheduler is running' && return 0
    sleep "${FILAS_ESPERA:-1}"
  done
  return 1
}

# Executa (ou só imprime, no modo seco). Saída de erro vai para $ERRO.
# Se o cupsd não respondeu (está reiniciando), espera e tenta de novo.
executar() {
  if [ "$DRY" = "1" ]; then
    echo "$*"
    return 0
  fi
  local tentativa
  for tentativa in 1 2 3 4 5; do
    ERRO="$("$@" 2>&1)" && return 0
    case "$ERRO" in *"Unable to connect to server"*) ;; *) return 1 ;; esac
    [ "$tentativa" -lt 5 ] && esperar_cups
  done
  return 1
}

# URI atual da fila em $ANTERIOR (vazio se a fila não existe).
# Retorna 1 se não deu para saber (cupsd sem responder): aí não se mexe na fila.
uri_atual() {
  local saida
  ANTERIOR=""
  saida="$(lpstat -v "$1" 2>&1)"
  case "$saida" in
    "device for $1: "*) ANTERIOR="${saida#"device for $1: "}" ;;
    *"Invalid destination name"*|*"does not exist"*) ;;
    *) return 1 ;;
  esac
}

# Desfaz uma fila que falhou no meio: nunca deixa fila imprimindo sem captura.
# Fila nova: apaga. Fila que já existia: volta a URI anterior.
# Se nem isso der certo, para a fila e recusa trabalhos.
desfazer() {
  local fila="$1" anterior="$2"
  [ "$DRY" = "1" ] && return 0
  esperar_cups
  if [ -z "$anterior" ]; then
    lpadmin -x "$fila" >/dev/null 2>&1 && { echo "  $fila: fila criada pela metade foi removida"; return 0; }
  else
    lpadmin -p "$fila" -v "$anterior" >/dev/null 2>&1 && { echo "  $fila: URI anterior restaurada ($anterior)"; return 0; }
  fi
  if cupsdisable "$fila" >/dev/null 2>&1 && cupsreject "$fila" >/dev/null 2>&1; then
    echo "  AVISO $fila: não consegui desfazer; fila parada e recusando trabalhos"
  else
    echo "  AVISO $fila: não consegui desfazer nem parar a fila; conferir com lpstat -v $fila e lpstat -p $fila"
  fi
}

# Política "printsrv": igual à padrão, mas Send-Document/Send-URI/Close-Job sem exigir
# login do dono. O Windows (IPP moderno, Add-Printer -IppURL) abre o trabalho com Create-Job
# e manda o conteúdo em OUTRA conexão sem autenticação; na política padrão o CUPS
# recusa (HTTP 426) e o trabalho fica preso em "job-incoming".
POLITICA='<Policy printsrv>
  JobPrivateAccess default
  JobPrivateValues default
  SubscriptionPrivateAccess default
  SubscriptionPrivateValues default
  <Limit Create-Job Print-Job Print-URI Validate-Job Send-Document Send-URI Close-Job>
    Order deny,allow
  </Limit>
  <Limit Hold-Job Release-Job Restart-Job Purge-Jobs Set-Job-Attributes Create-Job-Subscription Renew-Subscription Cancel-Subscription Get-Notifications Reprocess-Job Cancel-Current-Job Suspend-Current-Job Resume-Job Cancel-My-Jobs CUPS-Move-Job>
    Require user @OWNER @SYSTEM
    Order deny,allow
  </Limit>
  <Limit CUPS-Get-Document>
    AuthType Default
    Require user @OWNER @SYSTEM
    Order deny,allow
  </Limit>
  <Limit CUPS-Add-Modify-Printer CUPS-Delete-Printer CUPS-Add-Modify-Class CUPS-Delete-Class CUPS-Set-Default CUPS-Get-Devices>
    AuthType Default
    Require user @SYSTEM
    Order deny,allow
  </Limit>
  <Limit Pause-Printer Resume-Printer Enable-Printer Disable-Printer Pause-Printer-After-Current-Job Hold-New-Jobs Release-Held-New-Jobs Deactivate-Printer Activate-Printer Restart-Printer Shutdown-Printer Startup-Printer Promote-Job Schedule-Job-After Cancel-Jobs CUPS-Accept-Jobs CUPS-Reject-Jobs>
    AuthType Default
    Require user @SYSTEM
    Order deny,allow
  </Limit>
  <Limit Cancel-Job>
    Require user @OWNER @SYSTEM
    Order deny,allow
  </Limit>
  <Limit CUPS-Authenticate-Job>
    AuthType Default
    Require user @OWNER @SYSTEM
    Order deny,allow
  </Limit>
  <Limit All>
    Order deny,allow
  </Limit>
</Policy>'

# Acrescenta a política ao cupsd.conf se faltar (antes do cupsctl, que reinicia o cupsd).
garantir_politica() {
  [ "$DRY" = "1" ] && { echo "garantir politica printsrv em $CUPSD_CONF"; return 0; }
  grep -q '^<Policy printsrv>' "$CUPSD_CONF" 2>/dev/null && return 0
  printf '
%s
' "$POLITICA" >> "$CUPSD_CONF" || { echo "AVISO: não consegui gravar a política printsrv em $CUPSD_CONF"; return 1; }
  echo "política printsrv acrescentada em $CUPSD_CONF"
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

garantir_politica

executar cupsctl --remote-any --share-printers 'ServerAlias=*' ||
  echo "AVISO: cupsctl falhou: $ERRO"

# O cupsctl reinicia o cupsd: espera voltar antes do primeiro lpadmin.
# Antes de cada fila também se confere (o reinício pode vir com atraso).
[ "$DRY" != "1" ] && esperar_cups

while IFS= read -r linha || [ -n "$linha" ]; do
  linha="${linha%$'\r'}"
  case "$linha" in ''|\#*|[[:space:]]*\#*) continue ;; esac
  [ -z "${linha//[[:space:]]/}" ] && continue

  IFS=';' read -r fila uri modelo opcoes extra <<< "$linha"
  fila="$(aparar "$fila")"; uri="$(aparar "$uri")"; modelo="$(aparar "$modelo")"; opcoes="$(aparar "${opcoes:-}")"
  if [ -z "${fila:-}" ] || [ -z "${uri:-}" ] || [ -z "${modelo:-}" ] || [ -n "${extra:-}" ]; then
    echo "FALHOU ${fila:-?}: linha inválida (esperado fila;uri;modelo[;opcoes]): $linha"
    falhou=$((falhou + 1))
    continue
  fi
  # Opções: "nome=valor nome=valor", só letras, números e . _ , - (vão para lpadmin -o, sem shell)
  args_opcoes=()
  opcao_ruim=""
  for o in $opcoes; do
    if [[ "$o" =~ ^[A-Za-z0-9_-]+=[A-Za-z0-9._,-]+$ ]]; then args_opcoes+=(-o "$o"); else opcao_ruim="$o"; fi
  done
  if [ -n "$opcao_ruim" ]; then
    echo "FALHOU $fila: opção inválida: $opcao_ruim"
    falhou=$((falhou + 1))
    continue
  fi

  ERRO=""
  anterior=""
  if [ "$DRY" != "1" ]; then
    esperar_cups
    if ! uri_atual "$fila"; then
      echo "FALHOU $fila: não consegui consultar a fila no CUPS; nada foi alterado"
      falhou=$((falhou + 1))
      continue
    fi
    anterior="$ANTERIOR"
  fi
  # Modelo "raw" (driver original no PC): a fila não converte nada, só repassa (sem -m).
  args_modelo=(-m "$modelo")
  [ "$modelo" = "raw" ] && args_modelo=()
  if ! executar lpadmin -p "$fila" -E -v "$uri" "${args_modelo[@]}" -o printer-is-shared=true -o printer-error-policy=retry-job -o printer-op-policy=printsrv; then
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
  # Impressora colorida: colorido como padrão. O IPP Everywhere da Canon MF650C vem com cinza
  # (print-color-mode=monochrome) e tudo saía preto e branco. Falha aqui só avisa.
  if [ "$DRY" != "1" ] && [ "$modelo" != "raw" ] && grep -q '^\*ColorDevice: True' "$PPD_DIR/$fila.ppd" 2>/dev/null; then
    cor="-o print-color-mode-default=color"
    grep -Eq '^\*ColorModel RGB[/:]' "$PPD_DIR/$fila.ppd" 2>/dev/null && cor="$cor -o ColorModel=RGB"
    # shellcheck disable=SC2086
    executar lpadmin -p "$fila" $cor || echo "  $fila: aviso: não consegui pôr colorido como padrão: $ERRO"
  fi
  if [ "${#args_opcoes[@]}" -gt 0 ] && ! executar lpadmin -p "$fila" "${args_opcoes[@]}"; then
    echo "FALHOU $fila: lpadmin (opções $opcoes): $ERRO"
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
