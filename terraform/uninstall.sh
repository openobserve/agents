#!/bin/sh
# Removes what terraform/install.sh set up. Terraform itself, the backups the installer
# made and the data already in OpenObserve stay.
set -eu

BIN_DIR=""
case "${1-}" in
    '') ;;
    --bin-dir)
        if [ "$#" -ne 2 ] || [ -z "$2" ]; then
            echo "ERROR: --bin-dir needs a value" >&2
            exit 1
        fi
        BIN_DIR=$2
        ;;
    *)
        echo "Usage: $0 [--bin-dir DIR]   (the DIR given to install.sh; default ~/.local/bin, or /usr/local/bin as root)" >&2
        exit 1
        ;;
esac

if [ -z "${HOME:-}" ]; then
    echo "ERROR: HOME is not set" >&2
    exit 1
fi
if [ -z "$BIN_DIR" ]; then
    if [ "$(id -u)" -eq 0 ]; then
        BIN_DIR=/usr/local/bin
    else
        BIN_DIR=$HOME/.local/bin
    fi
fi
case "$BIN_DIR" in
    -*) BIN_DIR=./$BIN_DIR ;;
esac
CONFIG_DIR=$HOME/.config/openobserve

# Only files install.sh wrote are removed; anything else at the same path is left alone.
remove_ours() {
    if [ ! -f "$1" ]; then
        echo "$1 not found, nothing to remove"
        return
    fi
    case "$(sed -n 2p "$1")" in
        "# o2-terraform, installed by openobserve/agents terraform/install.sh"|"# Written by openobserve/agents terraform/install.sh")
            rm -f "$1"
            echo "Removed $1"
            ;;
        *) echo "Left $1 in place: it was not written by terraform/install.sh" ;;
    esac
}

remove_ours "$BIN_DIR/o2-terraform"
remove_ours "$CONFIG_DIR/terraform.env"
rmdir "$CONFIG_DIR" 2>/dev/null || true

echo "Terraform stays installed. Backups named *.bak.<timestamp> stay, and so does the data in OpenObserve."
echo "Revoke the ingestion token in OpenObserve if nothing else uses it."
