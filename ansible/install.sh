#!/bin/bash
# Sends a trace of every Ansible playbook run to OpenObserve with the
# community.general.opentelemetry callback. Must keep working on macOS /bin/bash 3.2.
set -euo pipefail

die() {
    echo "ERROR: $*" >&2
    exit 1
}

[ -n "${HOME:-}" ] || die "HOME is not set"

CALLBACK=community.general.opentelemetry
OTEL_PACKAGES="opentelemetry-api opentelemetry-sdk opentelemetry-exporter-otlp"
# First community.general release with the HTTP exporter option.
MIN_COLLECTION_MAJOR=9
CRED_DIR=$HOME/.config/openobserve
ENV_FILE=$CRED_DIR/ansible.env
PROFILE_COMMENT="# OpenObserve: Ansible tracing (openobserve/agents ansible/install.sh)"
# shellcheck disable=SC2016 # $HOME must stay literal: the shell startup file expands it
PROFILE_LINE='[ ! -r "$HOME/.config/openobserve/ansible.env" ] || . "$HOME/.config/openobserve/ansible.env"'

usage() {
    cat >&2 <<EOF
Usage: $0 <URL> <Authorization_Key> [options]

  <URL>                 e.g. https://api.openobserve.com/api/your_org/
  <Authorization_Key>   base64 Basic credential, without "Basic "

  --config PATH         edit this ansible.cfg (default: the one Ansible reads from the
                        current directory, else ~/.ansible.cfg)
  --no-profile          do not add a line to your shell startup file; print how to load
                        the credential file instead (for CI)
  --no-test             do not run the test playbook that sends a first trace

Run it on the machine that runs ansible-playbook, from the directory you run playbooks from.
EOF
    exit 1
}

# Copies $1 to $1.bak.<timestamp> and sets BACKUP to the copy; the name never reuses an existing file.
backup_file() {
    BACKUP=$1.bak.$(date +%Y%m%d%H%M%S)
    if [ -e "$BACKUP" ] || [ -L "$BACKUP" ]; then
        BACKUP=$BACKUP.$$
    fi
    cp -p "$1" "$BACKUP"
}

if [ "$#" -lt 2 ]; then
    usage
fi

URL=$1
AUTH_KEY=$2
shift 2

CONFIG=""
PROFILE_EDIT=true
RUN_TEST=true

while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-profile) PROFILE_EDIT=false; shift; continue ;;
        --no-test) RUN_TEST=false; shift; continue ;;
        --config) ;;
        -h|--help) usage ;;
        *) echo "ERROR: Unknown option: $1" >&2; usage ;;
    esac
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        die "$1 needs a value"
    fi
    CONFIG=$2
    shift 2
done

# ---- Validate everything before anything is changed ----

# The URL is written into a single-quoted shell string, so allow only plain URL characters.
URL_RE='^https?://[][A-Za-z0-9._~:%+,=/-]+/api/[A-Za-z0-9._~%-]+/?$'
if [[ ! "$URL" =~ $URL_RE ]]; then
    die "URL must look like https://host/api/your_org/ (got: $URL)"
fi
TRACES_URL=${URL%/}/v1/traces
case "$URL" in
    http://localhost[:/]*|http://127.*|'http://[::1]'*) ;;
    http://*) echo "WARNING: $URL is not HTTPS, so the key crosses the network unencrypted" >&2 ;;
esac

if [[ ! "$AUTH_KEY" =~ ^[A-Za-z0-9+/=]+$ ]]; then
    die "Authorization_Key must be the base64 credential, without the \"Basic \" prefix"
fi

# The key goes to curl on stdin, so it never shows in a process list.
check_credential() {
    local code
    command -v curl >/dev/null || die "curl is needed to check the key; install it and run again"
    echo "Checking $TRACES_URL"
    # An empty protobuf body is a valid, empty export: 200 when the key is accepted, 401 when
    # not. It creates no stream and no record.
    code=$(printf 'header = "Authorization: Basic %s"\n' "$AUTH_KEY" |
        curl -sSg -o /dev/null -w '%{http_code}' --max-time 15 -K - -X POST \
            -H 'Content-Type: application/x-protobuf' -H 'stream-name: ansible' --data-binary '' "$TRACES_URL") ||
        die "Could not connect to $TRACES_URL; nothing was changed"
    case "$code" in
        2??) ;;
        401|403) die "OpenObserve rejected the Authorization_Key or the URL (HTTP $code); nothing was changed" ;;
        *) die "Unexpected HTTP $code from $TRACES_URL: check the URL and organization; nothing was changed" ;;
    esac
}

check_credential

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# ---- Find Ansible ----

command -v ansible-playbook >/dev/null ||
    die "ansible-playbook is not on PATH: run this where Ansible is installed (for example, install it with pipx)"
command -v ansible-galaxy >/dev/null || die "ansible-galaxy is not on PATH: install ansible-core, not only ansible-playbook"
command -v ansible-config >/dev/null || die "ansible-config is not on PATH: install ansible-core, not only ansible-playbook"

ANSIBLE_INFO=$(ansible-playbook --version) || die "ansible-playbook --version failed"
CORE_VERSION=$(printf '%s\n' "$ANSIBLE_INFO" | sed -n 's/^ansible-playbook \[core \([^]]*\)\].*/\1/p')
# The interpreter is the last parenthesis on the "python version" line.
PY=$(printf '%s\n' "$ANSIBLE_INFO" | sed -n 's/^ *python version = .*(\([^()]*\)) *$/\1/p')
EFFECTIVE_CFG=$(printf '%s\n' "$ANSIBLE_INFO" | sed -n 's/^ *config file = //p')

[[ "$CORE_VERSION" =~ ^([0-9]+)\.([0-9]+) ]] || die "Could not read the ansible-core version from ansible-playbook --version; ansible-core 2.13 or later is needed"
CORE_MAJOR=${BASH_REMATCH[1]}
CORE_MINOR=${BASH_REMATCH[2]}
if [ "$CORE_MAJOR" -lt 2 ] || { [ "$CORE_MAJOR" -eq 2 ] && [ "$CORE_MINOR" -lt 13 ]; }; then
    die "ansible-core $CORE_VERSION is too old: community.general 9 needs ansible-core 2.13 or later"
fi
[ -n "$PY" ] && [ -x "$PY" ] || die "Could not read the Python interpreter from ansible-playbook --version"

# Keeps a playbook directory's own json.py or similar out of the interpreter's path.
py() { (cd "$WORK" && "$PY" "$@"); }

echo "Ansible: ansible-core $CORE_VERSION, Python $PY"

if [ -z "$CONFIG" ]; then
    if [ -n "$EFFECTIVE_CFG" ] && [ "$EFFECTIVE_CFG" != None ]; then
        CONFIG=$EFFECTIVE_CFG
    else
        CONFIG=$HOME/.ansible.cfg
    fi
fi
case "$CONFIG" in
    /*) ;;
    *) CONFIG=$PWD/$CONFIG ;;
esac
# Ansible refuses a config file with any other extension.
case "$CONFIG" in
    *.cfg|*.ini) ;;
    *) die "$CONFIG must end in .cfg or .ini, or Ansible will not read it" ;;
esac

# ---- Plan the ansible.cfg change, so a problem stops the install before anything changes ----

NEW_CONFIG=$WORK/ansible.cfg
OLD_CORE=0
if [ "$CORE_MAJOR" -eq 2 ] && [ "$CORE_MINOR" -lt 15 ]; then
    OLD_CORE=1
fi
# Copies the file with three edits: the callback joins [defaults] callbacks_enabled, and two keys
# are set in [callback_opentelemetry]. Comments and every other line stay as they were.
# shellcheck disable=SC2016 # awk program, not shell
AWK_EDIT='
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function out(s) { print s; last = s }
function fail(msg) { print "ERROR: " msg > "/dev/stderr"; exit 3 }
function sep() { if (last !~ /^[ \t]*$/) out("") }
function valof(line,   p, body) {
    p = match(line, /[=:]/); body = substr(line, p + 1)
    if (match(body, /[ \t]+;/)) body = substr(body, 1, RSTART - 1)
    return trim(body)
}
function setval(line, v,   p, rest, lead, cm) {
    if (valof(line) == v) return line
    p = match(line, /[=:]/); rest = substr(line, p + 1)
    cm = ""
    if (match(rest, /[ \t]+;/)) { cm = substr(rest, RSTART); rest = substr(rest, 1, RSTART - 1) }
    match(rest, /^[ \t]*/); lead = substr(rest, 1, RLENGTH)
    if (lead == "") lead = " "
    return substr(line, 1, p) lead v cm
}
function listed(v,   n, a, i) {
    n = split(v, a, ",")
    for (i = 1; i <= n; i++) if (trim(a[i]) == CALLBACK) return 1
    return 0
}
{ L[NR] = $0 }
END {
    n = NR; sec = ""
    for (i = 1; i <= n; i++) {
        l = L[i]
        if (l ~ /\r$/) fail("the file has Windows (CRLF) line endings; convert it first, for example with dos2unix")
        if (l ~ /^\[[^]]+\]/) {
            sec = l; sub(/^\[/, "", sec); sub(/\].*$/, "", sec)
            if (sec == "defaults" && !dh) dh = i
            if (sec == "callback_opentelemetry" && !oh) oh = i
            afterhdr = 1
            continue
        }
        if (afterhdr && l ~ /^[ \t]+[^ \t#;]/) fail("line " i " is indented right under a section header; edit the file by hand")
        if (l !~ /^[ \t]*([#;]|$)/) afterhdr = 0
        if (l ~ /^[ \t#;]/ || l == "") continue
        p = match(l, /[=:]/)
        if (!p) continue
        k = tolower(trim(substr(l, 1, p - 1)))
        if (sec == "defaults" && k == "callbacks_enabled" && !ck) ck = i
        if (sec == "defaults" && k == "callback_whitelist" && !wl) wl = i
        if (sec == "callback_opentelemetry" && k == "otel_service_name" && !sk) sk = i
        if (sec == "callback_opentelemetry" && k == "otel_exporter_otlp_traces_protocol" && !pk) pk = i
    }
    # ansible-core 2.13 and 2.14 still read callback_whitelist when callbacks_enabled is absent.
    if (OLD_CORE && wl && !ck) ck = wl
    split(ck " " sk " " pk, keys, " ")
    for (j in keys) {
        i = keys[j]
        if (i != "" && i < n && L[i + 1] ~ /^[ \t]+[^ \t#;]/) {
            fail("the value on line " i " spans several lines; edit the file by hand")
        }
    }
    for (i = 1; i <= n; i++) {
        l = L[i]
        if (i == ck) {
            v = valof(l)
            if (!listed(v)) l = setval(l, v == "" ? CALLBACK : v "," CALLBACK)
        }
        if (i == sk) l = setval(l, "ansible")
        if (i == pk) l = setval(l, "http/protobuf")
        out(l)
        if (i == dh && !ck) out("callbacks_enabled = " CALLBACK)
        if (i == oh) {
            if (!sk) out("otel_service_name = ansible")
            if (!pk) out("otel_exporter_otlp_traces_protocol = http/protobuf")
        }
    }
    if (!dh) { sep(); out("[defaults]"); out("callbacks_enabled = " CALLBACK) }
    if (!oh) {
        sep(); out("[callback_opentelemetry]")
        out("otel_service_name = ansible"); out("otel_exporter_otlp_traces_protocol = http/protobuf")
    }
}
'

if [ -e "$CONFIG" ] && [ ! -f "$CONFIG" ]; then
    die "$CONFIG is not a regular file"
fi
if [ -f "$CONFIG" ]; then
    [ -w "$CONFIG" ] || die "$CONFIG is not writable: run as a user that can write it, or pass --config PATH and set ANSIBLE_CONFIG to it"
    awk -v CALLBACK="$CALLBACK" -v OLD_CORE="$OLD_CORE" "$AWK_EDIT" "$CONFIG" >"$NEW_CONFIG" ||
        die "Could not edit $CONFIG, which was not changed: add $CALLBACK to callbacks_enabled by hand, or use the Manual tab of the Ansible card"
else
    [ -d "$(dirname "$CONFIG")" ] || die "$(dirname "$CONFIG") does not exist"
    [ -w "$(dirname "$CONFIG")" ] || die "$(dirname "$CONFIG") is not writable: pass --config PATH"
    awk -v CALLBACK="$CALLBACK" -v OLD_CORE="$OLD_CORE" "$AWK_EDIT" /dev/null >"$NEW_CONFIG"
fi

# Ansible reads the edited file the way it will at run time, so a layout the editor got wrong stops here.
ANSIBLE_CONFIG=$NEW_CONFIG ansible-config dump --only-changed 2>/dev/null | grep "^CALLBACKS_ENABLED.*'$CALLBACK'" >/dev/null ||
    die "Ansible would not enable $CALLBACK with the edited $CONFIG, which was not changed: check that ANSIBLE_CALLBACKS_ENABLED is not set, or add the callback by hand (Manual tab of the Ansible card)"

login_profile() {
    local shell_path name file
    shell_path=${SHELL:-}
    [ -n "$shell_path" ] || shell_path=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f7) || true
    name=${shell_path##*/}
    case "$name" in
        zsh) echo "${ZDOTDIR:-$HOME}/.zshrc" ;;
        bash)
            if [ "$(uname -s)" != Darwin ]; then
                echo "$HOME/.bashrc"
                return
            fi
            # A macOS terminal starts bash as a login shell, which reads the first of these, not .bashrc.
            for file in .bash_profile .bash_login .profile; do
                if [ -e "$HOME/$file" ]; then
                    echo "$HOME/$file"
                    return
                fi
            done
            echo "$HOME/.bash_profile" ;;
    esac
}

PROFILE=""
if $PROFILE_EDIT; then
    PROFILE=$(login_profile)
    if [ -z "$PROFILE" ]; then
        echo "NOTE: Could not tell which shell startup file to edit; load the credentials yourself, as shown below"
    fi
fi
if [ -n "$PROFILE" ]; then
    if [ -e "$PROFILE" ]; then
        [ -w "$PROFILE" ] || die "$PROFILE is not writable: fix that or use --no-profile"
    else
        [ -w "$(dirname "$PROFILE")" ] || die "$(dirname "$PROFILE") is not writable: fix that or use --no-profile"
    fi
fi

# ---- OpenTelemetry packages, in the interpreter that runs Ansible ----

OTEL_IMPORTS="import opentelemetry.sdk.trace.export, opentelemetry.exporter.otlp.proto.http.trace_exporter, opentelemetry.exporter.otlp.proto.grpc.trace_exporter"

install_packages() {
    local venv
    venv=${PY%/bin/*}
    if [ -f "$venv/pipx_metadata.json" ]; then
        command -v pipx >/dev/null || die "Ansible is installed with pipx but pipx is not on PATH"
        echo "Installing the OpenTelemetry packages into the pipx environment $(basename "$venv")"
        # shellcheck disable=SC2086 # the package list is words
        pipx inject "$(basename "$venv")" $OTEL_PACKAGES || die "pipx could not install the OpenTelemetry packages"
        return
    fi
    if py -c 'import os, sys, sysconfig
sys.exit(0 if sys.prefix == sys.base_prefix and os.path.exists(os.path.join(sysconfig.get_path("stdlib"), "EXTERNALLY-MANAGED")) else 1)'; then
        die "$PY is an externally managed Python (PEP 668), so packages cannot be installed into it: install Ansible with pipx or in a virtual environment, or use the Manual tab of the Ansible card"
    fi
    py -m pip --version >/dev/null 2>&1 || die "pip is not available for $PY: install the packages into it another way ($OTEL_PACKAGES), or use the Manual tab"
    echo "Installing the OpenTelemetry packages into $PY"
    # shellcheck disable=SC2086 # the package list is words
    py -m pip install --disable-pip-version-check -q $OTEL_PACKAGES || die "pip could not install the OpenTelemetry packages into $PY"
}

if py -c "$OTEL_IMPORTS" >/dev/null 2>&1; then
    echo "OpenTelemetry packages: already installed"
else
    install_packages
    py -c "$OTEL_IMPORTS" || die "The OpenTelemetry packages are installed but do not import in $PY"
fi

# ---- community.general ----

collection_version() {
    ansible-galaxy collection list community.general --format json 2>/dev/null |
        py -c 'import json, sys
for path in json.load(sys.stdin).values():
    version = path.get("community.general", {}).get("version")
    if version:
        print(version)
        break' 2>/dev/null || true
}

CG_VERSION=$(collection_version)
CG_MAJOR=${CG_VERSION%%.*}
if [ -n "$CG_VERSION" ] && [[ "$CG_MAJOR" =~ ^[0-9]+$ ]] && [ "$CG_MAJOR" -ge "$MIN_COLLECTION_MAJOR" ]; then
    echo "community.general: $CG_VERSION already installed"
else
    # The newest release each ansible-core supports (requires_ansible in its meta/runtime.yml).
    if [ "$CORE_MAJOR" -gt 2 ] || [ "$CORE_MINOR" -ge 19 ]; then
        CG_SPEC=community.general
    else
        case "$CORE_MINOR" in
            13|14) CG_SPEC='community.general:>=9.0.0,<10.0.0' ;;
            15) CG_SPEC='community.general:>=9.0.0,<11.0.0' ;;
            16) CG_SPEC='community.general:>=9.0.0,<12.0.0' ;;
            17) CG_SPEC='community.general:>=9.0.0,<13.0.0' ;;
            *) CG_SPEC='community.general:>=9.0.0,<14.0.0' ;;
        esac
    fi
    echo "Installing $CG_SPEC (found: ${CG_VERSION:-none})"
    ansible-galaxy collection install --upgrade "$CG_SPEC" || die "ansible-galaxy could not install $CG_SPEC: check that this machine can reach galaxy.ansible.com"
    CG_VERSION=$(collection_version)
    CG_MAJOR=${CG_VERSION%%.*}
    [[ "$CG_MAJOR" =~ ^[0-9]+$ ]] && [ "$CG_MAJOR" -ge "$MIN_COLLECTION_MAJOR" ] ||
        die "Ansible still finds community.general ${CG_VERSION:-nowhere} after the install: check ansible-galaxy collection list community.general"
fi

# ---- ansible.cfg ----

CONFIG_NOTE=""
if [ -f "$CONFIG" ] && cmp -s "$CONFIG" "$NEW_CONFIG"; then
    echo "$CONFIG: already up to date"
else
    if [ -f "$CONFIG" ]; then
        backup_file "$CONFIG"
        CONFIG_NOTE=" (backup: $BACKUP)"
    fi
    # Writing through cat keeps a symlinked or restricted-mode file as it is.
    cat "$NEW_CONFIG" >"$CONFIG"
    echo "Updated $CONFIG$CONFIG_NOTE"
fi
if [ -n "$EFFECTIVE_CFG" ] && [ "$EFFECTIVE_CFG" != None ] && [ "$EFFECTIVE_CFG" != "$CONFIG" ]; then
    echo "NOTE: Ansible reads $EFFECTIVE_CFG here, not $CONFIG; set ANSIBLE_CONFIG=$CONFIG to use it"
elif [ "$EFFECTIVE_CFG" = None ] && [ "$CONFIG" != "$HOME/.ansible.cfg" ]; then
    echo "NOTE: Ansible reads no config file here; set ANSIBLE_CONFIG=$CONFIG to use $CONFIG"
fi

# ---- Credentials ----

(
    umask 077
    mkdir -p "$CRED_DIR"
    chmod 700 "$CRED_DIR"
    ENV_TMP=$(mktemp "$CRED_DIR/.ansible.env.XXXXXX")
    {
        echo "# Written by openobserve/agents ansible/install.sh"
        echo "export OTEL_EXPORTER_OTLP_TRACES_ENDPOINT='$TRACES_URL'"
        echo "export OTEL_EXPORTER_OTLP_TRACES_HEADERS='Authorization=Basic%20$AUTH_KEY,stream-name=ansible'"
    } >"$ENV_TMP"
    mv "$ENV_TMP" "$ENV_FILE"
)
echo "Wrote $ENV_FILE (readable by you only)"

if [ -n "$PROFILE" ]; then
    if [ -f "$PROFILE" ] && grep -qxF -- "$PROFILE_LINE" "$PROFILE"; then
        echo "$PROFILE: already loads $ENV_FILE"
    else
        PROFILE_NOTE=""
        if [ -f "$PROFILE" ]; then
            backup_file "$PROFILE"
            PROFILE_NOTE=" (backup: $BACKUP)"
            # A last line without a newline would swallow the comment.
            if [ -s "$PROFILE" ] && [ -n "$(tail -c 1 "$PROFILE")" ]; then
                echo >>"$PROFILE"
            fi
        fi
        printf '%s\n%s\n' "$PROFILE_COMMENT" "$PROFILE_LINE" >>"$PROFILE"
        echo "Updated $PROFILE$PROFILE_NOTE"
    fi
    LOAD_HINT="Open a new shell, or run:  . \"$ENV_FILE\""
else
    LOAD_HINT="Load the credentials in every shell or CI job that runs playbooks:  . \"$ENV_FILE\""
fi

# ---- First trace ----

if $RUN_TEST; then
    cat >"$WORK/test.yml" <<'EOF'
- name: OpenObserve first trace
  hosts: localhost
  gather_facts: false
  tasks:
    - name: Check that Ansible runs
      ansible.builtin.ping:
    - name: Report
      ansible.builtin.debug:
        msg: This run is traced to OpenObserve
EOF
    echo "Running a test playbook against localhost (it changes nothing)"
    set +e
    TEST_OUT=$(
        # shellcheck source=/dev/null
        . "$ENV_FILE"
        ANSIBLE_CONFIG=$CONFIG ansible-playbook -i localhost, -c local "$WORK/test.yml" 2>&1
    )
    TEST_RC=$?
    set -e
    # The plugin exports when the run ends and only logs a failure, so ansible-playbook still exits 0.
    # Ansible wraps long warnings, so match on the text with its line breaks removed.
    TEST_FLAT=${TEST_OUT//$'\n'/ }
    if [ "$TEST_RC" -ne 0 ] || [[ "$TEST_FLAT" == *"Failed to export"* ]] ||
        [[ "$TEST_FLAT" == *"Exception while exporting"* ]] ||
        [[ "$TEST_FLAT" =~ (Failed\ to\ load\ callback|Skipping\ callback)[^[]{0,30}community\.general\.opentelemetry ]]; then
        printf '%s\n' "$TEST_OUT" >&2
        die "The test run did not send a trace; the settings are in place, fix the error above and run the installer again"
    fi
    echo "The test run finished without an export error; its trace is test.yml in the \"ansible\" traces stream."
fi

echo
echo "Done. ansible-playbook runs that read $CONFIG send a trace to the \"ansible\" stream once the credentials are loaded."
echo "$LOAD_HINT"
