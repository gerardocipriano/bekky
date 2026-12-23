#!/usr/bin/env bash
# Wrapper per il backup automatico (cron settimanale) di bekky/confsync.
# Legge la passphrase da file 0600, esegue il backup e scrive sempre una riga
# finale "== esito: ..." in last-run.log. Su fallimento notifica desktop e,
# se CONFSYNC_TELEGRAM_ENV e' in config, Telegram. Non-interattivo.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONF_DIR="$HOME/.config/confsync"
PASS_FILE="$CONF_DIR/passphrase"
LOG="$CONF_DIR/last-run.log"
STATUS_FILE="$CONF_DIR/last-status"
# shellcheck disable=SC1091
. "$DIR/lib/history.sh"
# shellcheck disable=SC1091
. "$DIR/lib/notify.sh"
# La config definisce CONFSYNC_TELEGRAM_ENV, CONFSYNC_BACKUP_TIMEOUT e CONFSYNC_STAGING_BASE.
# shellcheck disable=SC1090
[ -f "${CONFSYNC_CONFIG:-$CONF_DIR/config}" ] && . "${CONFSYNC_CONFIG:-$CONF_DIR/config}"

# Ambiente per uso da cron (PATH ridotto). L'SDK sta in $HOME se installato da
# tarball, in /usr/bin se dal pacchetto della distro: teniamo entrambi.
export PATH="$HOME/google-cloud-sdk/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:/snap/bin"
export CLOUDSDK_CONFIG="$HOME/.config/gcloud"

notify_fail() {
  local msg="$1" title="${2:-Bekky: backup FALLITO}"
  # Aggancia la sessione grafica dell'utente (necessario da cron)
  export DISPLAY="${DISPLAY:-:0}"
  export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=/run/user/$(id -u)/bus}"
  "${CONFSYNC_DESKTOP_NOTIFY:-notify-send}" -u critical "$title" "$msg (log: $LOG)" 2>/dev/null || true
  notify_telegram "$title: $msg ($(hostname))"
}

mkdir -p "$CONF_DIR"

# Una sola run alla volta: due run in parallelo si sovrascrivono il log.
exec 9>"$CONF_DIR/cron.lock"
if ! flock -n 9; then
  notify_fail "un'altra run e' ancora in corso" "Bekky: backup NON avviato"
  exit 1
fi

# Un log senza riga finale e' una run morta a meta' (kill, spegnimento, sospensione).
if [ -s "$LOG" ] && ! grep -q '^== esito: ' "$LOG"; then
  notify_fail "la run precedente non ha scritto un esito: interrotta" "Bekky: run precedente interrotta"
fi
# Il log della run precedente resta leggibile: la prima causa di un fallimento
# non va persa alla run successiva.
[ -s "$LOG" ] && cp -f "$LOG" "$LOG.prev"

: >"$LOG"
EXIT_RC=1
staging=""
# shellcheck disable=SC2329  # invocata via trap EXIT
finish() {
  [ -z "$staging" ] || rm -rf -- "$staging"
  if [ "$EXIT_RC" -eq 0 ]; then
    printf '== esito: ok (%s) ==\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$LOG"
    printf 'ok\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$STATUS_FILE"
  else
    printf '== esito: FALLITO rc=%s (%s) ==\n' "$EXIT_RC" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$LOG"
    printf 'fail\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$STATUS_FILE"
  fi
}
trap finish EXIT
# Sul segnale: l'exit lancia il trap EXIT, che scrive l'esito.
trap 'EXIT_RC=143; exit 143' TERM INT HUP

if [ ! -r "$PASS_FILE" ]; then
  history_add full fail 0
  notify_fail "passphrase non leggibile in $PASS_FILE"
  exit 1
fi

CONFSYNC_PASSPHRASE="$(cat "$PASS_FILE")"
export CONFSYNC_PASSPHRASE

# Config agenti generale su git (awesome-agent-config): best effort, non deve
# mai far fallire o saltare il backup cifrato. Il timeout evita che un push
# appeso blocchi la run. Exit 1 = il gate segreti ha bloccato la pubblicazione.
echo "== agent-config --push ==" >>"$LOG"
timeout 300 "$DIR/confsync" agent-config --push >>"$LOG" 2>&1
ac_rc=$?
echo "== agent-config exit code: $ac_rc ==" >>"$LOG"
if [ "$ac_rc" -eq 1 ]; then
  notify_fail "agent-config NON pubblicata su git: gate segreti fallito" "Bekky: agent-config bloccata"
fi
echo "== confsync backup ==" >>"$LOG"

# Il backup prepara gigabyte di file, segreti in chiaro compresi: su /tmp in
# tmpfs finirebbero in RAM. I residui di una run uccisa si tolgono qui: il lock
# garantisce che nessun'altra run del cron li stia usando.
base="${CONFSYNC_STAGING_BASE:-/var/tmp}"
find "$base" -maxdepth 1 -type d -name 'bekky-backup.*' -user "$(id -u)" \
  -exec rm -rf -- {} + 2>/dev/null || true
if ! staging="$(umask 077; mktemp -d "$base/bekky-backup.XXXXXX" 2>>"$LOG")"; then
  history_add full fail 0
  notify_fail "dir di lavoro non creabile in $base"
  exit 1
fi

# Il timeout evita che una rete sospesa o un gsutil appeso tengano il lock per sempre.
TMPDIR="$staging" timeout "${CONFSYNC_BACKUP_TIMEOUT:-3h}" "$DIR/confsync" backup >>"$LOG" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then
  EXIT_RC=0
  exit 0
fi
EXIT_RC=$rc
history_add full fail 0
if [ "$rc" -eq 124 ]; then
  notify_fail "timeout dopo ${CONFSYNC_BACKUP_TIMEOUT:-3h}"
else
  notify_fail "exit code $rc"
fi
exit "$rc"
