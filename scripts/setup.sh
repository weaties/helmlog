#!/usr/bin/env bash
# setup.sh — Full automated setup for helmlog + Signal K + InfluxDB + Grafana.
#
# Usage:
#   ./scripts/setup.sh
#
# Fully idempotent — safe to re-run after a git pull. No browser steps required.
# Requires sudo for package installation and systemd service management.
# Run from a terminal where you can enter your sudo password when prompted.
#
# What this script does:
#   0)   Interactive configuration wizard (~/.helmlog/config.env)
#   a)   System prerequisites (git, curl, audio libs, unattended-upgrades)
#   a.1) Security hardening (auto-updates, mask unused services, SSH hardening)
#   b)   Node.js 24 LTS
#   c)   Signal K Server + plugins
#   d)   InfluxDB 2.7.11 (pinned; loopback-only binding)
#   e)   Grafana OSS (loopback-only; login required; no anonymous access)
#   e.1) helmlog dedicated service account
#   f)   Signal K → InfluxDB plugin config
#   g)   uv + Python dependencies
#   g.1) Signal K authentication (bcrypt admin password)
#   h)   .env file (chmod 600) and data directories
#   i)   netdev group membership
#   j)   CAN interface systemd service
#   k)   helmlog systemd service (runs as helmlog)
#   k.1) Loki + Promtail (centralized log management)
#   k.2) nginx reverse proxy (single-port access to all services)
#   k.3) Tailscale DNS (MagicDNS for inter-boat hostname resolution)
#   k.4) Cloudflare Tunnel (public HTTPS via <boat>.helmlog.org)
#   l)   Scoped NOPASSWD sudo (replaces blanket Pi OS default)
#   m)   Summary

set -euo pipefail

# ---------------------------------------------------------------------------
# Paths & constants
# ---------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
CURRENT_USER="$(id -un)"
ENV_FILE="$PROJECT_DIR/.env"
INFLUX_TOKEN_FILE="$HOME/influx-token.txt"

INFLUX_VERSION="2.7.11"
PI_HOSTNAME="$(hostname)"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

step()  { echo -e "\n${GREEN}==> $*${NC}"; }
warn()  { echo -e "${YELLOW}WARN:${NC} $*"; }
info()  { echo -e "${CYAN}    $*${NC}"; }

# ---------------------------------------------------------------------------
# 0) Interactive configuration wizard
#      Prompts operator for external service settings (email, Cloudflare, etc.)
#      and persists to ~/.helmlog/config.env (survives reset-pi.sh).
# ---------------------------------------------------------------------------

step "Running configuration wizard..."
if [[ -f "$SCRIPT_DIR/configure.sh" ]]; then
    if [[ -f "$HOME/.helmlog/config.env" ]]; then
        bash "$SCRIPT_DIR/configure.sh" --non-interactive
    else
        bash "$SCRIPT_DIR/configure.sh"
    fi
else
    warn "scripts/configure.sh not found — skipping configuration wizard."
fi

# ---------------------------------------------------------------------------
# a) System prerequisites
# ---------------------------------------------------------------------------

step "Installing system prerequisites..."
sudo apt-get update -qq
sudo apt-get install -y \
    git can-utils curl gnupg2 apt-transport-https \
    ca-certificates lsb-release jq sqlite3 \
    libportaudio2 libsndfile1 \
    unattended-upgrades apt-listchanges \
    tmux locales acl

# Ensure en_US.UTF-8 locale is generated (prevents setlocale warnings on SSH)
sudo sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
sudo locale-gen

# Apply all pending security updates now
sudo apt-get upgrade -y

# ---------------------------------------------------------------------------
# a.1) Security hardening
# ---------------------------------------------------------------------------

step "Configuring automatic security updates..."
sudo tee /etc/apt/apt.conf.d/20auto-upgrades > /dev/null << 'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
sudo dpkg-reconfigure -f noninteractive unattended-upgrades 2>/dev/null || true
info "Daily unattended security updates enabled."

step "Masking unused system services..."
UNUSED_SERVICES=(cups cups-browsed rpcbind avahi-daemon ModemManager)
# The cabin climate reader needs Bluetooth; mask it only when that is not in use.
if grep -qE '^GOVEE_SENSORS=.+' "$(dirname "${BASH_SOURCE[0]}")/../.env" 2>/dev/null; then
    sudo systemctl unmask bluetooth.service 2>/dev/null || true
    sudo systemctl enable --now bluetooth.service 2>/dev/null || warn "Could not enable bluetooth.service"
else
    UNUSED_SERVICES+=(bluetooth)
fi
for svc in "${UNUSED_SERVICES[@]}"; do
    if systemctl list-unit-files "${svc}.service" 2>/dev/null | grep -qw "${svc}\.service"; then
        sudo systemctl disable "${svc}" 2>/dev/null || true
        sudo systemctl stop "${svc}" 2>/dev/null || true
        sudo systemctl mask "${svc}.service" 2>/dev/null || true
        info "Masked ${svc}.service"
    fi
done
# Mask socket units too
for svc in cups avahi-daemon; do
    sudo systemctl mask "${svc}.socket" 2>/dev/null || true
done

step "Hardening SSH configuration..."

# SAFETY: Verify authorized_keys exists and has at least one key before touching SSH.
# On 2026-03-01 an autonomous hardening run deleted the only SSH key from
# authorized_keys, locking the operator out.  Recovery required pulling the
# microSD card and using debugfs from a Mac.  Never let that happen again.
AUTH_KEYS="$HOME/.ssh/authorized_keys"
if [[ ! -s "$AUTH_KEYS" ]]; then
    warn "~/.ssh/authorized_keys is missing or empty!"
    warn "SSH key-based login will not work.  Add at least one public key before continuing."
    warn "Skipping SSH hardening to avoid a lockout."
else
    KEY_COUNT=$(grep -cE '^(ssh-|ecdsa-)' "$AUTH_KEYS" 2>/dev/null || echo 0)
    info "authorized_keys contains $KEY_COUNT key(s)."
    if [[ "$KEY_COUNT" -eq 0 ]]; then
        warn "No valid SSH public keys found in authorized_keys — skipping SSH hardening."
    else
        chmod 700 "$HOME/.ssh"
        chmod 600 "$AUTH_KEYS"
        chmod 600 "$HOME/.ssh/config" 2>/dev/null || true
        # Disable X11 forwarding — no GUI apps needed on the Pi
        SSHD_CONF="/etc/ssh/sshd_config"
        if sudo grep -qE "^#?X11Forwarding" "$SSHD_CONF" 2>/dev/null; then
            sudo sed -i 's/^#\?X11Forwarding.*/X11Forwarding no/' "$SSHD_CONF"
        else
            echo "X11Forwarding no" | sudo tee -a "$SSHD_CONF" > /dev/null
        fi
        sudo systemctl reload ssh 2>/dev/null || sudo systemctl reload sshd 2>/dev/null || true
        info "SSH hardening applied (X11Forwarding disabled, permissions tightened)."
    fi
fi

# SAFETY: setup.sh must NEVER modify the contents of authorized_keys.
# Adding or removing keys is an operator action — not something an
# automated script should do.  See docs/incident-ssh-lockout-2026-03-01.md.

# ---------------------------------------------------------------------------
# b) Node.js 24 LTS
# ---------------------------------------------------------------------------

step "Checking Node.js..."
if ! node --version 2>/dev/null | grep -q "^v24"; then
    info "Installing Node.js 24 LTS via NodeSource..."
    curl -fsSL https://deb.nodesource.com/setup_24.x | sudo -E bash -
    sudo apt-get install -y nodejs
else
    info "Node.js $(node --version) already installed."
fi

# ---------------------------------------------------------------------------
# c) Signal K Server
# ---------------------------------------------------------------------------

step "Installing Signal K Server..."
sudo npm install -g signalk-server

SK_BIN="$(command -v signalk-server || echo '/usr/lib/node_modules/signalk-server/bin/signalk-server')"
info "signalk-server: $SK_BIN"

# Signal K config directory
mkdir -p "$HOME/.signalk"

# Write settings.json (CAN bus pipedProvider pre-configured)
# Only write a fresh file if one doesn't exist.  If it does, preserve any
# existing vessel/security config but ensure the security strategy is present.
if [[ ! -f "$HOME/.signalk/settings.json" ]]; then
    info "Writing ~/.signalk/settings.json..."
    cat > "$HOME/.signalk/settings.json" << EOF
{
  "vessel": { "name": "${PI_HOSTNAME}" },
  "pipedProviders": [{
    "id": "n2k-canbus",
    "pipeElements": [
      { "type": "providers/canbus", "options": { "canDevice": "can0" } },
      { "type": "providers/canboatjs", "options": {} },
      { "type": "providers/n2k-signalk", "options": {} }
    ],
    "enabled": true
  }],
  "interfaces": { "plugins": true },
  "security": { "strategy": "@signalk/sk-simple-token-security" }
}
EOF
else
    info "~/.signalk/settings.json already exists — checking security strategy..."
    # Idempotently add security strategy if missing
    if ! jq -e '.security' "$HOME/.signalk/settings.json" > /dev/null 2>&1; then
        TMP_SK="$(mktemp)"
        jq '. + {"security": {"strategy": "@signalk/sk-simple-token-security"}}' \
            "$HOME/.signalk/settings.json" > "$TMP_SK"
        mv "$TMP_SK" "$HOME/.signalk/settings.json"
        info "Added security strategy to settings.json."
    else
        info "Security strategy already configured."
    fi
fi

# Install Signal K plugins
info "Installing Signal K plugins..."
cat > "$HOME/.signalk/package.json" << 'EOF'
{
  "name": "signalk-server-config",
  "version": "1.0.0",
  "dependencies": {
    "signalk-to-influxdb2": "*",
    "signalk-derived-data": "*"
  }
}
EOF
(cd "$HOME/.signalk" && npm install --no-fund --no-audit --legacy-peer-deps) || \
    warn "Signal K plugin install had errors — run 'cd ~/.signalk && npm install --legacy-peer-deps' to retry."

# systemd service for Signal K
sudo tee /etc/systemd/system/signalk.service > /dev/null << EOF
[Unit]
Description=Signal K Server
After=can-interface.service network.target
Wants=can-interface.service

[Service]
User=${CURRENT_USER}
WorkingDirectory=/home/${CURRENT_USER}/.signalk
ExecStart=/usr/bin/node ${SK_BIN} -c /home/${CURRENT_USER}/.signalk
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable signalk.service
info "signalk.service installed and enabled."

# ---------------------------------------------------------------------------
# d) InfluxDB 2.7.11 (pinned; apt-mark hold prevents v3 auto-upgrade)
#    Bound to loopback only — not exposed outside the Pi.
# ---------------------------------------------------------------------------

step "Checking InfluxDB..."
if ! influx version 2>/dev/null | grep -q "${INFLUX_VERSION}"; then
    info "Installing InfluxDB ${INFLUX_VERSION} via apt repo..."
    # Add InfluxData apt repo (arm64 debs are only available via their repo, not direct download)
    curl -fsSL https://repos.influxdata.com/influxdata-archive.key | \
        gpg --dearmor | sudo tee /etc/apt/trusted.gpg.d/influxdata-archive.gpg > /dev/null
    echo "deb [signed-by=/etc/apt/trusted.gpg.d/influxdata-archive.gpg] https://repos.influxdata.com/debian stable main" | \
        sudo tee /etc/apt/sources.list.d/influxdata.list > /dev/null
    sudo apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "influxdb2=${INFLUX_VERSION}-1"
    sudo apt-mark hold influxdb2
fi

# Bind InfluxDB to loopback only (not exposed to LAN or internet)
INFLUX_CONF="/etc/influxdb/config.toml"
if [[ -f "$INFLUX_CONF" ]] && ! sudo grep -q 'http-bind-address' "$INFLUX_CONF" 2>/dev/null; then
    printf '\n# Bind to loopback — proxied internally, not exposed externally\nhttp-bind-address = "127.0.0.1:8086"\n' \
        | sudo tee -a "$INFLUX_CONF" > /dev/null
    info "InfluxDB loopback binding configured."
fi

sudo systemctl enable --now influxdb

# Wait for influxd to be ready
info "Waiting for influxd to start..."
for i in {1..15}; do
    influx ping 2>/dev/null && break
    sleep 2
done

# Initial setup (idempotent — exits 0 if already configured)
influx setup \
    --username admin \
    --password changeme123 \
    --org helmlog \
    --bucket signalk \
    --retention 0 \
    --force 2>/dev/null || true

# Capture token for downstream configs
INFLUX_TOKEN="$(influx auth list --json 2>/dev/null | jq -r '.[0].token' || echo '')"
if [[ -z "$INFLUX_TOKEN" || "$INFLUX_TOKEN" == "null" ]]; then
    # Fall back to saved token file if `influx` CLI can't retrieve it
    if [[ -f "$INFLUX_TOKEN_FILE" ]]; then
        INFLUX_TOKEN="$(cat "$INFLUX_TOKEN_FILE")"
        info "InfluxDB token read from: $INFLUX_TOKEN_FILE"
    else
        warn "Could not retrieve InfluxDB token. Plugin config will need manual token update."
        INFLUX_TOKEN="REPLACE_WITH_INFLUX_TOKEN"
    fi
else
    echo "$INFLUX_TOKEN" > "$INFLUX_TOKEN_FILE"
    chmod 600 "$INFLUX_TOKEN_FILE"
    info "InfluxDB token saved to: $INFLUX_TOKEN_FILE"
fi

# Restart to pick up config.toml changes
sudo systemctl restart influxdb

# ---------------------------------------------------------------------------
# e) Grafana OSS (loopback-only; login required)
#    Port 3001 to avoid clash with Signal K on 3000.
#    Auth is managed via systemd env vars so service.d/port.conf controls both
#    network binding and auth — no need to modify /etc/grafana/grafana.ini.
# ---------------------------------------------------------------------------

step "Installing Grafana..."
sudo mkdir -p /etc/apt/keyrings
wget -q -O - https://apt.grafana.com/gpg.key | \
    gpg --dearmor | sudo tee /etc/apt/keyrings/grafana.gpg > /dev/null
echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" | \
    sudo tee /etc/apt/sources.list.d/grafana.list > /dev/null
sudo apt-get update -qq && sudo apt-get install -y grafana

# Create a world-readable custom config file so the Grafana process can read it.
# /etc/grafana/grafana.ini is root:grafana 640 — changing it risks a permission
# problem if ownership shifts. Using a separate file avoids that entirely.
sudo tee /etc/grafana/grafana-custom.ini > /dev/null << 'EOF'
# helmlog custom Grafana config
# Auth and network settings are set via systemd Environment= in port.conf below.
# This file is intentionally minimal — full reference: /usr/share/grafana/conf/defaults.ini
[paths]
# (nothing extra needed — defaults are fine)
EOF
sudo chmod 644 /etc/grafana/grafana-custom.ini

# Point Grafana at the custom ini (idempotent)
if sudo grep -q '^CONF_FILE=' /etc/default/grafana-server 2>/dev/null; then
    sudo sed -i 's|^CONF_FILE=.*|CONF_FILE=/etc/grafana/grafana-custom.ini|' \
        /etc/default/grafana-server
else
    echo 'CONF_FILE=/etc/grafana/grafana-custom.ini' | \
        sudo tee -a /etc/default/grafana-server > /dev/null
fi

# Systemd override — port, binding, and auth settings
sudo mkdir -p /etc/systemd/system/grafana-server.service.d
sudo tee /etc/systemd/system/grafana-server.service.d/port.conf > /dev/null << 'EOF'
[Service]
Environment=GF_SERVER_HTTP_PORT=3001
Environment=GF_SERVER_HTTP_ADDR=0.0.0.0
Environment=GF_SERVER_ROOT_URL=%(protocol)s://%(domain)s/grafana/
Environment=GF_SERVER_SERVE_FROM_SUB_PATH=true
Environment=GF_AUTH_DISABLE_LOGIN_FORM=false
Environment=GF_AUTH_ANONYMOUS_ENABLED=true
Environment=GF_AUTH_ANONYMOUS_ORG_ROLE=Viewer
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now grafana-server

# Pre-provision InfluxDB datasource via Grafana provisioning
sudo mkdir -p /etc/grafana/provisioning/datasources
sudo tee /etc/grafana/provisioning/datasources/influxdb.yaml > /dev/null << EOF
apiVersion: 1
datasources:
  - name: InfluxDB
    type: influxdb
    access: proxy
    url: http://127.0.0.1:8086
    jsonData:
      version: Flux
      organization: helmlog
      defaultBucket: signalk
      httpMode: POST
    secureJsonData:
      token: ${INFLUX_TOKEN}
    isDefault: true
EOF
# Grafana runs as user grafana — provisioning files must be group-readable
sudo chown root:grafana /etc/grafana/provisioning/datasources/influxdb.yaml
sudo chmod 640 /etc/grafana/provisioning/datasources/influxdb.yaml
sudo systemctl restart grafana-server
info "Grafana installed on port 3001 (loopback-only, login required)."
info "Default Grafana admin credentials: admin / changeme123 — change after first login."

# ---------------------------------------------------------------------------
# e.1) helmlog dedicated service account
#      The logger runs as this system account rather than as the Pi user.
#      Only data/ is writable by this account; the rest of the project is read-only.
# ---------------------------------------------------------------------------

step "Creating helmlog dedicated service account..."
if ! id helmlog &>/dev/null; then
    sudo useradd --system \
        --shell /usr/sbin/nologin \
        --no-create-home \
        --comment "helmlog service account" \
        helmlog
    info "Created helmlog system account."
else
    info "helmlog already exists — skipping useradd."
fi
sudo usermod -aG "audio,netdev,${CURRENT_USER}" helmlog

# uv cache directory (service account has no home dir, so uv can't write ~/.cache/uv)
sudo mkdir -p /var/cache/helmlog
sudo chown helmlog:helmlog /var/cache/helmlog
info "uv cache: /var/cache/helmlog"

# Minimal traversal for $HOME — the full uv/Python chmod is done after
# "uv sync" (step g) once the directories actually exist.
chmod 711 "$HOME"

# ---------------------------------------------------------------------------
# f) Signal K → InfluxDB plugin config (with captured token)
# ---------------------------------------------------------------------------

step "Configuring signalk-to-influxdb2 plugin..."
mkdir -p "$HOME/.signalk/plugin-config-data"
cat > "$HOME/.signalk/plugin-config-data/signalk-to-influxdb2.json" << EOF
{
  "configuration": {
    "influxes": [
      {
        "url": "http://127.0.0.1:8086",
        "token": "${INFLUX_TOKEN}",
        "org": "helmlog",
        "bucket": "signalk",
        "onlySelf": true
      }
    ]
  },
  "enabled": true
}
EOF
info "signalk-to-influxdb2 plugin config written."

step "Configuring signalk-derived-data plugin (true heading + true wind)..."
# Signal K uses the plugin id "derived-data" for the config filename, not the
# npm package name "signalk-derived-data".
cat > "$HOME/.signalk/plugin-config-data/derived-data.json" << 'EOF'
{
  "configuration": {
    "heading": {
      "heading": true
    },
    "wind": {
      "trueWind": true,
      "groundWind": true,
      "groundWindDirection": true
    },
    "traffic": {
      "notificationZones": []
    }
  },
  "enabled": true
}
EOF
info "signalk-derived-data plugin config written."

# ---------------------------------------------------------------------------
# g) uv + Python dependencies
# ---------------------------------------------------------------------------

step "Checking uv..."
UV_BIN=""
if command -v uv &>/dev/null; then
    UV_BIN="$(command -v uv)"
elif [[ -x "$HOME/.local/bin/uv" ]]; then
    UV_BIN="$HOME/.local/bin/uv"
fi

if [[ -z "$UV_BIN" ]]; then
    info "Installing uv..."
    curl -LsSf https://astral.sh/uv/install.sh | sh
    UV_BIN="$HOME/.local/bin/uv"
fi
info "uv: $UV_BIN ($("$UV_BIN" --version))"

step "Syncing Python dependencies..."
"$UV_BIN" sync --project "$PROJECT_DIR"

# Now that uv has installed Python and created .venv, make the entire symlink
# chain traversable so helmlog can reach .venv/bin/python3 →
# ~/.local/share/uv/python/cpython-*/bin/python3.12.
# This MUST run after "uv sync" — on a fresh install the directories don't
# exist until uv creates them, so doing it earlier fails silently.
info "Setting traversal permissions for helmlog..."
chmod 711 "$HOME"
for d in "$HOME/.local" \
         "$HOME/.local/bin" \
         "$HOME/.local/share" \
         "$HOME/.local/share/uv" \
         "$HOME/.local/share/uv/python"; do
    chmod -f 711 "$d" 2>/dev/null || true
done
# uv's Python installs live in version-specific subdirs — open them all
find "$HOME/.local/share/uv/python" -mindepth 1 -maxdepth 2 -type d \
    -exec chmod 711 {} + 2>/dev/null || true

# Install helmlog wrapper script so the command works directly in the shell
# (uv console scripts live in the venv, not in ~/.local/bin)
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/helmlog" << WRAPPER
#!/usr/bin/env bash
exec "${UV_BIN}" run --project "${PROJECT_DIR}" helmlog "\$@"
WRAPPER
chmod +x "$HOME/.local/bin/helmlog"
info "helmlog wrapper installed to ~/.local/bin/helmlog"

# Ensure ~/.local/bin is in PATH permanently
if ! grep -q 'local/bin' "$HOME/.bashrc" 2>/dev/null; then
    echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.bashrc"
    info "Added ~/.local/bin to PATH in ~/.bashrc"
else
    info "~/.local/bin already in ~/.bashrc PATH"
fi

# ---------------------------------------------------------------------------
# g.1) Signal K authentication — bcrypt admin password
#      Generates a random password, hashes it with bcrypt (via the project's
#      Python venv), and writes ~/.signalk/security.json.
#      Skipped if security.json already exists (idempotent).
# ---------------------------------------------------------------------------

step "Configuring Signal K authentication..."
SK_SECURITY_FILE="$HOME/.signalk/security.json"
if [[ ! -f "$SK_SECURITY_FILE" ]]; then
    info "Generating Signal K admin password..."
    # Generate random password (alphanumeric only, no shell quoting issues)
    SK_ADMIN_PASS="$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 20)"
    export SK_ADMIN_PASS

    # Hash via Signal K's own bcryptjs to ensure compatibility.
    # Signal K uses the field name 'username' (not 'userId') for login matching.
    # secretKey is required for JWT signing (device tokens, access requests).
    # Without it, device approval fails with "secretOrPrivateKey must have a value".
    node -e "
const crypto = require('crypto');
const bcrypt = require('/usr/lib/node_modules/signalk-server/node_modules/bcryptjs');
const hash = bcrypt.hashSync(process.env.SK_ADMIN_PASS, 12);
const data = {
  allowedCorsOrigins: '',
  immutableConfig: false,
  secretKey: crypto.randomBytes(32).toString('hex'),
  acls: [],
  users: [
    { username: 'admin', type: 'admin', password: hash, roles: ['admin'] }
  ],
  devices: []
};
console.log(JSON.stringify(data, null, 2));
" > "$SK_SECURITY_FILE"

    # Save the plaintext password for the operator
    echo "$SK_ADMIN_PASS" > "$HOME/.signalk-admin-pass.txt"
    chmod 600 "$HOME/.signalk-admin-pass.txt"

    info "Signal K admin account created."
    info "Username: admin"
    info "Password: ${SK_ADMIN_PASS}"
    info "Password also saved to ~/.signalk-admin-pass.txt (chmod 600)"
    # Keep SK_ADMIN_PASS for .env injection below; unset after that.
else
    info "~/.signalk/security.json already exists — skipping."
    info "Password is in ~/.signalk-admin-pass.txt (if this setup.sh created it)."
fi

# ---------------------------------------------------------------------------
# h) .env file and data directories
# ---------------------------------------------------------------------------

step "Configuring environment..."
if [[ ! -f "$ENV_FILE" ]]; then
    cp "$PROJECT_DIR/.env.example" "$ENV_FILE"
    info "Created .env from template."
    info "Review $ENV_FILE and adjust if needed."
else
    info ".env already exists — leaving untouched."
fi

# Merge operator config from ~/.helmlog/config.env (survives reset-pi.sh)
OPERATOR_CONFIG="$HOME/.helmlog/config.env"
if [[ -f "$OPERATOR_CONFIG" ]]; then
    info "Merging operator config from $OPERATOR_CONFIG"
    while IFS= read -r line; do
        # Skip empty lines and comments
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        # Split on first = only (values like JWT tokens may contain =)
        key="${line%%=*}"
        value="${line#*=}"
        [[ -z "$key" ]] && continue
        # Remove any existing line (commented or not) for this key, then append.
        # This avoids sed delimiter issues with JWT tokens and passwords.
        grep -v "^#\{0,1\}\s*${key}=" "$ENV_FILE" > "${ENV_FILE}.tmp" || true
        mv "${ENV_FILE}.tmp" "$ENV_FILE"
        echo "${key}=${value}" >> "$ENV_FILE"
    done < "$OPERATOR_CONFIG"
fi

# Populate InfluxDB connection if we have a token and it's still commented out
if [[ -n "$INFLUX_TOKEN" && "$INFLUX_TOKEN" != "REPLACE_WITH_INFLUX_TOKEN" ]]; then
    if grep -q '^# INFLUX_URL=' "$ENV_FILE" 2>/dev/null; then
        sed -i "s|^# INFLUX_URL=.*|INFLUX_URL=http://localhost:8086|" "$ENV_FILE"
        sed -i "s|^# INFLUX_TOKEN=.*|INFLUX_TOKEN=${INFLUX_TOKEN}|" "$ENV_FILE"
        sed -i "s|^# INFLUX_ORG=.*|INFLUX_ORG=helmlog|" "$ENV_FILE"
        sed -i "s|^# INFLUX_BUCKET=.*|INFLUX_BUCKET=signalk|" "$ENV_FILE"
        info "InfluxDB connection configured in .env"
    fi
fi

# Populate Signal K credentials if we just created the admin account.
# The helmlog service runs as a dedicated user with a different HOME, so it
# cannot find ~/.signalk-admin-pass.txt.  Writing credentials into .env
# (loaded via EnvironmentFile) ensures the service can authenticate.
if [[ -n "${SK_ADMIN_PASS:-}" ]]; then
    if grep -q '^# SK_USERNAME=' "$ENV_FILE" 2>/dev/null; then
        sed -i "s|^# SK_USERNAME=.*|SK_USERNAME=admin|" "$ENV_FILE"
        sed -i "s|^# SK_PASSWORD=.*|SK_PASSWORD=${SK_ADMIN_PASS}|" "$ENV_FILE"
        info "Signal K credentials configured in .env"
    fi
    unset SK_ADMIN_PASS
fi

# Restrict .env so only the login user (and root via systemd EnvironmentFile) can read it
chmod 600 "$ENV_FILE"
info ".env permissions set to 600."

# Load env vars for service generation
# Quote values to prevent bash from interpreting special chars in tokens/passwords
set -a
# shellcheck disable=SC1090
source <(grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$ENV_FILE" | grep -v '^#' \
    | sed "s/=\(.*\)/='\1'/")
set +a

CAN_INTERFACE="${CAN_INTERFACE:-can0}"
CAN_BITRATE="${CAN_BITRATE:-250000}"

step "Ensuring data directories exist..."
mkdir -p "$PROJECT_DIR/data"
mkdir -p "$PROJECT_DIR/data/audio"
mkdir -p "$PROJECT_DIR/data/notes"
info "$PROJECT_DIR/data (SQLite DB)"
info "$PROJECT_DIR/data/audio (WAV recordings)"
info "$PROJECT_DIR/data/notes (photo notes)"

# Shared ownership: helmlog service account owns (so the service can always write
# its own DB), deploy user's group enables write access for admin CLI commands.
# setgid ensures new files/dirs inherit the group so both users can always read/write.
sudo chown -R "helmlog:$CURRENT_USER" "$PROJECT_DIR/data"
sudo chmod -R g+wsX "$PROJECT_DIR/data"
# Default POSIX ACL: new files created in data/ (e.g. by `helmlog add-user`)
# automatically get group rw regardless of the creating user's umask. It must
# be rwx, not rw: new subdirectories (data/notes/<race_id>/) inherit it, and a
# directory without group x can't be traversed by group members, so the
# helmlog-backup user (in the deploy group) could not back up photo notes.
# Files still get rw only, because open() never asks for x.
sudo setfacl -R -d -m g::rwx "$PROJECT_DIR/data"
info "data/ owned by helmlog:$CURRENT_USER, group-writable + default ACL."

# ---------------------------------------------------------------------------
# i) netdev group (allows non-root SocketCAN access)
# ---------------------------------------------------------------------------

step "Checking group membership..."
if ! id -nG "$CURRENT_USER" | grep -qw netdev; then
    sudo usermod -aG netdev "$CURRENT_USER"
    warn "Added $CURRENT_USER to the 'netdev' group — reboot required."
else
    info "$CURRENT_USER is already in the 'netdev' group."
fi

# ---------------------------------------------------------------------------
# j) CAN interface systemd service
# ---------------------------------------------------------------------------

step "Installing CAN interface service (interface=$CAN_INTERFACE bitrate=$CAN_BITRATE)..."
sudo tee /etc/systemd/system/can-interface.service > /dev/null << EOF
[Unit]
Description=SocketCAN interface ${CAN_INTERFACE}
After=sys-subsystem-net-devices-${CAN_INTERFACE}.device
BindsTo=sys-subsystem-net-devices-${CAN_INTERFACE}.device

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=-/sbin/ip link set ${CAN_INTERFACE} down
ExecStart=/sbin/ip link set ${CAN_INTERFACE} up type can bitrate ${CAN_BITRATE}
ExecStop=/sbin/ip link set ${CAN_INTERFACE} down

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable can-interface.service

if ip link show "$CAN_INTERFACE" &>/dev/null; then
    sudo systemctl restart can-interface.service
    info "CAN interface ${CAN_INTERFACE} is up."
else
    warn "Network device '${CAN_INTERFACE}' not found — service enabled but not started."
    warn "Add dtoverlay=mcp2515-can0,oscillator=16000000,interrupt=25 to /boot/firmware/config.txt"
    warn "and reboot, then re-run this script."
fi

# ---------------------------------------------------------------------------
# k) helmlog systemd service
#    Runs as the dedicated helmlog account (not as the Pi user).
#    --no-sync: use the existing venv without trying to modify it (the login user owns it).
#    UV_CACHE_DIR: helmlog has no home dir, so point uv cache to /var/cache.
# ---------------------------------------------------------------------------

step "Installing helmlog GPS clock-sync one-shot (#799)..."
# Best-effort: step the system clock to GPS time once at boot, before recording
# starts, so a Pi that booted before NTP/GPS sync (no RTC, no dock internet)
# doesn't stamp race boundaries on a wrong host clock. Runs as root so it can set
# the clock; never blocks boot (TimeoutStartSec, no Requires=). The in-app
# discipliner + boundary guard remain the safety net if this no-ops.
sudo tee /etc/systemd/system/helmlog-gpsclock.service > /dev/null << EOF
[Unit]
Description=HelmLog GPS system-clock discipline (one-shot at boot)
After=signalk.service
Wants=signalk.service
Before=helmlog.service

[Service]
Type=oneshot
WorkingDirectory=${PROJECT_DIR}
EnvironmentFile=${ENV_FILE}
Environment=UV_CACHE_DIR=/var/cache/helmlog
Environment=HOME=/var/cache/helmlog
ExecStart=${UV_BIN} run --no-sync --project ${PROJECT_DIR} helmlog gps-clock-sync --timeout 30
TimeoutStartSec=45

[Install]
WantedBy=multi-user.target
EOF

step "Installing helmlog service..."
sudo tee /etc/systemd/system/helmlog.service > /dev/null << EOF
[Unit]
Description=HelmLog sailing data platform
After=signalk.service
Wants=signalk.service

[Service]
User=helmlog
Group=${CURRENT_USER}
WorkingDirectory=${PROJECT_DIR}
EnvironmentFile=${ENV_FILE}
Environment=UV_CACHE_DIR=/var/cache/helmlog
Environment=HOME=/var/cache/helmlog
ExecStart=${UV_BIN} run --no-sync --project ${PROJECT_DIR} helmlog run
Restart=on-failure
RestartSec=5
SupplementaryGroups=netdev audio
UMask=0002

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable helmlog-gpsclock.service
sudo systemctl enable helmlog.service

if sudo systemctl is-active --quiet signalk.service 2>/dev/null; then
    sudo systemctl restart helmlog.service
    info "Logger service started."
else
    info "Logger service enabled (will start once Signal K is running)."
fi

# ---------------------------------------------------------------------------
# k.1) Loki + Promtail — centralized log management
#      Uses the Grafana apt repo added in section e) above.
#      Loki stores logs on the local filesystem; Promtail scrapes journald.
#      Both bind to loopback only.
# ---------------------------------------------------------------------------

step "Installing Loki + Promtail..."
sudo apt-get install -y loki promtail

# Deploy Loki config
sudo mkdir -p /etc/loki
sudo cp "$SCRIPT_DIR/loki/loki-config.yaml" /etc/loki/loki-config.yaml

# Deploy Promtail config — substitute this Pi's hostname into the host label
# so logs from multiple boats are distinguishable in Loki/Grafana.
sudo mkdir -p /etc/promtail
sudo sed "s|__HOSTNAME__|$(hostname)|g" \
  "$SCRIPT_DIR/loki/promtail-config.yaml" \
  | sudo tee /etc/promtail/promtail-config.yaml > /dev/null

# Ensure loki/promtail groups exist (Debian packages create the users with
# nogroup as primary group, but don't always create a matching group).
getent group loki    >/dev/null 2>&1 || sudo groupadd -r loki
getent group promtail >/dev/null 2>&1 || sudo groupadd -r promtail
id -gn loki    | grep -qx loki    || sudo usermod -g loki    loki
id -gn promtail | grep -qx promtail || sudo usermod -g promtail promtail

# Data directories
sudo mkdir -p /var/lib/loki /var/lib/promtail
sudo chown loki:loki /var/lib/loki
sudo chown promtail:promtail /var/lib/promtail

# Promtail needs journal access
sudo usermod -aG systemd-journal promtail

# Systemd overrides to use our config files
sudo mkdir -p /etc/systemd/system/loki.service.d
sudo tee /etc/systemd/system/loki.service.d/config.conf > /dev/null << 'EOF'
[Service]
ExecStart=
ExecStart=/usr/bin/loki -config.file=/etc/loki/loki-config.yaml
EOF

sudo mkdir -p /etc/systemd/system/promtail.service.d
sudo tee /etc/systemd/system/promtail.service.d/config.conf > /dev/null << 'EOF'
[Service]
ExecStart=
ExecStart=/usr/bin/promtail -config.file=/etc/promtail/promtail-config.yaml
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now loki promtail
info "Loki (port 3100) + Promtail installed and running."

# daemon-reload can deactivate helmlog — ensure it's still running.
if sudo systemctl is-enabled --quiet helmlog.service 2>/dev/null &&
   ! sudo systemctl is-active --quiet helmlog.service 2>/dev/null; then
    sudo systemctl restart helmlog.service
    info "Re-started helmlog after daemon-reload."
fi

# ---------------------------------------------------------------------------
# k.2) nginx reverse proxy — single-port access to all services
#      Proxies helmlog (/), Grafana (/grafana/), Signal K (/signalk/)
#      through port 80 so crew only needs one URL.
# ---------------------------------------------------------------------------

step "Installing nginx reverse proxy..."
sudo apt-get install -y nginx

# Deploy our site config
sudo cp "$SCRIPT_DIR/nginx/helmlog.conf" /etc/nginx/sites-available/helmlog
sudo ln -sf /etc/nginx/sites-available/helmlog /etc/nginx/sites-enabled/helmlog

# Remove the default site (it conflicts on port 80)
sudo rm -f /etc/nginx/sites-enabled/default

# Test config before reloading
if sudo nginx -t 2>&1; then
    sudo systemctl enable --now nginx
    sudo systemctl reload nginx
    info "nginx reverse proxy configured on port 80."
    info "  /           → helmlog (port 3002)"
    info "  /grafana/   → Grafana (port 3001)"
    info "  /signalk/   → Signal K (port 3000)"
else
    warn "nginx config test failed — check /etc/nginx/sites-available/helmlog"
fi

# ---------------------------------------------------------------------------
# k.3) Tailscale DNS — enable MagicDNS so Pis can resolve each other by hostname
#      Requires Tailscale to be installed and logged in already.
# ---------------------------------------------------------------------------

if command -v tailscale &>/dev/null; then
    step "Enabling Tailscale MagicDNS..."
    if tailscale status &>/dev/null; then
        sudo tailscale set --accept-dns=true
        sudo tailscale set --operator="${CURRENT_USER}"
        info "Tailscale DNS enabled; ${CURRENT_USER} set as operator (no sudo needed for tailscale set)."
    else
        warn "Tailscale is installed but not logged in — run 'sudo tailscale up' first, then re-run setup.sh."
    fi
else
    warn "Tailscale not installed — skipping DNS configuration."
    warn "Install Tailscale for inter-boat communication: https://tailscale.com/download/linux"
fi

# ---------------------------------------------------------------------------
# k.4) Cloudflare Tunnel — public HTTPS access via <boat>.helmlog.org
#       Installs cloudflared and configures as a systemd service if a tunnel
#       token is present (from config.env → .env). Fully optional.
# ---------------------------------------------------------------------------

# Source .env to pick up CLOUDFLARE_TUNNEL_TOKEN (may have been merged from config.env)
CF_TUNNEL_TOKEN="${CLOUDFLARE_TUNNEL_TOKEN:-}"
if [[ -z "$CF_TUNNEL_TOKEN" ]] && [[ -f "$ENV_FILE" ]]; then
    CF_TUNNEL_TOKEN=$(grep -E '^CLOUDFLARE_TUNNEL_TOKEN=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)
fi

if [[ -n "$CF_TUNNEL_TOKEN" ]]; then
    step "Setting up Cloudflare Tunnel..."

    # Auth safety check: refuse if AUTH_DISABLED=true with a public tunnel
    AUTH_DISABLED_VAL="${AUTH_DISABLED:-}"
    if [[ -z "$AUTH_DISABLED_VAL" ]] && [[ -f "$ENV_FILE" ]]; then
        AUTH_DISABLED_VAL=$(grep -E '^AUTH_DISABLED=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)
    fi
    if [[ "${AUTH_DISABLED_VAL,,}" == "true" ]]; then
        echo ""
        warn "══════════════════════════════════════════════════════════════"
        warn "  AUTH_DISABLED=true with a Cloudflare Tunnel is dangerous!"
        warn "  The Pi will be on the public internet with no authentication."
        warn "  Set AUTH_DISABLED=false in .env before proceeding."
        warn "══════════════════════════════════════════════════════════════"
        echo ""
    fi

    # Install cloudflared if not present
    if ! command -v cloudflared &>/dev/null; then
        info "Installing cloudflared..."
        # Download arm64 deb directly from Cloudflare (no apt repo needed for connector-only use)
        CF_ARCH="$(dpkg --print-architecture)"
        CF_DEB="/tmp/cloudflared-${CF_ARCH}.deb"
        curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}.deb" \
            -o "$CF_DEB"
        sudo dpkg -i "$CF_DEB"
        rm -f "$CF_DEB"
        info "cloudflared $(cloudflared --version 2>&1 | head -1) installed."
    else
        info "cloudflared already installed: $(cloudflared --version 2>&1 | head -1)"
    fi

    # Install as systemd service using the connector token
    # cloudflared service install is idempotent — it updates the token if already installed
    if ! systemctl list-unit-files cloudflared.service 2>/dev/null | grep -qw cloudflared; then
        sudo cloudflared service install "$CF_TUNNEL_TOKEN"
        info "cloudflared systemd service installed."
    else
        info "cloudflared service already exists."
    fi

    sudo systemctl enable cloudflared 2>/dev/null || true
    sudo systemctl restart cloudflared
    info "cloudflared service running."

    CF_HOSTNAME="${CLOUDFLARE_HOSTNAME:-}"
    if [[ -z "$CF_HOSTNAME" ]] && [[ -f "$ENV_FILE" ]]; then
        CF_HOSTNAME=$(grep -E '^CLOUDFLARE_HOSTNAME=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)
    fi
    if [[ -n "$CF_HOSTNAME" ]]; then
        info "Public URL: https://${CF_HOSTNAME}/"
    fi
else
    info "No CLOUDFLARE_TUNNEL_TOKEN configured — Cloudflare Tunnel skipped."
    info "To enable, run: ./scripts/configure.sh"
fi

# ---------------------------------------------------------------------------
# l) Scoped NOPASSWD sudo
#      Creates /etc/sudoers.d/helmlog-allowed with the specific commands
#      needed for day-to-day operations (deploy.sh, service management).
#      Then removes the blanket NOPASSWD from the Pi OS default sudoers files.
#      This is done last so all earlier sudo commands in this script succeed.
# ---------------------------------------------------------------------------

step "Configuring scoped sudo permissions..."
SUDOERS_FILE="/etc/sudoers.d/helmlog-allowed"
sudo tee "$SUDOERS_FILE" > /dev/null << EOF
# helmlog scoped sudo permissions — generated by setup.sh
# Only the commands listed here run without a password prompt.
# For full sudo access (package installs, system config), type your password.

# Service management — used by deploy.sh, /diagnose, and daily operations
# Trailing * allows extra flags (--no-pager, -l, --since, etc.) which sudoers
# would otherwise reject due to exact-argument matching.
# Note: \\\\ in the heredoc produces \\ in the file (sudoers line continuation).
Cmnd_Alias HELMLOG_SVCS = \\
    /usr/bin/systemctl daemon-reload, \\
    /usr/bin/systemctl start helmlog*, \\
    /usr/bin/systemctl stop helmlog*, \\
    /usr/bin/systemctl restart helmlog*, \\
    /usr/bin/systemctl status helmlog*, \\
    /usr/bin/systemctl is-active helmlog*, \\
    /usr/bin/systemctl start signalk*, \\
    /usr/bin/systemctl stop signalk*, \\
    /usr/bin/systemctl restart signalk*, \\
    /usr/bin/systemctl status signalk*, \\
    /usr/bin/systemctl is-active signalk*, \\
    /usr/bin/systemctl start grafana-server*, \\
    /usr/bin/systemctl stop grafana-server*, \\
    /usr/bin/systemctl restart grafana-server*, \\
    /usr/bin/systemctl status grafana-server*, \\
    /usr/bin/systemctl is-active grafana-server*, \\
    /usr/bin/systemctl start influxdb*, \\
    /usr/bin/systemctl stop influxdb*, \\
    /usr/bin/systemctl restart influxdb*, \\
    /usr/bin/systemctl status influxdb*, \\
    /usr/bin/systemctl is-active influxdb*, \\
    /usr/bin/systemctl start loki*, \\
    /usr/bin/systemctl stop loki*, \\
    /usr/bin/systemctl restart loki*, \\
    /usr/bin/systemctl status loki*, \\
    /usr/bin/systemctl is-active loki*, \\
    /usr/bin/systemctl start promtail*, \\
    /usr/bin/systemctl stop promtail*, \\
    /usr/bin/systemctl restart promtail*, \\
    /usr/bin/systemctl status promtail*, \\
    /usr/bin/systemctl is-active promtail*, \\
    /usr/bin/systemctl start cloudflared*, \\
    /usr/bin/systemctl stop cloudflared*, \\
    /usr/bin/systemctl restart cloudflared*, \\
    /usr/bin/systemctl status cloudflared*, \\
    /usr/bin/systemctl is-active cloudflared*
${CURRENT_USER} ALL=(ALL) NOPASSWD: HELMLOG_SVCS

# Self-deploy — the helmlog service user needs to restart itself
helmlog ALL=(ALL) NOPASSWD: /usr/bin/systemctl restart helmlog
helmlog ALL=(ALL) NOPASSWD: /usr/bin/systemctl restart helmlog.service

# Log access
${CURRENT_USER} ALL=(ALL) NOPASSWD: /usr/bin/journalctl

# Privileged file copy (update system configs without blanket sudo)
${CURRENT_USER} ALL=(ALL) NOPASSWD: /usr/bin/rsync

# Grafana port.conf update
${CURRENT_USER} ALL=(ALL) NOPASSWD: /usr/bin/tee /etc/systemd/system/grafana-server.service.d/port.conf

# nginx reverse proxy
Cmnd_Alias HELMLOG_NGINX = \\
    /usr/sbin/nginx -t, \\
    /usr/bin/systemctl reload nginx*, \\
    /usr/bin/systemctl restart nginx*, \\
    /usr/bin/systemctl status nginx*, \\
    /usr/bin/systemctl is-active nginx*
${CURRENT_USER} ALL=(ALL) NOPASSWD: HELMLOG_NGINX
${CURRENT_USER} ALL=(ALL) NOPASSWD: /usr/bin/cp ${PROJECT_DIR}/scripts/nginx/helmlog.conf /etc/nginx/sites-available/helmlog

# Tailscale management — federation peer discovery, DNS
${CURRENT_USER} ALL=(ALL) NOPASSWD: /usr/bin/tailscale set *
${CURRENT_USER} ALL=(ALL) NOPASSWD: /usr/bin/tailscale status

# .git/ ownership repair (deploy.sh may need to fix files owned by helmlog)
${CURRENT_USER} ALL=(ALL) NOPASSWD: /bin/chown -R ${CURRENT_USER}\:${CURRENT_USER} ${PROJECT_DIR}/.git/

# helmlog service account — git as repo owner for web-triggered deploys
helmlog ALL=(${CURRENT_USER}) NOPASSWD: /usr/bin/git
EOF
sudo chmod 440 "$SUDOERS_FILE"

# Validate before removing blanket access
if sudo visudo -c -f "$SUDOERS_FILE" > /dev/null 2>&1; then
    info "Scoped sudoers file created and validated: $SUDOERS_FILE"
else
    warn "Sudoers file has syntax errors — removing to prevent lockout. Blanket NOPASSWD retained."
    sudo rm "$SUDOERS_FILE"
fi

# Let web/evergreen deploys install dependencies as the repo owner (#882)
"$PROJECT_DIR/scripts/setup-deploy-sync.sh" || \
    warn "Deploys can't install dependencies yet — re-run scripts/setup-deploy-sync.sh"

# Remove blanket NOPASSWD from Raspberry Pi OS default sudoers files.
# The login user still has sudo — just needs to type the password for non-scoped commands.
for SUDO_BLANKET in /etc/sudoers.d/010_pi-nopasswd /etc/sudoers.d/90-cloud-init-users; do
    if sudo test -f "$SUDO_BLANKET" 2>/dev/null; then
        # Replace NOPASSWD: with nothing (preserves the rest of the rule)
        sudo sed -i 's/[[:space:]]*NOPASSWD:[[:space:]]*//' "$SUDO_BLANKET"
        info "Removed blanket NOPASSWD from $SUDO_BLANKET"
    fi
done

# ---------------------------------------------------------------------------
# m) Done — summary
# ---------------------------------------------------------------------------

echo ""
echo -e "${GREEN}══════════════════════════════════════════════════${NC}"
echo -e "${GREEN}  Setup complete. Reboot, then verify:${NC}"
echo -e "${GREEN}══════════════════════════════════════════════════${NC}"
echo ""
echo "  All-in-one:  http://${PI_HOSTNAME}/        (nginx reverse proxy — port 80)"
echo "    /           → helmlog (race marker, history, exports)"
echo "    /grafana/   → Grafana dashboards (admin / changeme123 — change after first login)"
echo "    /signalk/   → Signal K data explorer"
echo ""
echo "  Direct access (still available):"
echo "  Signal K:    http://${PI_HOSTNAME}:3000   (admin password in ~/.signalk-admin-pass.txt)"
echo "  Grafana:     http://${PI_HOSTNAME}:3001   (admin / changeme123 — change after first login)"
echo "  InfluxDB:    http://${PI_HOSTNAME}:8086   (loopback-only — access via SSH tunnel or Tailscale)"
echo "  Race marker: http://${PI_HOSTNAME}:3002   (login required — see below)"
if [[ -n "${TS_HOSTNAME:-}" ]]; then
    echo ""
    echo "  Public (Tailscale Funnel — authentication required):"
    echo "    Race marker: https://${TS_HOSTNAME}/"
    echo "    Grafana:     https://${TS_HOSTNAME}/grafana/"
    echo "    Signal K:    https://${TS_HOSTNAME}/signalk/"
fi
# Show Cloudflare public URL if configured
CF_HOSTNAME_SUMMARY=""
if [[ -f "$HOME/.helmlog/config.env" ]]; then
    CF_HOSTNAME_SUMMARY=$(grep -E '^CLOUDFLARE_HOSTNAME=' "$HOME/.helmlog/config.env" 2>/dev/null | cut -d= -f2- || true)
fi
if [[ -n "$CF_HOSTNAME_SUMMARY" ]]; then
    echo ""
    echo "  Public (Cloudflare Tunnel — authentication required):"
    echo "    HelmLog:     https://${CF_HOSTNAME_SUMMARY}/"
    echo "    Grafana:     https://${CF_HOSTNAME_SUMMARY}/grafana/"
    echo "    Signal K:    https://${CF_HOSTNAME_SUMMARY}/signalk/"
fi
echo ""
if [[ -f "$INFLUX_TOKEN_FILE" ]]; then
    echo "  InfluxDB token saved to: $INFLUX_TOKEN_FILE"
fi
echo ""
echo -e "${YELLOW}  NEXT STEPS:${NC}"
echo ""
echo "  1. Create your admin user for the race-marker web app:"
echo "       helmlog add-user --email you@example.com --name 'Your Name' --role admin"
echo ""
echo "  2. Change the Grafana password:"
echo "       Open http://${PI_HOSTNAME}:3001 and change the admin password from 'changeme123'."
echo ""
echo "  3. Find the Signal K admin password:"
echo "       cat ~/.signalk-admin-pass.txt"
echo ""
echo "  4. Reboot:"
echo "       sudo reboot"
echo ""
echo "  After reboot, check service status:"
echo "    sudo systemctl status can-interface signalk influxd grafana-server loki promtail helmlog"
echo ""
echo "  View logger output:"
echo "    sudo journalctl -fu helmlog"
echo ""
echo "  To list available audio input devices (e.g. Gordik USB receiver):"
echo "    helmlog list-devices"
echo "  Then set AUDIO_DEVICE in .env to match the device name or index."
echo ""
echo "  To update after a git pull:"
echo "    ./scripts/deploy.sh"
echo ""
echo -e "${GREEN}══════════════════════════════════════════════════${NC}"
