#!/bin/bash
# Removes what vmware/install.sh set up on a Linux host.
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run as root (sudo)" >&2
    exit 1
fi

if [ -f /etc/systemd/system/openobserve-vmware.service ]; then
    # Removing the unit of a collector that is still running would orphan it.
    if systemctl is-active --quiet openobserve-vmware && ! systemctl stop openobserve-vmware; then
        echo "ERROR: Could not stop openobserve-vmware; nothing was removed" >&2
        exit 1
    fi
    systemctl disable openobserve-vmware >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/openobserve-vmware.service
    systemctl daemon-reload
    systemctl reset-failed openobserve-vmware >/dev/null 2>&1 || true
fi
rm -rf /etc/openobserve-vmware /opt/openobserve-vmware
if id -u openobserve-vmware >/dev/null 2>&1; then
    userdel openobserve-vmware
fi
if getent group openobserve-vmware >/dev/null; then
    groupdel openobserve-vmware
fi

echo "openobserve-vmware removed."
