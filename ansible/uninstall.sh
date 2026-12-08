#!/bin/bash
# Removes what ansible/install.sh set up for this user. The OpenTelemetry packages and
# community.general stay installed, since other tools may use them.
set -euo pipefail

die() {
    echo "ERROR: $*" >&2
    exit 1
}

[ -n "${HOME:-}" ] || die "HOME is not set"

CALLBACK=community.general.opentelemetry
ENV_FILE=$HOME/.config/openobserve/ansible.env
PROFILE_COMMENT="# OpenObserve: Ansible tracing (openobserve/agents ansible/install.sh)"
# shellcheck disable=SC2016 # $HOME must stay literal: the shell startup file expands it
PROFILE_LINE='[ ! -r "$HOME/.config/openobserve/ansible.env" ] || . "$HOME/.config/openobserve/ansible.env"'

# Copies $1 to $1.bak.<timestamp> and sets BACKUP to the copy; the name never reuses an existing file.
backup_file() {
    BACKUP=$1.bak.$(date +%Y%m%d%H%M%S)
    if [ -e "$BACKUP" ] || [ -L "$BACKUP" ]; then
        BACKUP=$BACKUP.$$
    fi
    cp -p "$1" "$BACKUP"
}

usage() {
    cat >&2 <<EOF
Usage: $0 [--config PATH]

  --config PATH   edit this ansible.cfg (default: the one Ansible reads from the
                  current directory, else ~/.ansible.cfg)

Run it from the directory you ran ansible/install.sh from.
EOF
    exit 1
}

CONFIG=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --config)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                die "--config needs a value"
            fi
            CONFIG=$2
            shift 2 ;;
        -h|--help) usage ;;
        *) echo "ERROR: Unknown option: $1" >&2; usage ;;
    esac
done

if [ -z "$CONFIG" ]; then
    if command -v ansible-playbook >/dev/null; then
        CONFIG=$(ansible-playbook --version 2>/dev/null | sed -n 's/^ *config file = //p') || true
    fi
    if [ -z "$CONFIG" ] || [ "$CONFIG" = None ]; then
        CONFIG=$HOME/.ansible.cfg
    fi
fi
case "$CONFIG" in
    /*) ;;
    *) CONFIG=$PWD/$CONFIG ;;
esac

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Undoes the installer's edits to ansible.cfg and drops a section that ends up empty; every
# other line is copied as it was.
# shellcheck disable=SC2016 # awk program, not shell
AWK_EDIT='
function fail(msg) { print "ERROR: " msg > "/dev/stderr"; exit 3 }
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function valof(line,   p, body) {
    p = match(line, /[=:]/); body = substr(line, p + 1)
    if (match(body, /[ \t]+;/)) body = substr(body, 1, RSTART - 1)
    return trim(body)
}
function setval(line, v,   p, rest, lead, cm) {
    p = match(line, /[=:]/); rest = substr(line, p + 1)
    cm = ""
    if (match(rest, /[ \t]+;/)) { cm = substr(rest, RSTART); rest = substr(rest, 1, RSTART - 1) }
    match(rest, /^[ \t]*/); lead = substr(rest, 1, RLENGTH)
    return substr(line, 1, p) lead v cm
}
function listed(v,   n, a, i) {
    n = split(v, a, ",")
    for (i = 1; i <= n; i++) if (trim(a[i]) == CALLBACK) return 1
    return 0
}
# The list without the callback, in its original spacing; "" when nothing is left.
function without(v,   n, a, i, r) {
    n = split(v, a, ",")
    for (i = 1; i <= n; i++) {
        if (trim(a[i]) == CALLBACK) continue
        r = (r == "" ? trim(a[i]) : r "," a[i])
    }
    return r
}
# Marks section header h (and its blank lines, and one blank line before it) for removal when we
# removed something from it and only blank lines are left.
function drop_if_empty(h,   i, e, touched) {
    if (!h) return
    for (e = h + 1; e <= n && L[e] !~ /^\[[^]]+\]/; e++) {
        if (del[e]) touched = 1
        else if (L[e] !~ /^[ \t]*$/) return
    }
    if (!touched) return
    for (i = h; i < e; i++) del[i] = 1
    if (h > 1 && L[h - 1] ~ /^[ \t]*$/) del[h - 1] = 1
}
{ L[NR] = $0 }
END {
    n = NR; sec = ""
    for (i = 1; i <= n; i++) {
        l = L[i]
        if (l ~ /\r$/) fail("the file has Windows (CRLF) line endings; remove the callback by hand")
        if (l ~ /^\[[^]]+\]/) {
            sec = l; sub(/^\[/, "", sec); sub(/\].*$/, "", sec)
            if (sec == "defaults" && !dh) dh = i
            if (sec == "callback_opentelemetry" && !oh) oh = i
            continue
        }
        if (l ~ /^[ \t#;]/ || l == "") continue
        p = match(l, /[=:]/)
        if (!p) continue
        k = tolower(trim(substr(l, 1, p - 1)))
        if (sec == "defaults" && (k == "callbacks_enabled" || k == "callback_whitelist")) cks[++nck] = i
        if (sec == "callback_opentelemetry" && (k == "otel_service_name" || k == "otel_exporter_otlp_traces_protocol")) del[i] = 1
    }
    for (j = 1; j <= nck; j++) {
        ck = cks[j]
        if (!listed(valof(L[ck]))) continue
        if (L[ck + 1] ~ /^[ \t]+[^ \t#;]/) fail("the value on line " ck " spans several lines; edit the file by hand")
        r = without(valof(L[ck]))
        if (r == "") del[ck] = 1
        else L[ck] = setval(L[ck], r)
    }
    for (i in del) if (L[i + 1] ~ /^[ \t]+[^ \t#;]/ && !((i + 1) in del)) fail("the value on line " i " spans several lines; edit the file by hand")
    drop_if_empty(oh)
    drop_if_empty(dh)
    for (i = 1; i <= n; i++) if (!del[i]) print L[i]
}
'

if [ -f "$CONFIG" ]; then
    awk -v CALLBACK="$CALLBACK" "$AWK_EDIT" "$CONFIG" >"$WORK/ansible.cfg" ||
        die "Could not edit $CONFIG: remove $CALLBACK from callbacks_enabled by hand"
    if cmp -s "$CONFIG" "$WORK/ansible.cfg"; then
        echo "$CONFIG: nothing to remove"
    else
        [ -w "$CONFIG" ] || die "$CONFIG is not writable"
        backup_file "$CONFIG"
        cat "$WORK/ansible.cfg" >"$CONFIG"
        echo "Updated $CONFIG (backup: $BACKUP)"
    fi
else
    echo "$CONFIG: not found, nothing to remove"
fi

if [ -e "$ENV_FILE" ]; then
    rm -f "$ENV_FILE"
    rmdir "$(dirname "$ENV_FILE")" 2>/dev/null || true
    echo "Removed $ENV_FILE"
fi

# Every startup file the installer may have edited.
for profile in "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile" "${ZDOTDIR:-$HOME}/.zshrc"; do
    if [ -f "$profile" ] && grep -qxF -- "$PROFILE_LINE" "$profile"; then
        [ -w "$profile" ] || die "$profile is not writable"
        backup_file "$profile"
        grep -vxF -e "$PROFILE_LINE" -e "$PROFILE_COMMENT" "$profile" >"$WORK/profile" || true
        cat "$WORK/profile" >"$profile"
        echo "Updated $profile (backup: $BACKUP)"
    fi
done

echo "Left in place: the OpenTelemetry Python packages and the community.general collection."
echo "A shell that is already open keeps the OTEL_EXPORTER_OTLP_TRACES_* variables; open a new one or unset them."
