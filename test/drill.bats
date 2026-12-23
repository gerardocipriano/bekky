#!/usr/bin/env bats
# Prova di ripristino su dati finti: bucket su filesystem, HOME temporanea.
# Mai bucket, passphrase o repo reali.
load helper

# Il backup finto si fa una volta per file (la cifratura e' lenta); ogni test
# lavora su una copia del bucket, cosi' i test che lo rovinano non si influenzano.
setup_file() {
  setup_confsync
  B="$BATS_FILE_TMPDIR"
  mkdir -p "$B/bucket" "$B/bin"
  make_fs_gsutil "$B/bin" "$B/bucket"
  FH="$B/home"; mkdir -p "$FH/.ssh" "$FH/code/acme"
  echo "alias x=y"  > "$FH/.zshrc"
  echo "SEGRETO-FINTO-123" > "$FH/.ssh/id_rsa"
  # repo con remote e commit non pushato (bundle incrementale)
  R1="$FH/code/acme/con-remote"; mkdir -p "$R1"
  git -C "$R1" init -q -b main
  git -C "$R1" config user.email t@example.com; git -C "$R1" config user.name t
  git init -q --bare "$B/origin.git"; git -C "$R1" remote add origin "$B/origin.git"
  echo a > "$R1/a.txt"; git -C "$R1" add .; git -C "$R1" commit -qm uno; git -C "$R1" push -q origin main
  echo b >> "$R1/a.txt"; git -C "$R1" commit -qam due
  # repo senza remote (bundle completo)
  R2="$FH/code/acme/senza-remote"; mkdir -p "$R2"
  git -C "$R2" init -q -b main
  git -C "$R2" config user.email t@example.com; git -C "$R2" config user.name t
  echo c > "$R2/c.txt"; git -C "$R2" add .; git -C "$R2" commit -qm tre
  env HOME="$FH" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$B/bin:$PATH" bash "$CONFSYNC" backup >/dev/null 2>&1
}

setup() {
  setup_confsync
  B="$BATS_FILE_TMPDIR"; FH="$B/home"
  T="$(mktemp -d)"
  export FAKE_BUCKET_DIR="$T/bucket"; cp -a "$B/bucket" "$FAKE_BUCKET_DIR"
  mkdir -p "$T/bin" "$T/tmp"; make_fs_gsutil "$T/bin" "$FAKE_BUCKET_DIR"
  DRILL="$BATS_TEST_DIRNAME/../scripts/restore-drill.sh"
}

teardown() { rm -rf "$T"; }

drill() {
  env HOME="$FH" TMPDIR="$T/tmp" CONFSYNC_PASSPHRASE="${PASS:-tp}" CONFSYNC_BUCKET=gs://testbucket \
      PATH="$T/bin:$PATH" DRILL_MIN_DOTFILES=1 "$@" bash "$DRILL"
}

@test "drill: backup valido -> ok, conteggi e bundle verificati" {
  run drill
  [ "$status" -eq 0 ]
  [[ "$output" == *"== drill: ok"* ]]
  [[ "$output" == *"repo nel manifest: 2, bundle: 2"* ]]
  [[ "$output" == *"completi: 1, incrementali: 1"* ]]
}

@test "drill: non stampa contenuti ne' nomi dei file" {
  run drill
  [[ "$output" != *"SEGRETO-FINTO"* ]]
  [[ "$output" != *"id_rsa"* ]]
  [[ "$output" != *"con-remote"* ]]
}

@test "drill: i dati in chiaro spariscono all'uscita, anche se fallisce" {
  run drill
  [ -z "$(ls -A "$T/tmp")" ]
  PASS=sbagliata run drill
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$T/tmp")" ]
}

@test "drill: rimuove i residui vecchi di una run uccisa, non quelli recenti" {
  mkdir -p "$T/tmp/bekky-drill.vecchio" "$T/tmp/bekky-drill.recente"
  touch -d '1 day ago' "$T/tmp/bekky-drill.vecchio"
  run drill
  [ "$status" -eq 0 ]
  [ ! -e "$T/tmp/bekky-drill.vecchio" ]
  [ -d "$T/tmp/bekky-drill.recente" ]
}

@test "drill: la HOME resta identica (nessuna scrittura)" {
  before="$(cd "$FH" && find . -printf '%p %s %T@\n' | sort)"
  run drill
  [ "$status" -eq 0 ]
  after="$(cd "$FH" && find . -printf '%p %s %T@\n' | sort)"
  [ "$before" = "$after" ]
}

@test "drill: la dir di lavoro e' 700 e rifiuta una dir dentro la HOME" {
  run env HOME="$FH" TMPDIR="$FH/.cache" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$T/bin:$PATH" DRILL_MIN_DOTFILES=1 bash -c 'mkdir -p "$TMPDIR"; exec bash "$0"' "$DRILL"
  [ "$status" -eq 1 ]
  [[ "$output" == *"dentro la HOME"* ]]
}

@test "drill: nessuna scrittura sul bucket" {
  : > "$FAKE_BUCKET_DIR/.snap"; before="$(cd "$FAKE_BUCKET_DIR" && find . -type f -printf '%p %s\n' | sort)"
  run drill
  after="$(cd "$FAKE_BUCKET_DIR" && find . -type f -printf '%p %s\n' | sort)"
  [ "$before" = "$after" ]
}

@test "drill: passphrase sbagliata -> fallisce" {
  PASS=sbagliata run drill
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRILL FALLITO"* ]]
}

@test "drill: senza passphrase non chiede nulla e fallisce" {
  run env -u CONFSYNC_PASSPHRASE HOME="$FH" TMPDIR="$T/tmp" CONFSYNC_BUCKET=gs://testbucket \
      PATH="$T/bin:$PATH" bash "$DRILL" < /dev/null
  [ "$status" -eq 1 ]
  [[ "$output" == *"passphrase non disponibile"* ]]
}

@test "drill: archivio corrotto nel bucket -> checksum non valido" {
  f="$(find "$FAKE_BUCKET_DIR" -name repo-bundles.tar.enc | head -1)"
  printf 'x' >> "$f"
  run drill
  [ "$status" -eq 1 ]
  [[ "$output" == *"checksum non valido"* ]]
}

@test "drill: soglia minima non raggiunta -> fallisce" {
  run drill DRILL_MIN_DOTFILES=9999
  [ "$status" -eq 1 ]
  [[ "$output" == *"dotfiles:"* ]]
}

@test "drill: ultimo backup troppo vecchio -> fallisce" {
  host="$(hostname)"
  d="$(find "$FAKE_BUCKET_DIR/$host" -mindepth 1 -maxdepth 1 -type d | head -1)"
  mv "$d" "$FAKE_BUCKET_DIR/$host/20200101T000000Z"
  printf '20200101T000000Z' > "$FAKE_BUCKET_DIR/$host/latest"
  run drill
  [ "$status" -eq 1 ]
  [[ "$output" == *"giorni"* ]]
}

@test "drill: un bundle corrotto nel campione -> fallisce" {
  work="$T/w"; mkdir -p "$work"
  env CONFSYNC_PASSPHRASE=tp bash -c 'source "$0" --source-only; decrypt_unpack "$1" "$2"' \
    "$CONFSYNC" "$(find "$FAKE_BUCKET_DIR" -name repo-bundles.tar.enc | head -1)" "$work/b"
  find "$work/b" -name repo.bundle | while read -r b; do echo garbage > "$b"; done
  # ricifra l'archivio e riallinea il manifest, cosi' l'unico difetto e' il bundle
  dir="$(dirname "$(find "$FAKE_BUCKET_DIR" -name repo-bundles.tar.enc | head -1)")"
  env CONFSYNC_PASSPHRASE=tp bash -c 'source "$0" --source-only; pack_encrypt "$1" "$2" .' \
    "$CONFSYNC" "$work/b" "$dir/repo-bundles.tar.enc"
  sha="$(sha256sum "$dir/repo-bundles.tar.enc" | awk '{print $1}')"
  sed -i "s/^[0-9a-f]*  repo-bundles.tar.enc/$sha  repo-bundles.tar.enc/" "$dir/MANIFEST.txt"
  run drill DRILL_SAMPLE=10
  [ "$status" -eq 1 ]
  [[ "$output" == *"git bundle verify fallito"* ]]
}

fake_telegram() {
  printf '#!/usr/bin/env bash\ncat >> "$CURL_STDIN"; printf "%%s\\n" "$*" >> "$CURL_ARGV"; printf 200\n' > "$T/bin/curl"
  chmod +x "$T/bin/curl"
  printf 'TELEGRAM_BOT_TOKEN=999:FAKE_tok\nTELEGRAM_CHAT_ID=1\n' > "$T/tg.env"
  export CURL_STDIN="$T/in" CURL_ARGV="$T/argv"
}

@test "drill: checksum errato e uscita imprevista mandano una sola notifica" {
  fake_telegram
  printf 'x' >> "$(find "$FAKE_BUCKET_DIR" -name repo-bundles.tar.enc | head -1)"
  run drill CONFSYNC_TELEGRAM_ENV="$T/tg.env" CONFSYNC_CURL="$T/bin/curl"
  [ "$status" -eq 1 ]
  [ "$(grep -c 'chat_id=' "$T/argv")" -eq 1 ]
  grep -q 'FALLITA: manifest' "$T/argv"
  rm "$T/argv"
  # bucket non configurato: esce con il die di confsync, non con fail
  run drill CONFSYNC_BUCKET= CONFSYNC_CONFIG=/dev/null CONFSYNC_TELEGRAM_ENV="$T/tg.env" CONFSYNC_CURL="$T/bin/curl"
  [ "$status" -ne 0 ]
  [ "$(grep -c 'chat_id=' "$T/argv")" -eq 1 ]
  grep -q 'INTERROTTA' "$T/argv"
}

@test "drill: al fallimento manda la notifica Telegram, senza token nell'output" {
  fake_telegram
  PASS=sbagliata run drill CONFSYNC_TELEGRAM_ENV="$T/tg.env" CONFSYNC_CURL="$T/bin/curl"
  [ "$status" -eq 1 ]
  grep -q 'FALLITA' "$T/argv"
  grep -q '999:FAKE_tok' "$T/in"
  ! grep -q '999:FAKE_tok' "$T/argv"
  [[ "$output" != *"999:FAKE_tok"* ]]
}
