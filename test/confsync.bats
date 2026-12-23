load helper

setup() { setup_confsync; }

@test "detect_distro riconosce arch da os-release" {
  run env CONFSYNC_OS_RELEASE=<(printf 'ID=arch\n') bash -c \
    'source "$0" --source-only; detect_distro' "$CONFSYNC"
  [ "$status" -eq 0 ]
  [ "$output" = "arch" ]
}

@test "require_deps fallisce con messaggio se manca openssl" {
  run env PATH="/usr/bin:/bin" CONFSYNC_FAKE_MISSING=openssl bash -c \
    'source "$0" --source-only; require_deps' "$CONFSYNC"
  [ "$status" -ne 0 ]
  [[ "$output" == *"openssl"* ]]
}

@test "pack_encrypt + decrypt_unpack round-trip preserva i file" {
  tmp="$(mktemp -d)"; src="$tmp/src"; dest="$tmp/dest"
  mkdir -p "$src/sub"; echo "ciao" > "$src/sub/file.txt"
  run env CONFSYNC_PASSPHRASE=testpass bash -c \
    'source "$0" --source-only; pack_encrypt "$1" "$2" sub' \
    "$CONFSYNC" "$src" "$tmp/out.tar.enc"
  [ "$status" -eq 0 ]; [ -f "$tmp/out.tar.enc" ]
  run grep -aq "ciao" "$tmp/out.tar.enc"; [ "$status" -ne 0 ]
  mkdir -p "$dest"
  run env CONFSYNC_PASSPHRASE=testpass bash -c \
    'source "$0" --source-only; decrypt_unpack "$1" "$2"' \
    "$CONFSYNC" "$tmp/out.tar.enc" "$dest"
  [ "$status" -eq 0 ]
  [ "$(cat "$dest/sub/file.txt")" = "ciao" ]
}

@test "decrypt con passphrase errata fallisce" {
  tmp="$(mktemp -d)"; mkdir -p "$tmp/src"; echo x > "$tmp/src/f"
  env CONFSYNC_PASSPHRASE=right bash -c \
    'source "$0" --source-only; pack_encrypt "$1" "$2" f' "$CONFSYNC" "$tmp/src" "$tmp/o.tar.enc"
  run env CONFSYNC_PASSPHRASE=wrong bash -c \
    'source "$0" --source-only; decrypt_unpack "$1" "$2"' "$CONFSYNC" "$tmp/o.tar.enc" "$tmp/d"
  [ "$status" -ne 0 ]
}

@test "collect_repos produce JSON con path e remote" {
  tmp="$(mktemp -d)"; r="$tmp/code/clientX/repo"
  mkdir -p "$r"; ( cd "$r"; git init -q; git remote add origin https://example.com/x.git )
  run bash -c 'source "$0" --source-only; REPO_SCAN_DIRS=("$1/code"); collect_repos "$2"' \
    "$CONFSYNC" "$tmp" "$tmp/repos.json"
  [ "$status" -eq 0 ]
  run grep -q "example.com/x.git" "$tmp/repos.json"; [ "$status" -eq 0 ]
  run grep -q "$r" "$tmp/repos.json"; [ "$status" -eq 0 ]
}

@test "is_secret_path riconosce .env e *.key" {
  run bash -c 'source "$0" --source-only; is_secret_path ".env"' "$CONFSYNC"; [ "$status" -eq 0 ]
  run bash -c 'source "$0" --source-only; is_secret_path "id_rsa.key"' "$CONFSYNC"; [ "$status" -eq 0 ]
  run bash -c 'source "$0" --source-only; is_secret_path "README.md"' "$CONFSYNC"; [ "$status" -ne 0 ]
}

@test "credenziali gcloud e gh: solo in secrets.tar.enc, mai in dotfiles.tar.enc" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"
  mkdir -p "$fakehome/.config/gcloud" "$fakehome/.config/gh"
  echo "alias x=y" > "$fakehome/.zshrc"
  echo '{"cred":"segreto"}' > "$fakehome/.config/gcloud/credentials.db"
  echo "oauth: segreto"     > "$fakehome/.config/gh/hosts.yml"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" CONFSYNC_WORKDIR_KEEP="$tmp/work" bash "$CONFSYNC" backup
  [ -f "$tmp/work/dotfiles.tar.enc" ]; [ -f "$tmp/work/secrets.tar.enc" ]
  for a in dotfiles secrets; do
    env CONFSYNC_PASSPHRASE=tp bash -c \
      'source "$0" --source-only; decrypt_unpack "$1" "$2"' \
      "$CONFSYNC" "$tmp/work/$a.tar.enc" "$tmp/ext-$a"
  done
  # i dotfiles non devono contenere credenziali...
  [ "$(cat "$tmp/ext-dotfiles/.zshrc")" = "alias x=y" ]
  [ ! -e "$tmp/ext-dotfiles/.config/gcloud/credentials.db" ]
  [ ! -e "$tmp/ext-dotfiles/.config/gh/hosts.yml" ]
  # ...ma l'archivio secrets cifrato sì
  [ "$(cat "$tmp/ext-secrets/.config/gcloud/credentials.db")" = '{"cred":"segreto"}' ]
  [ "$(cat "$tmp/ext-secrets/.config/gh/hosts.yml")" = "oauth: segreto" ]
}

@test "cmd_backup genera tutti gli artefatti e chiama upload" {
  tmp="$(mktemp -d)"; export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fake_gsutil "$fakebin"
  fakehome="$tmp/home"; mkdir -p "$fakehome/.ssh" "$fakehome/code/clientX/repo"
  echo "alias x=y" > "$fakehome/.zshrc"
  echo "PRIVATE"   > "$fakehome/.ssh/id_rsa"
  ( cd "$fakehome/code/clientX/repo"; git init -q; echo "ENV=1" > .env; echo "# ctx" > CLAUDE.md )
  run env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" CONFSYNC_WORKDIR_KEEP="$tmp/work" \
      bash "$CONFSYNC" backup
  [ "$status" -eq 0 ]
  [ -f "$tmp/work/dotfiles.tar.enc" ]
  [ -f "$tmp/work/secrets.tar.enc" ]
  [ -f "$tmp/work/repos.manifest.json" ]
  [ -f "$tmp/work/MANIFEST.txt" ]
  run grep -q "gsutil" "$FAKE_BUCKET_DIR/calls.log"; [ "$status" -eq 0 ]
}

@test "restore dotfiles ripristina i file in HOME" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome"
  echo "alias x=y" > "$fakehome/.zshrc"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket PATH="$fakebin:$PATH" bash "$CONFSYNC" backup
  newhome="$tmp/new"; mkdir -p "$newhome"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket PATH="$fakebin:$PATH" \
      bash "$CONFSYNC" restore --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$newhome/.zshrc")" = "alias x=y" ]
}

@test "backup registra la distro di origine e restore avverte se non coincide" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome"
  echo "alias x=y" > "$fakehome/.zshrc"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  srcosr="$tmp/os-release.src"; printf 'ID=arch\n' > "$srcosr"
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" CONFSYNC_OS_RELEASE="$srcosr" \
      CONFSYNC_WORKDIR_KEEP="$tmp/work" bash "$CONFSYNC" backup
  [ "$(cat "$tmp/work/packages.distro")" = "arch" ]
  # restore su una distro diversa da quella che ha prodotto il backup
  newhome="$tmp/new"; mkdir -p "$newhome"
  osr="$tmp/os-release"; printf 'ID=ubuntu\nID_LIKE=debian\n' > "$osr"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" CONFSYNC_OS_RELEASE="$osr" \
      bash "$CONFSYNC" restore --yes --packages
  [ "$status" -eq 0 ]
  [[ "$output" == *"ATTENZIONE"* ]]
}

@test "backup registra HOME di origine e restore avverte se cambia" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome"
  echo "alias x=y" > "$fakehome/.zshrc"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" CONFSYNC_WORKDIR_KEEP="$tmp/work" bash "$CONFSYNC" backup
  [ "$(cat "$tmp/work/origin.home")" = "$fakehome" ]
  newhome="$tmp/new"; mkdir -p "$newhome"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" restore --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"i path assoluti nelle config vanno riscritti"* ]]
  [ "$(cat "$newhome/.config/confsync/origin.home")" = "$fakehome" ]
}

@test "T2: commit/stash non pushati in bundle, file locali di repo routati correttamente" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  repo="$fakehome/code/acme/repo"; mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email t@example.com
  git -C "$repo" config user.name test
  git init -q --bare "$tmp/origin/repo.git"
  git -C "$repo" remote add origin "$tmp/origin/repo.git"
  printf 'terraform.tfvars\nnode_modules/\n' > "$repo/.gitignore"
  printf 'base\n'    > "$repo/readme.md"
  printf 'tracked\n' > "$repo/tracked.txt"
  git -C "$repo" add . && git -C "$repo" commit -qm init
  git -C "$repo" push -q origin main
  # commit locale non pushato
  printf 'nuovo\n' >> "$repo/readme.md"
  git -C "$repo" add readme.md && git -C "$repo" commit -qm unpushed
  # stash di un cambiamento tracciato
  printf 'mod\n' > "$repo/tracked.txt"
  git -C "$repo" add tracked.txt && git -C "$repo" stash push -qm "stash tracked"
  # file tracciato nuovamente modificato
  printf 'modv2\n' > "$repo/tracked.txt"
  # file ignorati: un .tfvars (segreto) e uno dentro node_modules/ (junk)
  printf 'secret=1\n' > "$repo/terraform.tfvars"
  mkdir -p "$repo/node_modules"; printf 'dep\n' > "$repo/node_modules/dep.js"

  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" CONFSYNC_WORKDIR_KEEP="$tmp/work" \
      bash "$CONFSYNC" backup

  [ -f "$tmp/work/repo-bundles.tar.enc" ]
  [ -f "$tmp/work/repo-localfiles.tar.enc" ]
  headsha="$(git -C "$repo" rev-parse HEAD)"
  for a in repo-bundles repo-localfiles secrets; do
    env CONFSYNC_PASSPHRASE=tp bash -c \
      'source "$0" --source-only; decrypt_unpack "$1" "$2"' \
      "$CONFSYNC" "$tmp/work/$a.tar.enc" "$tmp/ext-$a"
  done
  # il bundle porta il branch locale (commit non pushato) e lo stash
  run git bundle list-heads "$tmp/ext-repo-bundles/code/acme/repo/repo.bundle"
  [ "$status" -eq 0 ]
  grep -q 'refs/heads/main'    <<<"$output"
  grep -q 'refs/bekky/stash/0' <<<"$output"
  grep -q "$headsha"           <<<"$output"
  # file tracciato modificato -> repo-localfiles
  [ "$(cat "$tmp/ext-repo-localfiles/code/acme/repo/tracked.txt")" = "modv2" ]
  # ignorato segreto -> secrets, ignorato in node_modules -> da nessuna parte
  [ "$(cat "$tmp/ext-secrets/code/acme/repo/terraform.tfvars")" = "secret=1" ]
  [ ! -e "$tmp/ext-repo-localfiles/code/acme/repo/node_modules" ]
  [ ! -e "$tmp/ext-secrets/code/acme/repo/node_modules" ]
  # i ref temporanei dei bundle NON restano nella repo sorgente
  [ -z "$(git -C "$repo" for-each-ref refs/bekky)" ]
}

@test "T2: file fuori da ogni repo (note/script sparsi) finiscono in repo-localfiles" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  # senza git: CLAUDE.md in una dir cliente e una cartella di script
  mkdir -p "$fakehome/code/clienteX"
  printf 'contest\n' > "$fakehome/code/clienteX/CLAUDE.md"
  mkdir -p "$fakehome/code/scripts"
  printf 'echo hi\n' > "$fakehome/code/scripts/helper.sh"

  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" CONFSYNC_WORKDIR_KEEP="$tmp/work" \
      bash "$CONFSYNC" backup

  [ -f "$tmp/work/repo-localfiles.tar.enc" ]
  env CONFSYNC_PASSPHRASE=tp bash -c \
    'source "$0" --source-only; decrypt_unpack "$1" "$2"' \
    "$CONFSYNC" "$tmp/work/repo-localfiles.tar.enc" "$tmp/ext"
  [ "$(cat "$tmp/ext/code/clienteX/CLAUDE.md")" = "contest" ]
  [ "$(cat "$tmp/ext/code/scripts/helper.sh")" = "echo hi" ]
}

# /etc finto: l'inventario non deve mai guardare il sistema vero
setup_fake_etc() {
  local root="$1"
  mkdir -p "$root/etc/systemd/system" "$root/etc/sudoers.d"
  printf 'ID=fakelinux\n' > "$root/etc/os-release"
  printf '127.0.0.1 localhost\n' > "$root/etc/hosts"
  printf '[Service]\nExecStart=/x\n' > "$root/etc/systemd/system/mia.service"
  printf 'Defaults\ttimestamp_timeout=30\n' > "$root/etc/sudoers.d/mio"
  # symlink: mai copiato, non e' un file
  ln -s /etc/hosts "$root/etc/systemd/system/link.service"
}

@test "T3: inventario col /etc finto dentro inventory.tar.enc, ripristinato sempre" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome"
  echo "alias x=y" > "$fakehome/.zshrc"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  setup_fake_etc "$tmp/etcroot"

  # PATH ridotto: l'inventario non deve dipendere dai tool della macchina
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:/usr/bin:/bin" CONFSYNC_ETC_ROOT="$tmp/etcroot" \
      CONFSYNC_WORKDIR_KEEP="$tmp/work" bash "$CONFSYNC" backup

  [ -f "$tmp/work/inventory.tar.enc" ]
  run grep -q "inventory.tar.enc" "$tmp/work/MANIFEST.txt"; [ "$status" -eq 0 ]
  env CONFSYNC_PASSPHRASE=tp bash -c \
    'source "$0" --source-only; decrypt_unpack "$1" "$2"' \
    "$CONFSYNC" "$tmp/work/inventory.tar.enc" "$tmp/ext-inv"

  # /etc finto, path mantenuto (/etc/hosts -> system/etc/etc/hosts)
  [ "$(cat "$tmp/ext-inv/system/etc/etc/hosts")" = "127.0.0.1 localhost" ]
  [ -f "$tmp/ext-inv/system/etc/etc/systemd/system/mia.service" ]
  [ -f "$tmp/ext-inv/system/etc/etc/sudoers.d/mio" ]
  # i symlink non vengono copiati
  [ ! -e "$tmp/ext-inv/system/etc/etc/systemd/system/link.service" ]
  # il resto dell'inventario e' documentato
  [ -f "$tmp/ext-inv/README.txt" ]
  run grep -q "system/etc/etc/hosts" "$tmp/ext-inv/README.txt"; [ "$status" -eq 0 ]
  [ "$(cat "$tmp/ext-inv/system/os-release")" = "ID=fakelinux" ]
  # la shell di login arriva dal campo giusto di passwd
  [ -n "$(cat "$tmp/ext-inv/system/shell.txt")" ]

  # restore --yes: l'inventario esce senza flag, in ~/.config/confsync/inventory
  newhome="$tmp/new"; mkdir -p "$newhome/.config/confsync/inventory"
  printf 'vecchio\n' > "$newhome/.config/confsync/inventory/vecchio.txt"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:/usr/bin:/bin" bash "$CONFSYNC" restore --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"inventario"* ]]
  [ -f "$newhome/.config/confsync/inventory/README.txt" ]
  [ "$(cat "$newhome/.config/confsync/inventory/system/etc/etc/hosts")" = "127.0.0.1 localhost" ]
  # il contenuto precedente e' sostituito, non accodato
  [ ! -e "$newhome/.config/confsync/inventory/vecchio.txt" ]
}

@test "T3: restore --repos estrae i bundle dove serve a ripristinare le repo" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  # repo senza remote: tutto da mettere nel bundle
  repo="$fakehome/code/acme/repo"; mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email t@example.com
  git -C "$repo" config user.name test
  printf 'x\n' > "$repo/f.txt"
  git -C "$repo" add f.txt && git -C "$repo" commit -qm init
  headsha="$(git -C "$repo" rev-parse HEAD)"

  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" backup

  newhome="$tmp/new"; mkdir -p "$newhome"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" restore --yes --repos
  [ "$status" -eq 0 ]
  local b="$newhome/.config/confsync/bundles/code/acme/repo/repo.bundle"
  [ -f "$b" ]
  run git bundle list-heads "$b"
  [ "$status" -eq 0 ]
  grep -q "$headsha" <<<"$output"
}

@test "T3: in /etc nell'inventario ci sono solo i file non posseduti da un pacchetto" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome"
  etcroot="$tmp/etcroot"; mkdir -p "$etcroot/etc/sudoers.d"
  printf 'ID=debian\n' > "$etcroot/etc/os-release"
  printf 'del pacchetto\n' > "$etcroot/etc/sudoers.d/dpkg.conf"
  printf 'mio\n'          > "$etcroot/etc/sudoers.d/mio.conf"
  # dpkg finto: dice di possedere solo dpkg.conf
  fakebin="$tmp/bin"; mkdir -p "$fakebin"
  cat > "$fakebin/dpkg" <<'EOF'
#!/usr/bin/env bash
[ "$1" = "-S" ] && case "$2" in */sudoers.d/dpkg.conf) exit 0 ;; esac
exit 1
EOF
  chmod +x "$fakebin/dpkg"

  run env HOME="$fakehome" CONFSYNC_ETC_ROOT="$etcroot" PATH="$fakebin:/usr/bin:/bin" \
      bash -c 'source "$0" --source-only; collect_inventory "$1"' "$CONFSYNC" "$tmp/inv"
  [ "$status" -eq 0 ]
  [ -f "$tmp/inv/system/etc/etc/sudoers.d/mio.conf" ]
  [ ! -e "$tmp/inv/system/etc/etc/sudoers.d/dpkg.conf" ]
  # su una distro non riconosciuta la ownership non e' verificabile: copia tutto
  run env HOME="$fakehome" CONFSYNC_ETC_ROOT="$etcroot" CONFSYNC_OS_RELEASE=/dev/null \
      PATH="$fakebin:/usr/bin:/bin" \
      bash -c 'source "$0" --source-only; collect_inventory "$1"' "$CONFSYNC" "$tmp/inv2"
  [ "$status" -eq 0 ]
  [ -f "$tmp/inv2/system/etc/etc/sudoers.d/mio.conf" ]
  [ -f "$tmp/inv2/system/etc/etc/sudoers.d/dpkg.conf" ]
}

@test "T3: output dell'inventario deterministico (dedup) e ordinato" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome/.nvm/versions/node"
  setup_fake_etc "$tmp/etcroot"
  for d in "$fakehome/.nvm/versions/node/v20" "$fakehome/.nvm/versions/node/v22"; do mkdir -p "$d"; done
  mkdir -p "$fakehome/go/bin"; printf 'k9s\n' > "$fakehome/go/bin/k9s"
  collect_twice() {
    env HOME="$fakehome" CONFSYNC_ETC_ROOT="$tmp/etcroot" PATH="/usr/bin:/bin" \
        bash -c 'source "$0" --source-only; collect_inventory "$1"' "$CONFSYNC" "$1"
  }
  collect_twice "$tmp/inv1"
  collect_twice "$tmp/inv2"
  # stesso contenuto, stesso sha: altrimenti il dedup scarta i backup con modifiche vere
  run bash -c 'cd "$1" && find . -type f | sort | xargs sha256sum' _ "$tmp/inv1"
  sha1="$output"
  run bash -c 'cd "$1" && find . -type f | sort | xargs sha256sum' _ "$tmp/inv2"
  [ "$output" = "$sha1" ]
  [ -f "$tmp/inv1/dev/nvm-versions.txt" ]
  # le versioni nvm sono ordinate, non nell'ordine di ls
  [ "$(cat "$tmp/inv1/dev/nvm-versions.txt")" = "$(printf 'v20\nv22')" ]
}

# Repo di prova con remote bare locale, commit non pushato, stash e un file
# tracciato modificato: il caso completo del T4.
setup_repo_sporca() {
  local home="$1" origin="$2"
  local repo="$home/code/acme/repo"; mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email t@example.com
  git -C "$repo" config user.name test
  git init -q --bare "$origin/repo.git"
  git -C "$repo" remote add origin "$origin/repo.git"
  printf 'base\n'    > "$repo/readme.md"
  printf 'tracked\n' > "$repo/tracked.txt"
  git -C "$repo" add readme.md tracked.txt
  git -C "$repo" commit -qm init
  git -C "$repo" push -q origin main
  # commit locale non pushato
  printf 'nuovo\n' >> "$repo/readme.md"
  git -C "$repo" add readme.md && git -C "$repo" commit -qm unpushed
  # branch con slash mai pushato
  git -C "$repo" checkout -qb feat/x
  printf 'feat\n' > "$repo/feat.txt"
  git -C "$repo" add feat.txt && git -C "$repo" commit -qm feat
  git -C "$repo" checkout -q main
  # due stash in successione: al restore l'ordine deve restare lo stesso
  printf 'traccia1\n' > "$repo/tracked.txt"
  git -C "$repo" add tracked.txt && git -C "$repo" stash push -qm "stash vecchio"
  printf 'traccia2\n' > "$repo/altro.txt"
  git -C "$repo" add altro.txt && git -C "$repo" stash push -qm "stash recente"
  # file tracciato modificato di nuovo: torna da repo-localfiles
  printf 'dal-backup\n' > "$repo/tracked.txt"
  # file fuori da ogni repo
  printf 'contest\n' > "$home/code/acme/CLAUDE.md"
}

@test "T4: restore --repos porta indietro commit non pushati, stash e file locali" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  setup_repo_sporca "$fakehome" "$tmp/origin"
  repo="$fakehome/code/acme/repo"
  headsha="$(git -C "$repo" rev-parse HEAD)"
  stashesha0="$(git -C "$repo" rev-parse 'stash@{0}')"
  stashesha1="$(git -C "$repo" rev-parse 'stash@{1}')"
  featsha="$(git -C "$repo" rev-parse feat/x)"

  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" backup

  newhome="$tmp/new"; mkdir -p "$newhome"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" restore --yes --repos
  [ "$status" -eq 0 ]

  newrepo="$newhome/code/acme/repo"
  [ -d "$newrepo/.git" ]
  # il commit non pushato e' sul branch, non solo nel remote
  [ "$(git -C "$newrepo" symbolic-ref --short HEAD)" = "main" ]
  [ "$(git -C "$newrepo" rev-parse HEAD)" = "$headsha" ]
  [ "$(cat "$newrepo/readme.md")" = "base
nuovo" ]
  # lo stash torna indietro, con lo stesso ordine (stash@{0} era il piu' recente)
  [ -n "$(git -C "$newrepo" stash list)" ]
  [ "$(git -C "$newrepo" rev-parse 'stash@{0}')" = "$stashesha0" ]
  [ "$(git -C "$newrepo" rev-parse 'stash@{1}')" = "$stashesha1" ]
  # i file locali sovrascrivono i tracciati modificati col contenuto del backup
  [ "$(cat "$newrepo/tracked.txt")" = "dal-backup" ]
  [ "$(cat "$newhome/code/acme/CLAUDE.md")" = "contest" ]
  [ "$(git -C "$newrepo" rev-parse feat/x)" = "$featsha" ]
  # nessun ref temporaneo resta nella repo ripristinata
  [ -z "$(git -C "$newrepo" for-each-ref refs/bekky-restore)" ]
  # un secondo restore non duplica gli stash
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" restore --yes --repos
  [ "$status" -eq 0 ]
  [ "$(git -C "$newrepo" stash list | wc -l)" -eq 2 ]
  [ "$(cat "$newrepo/tracked.txt")" = "dal-backup" ]
}

@test "T4: repo senza remote ripristinata dal bundle, senza origin pendente" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  # nessun remote: il bundle e' l'unica copia
  repo="$fakehome/code/solo/repo"; mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email t@example.com
  git -C "$repo" config user.name test
  printf 'uno\n' > "$repo/f.txt"; git -C "$repo" add f.txt; git -C "$repo" commit -qm primo
  printf 'due\n' > "$repo/g.txt"; git -C "$repo" add g.txt; git -C "$repo" commit -qm secondo
  printf 'stash\n' > "$repo/f.txt"
  git -C "$repo" stash push -qm "stash locale"
  headsha="$(git -C "$repo" rev-parse HEAD)"
  stashsha="$(git -C "$repo" rev-parse 'stash@{0}')"

  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" backup

  newhome="$tmp/new"; mkdir -p "$newhome"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" restore --yes --repos
  [ "$status" -eq 0 ]
  newrepo="$newhome/code/solo/repo"
  [ -d "$newrepo/.git" ]
  [ "$(git -C "$newrepo" rev-parse HEAD)" = "$headsha" ]
  [ "$(git -C "$newrepo" rev-parse 'stash@{0}')" = "$stashsha" ]
  # il remote origin punterebbe al bundle, che il restore successivo rimpiazza
  [ -z "$(git -C "$newrepo" remote)" ]
  [ -z "$(git -C "$newrepo" for-each-ref refs/bekky-restore)" ]
}

@test "T4: restore --repos su repo gia' presente non riclona e non perde il branch locale" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  setup_repo_sporca "$fakehome" "$tmp/origin"
  repo="$fakehome/code/acme/repo"
  headsha="$(git -C "$repo" rev-parse HEAD)"
  stashesha0="$(git -C "$repo" rev-parse 'stash@{0}')"

  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" backup

  # dopo il backup il branch e' stato resettato e rilanciato altrove: il
  # bundle non puo' piu' essere applicato con un fast-forward
  git -C "$repo" checkout -q main
  git -C "$repo" reset --hard -q origin/main
  printf 'altra-strada\n' > "$repo/readme.md"
  git -C "$repo" add readme.md && git -C "$repo" commit -qm "reset e ricominciato"
  localsha="$(git -C "$repo" rev-parse HEAD)"

  # backup e restore sulla stessa HOME: la repo c'e' gia', non si riclona
  run env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" restore --yes --repos
  [ "$status" -eq 0 ]
  [[ "$output" == *"divergente"* ]]
  [ -n "$(git -C "$repo" remote get-url origin)" ]
  [ "$(git -C "$repo" rev-parse HEAD)" = "$localsha" ]
  # il branch locale vince, il bundle resta su bekky/main
  [ "$(git -C "$repo" rev-parse refs/heads/bekky/main)" = "$headsha" ]
  # gli stash identici non si duplicano
  [ "$(git -C "$repo" stash list | wc -l)" -eq 2 ]
  [ "$(git -C "$repo" rev-parse 'stash@{0}')" = "$stashesha0" ]
  # i file locali tornano col contenuto del backup
  [ "$(cat "$repo/tracked.txt")" = "dal-backup" ]
  [ -z "$(git -C "$repo" for-each-ref refs/bekky-restore)" ]
}


@test "restore --repos clona anche se la dir esiste gia' senza .git (clone precedente fallito)" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  setup_repo_sporca "$fakehome" "$tmp/origin"
  headsha="$(git -C "$fakehome/code/acme/repo" rev-parse HEAD)"
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" backup
  newhome="$tmp/new"; newrepo="$newhome/code/acme/repo"
  mkdir -p "$newrepo"; printf 'locale\n' > "$newrepo/untracked-gia-estratto.txt"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" restore --yes --repos
  [ "$status" -eq 0 ]
  [ "$(git -C "$newrepo" rev-parse HEAD)" = "$headsha" ]
  [ "$(cat "$newrepo/untracked-gia-estratto.txt")" = "locale" ]
  [ "$(cat "$newrepo/tracked.txt")" = "dal-backup" ]
  [ ! -e "$newrepo.bekky-clone" ]
}

@test "backup senza CONFSYNC_PASSPHRASE: una sola passphrase per tutti gli archivi" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome/.ssh"
  echo "alias x=y" > "$fakehome/.zshrc"; echo "PRIVATE" > "$fakehome/.ssh/id_rsa"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  # op che a ogni chiamata restituisce una passphrase diversa (p1, p2, ...)
  cat > "$fakebin/op" <<OPEOF
#!/usr/bin/env bash
n=\$(( \$(cat "$tmp/opcount" 2>/dev/null || echo 0) + 1 )); echo \$n > "$tmp/opcount"; echo "p\$n"
OPEOF
  chmod +x "$fakebin/op"
  run env -u CONFSYNC_PASSPHRASE HOME="$fakehome" CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" CONFSYNC_WORKDIR_KEEP="$tmp/work" bash "$CONFSYNC" backup </dev/null
  [ "$status" -eq 0 ]
  [ "$(cat "$tmp/opcount")" = "1" ]
  for a in dotfiles secrets inventory; do
    [ -f "$tmp/work/$a.tar.enc" ] || continue
    run env CONFSYNC_PASSPHRASE=p1 bash -c \
      'source "$0" --source-only; decrypt_unpack "$1" "$2"' "$CONFSYNC" "$tmp/work/$a.tar.enc" "$tmp/ext-$a"
    [ "$status" -eq 0 ]
  done
}

@test "backup con passphrase vuota si ferma prima di cifrare" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome"; echo x > "$fakehome/.zshrc"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  printf '#!/bin/sh\nexit 1\n' > "$fakebin/op"; chmod +x "$fakebin/op"
  run env -u CONFSYNC_PASSPHRASE HOME="$fakehome" CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" CONFSYNC_WORKDIR_KEEP="$tmp/work" bash "$CONFSYNC" backup </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"passphrase vuota"* ]]
  [ ! -f "$tmp/work/dotfiles.tar.enc" ]
}

@test "npm globali: usa l'npm della versione nvm di default, non quello di sistema" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"
  for v in v20.1.0 v22.3.0 v22.10.0; do
    mkdir -p "$fakehome/.nvm/versions/node/$v/bin"
    printf '#!/bin/sh\necho %s\n' "'{\"dependencies\":{\"tool-$v\":{\"version\":\"1.0.0\"}}}'" \
      > "$fakehome/.nvm/versions/node/$v/bin/npm"
    chmod +x "$fakehome/.nvm/versions/node/$v/bin/npm"
  done
  mkdir -p "$fakehome/.nvm/alias"; echo 22 > "$fakehome/.nvm/alias/default"
  # npm "di sistema" nel PATH, come da cron
  fakebin="$tmp/bin"; mkdir -p "$fakebin"
  printf '#!/bin/sh\necho %s\n' "'{\"dependencies\":{\"node-gyp\":{\"version\":\"13.0.2\"}}}'" > "$fakebin/npm"
  chmod +x "$fakebin/npm"
  run env -u NVM_DIR HOME="$fakehome" PATH="$fakebin:$PATH" bash -c \
    'source "$0" --source-only; _inv_npm_global' "$CONFSYNC"
  [ "$status" -eq 0 ]
  [ "$output" = "tool-v22.10.0 1.0.0" ]
}

@test "unit utente abilitate lette dalle dir .wants, anche senza systemctl" {
  tmp="$(mktemp -d)"; u="$tmp/home/.config/systemd/user"
  mkdir -p "$u/default.target.wants" "$u/timers.target.wants"
  touch "$u/a.service" "$u/b.timer" "$u/disabled.service"
  ln -s ../a.service "$u/default.target.wants/a.service"
  ln -s ../b.timer "$u/timers.target.wants/b.timer"
  run env HOME="$tmp/home" PATH="/usr/bin:/bin" bash -c \
    'source "$0" --source-only; _inv_capture "$1" _inv_user_units; cat "$1"' "$CONFSYNC" "$tmp/out.txt"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'a.service\nb.timer')" ]
}

@test ".config/confsync fuori dai dotfiles: il backup non lo salva" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome/.config/confsync" "$fakehome/.config/app"
  echo 'export CONFSYNC_HOST_TAG="vecchio"' > "$fakehome/.config/confsync/config"
  echo "a=1" > "$fakehome/.config/app/conf"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$fakebin:$PATH" CONFSYNC_WORKDIR_KEEP="$tmp/work" bash "$CONFSYNC" backup
  env CONFSYNC_PASSPHRASE=tp bash -c 'source "$0" --source-only; decrypt_unpack "$1" "$2"' \
      "$CONFSYNC" "$tmp/work/dotfiles.tar.enc" "$tmp/ext"
  [ "$(cat "$tmp/ext/.config/app/conf")" = "a=1" ]
  [ ! -e "$tmp/ext/.config/confsync" ]
}

@test "restore di un backup vecchio con .config/confsync non sovrascrive la config locale" {
  tmp="$(mktemp -d)"; old="$tmp/old"; mkdir -p "$old/.config/confsync"
  echo "# VECCHIA" > "$old/.config/confsync/config"; echo "alias x=y" > "$old/.zshrc"
  # archivio dotfiles "vecchio stile", costruito a mano con .config/confsync dentro
  export FAKE_BUCKET_DIR="$tmp/bucket"; d="$FAKE_BUCKET_DIR/myhost/20260101T000000Z"; mkdir -p "$d"
  tar -C "$old" -cf - .zshrc .config | zstd -q | openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt \
      -pass pass:tp -out "$d/dotfiles.tar.enc"
  ( cd "$d" && sha256sum dotfiles.tar.enc > MANIFEST.txt )
  echo 20260101T000000Z > "$FAKE_BUCKET_DIR/myhost/latest"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  newhome="$tmp/new"; mkdir -p "$newhome/.config/confsync"; echo "# NUOVA" > "$newhome/.config/confsync/config"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket CONFSYNC_HOST_TAG=myhost \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" restore --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$newhome/.zshrc")" = "alias x=y" ]
  [ "$(cat "$newhome/.config/confsync/config")" = "# NUOVA" ]
}

@test "rehome.sh --apply riscrive file e symlink che puntano al vecchio HOME" {
  tmp="$(mktemp -d)"; h="$tmp/nuovo"; old="/home/vecchio"
  mkdir -p "$h/.config/confsync" "$h/bin" "$h/.claude/skills" "$h/.tool/v1"
  echo "$old" > "$h/.config/confsync/origin.home"
  echo "path=$old/.tool" > "$h/.zshrc"
  touch "$h/.tool/v1/terraform"
  ln -s "$old/.tool/v1/terraform" "$h/bin/terraform"
  ln -s "$old/.tool/v1" "$h/.claude/skills/mia-skill"
  ln -s "/opt/altro" "$h/bin/esterno"
  run env HOME="$h" bash "$BATS_TEST_DIRNAME/../scripts/rehome.sh" --apply
  [ "$status" -eq 0 ]
  [ "$(cat "$h/.zshrc")" = "path=$h/.tool" ]
  [ "$(readlink "$h/bin/terraform")" = "$h/.tool/v1/terraform" ]
  [ "$(readlink "$h/.claude/skills/mia-skill")" = "$h/.tool/v1" ]
  [ "$(readlink "$h/bin/esterno")" = "/opt/altro" ]
}

@test "restore conserva i file di init della shell locali e avvisa se li sovrascrive" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome"
  echo "# profile vecchio" > "$fakehome/.profile"; echo "alias x=y" > "$fakehome/.zshrc"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket PATH="$fakebin:$PATH" bash "$CONFSYNC" backup
  newhome="$tmp/new"; mkdir -p "$newhome"; echo 'PATH="$HOME/.local/bin:$PATH"' > "$newhome/.profile"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket PATH="$fakebin:$PATH" \
      bash "$CONFSYNC" restore --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$newhome/.profile")" = "# profile vecchio" ]
  [ "$(cat "$newhome/.config/confsync/pre-restore/.profile")" = 'PATH="$HOME/.local/bin:$PATH"' ]
  [[ "$output" == *"sovrascritti .profile"* ]]
  # .zshrc non c'era: nessun avviso
  [[ "$output" != *".zshrc"* ]]
}

@test "download fallito: l'errore riporta host tag e causa di gsutil" {
  tmp="$(mktemp -d)"; fakebin="$tmp/bin"; mkdir -p "$fakebin" "$tmp/home"
  cat > "$fakebin/gsutil" <<'GSEOF'
#!/usr/bin/env bash
[ "$1" = "-m" ] && shift
case "$1" in
  cat) echo 20260101T000000Z ;;
  cp)  echo "CommandException: No URLs matched: gs://b/altro-host/20260101T000000Z/*" >&2
       echo "CommandException: 1 file/object could not be transferred." >&2; exit 1 ;;
esac
GSEOF
  chmod +x "$fakebin/gsutil"
  run env HOME="$tmp/home" CONFSYNC_BUCKET=gs://b CONFSYNC_HOST_TAG=altro-host PATH="$fakebin:$PATH" \
      bash "$CONFSYNC" restore --dry-run
  [ "$status" -ne 0 ]
  [[ "$output" == *"altro-host/20260101T000000Z fallito: CommandException: No URLs matched"* ]]
}

@test "CONFSYNC_RESTORE_TS ripristina un backup diverso da latest" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  echo "alias v=1" > "$fakehome/.zshrc"
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket CONFSYNC_HOST_TAG=h \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" backup
  first="$(cat "$FAKE_BUCKET_DIR/h/latest")"; sleep 1
  echo "alias v=2" > "$fakehome/.zshrc"
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket CONFSYNC_HOST_TAG=h \
      PATH="$fakebin:$PATH" bash "$CONFSYNC" backup
  [ "$(cat "$FAKE_BUCKET_DIR/h/latest")" != "$first" ]
  newhome="$tmp/new"; mkdir -p "$newhome"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket CONFSYNC_HOST_TAG=h \
      CONFSYNC_RESTORE_TS="$first" PATH="$fakebin:$PATH" bash "$CONFSYNC" restore --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$newhome/.zshrc")" = "alias v=1" ]
}

@test "restore --no-dotfiles non tocca i dotfiles locali" {
  tmp="$(mktemp -d)"; fakehome="$tmp/home"; mkdir -p "$fakehome"; echo "alias x=backup" > "$fakehome/.zshrc"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  fakebin="$tmp/bin"; mkdir -p "$fakebin"; make_fs_gsutil "$fakebin" "$FAKE_BUCKET_DIR"
  env HOME="$fakehome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket PATH="$fakebin:$PATH" bash "$CONFSYNC" backup
  newhome="$tmp/new"; mkdir -p "$newhome"; echo "alias x=locale" > "$newhome/.zshrc"
  run env HOME="$newhome" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket PATH="$fakebin:$PATH" \
      bash "$CONFSYNC" restore --yes --no-dotfiles
  [ "$status" -eq 0 ]
  [ "$(cat "$newhome/.zshrc")" = "alias x=locale" ]
}

# --- agent-config -------------------------------------------------------------

# Repo finto con uno scripts/backup.sh che scrive su file gli argomenti ricevuti
make_fake_aac() {
  mkdir -p "$1/scripts"
  cat > "$1/scripts/backup.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$(dirname "$0")/args.txt"
exit "${FAKE_AAC_RC:-0}"
FAKE
  chmod +x "$1/scripts/backup.sh"
}

@test "agent-config: trova il repo da CONFSYNC_AGENT_CONFIG_REPO e passa i flag" {
  tmp="$(mktemp -d)"; make_fake_aac "$tmp/aac"; mkdir -p "$tmp/home"
  run env HOME="$tmp/home" CONFSYNC_AGENT_CONFIG_REPO="$tmp/aac" bash "$CONFSYNC" agent-config --push --dry-run
  [ "$status" -eq 0 ]
  [ "$(cat "$tmp/aac/scripts/args.txt")" = "--push --dry-run" ]
}

@test "agent-config: l'exit code di backup.sh arriva al chiamante" {
  tmp="$(mktemp -d)"; make_fake_aac "$tmp/aac"; mkdir -p "$tmp/home"
  run env HOME="$tmp/home" FAKE_AAC_RC=1 CONFSYNC_AGENT_CONFIG_REPO="$tmp/aac" bash "$CONFSYNC" agent-config --push
  [ "$status" -eq 1 ]
}

@test "agent-config: senza variabile usa il symlink ~/.agent-config" {
  tmp="$(mktemp -d)"; make_fake_aac "$tmp/aac"; mkdir -p "$tmp/home"
  ln -s "$tmp/aac" "$tmp/home/.agent-config"
  run env -u CONFSYNC_AGENT_CONFIG_REPO HOME="$tmp/home" bash "$CONFSYNC" agent-config --dry-run
  [ "$status" -eq 0 ]
  [ "$(cat "$tmp/aac/scripts/args.txt")" = "--dry-run" ]
}

@test "agent-config: repo assente, esce 0 con un avviso" {
  tmp="$(mktemp -d)"; mkdir -p "$tmp/home"
  run env -u CONFSYNC_AGENT_CONFIG_REPO HOME="$tmp/home" bash "$CONFSYNC" agent-config --push
  [ "$status" -eq 0 ]
  [[ "$output" == *"repo non trovato"* ]]
  run env HOME="$tmp/home" CONFSYNC_AGENT_CONFIG_REPO="$tmp/non-esiste" bash "$CONFSYNC" agent-config --push
  [ "$status" -eq 0 ]
  [[ "$output" == *"repo non trovato"* ]]
}

@test "agent-config: repo senza scripts/backup.sh, esce 0 con un avviso" {
  tmp="$(mktemp -d)"; mkdir -p "$tmp/home" "$tmp/aac"
  run env HOME="$tmp/home" CONFSYNC_AGENT_CONFIG_REPO="$tmp/aac" bash "$CONFSYNC" agent-config
  [ "$status" -eq 0 ]
  [[ "$output" == *"backup.sh mancante"* ]]
}

@test "il comando sconosciuto elenca agent-config" {
  run bash "$CONFSYNC" boh
  [ "$status" -ne 0 ]
  [[ "$output" == *"agent-config"* ]]
}

# --- esclusioni runtime di ~/.claude -------------------------------------------

@test "exclude runtime Claude: una sola lista, presente in quick e nel backup completo" {
  run env CONFSYNC_PASSPHRASE=tp bash -c '
    source "$0" --source-only
    [ "${#CLAUDE_RUNTIME_EXCLUDES[@]}" -gt 10 ] || exit 10
    for e in "${CLAUDE_RUNTIME_EXCLUDES[@]}"; do
      printf "%s\n" "${QUICK_EXCLUDES[@]}" | grep -qxF -- "$e" || { echo "quick senza $e"; exit 11; }
      [ "$e" = .claude/projects ] && continue
      printf "%s\n" "${TAR_ANCHORED_EXCLUDES[@]}" | grep -qxF -- "$e" || { echo "full senza $e"; exit 12; }
    done
    # history.jsonl e la config vera non si escludono mai
    printf "%s\n" "${CLAUDE_RUNTIME_EXCLUDES[@]}" "${TAR_ANCHORED_EXCLUDES[@]}" | grep -q "history.jsonl" && exit 13
    # l overlay privato viaggia nel quick; .config intero e nel backup completo
    printf "%s\n" "${QUICK_INCLUDE[@]}" | grep -qxF .config/agent-config || exit 14
    printf "%s\n" "${INCLUDE_DOTFILES[@]}" | grep -qxF .config || exit 15
    exit 0
  ' "$CONFSYNC"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "backup completo: runtime di ~/.claude escluso, memory e history.jsonl restano, exclude ancorati" {
  tmp="$(mktemp -d)"; h="$tmp/home"; make_quick_fixture "$h"
  u=0f8c1a2e-1111-4222-8333-444455556666
  mkdir -p "$h/.claude/projects/-home-x/$u" "$h/.claude/state" "$h/.claude/tasks" \
           "$h/.claude/sessions" "$h/.claude/backups" "$h/.claude/.telegram-pending" \
           "$h/Documents/proj/.claude/state" "$h/.config/agent-config/rules"
  echo '{"t":2}' > "$h/.claude/projects/-home-x/$u.jsonl"
  echo x > "$h/.claude/projects/-home-x/$u/tool.txt"
  echo s > "$h/.claude/state/s"; echo t > "$h/.claude/tasks/t"; echo s > "$h/.claude/sessions/s"
  echo b > "$h/.claude/backups/b"; echo p > "$h/.claude/.telegram-pending/p"; echo o > "$h/.claude/.telegram-offset"
  echo "tieni" > "$h/Documents/proj/.claude/state/keep"
  echo "regola privata" > "$h/.config/agent-config/rules/cliente.md"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  mkdir -p "$tmp/bin"; make_fs_gsutil "$tmp/bin" "$FAKE_BUCKET_DIR"
  env HOME="$h" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$tmp/bin:$PATH" CONFSYNC_WORKDIR_KEEP="$tmp/work" bash "$CONFSYNC" backup
  env CONFSYNC_PASSPHRASE=tp bash -c 'source "$0" --source-only; decrypt_unpack "$1" "$2"' \
      "$CONFSYNC" "$tmp/work/dotfiles.tar.enc" "$tmp/ext"
  c="$tmp/ext/.claude"
  # config e dati da tenere
  [ -f "$c/settings.json" ]
  [ -f "$c/history.jsonl" ]
  [ -f "$c/projects/-home-x/memory/MEMORY.md" ]
  [ -f "$c/plugins/data/m1/p.txt" ]
  [ -f "$tmp/ext/.config/agent-config/rules/cliente.md" ]
  # sessioni e runtime fuori
  [ ! -e "$c/projects/-home-x/$u.jsonl" ]
  [ ! -e "$c/projects/-home-x/$u" ]
  for d in file-history state tasks sessions backups .telegram-pending .telegram-offset \
           plugins/marketplaces plugins/cache; do
    [ ! -e "$c/$d" ]
  done
  # stesso nome altrove: l'exclude e' ancorato a ~/.claude
  [ "$(cat "$tmp/ext/Documents/proj/.claude/state/keep")" = "tieni" ]
}

@test "backup --quick: l'overlay privato agent-config e nel core, il runtime no" {
  tmp="$(mktemp -d)"; make_quick_fixture "$tmp/home"
  mkdir -p "$tmp/home/.config/agent-config" "$tmp/home/.claude/state"
  echo "x=1" > "$tmp/home/.config/agent-config/env"; echo s > "$tmp/home/.claude/state/s"
  run env HOME="$tmp/home" bash "$CONFSYNC" quick-list
  [ "$status" -eq 0 ]
  [[ "$output" == *".config/agent-config/env"* ]]
  [[ "$output" == *".claude/history.jsonl"* ]]
  [[ "$output" != *".claude/state"* ]]
  [[ "$output" != *".claude/plugins/marketplaces"* ]]
  [[ "$output" != *".claude/plugins/cache"* ]]
}

@test "backup completo: runtime degli agenti, binari e screenshot degli handoff restano fuori" {
  tmp="$(mktemp -d)"; h="$tmp/home"; make_quick_fixture "$h"
  mkdir -p "$h/.hermes/tools/node/bin" "$h/.hermes/sessions" "$h/.opencode/bin" \
           "$h/.opencode-shared/proj/out" "$h/.opencode-shared/proj/notes" "$h/.local/bin" "$h/bin/argocd-2.0"
  echo bin > "$h/.hermes/tools/node/bin/node"; echo s > "$h/.hermes/sessions/s.json"
  echo "model: x" > "$h/.hermes/config.yaml"; echo bin > "$h/.opencode/bin/opencode"
  echo png > "$h/.opencode-shared/proj/out/shot.png"; echo nota > "$h/.opencode-shared/proj/notes/n.md"
  echo bin > "$h/.local/bin/k9s"; printf '#!/bin/sh\n' > "$h/.local/bin/mio.sh"; echo bin > "$h/bin/argocd-2.0/argocd"
  r="$h/code/misc/app"; mkdir -p "$r/handoff/t1/shots"
  ( cd "$r"; git init -q; git remote add origin https://example.com/app.git )
  echo png > "$r/handoff/t1/shots/a.png"; echo stato > "$r/handoff/t1/STATUS.md"
  export FAKE_BUCKET_DIR="$tmp/bucket"; mkdir -p "$FAKE_BUCKET_DIR"
  mkdir -p "$tmp/bin"; make_fs_gsutil "$tmp/bin" "$FAKE_BUCKET_DIR"
  env HOME="$h" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$tmp/bin:$PATH" CONFSYNC_WORKDIR_KEEP="$tmp/work" bash "$CONFSYNC" backup
  for a in dotfiles repo-localfiles; do
    env CONFSYNC_PASSPHRASE=tp bash -c 'source "$0" --source-only; decrypt_unpack "$1" "$2"' \
        "$CONFSYNC" "$tmp/work/$a.tar.enc" "$tmp/ext"
  done
  e="$tmp/ext"
  # config e file scritti a mano restano
  [ -f "$e/.hermes/config.yaml" ]
  [ -f "$e/.opencode-shared/proj/notes/n.md" ]
  [ -f "$e/.local/bin/mio.sh" ]
  [ -f "$e/code/misc/app/handoff/t1/STATUS.md" ]
  # runtime, binari e screenshot fuori
  [ ! -e "$e/.hermes/tools" ]; [ ! -e "$e/.hermes/sessions" ]; [ ! -e "$e/.opencode/bin" ]
  [ ! -e "$e/.opencode-shared/proj/out" ]; [ ! -e "$e/.local/bin/k9s" ]; [ ! -e "$e/bin/argocd-2.0" ]
  [ ! -e "$e/code/misc/app/handoff/t1/shots" ]
}

# gsutil finto: "cat" fallisce con il messaggio in $CAT_ERR, il resto va su filesystem
_gsutil_cat_fails() {
  local tmp="$1"
  mkdir -p "$tmp/bin" "$tmp/bucket"
  make_fs_gsutil "$tmp/bin" "$tmp/bucket"
  mv "$tmp/bin/gsutil" "$tmp/bin/gsutil-fs"
  cat > "$tmp/bin/gsutil" <<'STUB'
#!/usr/bin/env bash
args=("$@"); [ "${args[0]}" = "-m" ] && args=("${args[@]:1}")
if [ "${args[0]}" = cat ]; then printf '%s\n' "$CAT_ERR" >&2; exit 1; fi
exec "$(dirname "$0")/gsutil-fs" "$@"
STUB
  chmod +x "$tmp/bin/gsutil"
}

@test "backup: un errore di gsutil sul bucket (reauth) ferma tutto e lo dice" {
  tmp="$(mktemp -d)"; _gsutil_cat_fails "$tmp"
  mkdir -p "$tmp/home"; echo "alias x=y" > "$tmp/home/.zshrc"
  run env HOME="$tmp/home" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$tmp/bin:$PATH" CAT_ERR="ReauthUnattendedError: reauth needed" bash "$CONFSYNC" backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"reauth scaduto"* ]]
  [ ! -e "$tmp/bucket/$(hostname)/latest" ]
}

@test "backup: primo backup (nessun latest nel bucket) prosegue e carica" {
  tmp="$(mktemp -d)"; _gsutil_cat_fails "$tmp"
  mkdir -p "$tmp/home"; echo "alias x=y" > "$tmp/home/.zshrc"
  run env HOME="$tmp/home" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$tmp/bin:$PATH" CAT_ERR="CommandException: No URLs matched: gs://testbucket/x/latest" bash "$CONFSYNC" backup
  [ "$status" -eq 0 ]
  [[ "$output" == *"backup completato"* ]]
  [[ "$output" != *"comando fallito"* ]]
}

@test "backup: un comando che fallisce lascia funzione e riga, mai la passphrase" {
  tmp="$(mktemp -d)"; _gsutil_cat_fails "$tmp"
  mkdir -p "$tmp/home"; echo "alias x=y" > "$tmp/home/.zshrc"
  # tar >= 2 e' fatale: un percorso illeggibile come radice non lo e', quindi simuliamo con tar finto
  printf '#!/usr/bin/env bash\nexit 2\n' > "$tmp/bin/tar"; chmod +x "$tmp/bin/tar"
  run env HOME="$tmp/home" CONFSYNC_PASSPHRASE=passphrase-segreta-xyz CONFSYNC_BUCKET=gs://testbucket \
      PATH="$tmp/bin:$PATH" CAT_ERR="No URLs matched" bash "$CONFSYNC" backup
  [ "$status" -ne 0 ]
  [[ "$output" == *"ERRORE: comando fallito"* ]]
  [[ "$output" != *"passphrase-segreta-xyz"* ]]
}

# tar vero, ma sulla creazione di archivi esce col codice scelto, come fa GNU tar
# quando un file sparisce (1) o c'e' un errore fatale (2).
make_tar_rc() {
  local real; real="$(command -v tar)"
  cat > "$1/tar" <<EOF
#!/usr/bin/env bash
"$real" "\$@" || exit \$?
case " \$* " in *" -cf "*) exit $2 ;; esac
EOF
  chmod +x "$1/tar"
}

@test "backup: un file sparito durante la lettura (tar exit 1) non ferma il backup, exit 2 si'" {
  T="$(mktemp -d)"; FH="$T/home"; mkdir -p "$FH" "$T/bin" "$T/bucket"
  echo "alias x=y" > "$FH/.zshrc"
  make_fs_gsutil "$T/bin" "$T/bucket"
  make_tar_rc "$T/bin" 1
  run env HOME="$FH" TMPDIR="$T" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$T/bin:$PATH" bash "$CONFSYNC" backup
  [ "$status" -eq 0 ]
  [ -s "$T/bucket/$(hostname)/latest" ]
  rm -rf "$T/bucket"; mkdir "$T/bucket"
  make_tar_rc "$T/bin" 2
  run env HOME="$FH" TMPDIR="$T" CONFSYNC_PASSPHRASE=tp CONFSYNC_BUCKET=gs://testbucket \
      PATH="$T/bin:$PATH" bash "$CONFSYNC" backup
  [ "$status" -ne 0 ]
  [ ! -e "$T/bucket/$(hostname)/latest" ]
  rm -rf "$T"
}

@test "backup: lo stato dei worker in ~/.iii/run resta fuori, la config di ~/.iii no" {
  T="$(mktemp -d)"; mkdir -p "$T/home/.iii/run" "$T/home/progetto/.iii/run"
  echo a > "$T/home/.iii/run/worker-1-1.json"; echo b > "$T/home/.iii/telemetry.yaml"
  echo c > "$T/home/progetto/.iii/run/tieni"
  run env CONFSYNC_PASSPHRASE=tp bash -c 'source "$0" --source-only
    PACK_DOTFILES=1 pack_encrypt "$1/home" "$1/o.enc" .iii progetto && decrypt_list "$1/o.enc"' "$CONFSYNC" "$T"
  [ "$status" -eq 0 ]
  [[ "$output" == *".iii/telemetry.yaml"* ]]
  [[ "$output" == *"progetto/.iii/run/tieni"* ]]
  [[ "$output" != *"worker-1-1"* ]]
  rm -rf "$T"
}
