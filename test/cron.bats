#!/usr/bin/env bats
# Wrapper del cron e notifica Telegram: confsync, curl e notify-send sono finti,
# HOME e' una dir temporanea. Nessun backup reale, nessun messaggio reale.

setup() {
  T="$(mktemp -d)"
  export HOME="$T/home"
  mkdir -p "$HOME/.config/confsync" "$T/app/scripts" "$T/bin"
  cp "$BATS_TEST_DIRNAME/../scripts/bekky-cron.sh" "$T/app/scripts/"
  cp -r "$BATS_TEST_DIRNAME/../lib" "$T/app/lib"
  echo "frase-finta" > "$HOME/.config/confsync/passphrase"
  chmod 600 "$HOME/.config/confsync/passphrase"
  LOG="$HOME/.config/confsync/last-run.log"

  # confsync finto: esito e durata decisi dal test
  cat > "$T/app/confsync" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  agent-config) exit 0 ;;
  backup)
    echo ">> backup finto"
    echo segreto > "$(mktemp -d)/chiaro"
    echo "$TMPDIR $(stat -c %a "$TMPDIR")" > "$STAGING_SEEN"
    sleep "${STUB_SLEEP:-0}"; exit "${STUB_BACKUP_RC:-0}" ;;
esac
STUB
  chmod +x "$T/app/confsync"

  # curl finto: registra argv e stdin a parte, risponde col codice scelto
  cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_ARGV"
cat >> "$CURL_STDIN"
printf '%s' "${CURL_CODE:-200}"
STUB
  printf '#!/usr/bin/env bash\necho "$*" >> "$NOTIFY_LOG"\n' > "$T/bin/notify"
  chmod +x "$T/bin/curl" "$T/bin/notify"
  export CURL_ARGV="$T/curl.argv" CURL_STDIN="$T/curl.stdin" NOTIFY_LOG="$T/notify.log"
  export CONFSYNC_CURL="$T/bin/curl" CONFSYNC_DESKTOP_NOTIFY="$T/bin/notify"

  TOKEN="123456:FAKE-token_ZZZ"
  printf 'TELEGRAM_BOT_TOKEN=%s\nTELEGRAM_CHAT_ID=-100999\n' "$TOKEN" > "$T/tg.env"
  printf 'export CONFSYNC_TELEGRAM_ENV="%s"\n' "$T/tg.env" > "$T/config"
  export CONFSYNC_CONFIG="$T/config"
  mkdir "$T/staging"
  export CONFSYNC_STAGING_BASE="$T/staging" STAGING_SEEN="$T/staging.seen"
  CRON="$T/app/scripts/bekky-cron.sh"
}

teardown() { rm -rf "$T"; }

@test "run riuscita: riga finale ok, status ok, nessuna notifica" {
  run bash "$CRON"
  [ "$status" -eq 0 ]
  tail -1 "$LOG" | grep -q '^== esito: ok'
  grep -q '^ok' "$HOME/.config/confsync/last-status"
  [ ! -e "$CURL_ARGV" ]
  [ ! -e "$NOTIFY_LOG" ]
}

@test "backup fallito: esito FALLITO nel log, storico, notifica desktop e Telegram" {
  run env STUB_BACKUP_RC=7 bash "$CRON"
  [ "$status" -eq 7 ]
  tail -1 "$LOG" | grep -q '^== esito: FALLITO rc=7'
  grep -q '^fail' "$HOME/.config/confsync/last-status"
  grep -q 'full	fail' "$HOME/.config/confsync/history.tsv"
  grep -q 'FALLITO' "$NOTIFY_LOG"
  grep -q 'chat_id=-100999' "$CURL_ARGV"
  grep -q 'exit code 7' "$CURL_ARGV"
}

@test "il token va a curl da stdin: mai in argv, nei log o nell'output" {
  run env STUB_BACKUP_RC=1 bash "$CRON"
  grep -q "$TOKEN" "$CURL_STDIN"
  ! grep -q "$TOKEN" "$CURL_ARGV"
  ! grep -q "$TOKEN" "$LOG"
  ! grep -q "$TOKEN" "$NOTIFY_LOG"
  [[ "$output" != *"$TOKEN"* ]]
}

@test "Telegram rifiuta (401): avviso senza token, il cron esce comunque col codice del backup" {
  run env STUB_BACKUP_RC=3 CURL_CODE=401 bash "$CRON"
  [ "$status" -eq 3 ]
  [[ "$output" == *"esito: 401"* ]]
  [[ "$output" != *"$TOKEN"* ]]
}

@test "senza CONFSYNC_TELEGRAM_ENV la notifica Telegram e' disattivata" {
  : > "$T/config"
  run env STUB_BACKUP_RC=1 bash "$CRON"
  [ "$status" -eq 1 ]
  [ ! -e "$CURL_ARGV" ]
  grep -q 'FALLITO' "$NOTIFY_LOG"
}

@test "file env Telegram non leggibile: avviso, nessun crash" {
  rm "$T/tg.env"
  run env STUB_BACKUP_RC=1 bash "$CRON"
  [ "$status" -eq 1 ]
  [[ "$output" == *"file env non leggibile"* ]]
}

@test "passphrase mancante: fallimento notificato e registrato" {
  rm "$HOME/.config/confsync/passphrase"
  run bash "$CRON"
  [ "$status" -eq 1 ]
  tail -1 "$LOG" | grep -q '^== esito: FALLITO'
  grep -q 'passphrase non leggibile' "$NOTIFY_LOG"
  grep -q 'chat_id' "$CURL_ARGV"
}

@test "log della run precedente senza esito: notifica 'interrotta' e copia in .prev" {
  printf '== confsync backup ==\n>> raccolgo dotfiles\n' > "$LOG"
  run bash "$CRON"
  [ "$status" -eq 0 ]
  grep -q 'interrotta' "$NOTIFY_LOG"
  grep -q 'raccolgo dotfiles' "$LOG.prev"
  tail -1 "$LOG" | grep -q '^== esito: ok'
}

@test "timeout del backup: exit 124 e notifica con la causa" {
  run env STUB_SLEEP=5 CONFSYNC_BACKUP_TIMEOUT=1 bash "$CRON"
  [ "$status" -eq 124 ]
  tail -1 "$LOG" | grep -q '^== esito: FALLITO rc=124'
  grep -q 'timeout' "$NOTIFY_LOG"
}

@test "run gia' in corso: non parte, lo dice, e non tocca il log" {
  echo "log in uso" > "$LOG"; echo "== esito: ok (x) ==" >> "$LOG"
  exec 8>"$HOME/.config/confsync/cron.lock"; flock -n 8
  run bash "$CRON"
  exec 8>&-
  [ "$status" -eq 1 ]
  grep -q 'NON avviato' "$NOTIFY_LOG"
  grep -q 'log in uso' "$LOG"
}

@test "staging: dir 700 nella base scelta, vuota dopo successo, errore e timeout" {
  run bash "$CRON"
  [ "$status" -eq 0 ]
  grep -Eq "^$T/staging/bekky-backup\.[^ ]+ 700$" "$STAGING_SEEN"
  [ -z "$(ls -A "$T/staging")" ]
  run env STUB_BACKUP_RC=5 bash "$CRON"
  [ "$status" -eq 5 ]
  [ -z "$(ls -A "$T/staging")" ]
  run env STUB_SLEEP=5 CONFSYNC_BACKUP_TIMEOUT=1 bash "$CRON"
  [ "$status" -eq 124 ]
  [ -z "$(ls -A "$T/staging")" ]
}

@test "staging: toglie i residui di una run uccisa, non le dir altrui" {
  mkdir "$T/staging/bekky-backup.vecchio" "$T/staging/altro"
  run bash "$CRON"
  [ "$status" -eq 0 ]
  [ "$(ls -A "$T/staging")" = altro ]
}

@test "staging: base inesistente -> fallimento notificato, backup non lanciato" {
  run env CONFSYNC_STAGING_BASE="$T/manca" bash "$CRON"
  [ "$status" -eq 1 ]
  grep -q 'dir di lavoro non creabile' "$NOTIFY_LOG"
  [ ! -e "$STAGING_SEEN" ]
}
