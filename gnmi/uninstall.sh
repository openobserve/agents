#!/bin/bash
# Removes what gnmi/install.sh set up. Telegraf itself stays installed, since
# other configs may use it.
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run as root (sudo)" >&2
    exit 1
fi

if [ -f /etc/systemd/system/openobserve-gnmi.service ]; then
    # Removing the unit of a collector that is still running would orphan it.
    if systemctl is-active --quiet openobserve-gnmi && ! systemctl stop openobserve-gnmi; then
        echo "ERROR: Could not stop openobserve-gnmi; nothing was removed" >&2
        exit 1
    fi
    systemctl disable openobserve-gnmi >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/openobserve-gnmi.service
    systemctl daemon-reload
    systemctl reset-failed openobserve-gnmi >/dev/null 2>&1 || true
fi
rm -rf /etc/openobserve-gnmi

echo "openobserve-gnmi removed. Telegraf is still installed; remove it with your package manager if nothing else uses it."
