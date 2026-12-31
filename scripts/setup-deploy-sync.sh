#!/usr/bin/env bash
# setup-deploy-sync.sh — Let web/evergreen deploys install dependencies (#882).
#
# Run on the Pi as the repo owner:  ./scripts/setup-deploy-sync.sh
# setup.sh runs it on new installs. Idempotent. Needs sudo.
#
# The helmlog service can't write .venv (it belongs to the repo owner), so:
#   1. sudoers: helmlog may run one exact `uv sync` command as the repo owner
#   2. .venv is handed back to the owner (a root-run unit left files in it)
#   3. that unit stops writing bytecode into .venv

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OWNER="$(stat -c '%U' "$PROJECT_DIR")"
OWNER_HOME="$(getent passwd "$OWNER" | cut -d: -f6)"
UV_BIN="$OWNER_HOME/.local/bin/uv"
[ -x "$UV_BIN" ] || { echo "ERROR: uv not found at $UV_BIN" >&2; exit 1; }

# 1. Validate before installing: a broken sudoers file can lock sudo out.
# The arguments must match _sync_dependencies() in src/helmlog/deploy.py.
RULE="$(mktemp)"
trap 'rm -f "$RULE"' EXIT
echo "helmlog ALL=($OWNER) NOPASSWD: $UV_BIN sync --frozen --project $PROJECT_DIR" > "$RULE"
sudo visudo -cf "$RULE" >/dev/null
sudo install -o root -g root -m 440 "$RULE" /etc/sudoers.d/helmlog-deploy
echo "sudoers rule installed"

# 2. Only touches files the owner doesn't already have.
sudo find "$PROJECT_DIR/.venv" ! -user "$OWNER" -exec chown -h "$OWNER:$OWNER" {} +
echo ".venv ownership OK"

# 3. Drop-in, so it also reaches Pis whose unit predates this script.
DROPIN=/etc/systemd/system/helmlog-gpsclock.service.d
sudo mkdir -p "$DROPIN"
printf '[Service]\nEnvironment=PYTHONDONTWRITEBYTECODE=1\n' | \
    sudo tee "$DROPIN/no-bytecode.conf" >/dev/null
sudo systemctl daemon-reload

# Prove it end to end as the service user.
sudo -u helmlog sudo -n -u "$OWNER" "$UV_BIN" sync --frozen --project "$PROJECT_DIR"
echo "OK: deploys can install dependencies"
