#!/usr/bin/env bash
set -Eeuo pipefail

SOURCE_ARCHIVE="https://github.com/si-elon/rainforce/archive/refs/heads/main.tar.gz"
EXPECTED_VERSION="0.1.0"
APP_PARENT="$HOME/.local/opt"
APP_DIR="$HOME/.local/opt/rainforce"
SERVICE="rainforce.service"
LEGACY_SERVICE="sat-command-center.service"
APP_URL="http://127.0.0.1:4173"
DATA_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}"
DATA_DIR="$DATA_ROOT/rainforce"
DB_PATH="${RAINFORCE_DB_PATH:-$DATA_DIR/rainforce.sqlite}"
DB_DIR="$(dirname "$DB_PATH")"
LEGACY_DB_PATH="$DATA_ROOT/sat-command-center/sat.sqlite"
SERVICE_FILE="$HOME/.config/systemd/user/$SERVICE"

fail(){ printf '\nERROR: %s\n' "$*" >&2; exit 1; }
step(){ printf '\n==> %s\n' "$*"; }

[[ "$(uname -s)" == Linux ]] || fail "Rainforce supports Linux desktop systems such as Omarchy."
for cmd in curl tar systemctl; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Missing '$cmd'. Install it with your package manager and rerun."
done
systemctl --user show-environment >/dev/null 2>&1 || fail "No systemd user session. Run this from your logged-in desktop session."

if ! command -v bun >/dev/null 2>&1; then
  if [[ ! -x "$HOME/.bun/bin/bun" ]]; then
    step "Installing Bun in your user account. Rainforce will not uninstall or modify it later."
    curl -fsSL https://bun.sh/install | bash
    [[ -x "$HOME/.bun/bin/bun" ]] || fail "Bun installation did not complete."
  fi
  export PATH="$HOME/.bun/bin:$PATH"
fi
BUN_BIN="$(command -v bun || true)"
[[ -x "$BUN_BIN" ]] || fail "Bun is not available. Open a new terminal and rerun this installer."

mkdir -p "$APP_PARENT" "$DB_DIR" "$HOME/.config/systemd/user"
[[ ! -L "$APP_DIR" ]] || fail "Refusing to install through a symlinked application directory: $APP_DIR"
[[ ! -e "$APP_DIR" || -d "$APP_DIR" ]] || fail "The application path is not a directory: $APP_DIR"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/rainforce.XXXXXX")"
STAGE="$(mktemp -d "$APP_PARENT/.rainforce-install.XXXXXX")"
DEPLOYED=0
BACKED_UP=0
SERVICE_WAS_ACTIVE=0
HAD_SERVICE_FILE=0
SERVICE_CHANGED=0
SUCCEEDED=0
UNIT_TMP=""
cleanup() {
  if [[ "$SUCCEEDED" -eq 0 ]]; then
    if [[ "$DEPLOYED" -eq 1 ]]; then
      systemctl --user stop "$SERVICE" >/dev/null 2>&1 || true
      rm -rf -- "$APP_DIR"
    fi
    if [[ "$BACKED_UP" -eq 1 && -d "$STAGE/previous" ]]; then
      mv -- "$STAGE/previous" "$APP_DIR"
    fi
    if [[ "$SERVICE_CHANGED" -eq 1 ]]; then
      if [[ "$HAD_SERVICE_FILE" -eq 1 && -f "$STAGE/previous-service" ]]; then
        mv -- "$STAGE/previous-service" "$SERVICE_FILE"
      else
        rm -f -- "$SERVICE_FILE"
      fi
      systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi
    if [[ "$SERVICE_WAS_ACTIVE" -eq 1 ]]; then
      systemctl --user start "$SERVICE" >/dev/null 2>&1 || true
    fi
  fi
  rm -rf -- "$TMP"
  rm -rf -- "$STAGE"
  [[ -z "$UNIT_TMP" ]] || rm -f -- "$UNIT_TMP"
}
trap cleanup EXIT
step "Downloading the Rainforce source."
curl -fL --retry 3 "$SOURCE_ARCHIVE" -o "$TMP/source.tar.gz"
tar -xzf "$TMP/source.tar.gz" -C "$TMP"
APP_SOURCE="$TMP/rainforce-main/rainforce"
[[ -f "$APP_SOURCE/package.json" ]] || fail "The source archive does not contain the Rainforce application."
SOURCE_VERSION="$(cd "$APP_SOURCE" && "$BUN_BIN" -e 'console.log((await Bun.file("package.json").json()).version)')"
[[ "$SOURCE_VERSION" == "$EXPECTED_VERSION" ]] ||
fail "Expected Rainforce $EXPECTED_VERSION source, but the archive contains version $SOURCE_VERSION."

step "Preparing Rainforce $EXPECTED_VERSION. Existing study data is kept."
mkdir "$STAGE/new"
cp -a "$APP_SOURCE/." "$STAGE/new/"
(cd "$STAGE/new" && "$BUN_BIN" run build)

if systemctl --user is-active --quiet "$SERVICE"; then SERVICE_WAS_ACTIVE=1; fi
if [[ -f "$SERVICE_FILE" ]]; then
  cp -p -- "$SERVICE_FILE" "$STAGE/previous-service"
  HAD_SERVICE_FILE=1
fi

step "Stopping legacy service and migrating existing study data."
systemctl --user disable --now "$LEGACY_SERVICE" >/dev/null 2>&1 || true
systemctl --user stop "$SERVICE" >/dev/null 2>&1 || true
export RAINFORCE_DB_PATH="$DB_PATH"
bash "$STAGE/new/scripts/migrate-data.sh" || fail "The Rainforce database migration failed."

if [[ -d "$APP_DIR" ]]; then
  BACKED_UP=1
  mv -- "$APP_DIR" "$STAGE/previous"
fi
DEPLOYED=1
mv -- "$STAGE/new" "$APP_DIR"

step "Installing and starting the Rainforce user service."
UNIT_TMP="$(mktemp "$HOME/.config/systemd/user/.rainforce.service.XXXXXX")"
cat > "$UNIT_TMP" <<UNIT
[Unit]
Description=Rainforce local SAT and IELTS learning system
After=default.target

[Service]
Type=simple
WorkingDirectory=$APP_DIR
ExecStart=$BUN_BIN run server/index.ts
Restart=on-failure
RestartSec=3
UMask=0077
Environment=HOST=127.0.0.1
Environment=PORT=4173
Environment=NODE_ENV=production
Environment=XDG_DATA_HOME=$DATA_ROOT
Environment=RAINFORCE_DB_PATH=$DB_PATH
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=read-only
ReadWritePaths=$DB_DIR

[Install]
WantedBy=default.target
UNIT
mv -f -- "$UNIT_TMP" "$SERVICE_FILE"
SERVICE_CHANGED=1

systemctl --user daemon-reload
systemctl --user enable --now "$SERVICE"

for _ in $(seq 1 30); do
  if curl --silent --show-error --fail "$APP_URL/api/health" >/dev/null 2>&1; then
    SUCCEEDED=1
    step "Removing obsolete Rainforce application files and PostgreSQL config."
    if ! rm -rf -- "$DATA_DIR/source" ||
      ! rm -f -- "$DATA_DIR/rainforce-api" "$DATA_DIR/content-seed.json" "$DATA_DIR/.env"; then
      fail "Rainforce is running, but some old application files could not be removed from $DATA_DIR."
    fi
    rm -f -- "$HOME/.config/systemd/user/$LEGACY_SERVICE"
    systemctl --user daemon-reload >/dev/null 2>&1 || true
    step "Rainforce $EXPECTED_VERSION is installed and healthy."
    printf 'App:      %s\n' "$APP_URL"
    printf 'Files:    %s\n' "$APP_DIR"
    printf 'Database: %s\n' "$DB_PATH"
    printf 'Service:  systemctl --user status %s\n' "$SERVICE"
    printf 'Logs:     journalctl --user -u %s -n 100 --no-pager\n' "$SERVICE"
    if [[ -f "$LEGACY_DB_PATH" ]]; then
      printf 'Legacy data backup retained at: %s\n' "$LEGACY_DB_PATH"
    fi
    if command -v xdg-open >/dev/null 2>&1; then xdg-open "$APP_URL" >/dev/null 2>&1 & disown || true; fi
    exit 0
  fi
  sleep 1
done
systemctl --user status "$SERVICE" --no-pager || true
fail "Rainforce did not become healthy. Inspect logs with: journalctl --user -u $SERVICE -n 100 --no-pager"
