# shellcheck shell=bash
# notify_telegram <testo>: messaggio Telegram opzionale. Attivo solo se
# CONFSYNC_TELEGRAM_ENV punta a un file env con TELEGRAM_BOT_TOKEN e
# TELEGRAM_CHAT_ID, letto a ogni chiamata. Non fallisce mai e non stampa il token.
notify_telegram() {
  local envf="${CONFSYNC_TELEGRAM_ENV:-}" text="${1:-}"
  [ -n "$envf" ] || return 0
  if [ ! -r "$envf" ]; then
    echo "notifica Telegram non inviata: file env non leggibile" >&2
    return 0
  fi
  # Subshell: il file env non lascia variabili nell'ambiente del chiamante.
  (
    set +x
    TELEGRAM_BOT_TOKEN="" TELEGRAM_CHAT_ID=""
    set -a
    # shellcheck disable=SC1090
    . "$envf"
    set +a
    token="${TELEGRAM_BOT_TOKEN:-}"; chat="${TELEGRAM_CHAT_ID:-}"
    if [ -z "$token" ] || [ -z "$chat" ]; then
      echo "notifica Telegram non inviata: token o chat id mancanti nel file env" >&2
      exit 0
    fi
    case "$token$chat" in
      *[!A-Za-z0-9:_@-]*) echo "notifica Telegram non inviata: formato token o chat id non valido" >&2; exit 0 ;;
    esac
    # Il token passa a curl da stdin (-K -): sulla riga di comando finirebbe in ps.
    # Lo stderr di curl e' scartato perche' puo' citare l'URL.
    code="$(printf 'url = "%s/bot%s/sendMessage"\n' "${CONFSYNC_TELEGRAM_API:-https://api.telegram.org}" "$token" \
      | "${CONFSYNC_CURL:-curl}" -sS -m 20 -o /dev/null -w '%{http_code}' -K - \
          --data-urlencode "chat_id=$chat" --data-urlencode "text=${text:0:1000}" 2>/dev/null)" || code="errore"
    [ "$code" = 200 ] || echo "notifica Telegram non inviata (esito: ${code:-nessuno})" >&2
    exit 0
  )
  return 0
}
