#!/usr/bin/env bash
# Hero Cloud V2 — automatic installer (also upgrades a V1 install)
# Finds hero-cloud-v2.zip itself: local file → repo (main/master, several owner spellings) → GitHub Release.
set -Eeuo pipefail
[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo 'Run as root: sudo bash install.sh'; exit 1; }

REPOS=("${HERO_REPO:-cuteboy27/Hero-cloud-VPS-panel}" cuteboy27/Hero-cloud-VPS-panel)
BRANCHES=(main master)
ZIPNAME='hero-cloud-v2.zip'
DEST="${HERO_DEST:-/opt/hero-cloud-v2}"
OLD="${HERO_OLD:-/opt/hero-cloud-v1}"
ok(){ printf '\033[0;32m✓ %s\033[0m\n' "$*"; }
info(){ printf '\033[0;36m▶ %s\033[0m\n' "$*"; }
warn(){ printf '\033[1;33m⚠ %s\033[0m\n' "$*"; }
die(){ printf '\033[0;31m✘ %s\033[0m\n' "$*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
APT=(apt-get -o DPkg::Lock::Timeout=120 -o Dpkg::Use-Pty=0)

echo '  HERO CLOUD V2 — automatic installer'
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

zip_valid(){
  [[ -s "$1" ]] || return 1
  if command -v unzip >/dev/null 2>&1; then unzip -tq "$1" >/dev/null 2>&1
  else python3 -c 'import sys,zipfile; sys.exit(0 if zipfile.is_zipfile(sys.argv[1]) and zipfile.ZipFile(sys.argv[1]).testzip() is None else 1)' "$1" 2>/dev/null; fi
}
need_tools(){
  [[ "${HERO_SKIP_DEPS:-0}" == 1 ]] && return 0
  local miss=(); for t in curl unzip; do command -v "$t" >/dev/null 2>&1 || miss+=("$t"); done
  (( ${#miss[@]} == 0 )) && return 0
  info "Installing ${miss[*]}..."; "${APT[@]}" update -qq >/dev/null 2>&1 || true; "${APT[@]}" install -y -qq "${miss[@]}" ca-certificates >/dev/null 2>&1 || die "Could not install: ${miss[*]}"
}
find_zip(){
  local z d
  [[ -n "${HERO_ZIP:-}" ]] && zip_valid "$HERO_ZIP" && { ZIP="$HERO_ZIP"; ok "Using local zip: $ZIP"; return 0; }
  for d in "$PWD" /root "$(dirname "${BASH_SOURCE[0]:-$0}")"; do
    z="$d/$ZIPNAME"; if [[ -f "$z" ]] && zip_valid "$z"; then ZIP="$z"; ok "Using local zip: $ZIP"; return 0; fi
  done
  if [[ -n "${HERO_ZIP_URL:-}" ]]; then
    curl -fsSL --retry 2 --connect-timeout 15 "$HERO_ZIP_URL" -o "$W/$ZIPNAME" 2>/dev/null && zip_valid "$W/$ZIPNAME" && { ZIP="$W/$ZIPNAME"; ok "Downloaded: $HERO_ZIP_URL"; return 0; }
    warn "HERO_ZIP_URL did not give a valid zip: $HERO_ZIP_URL"
  fi
  local seen=' ' r b url
  for r in "${REPOS[@]}"; do
    [[ "$seen" == *" $r "* ]] && continue; seen+="$r "
    for b in "${BRANCHES[@]}" ; do
      url="https://raw.githubusercontent.com/$r/$b/$ZIPNAME"
      if curl -fsSL --retry 2 --connect-timeout 15 "$url" -o "$W/$ZIPNAME" 2>/dev/null && zip_valid "$W/$ZIPNAME"; then ZIP="$W/$ZIPNAME"; ok "Downloaded: $url"; return 0; fi
    done
    url="https://github.com/$r/releases/latest/download/$ZIPNAME"
    if curl -fsSL --retry 2 --connect-timeout 15 "$url" -o "$W/$ZIPNAME" 2>/dev/null && zip_valid "$W/$ZIPNAME"; then ZIP="$W/$ZIPNAME"; ok "Downloaded (release): $url"; return 0; fi
  done
  return 1
}
install_deps(){
  [[ "${HERO_SKIP_DEPS:-0}" == 1 ]] && return 0
  info 'Installing dependencies (node, qemu, tools)...'
  "${APT[@]}" update -qq >/dev/null 2>&1 || true
  "${APT[@]}" install -y -qq ca-certificates curl unzip iproute2 qemu-system-x86 qemu-utils cloud-image-utils genisoimage >/dev/null 2>&1 \
    || { dpkg --configure -a >/dev/null 2>&1 || true; "${APT[@]}" -f install -y -qq >/dev/null 2>&1 || true; "${APT[@]}" install -y -qq qemu-system-x86 qemu-utils >/dev/null 2>&1 || warn 'Some qemu packages could not be installed.'; }
  "${APT[@]}" install -y -qq lxc lxc-templates lxcfs >/dev/null 2>&1 || warn 'LXC could not be installed; KVM still works.'
  systemctl enable --now lxcfs >/dev/null 2>&1 || warn 'lxcfs did not start; LXC RAM limits will not show inside containers.'
  local major=0
  command -v node >/dev/null 2>&1 && major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
  if (( major < 18 )); then
    info 'Installing Node.js 20...'
    curl -fsSL https://deb.nodesource.com/setup_20.x -o "$W/node.sh" && bash "$W/node.sh" >/dev/null 2>&1 && "${APT[@]}" install -y -qq nodejs >/dev/null 2>&1 \
      || "${APT[@]}" install -y -qq nodejs npm >/dev/null 2>&1 || die 'Could not install Node.js.'
  fi
  command -v npm >/dev/null 2>&1 || "${APT[@]}" install -y -qq npm >/dev/null 2>&1 || true
}
npm_install_all(){
  local d
  while IFS= read -r d; do
    [[ -d "$d/node_modules" ]] && continue
    info "npm install in $d"
    if ! (cd "$d" && npm install --omit=dev --no-audit --no-fund --loglevel=error); then
      warn 'npm install failed; installing build tools and retrying...'
      "${APT[@]}" install -y -qq build-essential python3 make g++ >/dev/null 2>&1 || true
      (cd "$d" && npm install --omit=dev --no-audit --no-fund --loglevel=error) || die "npm install failed in $d"
    fi
  done < <(find "$DEST" -maxdepth 3 -name package.json -not -path '*/node_modules/*' -printf '%h\n' | sort -u)
}
install_services(){
  [[ "${HERO_NO_SERVICE:-0}" == 1 ]] && return 0
  local s n=0 entry
  for s in "$W"/x/services/*.service; do
    [[ -f "$s" ]] || continue
    cp "$s" "/etc/systemd/system/$(basename "$s")"; n=$((n+1))
  done
  if (( n == 0 )); then
    entry="$(find_entry)" || {
      echo "Files found in $DEST (first 40):"; find "$DEST" -maxdepth 3 -not -path '*/node_modules/*' 2>/dev/null | head -40 | sed 's/^/    /'
      die "No app.js / server.js found in the panel folder (see the list above)."; }
    echo "  entry file: $entry"
    cat > /etc/systemd/system/hero-cloud.service <<UNIT
[Unit]
Description=Hero Cloud V2 Panel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$(dirname "$entry")
ExecStart=$(command -v node) $entry
Restart=always
KillMode=process
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
    echo '  (default service created: hero-cloud)'
  fi
  systemctl daemon-reload || true
  systemctl enable hero-cloud.service >/dev/null 2>&1 || true
  systemctl restart hero-cloud.service || die "hero-cloud service did not start."
}

# Direct copy from the working server (no GitHub, no zip):  HERO_FROM=root@OLD_SERVER_IP bash install.sh
pull_from_server(){
  local from="$1" src="${HERO_REMOTE_DIR:-/opt/hero-cloud-v2}" st="$W/x" ctl="$W/ssh.sock" base parent u list
  base="$(basename "$src")"; parent="$(dirname "$src")"
  [[ "$from" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9._:-]+$ ]] || die "HERO_FROM must look like root@1.2.3.4 (got: $from)"
  command -v ssh >/dev/null 2>&1 || { "${APT[@]}" update -qq >/dev/null 2>&1 || true; "${APT[@]}" install -y -qq openssh-client >/dev/null 2>&1 || die 'Could not install openssh-client.'; }
  local sshc=(ssh -o StrictHostKeyChecking=accept-new -o ControlMaster=auto -o "ControlPath=$ctl" -o ControlPersist=120)
  mkdir -p "$st/services" "$st/$base"
  info "Copying the panel from $from  (type that server's SSH password if asked — only once)"
  "${sshc[@]}" "$from" "tar -C '$parent' --exclude=node_modules --exclude=.git --exclude='*.db' --exclude='*.db-wal' --exclude='*.db-shm' --exclude='*.sqlite' --exclude='*.sqlite3' --exclude='*.bak-*' --exclude='*.log' --exclude=logs --exclude=backups --exclude=hero-ssh-ports.json --exclude='*.qcow2' --exclude='*.img' --exclude='*.iso' --exclude='*.raw' --exclude=vms --exclude=vm-disks -czf - '$base'" \
    | tar -C "$st" -xzf - || die "Could not copy from $from (wrong password, or $src does not exist there)."
  [[ -n "$(ls -A "$st/$base" 2>/dev/null)" ]] || die "Nothing was copied from $from:$src"
  list="$("${sshc[@]}" "$from" "grep -l '$src' /etc/systemd/system/*.service 2>/dev/null || true")"
  for u in $list; do
    u="$(basename "$u")"; grep -qiE 'license|cute-boy' <<<"$u" && continue
    "${sshc[@]}" "$from" "cat '/etc/systemd/system/$u'" > "$st/services/$u" 2>/dev/null && echo "  + service: $u"
  done
  "${sshc[@]}" -O exit "$from" >/dev/null 2>&1 || true
  ok "Panel copied from $from (the .env was copied too; the database and VM disks were not)."
}

# The zip may have a wrapper folder, a nested folder, or the files directly in its root.
resolve_root(){
  local d="$1" i; local -a kids=()
  if [[ -f "$d/app.js" || -f "$d/package.json" || -f "$d/server.js" || -f "$d/index.js" ]]; then
    mkdir -p "$W/root"
    find "$d" -mindepth 1 -maxdepth 1 -not -name services -not -name __MACOSX -exec mv {} "$W/root/" \;
    printf '%s' "$W/root"; return 0
  fi
  for i in 1 2 3 4; do
    mapfile -t kids < <(find "$d" -mindepth 1 -maxdepth 1 -type d -not -name services -not -name __MACOSX)
    (( ${#kids[@]} == 1 )) || break
    d="${kids[0]}"
    [[ -f "$d/app.js" || -f "$d/package.json" || -f "$d/server.js" || -f "$d/index.js" || -d "$d/panel" ]] && break
  done
  printf '%s' "$d"
}
find_entry(){
  local f main
  if [[ -f "$DEST/package.json" ]] && command -v node >/dev/null 2>&1; then
    main="$(node -p "try{require(process.argv[1]).main||''}catch(e){''}" "$DEST/package.json" 2>/dev/null || true)"
    [[ -n "$main" && -f "$DEST/$main" ]] && { printf '%s' "$DEST/$main"; return 0; }
  fi
  for f in app.js server.js index.js panel/app.js panel/server.js panel/index.js src/index.js src/app.js src/server.js; do
    [[ -f "$DEST/$f" ]] && { printf '%s' "$DEST/$f"; return 0; }
  done
  f="$(find "$DEST" -maxdepth 3 \( -name app.js -o -name server.js \) -not -path '*/node_modules/*' 2>/dev/null | head -n1)"
  [[ -n "$f" ]] && { printf '%s' "$f"; return 0; }
  return 1
}

need_tools
ZIP=''
if [[ -n "${HERO_FROM:-}" ]]; then
  pull_from_server "$HERO_FROM"
else
if ! find_zip; then
  echo
  die "$ZIPNAME was not found anywhere (checked: local folders, repos ${REPOS[*]}, branches ${BRANCHES[*]}, releases).
  Fix (pick one):
   1) Upload $ZIPNAME to the ROOT of the GitHub repo (next to install.sh), or attach it to a Release.
   2) Copy the zip to this server's /root and run again:  cd /root && sudo bash install.sh
   3) NO ZIP NEEDED — copy straight from the working server:
        HERO_FROM=root@WORKING_SERVER_IP bash install.sh   (or: HERO_ZIP_URL=https://... if the zip is hosted elsewhere)"
fi

info 'Unpacking...'
mkdir -p "$W/x"; if command -v unzip >/dev/null 2>&1; then unzip -qo "$ZIP" -d "$W/x"; else python3 -m zipfile -e "$ZIP" "$W/x"; fi
fi
SRC_DIR="$(resolve_root "$W/x")"
[[ -n "$SRC_DIR" && -d "$SRC_DIR" ]] || die 'The zip has an unexpected layout (no panel folder inside).'

SRC_OLD=''
if [[ -d "$DEST" ]]; then SRC_OLD="$DEST"; elif [[ -d "$OLD" ]]; then SRC_OLD="$OLD"; fi

# if anything fails from here on, put the previous panel service back
DONE=0; ACTIVE=(); UNITS="$W/units"; mkdir -p "$UNITS"; bk=''
restore(){
  local rc=$?
  if (( ! DONE )); then
    warn 'Install failed; restoring the previous panel.'
    [[ -n "$bk" && -d "$bk" ]] && { rm -rf "$DEST"; mv "$bk" "$DEST"; }
    if [[ "${HERO_NO_SERVICE:-0}" != 1 ]]; then
      cp -a "$UNITS"/. /etc/systemd/system/ 2>/dev/null || true
      systemctl daemon-reload || true
      for u in "${ACTIVE[@]}"; do systemctl enable "$u" >/dev/null 2>&1 || true; systemctl restart "$u" || true; done
    fi
  fi
  rm -rf "$W"
}
trap restore EXIT

if [[ "${HERO_NO_SERVICE:-0}" != 1 ]]; then
  for s in /etc/systemd/system/hero-cloud*.service; do
    [[ -f "$s" ]] || continue
    u="$(basename "$s")"; cp -a "$s" "$UNITS/$u"
    systemctl is-active --quiet "$u" && ACTIVE+=("$u") || true
    systemctl disable --now "$u" >/dev/null 2>&1 || true
  done
fi

# database is in ~/.hkvm (VM disks in ~/vms are not touched)
data="${HKVM_DATA_DIR:-$HOME/.hkvm}"
if [[ -d "$data" ]]; then cp -a "$data" "$data.backup-$(date +%Y%m%d-%H%M%S)"; ok 'Database backed up.'; fi

if [[ -n "$SRC_OLD" ]]; then
  info "Keeping settings from $SRC_OLD"
  for keep in .env hero-ssh-ports.json registration.disabled; do [[ -f "$SRC_OLD/$keep" ]] && cp -a "$SRC_OLD/$keep" "$SRC_DIR/$keep" || true; done
  for f in "$SRC_OLD"/*.db* "$SRC_OLD"/*.sqlite*; do [[ -f "$f" ]] && cp -a "$f" "$SRC_DIR/" || true; done
  if [[ -d "$SRC_OLD/public/uploads" ]]; then mkdir -p "$SRC_DIR/public/uploads"; cp -a "$SRC_OLD/public/uploads/." "$SRC_DIR/public/uploads/"; fi
  [[ -f "$SRC_DIR/.env" ]] && sed -i 's/Hero Cloud V1/Hero Cloud V2/g; s/^PANEL_VERSION=V1\.0/PANEL_VERSION=V2.0/' "$SRC_DIR/.env"
fi
if [[ -d "$DEST" ]]; then bk="${DEST}.backup-$(date +%Y%m%d-%H%M%S)"; info "Backing up $DEST to $bk"; mv "$DEST" "$bk"; fi
mkdir -p "$(dirname "$DEST")"; mv "$SRC_DIR" "$DEST"
[[ -f "$DEST/.env" || ! -f "$DEST/.env.example" ]] || { cp "$DEST/.env.example" "$DEST/.env"; warn '.env created from .env.example — edit it (keys, passwords) before using the panel.'; }

install_deps
npm_install_all
install_services
if [[ "${HERO_NO_SERVICE:-0}" != 1 ]]; then
  port="$(sed -n 's/^PORT=\([0-9]*\).*/\1/p' "$DEST/.env" 2>/dev/null | head -n1)"; port="${port:-8080}"
  code=000
  for i in $(seq 1 20); do code="$(curl -s -o /dev/null -w '%{http_code}' -m 3 "http://127.0.0.1:$port/login" || true)"; [[ "$code" == 200 ]] && break; sleep 1; done
  [[ "$code" == 200 ]] || { journalctl -u hero-cloud -n 20 --no-pager || true; die "Panel did not answer on port $port (HTTP $code)."; }
fi
DONE=1
ip="$(curl -4fsS --max-time 5 https://api.ipify.org 2>/dev/null || echo YOUR-VPS-IP)"
ok 'Hero Cloud V2 installed.'
echo "  Panel: http://$ip:${port:-8080}   (if the port differs: ss -tlnp | grep node)"
echo '  Logs:  journalctl -u hero-cloud -n 50 --no-pager'
