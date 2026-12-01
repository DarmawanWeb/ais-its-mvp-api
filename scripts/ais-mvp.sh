#!/usr/bin/env bash
# =============================================================================
# AIS Maritime Intelligence — MVP on one Mac (also Linux)
#
#   API  : github.com/DarmawanWeb/ais-its-mvp-api  (branch mvp-version) — PM2
#   Web  : github.com/DarmawanWeb/ais-its-web      (branch mvp-version) — PM2 (serve)
#   DB   : MongoDB 7 in Docker (container ais-mvp-mongo, volume ais-mvp-mongo-data)
#
# First time (Terminal):
#   curl -fsSL https://raw.githubusercontent.com/DarmawanWeb/ais-its-mvp-api/mvp-version/scripts/ais-mvp.sh -o ais-mvp.sh && bash ais-mvp.sh
# Afterwards:   ais-run | ais-stop | ais-restart | ais-update | ais-status
#               ais-logs [api|web|mongo] | ais-backup | ais-restore <file> [old-db-name]
#               ais-config | ais-autostart
#
# Everything lives in ~/ais-mvp (override with AIS_HOME). Settings and secrets are in
# ~/ais-mvp/config.env, outside the git checkouts, so `ais-update` never conflicts.
# Requirements: git, Docker Desktop (or OrbStack), Node.js >= 20 (installed with Homebrew
# when missing). Works with the bash 3.2 that ships with macOS.
# =============================================================================
set -euo pipefail

AIS_HOME="${AIS_HOME:-$HOME/ais-mvp}"
GH_OWNER="${AIS_GH_OWNER:-DarmawanWeb}"
API_REPO="ais-its-mvp-api"
WEB_REPO="ais-its-web"
API_BRANCH="${AIS_API_BRANCH:-mvp-version}"
WEB_BRANCH="${AIS_WEB_BRANCH:-mvp-version}"
PNPM_VERSION="10.6.2"
NODE_MIN_MAJOR=20
MONGO_IMAGE="${AIS_MONGO_IMAGE:-mongo:7}"
MONGO_CONTAINER="ais-mvp-mongo"
MONGO_VOLUME="ais-mvp-mongo-data"

API_DIR="$AIS_HOME/api"
WEB_DIR="$AIS_HOME/web"
CONFIG="$AIS_HOME/config.env"
ECOSYSTEM="$AIS_HOME/ecosystem.config.js"
LOG_DIR="$AIS_HOME/logs"
BACKUP_DIR="$AIS_HOME/backups"
SELF_COPY="$AIS_HOME/ais-mvp.sh"
BIN_DIR="${AIS_BIN_DIR:-$HOME/.local/bin}"
COMMANDS="run stop restart update status logs backup restore config autostart"
PM2_APPS="ais-mvp-api ais-mvp-web ais-mvp-worker"

export HUSKY=0 CI=true                      # no git hooks and no prompts during installs

if [ -t 1 ]; then
  BOLD=$'\033[1m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'; RESET=$'\033[0m'
else
  BOLD=''; GREEN=''; YELLOW=''; RED=''; RESET=''
fi
step() { printf '\n%s==> %s%s\n' "$BOLD" "$*" "$RESET"; }
ok()   { printf '  %s✓%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '  %s!%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die()  { printf '\n%sGagal:%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }
is_mac() { [ "$(uname -s)" = "Darwin" ]; }

# --- tools --------------------------------------------------------------------

# Non-interactive shells do not load nvm or Homebrew's keg-only node@22: add them here.
setup_path() {
  local p
  for p in /opt/homebrew/bin /usr/local/bin /opt/homebrew/opt/node@22/bin /usr/local/opt/node@22/bin; do
    if [ -d "$p" ]; then
      case ":$PATH:" in *":$p:"*) ;; *) PATH="$p:$PATH" ;; esac
    fi
  done
  export PATH
  NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
  export NVM_DIR
  if [ -s "$NVM_DIR/nvm.sh" ]; then
    # shellcheck disable=SC1091
    . "$NVM_DIR/nvm.sh" >/dev/null 2>&1 || true
  fi
}

node_major() { node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0; }

ensure_node() {
  if command -v node >/dev/null 2>&1 && [ "$(node_major)" -ge "$NODE_MIN_MAJOR" ]; then
    ok "Node.js $(node -v)"
    return
  fi
  if command -v brew >/dev/null 2>&1; then
    step "Memasang Node.js 22 dengan Homebrew"
    brew install node@22
    setup_path
  elif command -v nvm >/dev/null 2>&1; then
    step "Memasang Node.js 22 dengan nvm"
    nvm install 22 && nvm alias default 22
  fi
  if ! command -v node >/dev/null 2>&1 || [ "$(node_major)" -lt "$NODE_MIN_MAJOR" ]; then
    die "Butuh Node.js >= $NODE_MIN_MAJOR. Pasang Node.js 22 LTS dari https://nodejs.org lalu jalankan skrip ini lagi."
  fi
  ok "Node.js $(node -v)"
}

PNPM=""
resolve_pnpm() {
  local v
  if command -v pnpm >/dev/null 2>&1; then
    v="$(pnpm --version 2>/dev/null || echo 0)"
    case "$v" in 9.*|1[0-9].*) PNPM="pnpm"; return ;; esac
  fi
  PNPM="npx --yes pnpm@$PNPM_VERSION"     # no global install, no sudo
}

PM2=""
resolve_pm2() {
  if command -v pm2 >/dev/null 2>&1; then
    PM2="pm2"
  elif [ -x "$API_DIR/node_modules/.bin/pm2" ]; then
    PM2="$API_DIR/node_modules/.bin/pm2"   # pm2 is a dependency of the MVP API
  else
    die "pm2 tidak ditemukan. Jalankan ais-update (atau bash ais-mvp.sh) sekali lagi."
  fi
}

ensure_docker() {
  command -v docker >/dev/null 2>&1 || die "Docker belum terpasang. Pasang Docker Desktop (atau OrbStack) dulu."
  if ! docker info >/dev/null 2>&1; then
    if is_mac; then
      step "Menyalakan Docker"
      open -a Docker >/dev/null 2>&1 || open -a OrbStack >/dev/null 2>&1 || true
      local i=0
      while ! docker info >/dev/null 2>&1; do
        i=$((i + 1))
        [ "$i" -le 90 ] || die "Docker tidak menyala. Buka Docker Desktop secara manual lalu coba lagi."
        sleep 2
      done
    else
      die "Docker daemon tidak berjalan."
    fi
  fi
  ok "Docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?')"
}

# --- configuration --------------------------------------------------------------

load_config() {
  [ -f "$CONFIG" ] || die "Belum terpasang ($CONFIG tidak ada). Jalankan: bash ais-mvp.sh"
  set -a
  # shellcheck disable=SC1090
  . "$CONFIG"
  set +a
  : "${API_PORT:=3002}" "${WEB_PORT:=3000}" "${WS_PORT:=3004}" "${MONGO_PORT:=27017}"
  : "${MONGO_DB:=ais_mvp}" "${MONGO_USER:=ais}" "${ENABLE_WORKER:=false}"
  : "${PUBLIC_API_URL:=http://localhost:$API_PORT/api/v1}" "${ALLOWED_ORIGINS:=http://localhost:$WEB_PORT}"
  : "${JWT_EXPIRATION:=1h}" "${REFRESH_TOKEN_EXPIRATION:=30d}"
  : "${WEBSOCKET_URI:=}" "${WEBSOCKET_BATAM_URI:=}" "${WEBSOCKET_TOKEN:=}" "${STADIA_MAPS_API_KEY:=}"
  [ -n "${MONGO_PASSWORD:-}" ] || die "MONGO_PASSWORD kosong di $CONFIG."
  export API_PORT WEB_PORT WS_PORT MONGO_PORT MONGO_DB MONGO_USER ENABLE_WORKER PUBLIC_API_URL \
    ALLOWED_ORIGINS JWT_EXPIRATION REFRESH_TOKEN_EXPIRATION WEBSOCKET_URI WEBSOCKET_BATAM_URI \
    WEBSOCKET_TOKEN STADIA_MAPS_API_KEY
}

# KEY='value' with single quotes escaped, so any URL or token survives `. config.env`.
kv() { printf "%s='%s'\n" "$1" "$(printf '%s' "$2" | sed "s/'/'\\\\''/g")"; }

ask() { # ask <prompt> <value-from-environment> [secret] — asks only when no value was given
  local answer=""
  if [ -n "$2" ]; then printf '%s' "$2"; return; fi
  if [ -t 0 ]; then
    if [ "${3:-}" = secret ]; then read -r -s -p "  $1: " answer; echo >&2; else read -r -p "  $1: " answer; fi
  fi
  printf '%s' "${answer:-$2}"
}

create_config() {
  step "Konfigurasi (tekan Enter untuk melewati; bisa diubah nanti dengan ais-config)"
  local uri batam token stadia
  uri="$(ask 'URL websocket AIS utama (WEBSOCKET_URI MVP)' "${AIS_WEBSOCKET_URI:-}")"
  batam="$(ask 'URL websocket AIS Batam (WEBSOCKET_BATAM_URI)' "${AIS_WEBSOCKET_BATAM_URI:-}")"
  token="$(ask 'Token websocket (WEBSOCKET_TOKEN)' "${AIS_WEBSOCKET_TOKEN:-}" secret)"
  stadia="$(ask 'API key Stadia Maps (opsional)' "${AIS_STADIA_MAPS_API_KEY:-}")"
  umask 077
  {
    echo "# AIS MVP — settings and secrets. Edit with: ais-config (applied right after saving)."
    echo "# Do not change MONGO_USER / MONGO_PASSWORD after the first start: MongoDB keeps the"
    echo "# credentials it was created with."
    echo
    echo "# Ports on this Mac"
    kv API_PORT 3002
    kv WEB_PORT 3000
    kv WS_PORT 3004
    kv MONGO_PORT 27017
    echo
    echo "# The API address the browser uses (built into the web app; ais-config rebuilds it)"
    kv PUBLIC_API_URL "http://localhost:3002/api/v1"
    echo "# Web origins allowed to call the API (comma-separated)"
    kv ALLOWED_ORIGINS "http://localhost:3000"
    echo
    echo "# AIS feeds of the MVP (socket.io); empty = not connected"
    kv WEBSOCKET_URI "$uri"
    kv WEBSOCKET_BATAM_URI "$batam"
    kv WEBSOCKET_TOKEN "$token"
    echo
    echo "# Map tiles (Stadia Maps key; optional on localhost)"
    kv STADIA_MAPS_API_KEY "$stadia"
    echo
    echo "# Illegal-transhipment worker (off in the MVP production setup): true / false"
    kv ENABLE_WORKER false
    echo
    echo "# MongoDB (Docker) and tokens — generated, keep them secret"
    kv MONGO_DB ais_mvp
    kv MONGO_USER ais
    kv MONGO_PASSWORD "$(openssl rand -hex 24)"
    kv JWT_SECRET "$(openssl rand -hex 32)"
    kv REFRESH_TOKEN_SECRET "$(openssl rand -hex 32)"
    kv JWT_EXPIRATION 1h
    kv REFRESH_TOKEN_EXPIRATION 30d
  } > "$CONFIG"
  chmod 600 "$CONFIG"
  ok "Feed AIS utama : ${uri:-(kosong)}"
  ok "Feed AIS Batam : ${batam:-(kosong)}"
  if [ -n "$token" ]; then ok "Token websocket: (terisi)"; else ok "Token websocket: (kosong)"; fi
  ok "Disimpan di $CONFIG (ubah dengan: ais-config)"
}

# PM2 ecosystem generated from config.env (JSON-encoded by node, so values need no escaping).
write_ecosystem() {
  mkdir -p "$LOG_DIR"
  AIS_API_DIR="$API_DIR" AIS_WEB_DIR="$WEB_DIR" AIS_LOG_DIR="$LOG_DIR" node - "$ECOSYSTEM" <<'JS'
const fs = require('fs');
const e = process.env;
const mongoUri = `mongodb://${encodeURIComponent(e.MONGO_USER)}:${encodeURIComponent(e.MONGO_PASSWORD)}` +
  `@127.0.0.1:${e.MONGO_PORT}/${e.MONGO_DB}?authSource=admin`;
const common = {
  autorestart: true,
  max_restarts: 1000,              // keep retrying while Docker/MongoDB start after a reboot
  exp_backoff_restart_delay: 2000,
  kill_timeout: 5000,
  merge_logs: true,
  log_date_format: 'YYYY-MM-DD HH:mm:ss Z',
};
const apiEnv = {
  NODE_ENV: 'production',
  PORT: e.API_PORT,
  WEBSOCKET_SERVER_PORT: e.WS_PORT,
  MONGO_URI: mongoUri,
  MONGO_DB_NAME: e.MONGO_DB,
  MONGO_INITDB_ROOT_USERNAME: e.MONGO_USER,
  MONGO_INITDB_ROOT_PASSWORD: e.MONGO_PASSWORD,
  JWT_SECRET: e.JWT_SECRET,
  JWT_EXPIRATION: e.JWT_EXPIRATION,
  REFRESH_TOKEN_SECRET: e.REFRESH_TOKEN_SECRET,
  REFRESH_TOKEN_EXPIRATION: e.REFRESH_TOKEN_EXPIRATION,
  ALLOWED_ORIGINS: e.ALLOWED_ORIGINS,
  WEBSOCKET_URI: e.WEBSOCKET_URI,
  WEBSOCKET_BATAM_URI: e.WEBSOCKET_BATAM_URI,
  WEBSOCKET_TOKEN: e.WEBSOCKET_TOKEN,
};
const log = (name) => ({ out_file: `${e.AIS_LOG_DIR}/${name}-out.log`, error_file: `${e.AIS_LOG_DIR}/${name}-error.log` });
const apps = [
  { name: 'ais-mvp-api', cwd: e.AIS_API_DIR, script: 'dist/bin/www.js', node_args: '--max-old-space-size=1280',
    max_memory_restart: '1500M', env: apiEnv, ...log('api'), ...common },
  { name: 'ais-mvp-web', cwd: e.AIS_WEB_DIR, script: 'node_modules/serve/build/main.js',
    args: ['-s', 'dist', '-l', String(e.WEB_PORT)], env: { NODE_ENV: 'production' }, ...log('web'), ...common },
];
if (e.ENABLE_WORKER === 'true') {
  apps.push({ name: 'ais-mvp-worker', cwd: e.AIS_API_DIR, script: 'dist/bin/worker.js',
    node_args: '--max-old-space-size=896 --expose-gc', max_memory_restart: '1000M', env: apiEnv, ...log('worker'), ...common });
}
fs.writeFileSync(process.argv[2],
  '// Generated by ais-mvp.sh from config.env — edit config.env (ais-config), not this file.\n' +
  'module.exports = ' + JSON.stringify({ apps }, null, 2) + ';\n', { mode: 0o600 });
JS
}

# --- code -----------------------------------------------------------------------

clone_repo() { # clone_repo <dir> <repo> <branch>
  local dir="$1" repo="$2" branch="$3"
  if [ -d "$dir/.git" ]; then ok "$repo sudah ada ($dir)"; return; fi
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    gh repo clone "$GH_OWNER/$repo" "$dir" -- --branch "$branch" --quiet
  else
    git clone --quiet --branch "$branch" "https://github.com/$GH_OWNER/$repo.git" "$dir"
  fi
  ok "$repo ($branch) → $dir"
}

pull_repo() { # pull_repo <dir> <branch>
  local dir="$1" branch="$2" before after
  if [ -n "$(git -C "$dir" status --porcelain --untracked-files=no)" ]; then
    git -C "$dir" status --short --untracked-files=no >&2
    die "$dir punya perubahan lokal. Simpan atau buang dulu (git -C \"$dir\" stash), lalu ulangi."
  fi
  before="$(git -C "$dir" rev-parse --short HEAD)"
  git -C "$dir" fetch --quiet origin "$branch"
  git -C "$dir" checkout --quiet "$branch"
  git -C "$dir" merge --quiet --ff-only "origin/$branch" ||
    die "$dir: branch $branch sudah berbeda dari origin/$branch (tidak bisa fast-forward)."
  after="$(git -C "$dir" rev-parse --short HEAD)"
  if [ "$before" = "$after" ]; then ok "$(basename "$dir"): sudah terbaru ($after)"; else ok "$(basename "$dir"): $before → $after"; fi
}

# Install exactly what the lockfile says; if the lockfile is out of date, install anyway and put
# the tracked lockfile back so the next `ais-update` can still fast-forward.
install_deps() { # install_deps <dir>
  local dir="$1"
  if ! (cd "$dir" && $PNPM install --frozen-lockfile); then
    warn "Lockfile $(basename "$dir") tidak cocok dengan package.json; memasang tanpa --frozen-lockfile."
    (cd "$dir" && $PNPM install --no-frozen-lockfile)
    git -C "$dir" checkout -- pnpm-lock.yaml 2>/dev/null || true
  fi
}

build_api() {
  step "Build API"
  install_deps "$API_DIR"
  (cd "$API_DIR" && $PNPM build)
  [ -f "$API_DIR/dist/bin/www.js" ] || die "Build API tidak menghasilkan dist/bin/www.js."
  ok "API siap"
}

build_web() {
  step "Build web (API: $PUBLIC_API_URL)"
  install_deps "$WEB_DIR"
  (cd "$WEB_DIR" && VITE_BACKEND_URI="$PUBLIC_API_URL" VITE_STADIA_MAPS_API_KEY="$STADIA_MAPS_API_KEY" $PNPM build)
  [ -f "$WEB_DIR/dist/index.html" ] || die "Build web tidak menghasilkan dist/index.html."
  [ -f "$WEB_DIR/node_modules/serve/build/main.js" ] || die "Paket 'serve' tidak terpasang di web/node_modules."
  ok "Web siap"
}

# --- MongoDB (Docker) -----------------------------------------------------------

mongo_ping() {
  docker exec "$MONGO_CONTAINER" mongosh --quiet -u "$MONGO_USER" -p "$MONGO_PASSWORD" \
    --authenticationDatabase admin --eval 'db.adminCommand({ ping: 1 }).ok' 2>/dev/null | grep -q 1
}

start_mongo() {
  if docker container inspect "$MONGO_CONTAINER" >/dev/null 2>&1; then
    if [ "$(docker inspect -f '{{.State.Running}}' "$MONGO_CONTAINER")" != "true" ]; then
      docker start "$MONGO_CONTAINER" >/dev/null
    fi
  else
    docker run -d --name "$MONGO_CONTAINER" --restart unless-stopped \
      -p "127.0.0.1:$MONGO_PORT:27017" -v "$MONGO_VOLUME:/data/db" \
      -e MONGO_INITDB_ROOT_USERNAME="$MONGO_USER" -e MONGO_INITDB_ROOT_PASSWORD="$MONGO_PASSWORD" \
      "$MONGO_IMAGE" >/dev/null
  fi
  local i=0
  until mongo_ping; do
    i=$((i + 1))
    if [ "$i" -gt 60 ]; then
      docker logs --tail 30 "$MONGO_CONTAINER" >&2 || true
      die "MongoDB tidak siap. Kalau volume $MONGO_VOLUME dibuat dengan password lain, password di config.env harus sama."
    fi
    sleep 2
  done
  ok "MongoDB ($MONGO_IMAGE) di 127.0.0.1:$MONGO_PORT, database $MONGO_DB"
}

# --- helpers ------------------------------------------------------------------------

wait_http() { # wait_http <url> <name>
  local i=0
  until curl -fsS -o /dev/null --max-time 3 "$1" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt 45 ]; then warn "$2 belum menjawab di $1 (lihat: ais-logs)"; return 1; fi
    sleep 2
  done
  ok "$2: $1"
}

warn_old_pm2_apps() {
  local name
  for name in ais-api ais-fe ais-be; do
    if $PM2 describe "$name" >/dev/null 2>&1; then
      warn "Proses PM2 lama '$name' masih ada dan bisa bentrok port. Hentikan dengan: pm2 delete $name"
    fi
  done
}

runtime() { setup_path; ensure_node; load_config; resolve_pnpm; ensure_docker; }

# --- commands -----------------------------------------------------------------------

cmd_run() {
  runtime
  step "Menyalakan MongoDB"
  start_mongo
  [ -f "$API_DIR/dist/bin/www.js" ] || build_api
  [ -f "$WEB_DIR/dist/index.html" ] || build_web
  resolve_pm2
  warn_old_pm2_apps
  step "Menyalakan API dan web (PM2)"
  write_ecosystem
  $PM2 startOrReload "$ECOSYSTEM" --update-env >/dev/null
  if [ "$ENABLE_WORKER" != "true" ]; then $PM2 delete ais-mvp-worker >/dev/null 2>&1 || true; fi
  $PM2 save >/dev/null 2>&1 || true
  wait_http "http://127.0.0.1:$API_PORT/" "API" || true
  wait_http "http://127.0.0.1:$WEB_PORT/" "Web" || true
  printf '\n%sAIS MVP berjalan:%s http://localhost:%s   (API %s)\n' "$BOLD" "$RESET" "$WEB_PORT" "$PUBLIC_API_URL"
  if is_mac && [ -t 1 ] && [ -z "${AIS_NO_OPEN:-}" ]; then open "http://localhost:$WEB_PORT" >/dev/null 2>&1 || true; fi
}

cmd_stop() {
  setup_path; load_config
  step "Menghentikan AIS MVP"
  if command -v pm2 >/dev/null 2>&1 || [ -x "$API_DIR/node_modules/.bin/pm2" ]; then
    resolve_pm2
    local app
    for app in $PM2_APPS; do $PM2 stop "$app" >/dev/null 2>&1 || true; done
    ok "API dan web berhenti"
  fi
  if docker info >/dev/null 2>&1 && docker container inspect "$MONGO_CONTAINER" >/dev/null 2>&1; then
    docker stop "$MONGO_CONTAINER" >/dev/null
    ok "MongoDB berhenti (data tetap tersimpan)"
  fi
}

cmd_restart() { cmd_stop; cmd_run; }

cmd_update() {
  runtime
  step "Mengambil kode terbaru"
  pull_repo "$API_DIR" "$API_BRANCH"
  # This script lives in the API repository (scripts/ais-mvp.sh): take a newer version and
  # continue the update with it (mv gives a new file, so the running copy is not touched).
  local repo_script="$API_DIR/scripts/ais-mvp.sh"
  if [ -f "$repo_script" ] && [ -f "$SELF_COPY" ] && ! cmp -s "$repo_script" "$SELF_COPY"; then
    cp "$repo_script" "$SELF_COPY.tmp" && chmod 755 "$SELF_COPY.tmp" && mv "$SELF_COPY.tmp" "$SELF_COPY"
    ok "Skrip ais-mvp.sh diperbarui dari repo; melanjutkan dengan versi baru"
    exec "$SELF_COPY" update
  fi
  pull_repo "$WEB_DIR" "$WEB_BRANCH"
  build_api
  build_web
  cmd_run
}

cmd_status() {
  setup_path; load_config
  step "Kode"
  printf '  api  %s  %s\n' "$(git -C "$API_DIR" rev-parse --abbrev-ref HEAD)" "$(git -C "$API_DIR" log -1 --format='%h %cd %s' --date=short)"
  printf '  web  %s  %s\n' "$(git -C "$WEB_DIR" rev-parse --abbrev-ref HEAD)" "$(git -C "$WEB_DIR" log -1 --format='%h %cd %s' --date=short)"
  step "MongoDB (Docker)"
  docker ps -a --filter "name=^${MONGO_CONTAINER}\$" --format '  {{.Names}}  {{.Status}}  {{.Ports}}' 2>/dev/null || warn "Docker tidak berjalan"
  step "PM2"
  resolve_pm2
  $PM2 ls
  step "Alamat"
  printf '  Web  http://localhost:%s\n  API  %s\n  WS   ws://localhost:%s (ingest ais:data)\n' "$WEB_PORT" "$PUBLIC_API_URL" "$WS_PORT"
}

cmd_logs() {
  setup_path; load_config
  case "${1:-}" in
    mongo|db) docker logs -f --tail 200 "$MONGO_CONTAINER" ;;
    api)      resolve_pm2; $PM2 logs ais-mvp-api --lines 200 ;;
    web|fe)   resolve_pm2; $PM2 logs ais-mvp-web --lines 200 ;;
    worker)   resolve_pm2; $PM2 logs ais-mvp-worker --lines 200 ;;
    "")       resolve_pm2; $PM2 logs --lines 100 ;;
    *)        die "Pilihan: ais-logs [api|web|worker|mongo]" ;;
  esac
}

cmd_backup() {
  setup_path; load_config; ensure_docker
  mongo_ping || die "MongoDB tidak berjalan (jalankan ais-run dulu)."
  mkdir -p "$BACKUP_DIR"
  local file
  file="$BACKUP_DIR/ais-mvp-$(date +%Y%m%d-%H%M%S).archive.gz"
  step "Backup database $MONGO_DB"
  docker exec "$MONGO_CONTAINER" mongodump --quiet -u "$MONGO_USER" -p "$MONGO_PASSWORD" \
    --authenticationDatabase admin --db "$MONGO_DB" --archive --gzip > "$file"
  ok "$file ($(du -h "$file" | cut -f1))"
}

# ais-restore <file.archive.gz> [source-db-name]: replaces the collections in the archive.
# For a dump of another server: mongodump --uri '<uri>' --db <name> --archive=old.archive.gz --gzip
cmd_restore() {
  local file="${1:-}" from="${2:-}"
  [ -n "$file" ] && [ -f "$file" ] || die "Pakai: ais-restore <file.archive.gz> [nama-db-asal]"
  setup_path; load_config; ensure_docker
  mongo_ping || die "MongoDB tidak berjalan (jalankan ais-run dulu)."
  [ -n "$from" ] || from="$MONGO_DB"
  if [ -t 0 ]; then
    local answer
    read -r -p "  Koleksi di database $MONGO_DB akan DITIMPA dari $file. Lanjut? [y/N] " answer
    case "$answer" in y|Y|ya|Ya) ;; *) die "Dibatalkan." ;; esac
  fi
  step "Restore $file → $MONGO_DB"
  docker exec -i "$MONGO_CONTAINER" mongorestore --quiet -u "$MONGO_USER" -p "$MONGO_PASSWORD" \
    --authenticationDatabase admin --archive --gzip --drop \
    --nsInclude "$from.*" --nsFrom "$from.*" --nsTo "$MONGO_DB.*" < "$file"
  ok "Selesai"
}

cmd_config() {
  setup_path; load_config
  local editor="${EDITOR:-}"
  if [ -z "$editor" ]; then
    if command -v nano >/dev/null 2>&1; then editor="nano"; else editor="vi"; fi
  fi
  $editor "$CONFIG"
  step "Menerapkan konfigurasi"
  runtime
  build_web
  cmd_run
}

cmd_autostart() {
  runtime; resolve_pm2
  write_ecosystem
  $PM2 save
  step "Agar menyala otomatis setelah Mac restart"
  echo "  1. Docker Desktop → Settings → General → centang 'Start Docker Desktop when you sign in'."
  echo "     (MongoDB ikut menyala: container-nya memakai --restart unless-stopped.)"
  echo "  2. Jalankan perintah 'sudo …' yang dicetak PM2 di bawah ini (sekali saja):"
  echo
  $PM2 startup || true
}

cmd_install() {
  step "Memeriksa alat"
  setup_path
  command -v git >/dev/null 2>&1 || die "git belum terpasang (macOS: xcode-select --install)."
  command -v curl >/dev/null 2>&1 || die "curl belum terpasang."
  command -v openssl >/dev/null 2>&1 || die "openssl belum terpasang."
  ok "git $(git --version | awk '{print $3}')"
  ensure_node
  resolve_pnpm
  ensure_docker
  mkdir -p "$AIS_HOME" "$LOG_DIR" "$BACKUP_DIR"
  chmod 700 "$AIS_HOME"

  step "Mengunduh kode"
  clone_repo "$API_DIR" "$API_REPO" "$API_BRANCH"
  clone_repo "$WEB_DIR" "$WEB_REPO" "$WEB_BRANCH"

  if [ -f "$CONFIG" ]; then step "Konfigurasi"; ok "Memakai $CONFIG yang sudah ada"; else create_config; fi
  load_config

  install_commands
  build_api
  build_web
  cmd_run

  cat <<EOF

${BOLD}Perintah yang tersedia${RESET} (buka Terminal baru dulu kalau belum dikenali):
  ais-run              nyalakan semuanya
  ais-stop             hentikan semuanya
  ais-restart          stop lalu run
  ais-update           ambil kode terbaru, build ulang, restart
  ais-status           status, versi kode dan alamat
  ais-logs [api|web|mongo]
  ais-backup           backup MongoDB ke $BACKUP_DIR
  ais-restore <file>   kembalikan backup
  ais-config           ubah URL AIS, port, dll. lalu terapkan
  ais-autostart        nyalakan otomatis setelah Mac restart
EOF
}

install_commands() {
  step "Memasang perintah ais-*"
  local src="${BASH_SOURCE[0]}" c rc line
  [ -f "$src" ] || die "Jalankan skrip ini sebagai file: bash ais-mvp.sh"
  if [ "$(cd "$(dirname "$src")" && pwd)/$(basename "$src")" != "$SELF_COPY" ]; then
    cp "$src" "$SELF_COPY.tmp" && mv "$SELF_COPY.tmp" "$SELF_COPY"
  fi
  chmod 755 "$SELF_COPY"
  mkdir -p "$BIN_DIR"
  for c in $COMMANDS; do
    printf '#!/usr/bin/env bash\nexec "%s" %s "$@"\n' "$SELF_COPY" "$c" > "$BIN_DIR/ais-$c"
    chmod 755 "$BIN_DIR/ais-$c"
  done
  ok "ais-run, ais-stop, ais-update, … di $BIN_DIR"
  case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *)
      line="export PATH=\"$BIN_DIR:\$PATH\"  # ais-mvp"
      for rc in "$HOME/.zshrc" "$HOME/.bash_profile"; do
        if [ "$rc" = "$HOME/.zshrc" ] || [ -f "$rc" ]; then
          grep -qs '# ais-mvp' "$rc" || printf '\n%s\n' "$line" >> "$rc"
        fi
      done
      ok "PATH ditambahkan ke ~/.zshrc (berlaku di Terminal baru)"
      ;;
  esac
}

usage() {
  sed -n '3,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

main() {
  local cmd="${1:-install}"
  [ $# -gt 0 ] && shift
  case "$cmd" in
    install)  cmd_install ;;
    run|start) cmd_run ;;
    stop)     cmd_stop ;;
    restart)  cmd_restart ;;
    update)   cmd_update ;;
    status)   cmd_status ;;
    logs)     cmd_logs "$@" ;;
    backup)   cmd_backup ;;
    restore)  cmd_restore "$@" ;;
    config)   cmd_config ;;
    autostart) cmd_autostart ;;
    -h|--help|help) usage ;;
    *) usage; exit 2 ;;
  esac
}

main "$@"
