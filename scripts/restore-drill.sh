#!/usr/bin/env bash
# Prova di ripristino: scarica l'ultimo backup completo in una dir temporanea
# (700), lo decifra e controlla integrita' e contenuto minimo (solo conteggi).
# Non scrive nella HOME e non modifica il bucket; i dati in chiaro spariscono
# all'uscita. Passphrase: CONFSYNC_PASSPHRASE o il file della config, mai prompt.
# Env: DRILL_MIN_DOTFILES, DRILL_MIN_SECRETS, DRILL_MIN_REPOS, DRILL_SAMPLE,
# DRILL_MAX_AGE_DAYS, DRILL_TMPDIR, CONFSYNC_RESTORE_TS (backup specifico).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=confsync
. "$ROOT/confsync" --source-only
# shellcheck source=lib/notify.sh
. "$ROOT/lib/notify.sh"
export PATH="$PATH:$HOME/google-cloud-sdk/bin:$HOME/.local/bin:/snap/bin"

MIN_DOTFILES="${DRILL_MIN_DOTFILES:-20}"
MIN_SECRETS="${DRILL_MIN_SECRETS:-1}"
MIN_REPOS="${DRILL_MIN_REPOS:-1}"
SAMPLE="${DRILL_SAMPLE:-5}"
MAX_AGE_DAYS="${DRILL_MAX_AGE_DAYS:-10}"

work=""
notified=0
# Anche un'uscita non prevista (set -e, die di confsync, segnale) va notificata.
cleanup() {
  local rc=$?
  [ -z "$work" ] || rm -rf "$work"
  if [ "$rc" -ne 0 ] && [ "$notified" -eq 0 ]; then
    notify_telegram "Bekky: prova di ripristino INTERROTTA: exit $rc ($(hostname))"
  fi
}
trap cleanup EXIT
trap 'exit 143' TERM INT HUP

# Chi fallisce qui notifica (se configurato) prima di uscire con exit 1.
fail() {
  printf 'DRILL FALLITO: %s\n' "$*" >&2
  notified=1
  notify_telegram "Bekky: prova di ripristino FALLITA: $* ($(hostname))"
  exit 1
}
ok() { printf 'ok   %s\n' "$*"; }

# Conta i file regolari (non le directory) di una lista tar
count_files() { grep -vc '/$' "$1" || true; }

# --- dipendenze e passphrase (niente prompt: da cron non c'e' un TTY) --------
require_deps
require_bucket
if [ -z "${CONFSYNC_PASSPHRASE:-}" ]; then
  pf="${CONFSYNC_PASSPHRASE_FILE:-$HOME/.config/confsync/passphrase}"
  [ -r "$pf" ] || fail "passphrase non disponibile (nessuna CONFSYNC_PASSPHRASE e file non leggibile)"
  CONFSYNC_PASSPHRASE="$(cat "$pf")"
fi
[ -n "$CONFSYNC_PASSPHRASE" ] || fail "passphrase vuota"
export CONFSYNC_PASSPHRASE

# --- dir di lavoro: 700, fuori dalla HOME -------------------------------------
base="${DRILL_TMPDIR:-${TMPDIR:-/tmp}}"
# Un kill -9 o uno spegnimento salta il trap: i residui di run vecchie vanno via
# qui (3 ore: oltre il limite dato al drill nella riga di cron).
find "$base" -maxdepth 1 -type d -name 'bekky-drill.*' -user "$(id -u)" -mmin +180 \
  -exec rm -rf -- {} + 2>/dev/null || true
work="$(umask 077; mktemp -d "$base/bekky-drill.XXXXXX")" || fail "dir temporanea non creabile"
chmod 700 "$work"
real_work="$(cd "$work" && pwd -P)"; real_home="$(cd "$HOME" && pwd -P)"
case "$real_work/" in "$real_home"/*) fail "la dir temporanea e' dentro la HOME: usa DRILL_TMPDIR" ;; esac

# --- download dell'ultimo backup (sola lettura sul bucket) ---------------------
ts="${CONFSYNC_RESTORE_TS:-}"
[ -n "$ts" ] || ts="$(GSUTIL cat "$BUCKET/$HOSTNAME_TAG/latest" 2>/dev/null || true)"
[ -n "$ts" ] || fail "nessun backup trovato nel bucket"
# Il download sta tutto su disco (/tmp puo' essere tmpfs): meglio saperlo prima
remote="$(GSUTIL du -s "$BUCKET/$HOSTNAME_TAG/$ts/" 2>/dev/null | awk 'NR==1{print $1}' || true)"
avail="$(df -PB1 "$work" | awk 'NR==2{print $4}')"
if [[ "$remote" =~ ^[0-9]+$ ]] && [ "$avail" -lt $((remote + remote / 10 + 209715200)) ]; then
  fail "spazio insufficiente in $base: servono $((remote / 1048576)) MiB piu' margine, liberi $((avail / 1048576)) (usa DRILL_TMPDIR)"
fi
log "scarico il backup $ts"
CONFSYNC_RESTORE_TS="$ts" gcs_fetch_latest "$work/dl" >/dev/null || fail "download del backup non riuscito"
dl="$work/dl"
size="$(du -sb "$dl" | awk '{print $1}')"
ok "backup $ts scaricato ($size byte)"

# Un cron fermo da settimane lascia un "latest" vecchio ma integro: va segnalato
epoch="$(date -u -d "${ts:0:4}-${ts:4:2}-${ts:6:2} ${ts:9:2}:${ts:11:2}:${ts:13:2}" +%s 2>/dev/null || echo 0)"
age_days=$(( ($(date -u +%s) - epoch) / 86400 ))
[ "$epoch" -gt 0 ] || fail "timestamp del backup non interpretabile: $ts"
[ "$age_days" -le "$MAX_AGE_DAYS" ] || fail "l'ultimo backup ha $age_days giorni (limite $MAX_AGE_DAYS)"
ok "eta' del backup: $age_days giorni"

# --- integrita' dei file cifrati ------------------------------------------------
( verify_manifest "$dl" ) || fail "manifest: file mancante o checksum non valido"
ok "checksum del manifest"
[ -s "$dl/BUNDLE.sha" ] || fail "BUNDLE.sha assente o vuoto"

# --- decifratura in streaming: conteggi senza scrivere il chiaro --------------
for a in dotfiles secrets repo-localfiles inventory; do
  [ -f "$dl/$a.tar.enc" ] || fail "archivio mancante: $a.tar.enc"
  decrypt_list "$dl/$a.tar.enc" > "$work/$a.list" || fail "$a.tar.enc non si decifra o e' corrotto"
done
n_dot="$(count_files "$work/dotfiles.list")"
n_sec="$(count_files "$work/secrets.list")"
n_loc="$(count_files "$work/repo-localfiles.list")"
n_inv="$(count_files "$work/inventory.list")"
[ "$n_dot" -ge "$MIN_DOTFILES" ] || fail "dotfiles: $n_dot file (minimo $MIN_DOTFILES)"
[ "$n_sec" -ge "$MIN_SECRETS" ] || fail "secrets: $n_sec file (minimo $MIN_SECRETS)"
[ "$n_inv" -ge 1 ] || fail "inventario vuoto"
found=0
for e in "${INCLUDE_DOTFILES[@]}"; do
  if grep -qE "^(\./)?${e//./\\.}(/|$)" "$work/dotfiles.list"; then found=$((found + 1)); fi
done
[ "$found" -ge 1 ] || fail "nessuna voce di INCLUDE_DOTFILES presente nei dotfiles"
ok "dotfiles: $n_dot file, secrets: $n_sec, file locali di repo: $n_loc, inventario: $n_inv"

# --- repo: manifest e bundle ----------------------------------------------------
[ -s "$dl/repos.manifest.json" ] || fail "repos.manifest.json assente o vuoto"
n_repos="$(grep -o '"path":"' "$dl/repos.manifest.json" | wc -l)"
n_expect="$(grep -o '"bundle":"1"' "$dl/repos.manifest.json" | wc -l)"
[ "$n_repos" -ge "$MIN_REPOS" ] || fail "repo nel manifest: $n_repos (minimo $MIN_REPOS)"
bund="$work/bundles"
if [ -f "$dl/repo-bundles.tar.enc" ]; then
  decrypt_unpack "$dl/repo-bundles.tar.enc" "$bund" || fail "repo-bundles.tar.enc non si decifra"
else
  mkdir -p "$bund"
fi
mapfile -t bundles < <(find "$bund" -name repo.bundle -type f)
n_bund="${#bundles[@]}"
if [ "$n_expect" -gt 0 ] && [ "$n_bund" -eq 0 ]; then fail "il manifest prevede $n_expect bundle, nell'archivio ce ne sono 0"; fi
[ "$n_bund" -ge "$n_expect" ] || printf 'warn bundle nell archivio: %s, previsti dal manifest: %s\n' "$n_bund" "$n_expect"
ok "repo nel manifest: $n_repos, bundle: $n_bund"

# Verifica a campione in una repo vuota. Un bundle incrementale (solo cio che
# manca al remote) non ha i prerequisiti qui: l'intestazione valida basta.
if [ "$n_bund" -gt 0 ]; then
  scratch="$work/scratch"; git init -q "$scratch"
  checked=0; full=0; incr=0
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    if out="$(LC_ALL=C git -C "$scratch" bundle verify "$b" 2>&1)"; then
      full=$((full + 1))
    elif grep -qi 'prerequisite' <<<"$out" && LC_ALL=C git bundle list-heads "$b" >/dev/null 2>&1; then
      incr=$((incr + 1))
    else
      fail "git bundle verify fallito su un bundle del campione"
    fi
    checked=$((checked + 1))
  done < <(printf '%s\n' "${bundles[@]}" | shuf -n "$SAMPLE")
  ok "bundle verificati: $checked (completi: $full, incrementali: $incr)"
fi

printf '== drill: ok (backup %s) ==\n' "$ts"
