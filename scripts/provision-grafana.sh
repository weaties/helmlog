#!/usr/bin/env bash
# provision-grafana.sh — Deploy sailing dashboards and datasource provisioning.
# Idempotent: safe to run multiple times.
#
# NOTE: Auth and network binding for Grafana are managed via systemd env vars
# in /etc/systemd/system/grafana-server.service.d/port.conf (set by setup.sh).
# This script does NOT touch grafana.ini or auth settings.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DASHBOARD_SRC="$SCRIPT_DIR/grafana/sailing-data.json"
PI_HEALTH_SRC="$SCRIPT_DIR/grafana/pi-health.json"
SERVICE_LOGS_SRC="$SCRIPT_DIR/grafana/service-logs.json"
NET_BW_SRC="$SCRIPT_DIR/grafana/network-bandwidth.json"
CABIN_SRC="$SCRIPT_DIR/grafana/cabin-weather.json"
PROVISION_SRC="$SCRIPT_DIR/grafana/dashboards.yaml"
DATASOURCE_SRC="$SCRIPT_DIR/grafana/datasources.yaml"

DASHBOARD_DEST_DIR="/var/lib/grafana/dashboards"
PROVISION_DEST="/etc/grafana/provisioning/dashboards/helmlog.yaml"
DATASOURCE_DEST="/etc/grafana/provisioning/datasources/helmlog.yaml"

echo "==> Copying dashboard JSONs"
# sailing-data.json templates the logger URL on __HOSTNAME__ so click-through
# links work on whatever Pi this is deployed to. Substitute before install.
SAILING_TMP="$(mktemp)"
sed "s|__HOSTNAME__|$(hostname)|g" "$DASHBOARD_SRC" > "$SAILING_TMP"
sudo rsync --mkpath --chown=root:grafana --chmod=0640 "$SAILING_TMP" "$DASHBOARD_DEST_DIR/sailing-data.json"
rm -f "$SAILING_TMP"
sudo rsync --chown=root:grafana --chmod=0640 "$PI_HEALTH_SRC" "$DASHBOARD_DEST_DIR/pi-health.json"
sudo rsync --chown=root:grafana --chmod=0640 "$SERVICE_LOGS_SRC" "$DASHBOARD_DEST_DIR/service-logs.json"
sudo rsync --chown=root:grafana --chmod=0640 "$NET_BW_SRC" "$DASHBOARD_DEST_DIR/network-bandwidth.json"
sudo rsync --chown=root:grafana --chmod=0640 "$CABIN_SRC" "$DASHBOARD_DEST_DIR/cabin-weather.json"

echo "==> Copying dashboard provisioning config"
sudo rsync --chown=root:grafana --chmod=0640 "$PROVISION_SRC" "$PROVISION_DEST"

echo "==> Copying datasource provisioning config"
sudo rsync --chown=root:grafana --chmod=0640 "$DATASOURCE_SRC" "$DATASOURCE_DEST"

# Ensure the InfluxDB datasource has the real token (not the placeholder)
INFLUX_TOKEN_FILE="$HOME/influx-token.txt"
INFLUX_DS="/etc/grafana/provisioning/datasources/influxdb.yaml"
if [[ -f "$INFLUX_TOKEN_FILE" ]] && [[ -f "$INFLUX_DS" ]]; then
    INFLUX_TOKEN="$(cat "$INFLUX_TOKEN_FILE")"
    if grep -q 'REPLACE_WITH_INFLUX_TOKEN' "$INFLUX_DS" 2>/dev/null; then
        echo "==> Updating InfluxDB datasource token from $INFLUX_TOKEN_FILE"
        TMPDS="$(mktemp)"
        sed "s/REPLACE_WITH_INFLUX_TOKEN/${INFLUX_TOKEN}/" "$INFLUX_DS" > "$TMPDS"
        sudo rsync --chown=root:grafana --chmod=0640 "$TMPDS" "$INFLUX_DS"
        rm -f "$TMPDS"
    fi
fi

echo "==> Restarting grafana-server"
sudo systemctl restart grafana-server

echo ""
echo "Done."
echo "  Sailing data:  http://$(hostname):3001/d/helmlog-sailing/sailing-data"
echo "  Pi health:     http://$(hostname):3001/d/pi-health/pi-health"
echo "  Service logs:  http://$(hostname):3001/d/service-logs/service-logs"
echo "  Network BW:    http://$(hostname):3001/d/network-bandwidth/network-bandwidth"
echo "  Cabin/weather: http://$(hostname):3001/d/cabin-weather/cabin-weather"
