#!/bin/sh
# Installs o2-terraform, a wrapper that runs Terraform and sends its JSON events to
# OpenObserve. POSIX sh rather than bash, so it also runs in the hashicorp/terraform
# image (Alpine, no bash) and under macOS /bin/sh.
set -eu

usage() {
    cat >&2 <<EOF
Usage: $0 <URL> <Authorization_Key> [options]

  <URL>                 e.g. https://api.openobserve.com/api/your_org/
  <Authorization_Key>   base64 Basic credential, without "Basic "

  --bin-dir DIR         where to put o2-terraform
                        (default: ~/.local/bin, or /usr/local/bin when run as root)
EOF
    exit 1
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

if [ "$#" -lt 2 ]; then
    usage
fi

URL=$1
AUTH_KEY=$2
shift 2

BIN_DIR=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --bin-dir)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                die "--bin-dir needs a value"
            fi
            BIN_DIR=$2
            shift 2
            ;;
        -h|--help) usage ;;
        *) echo "ERROR: Unknown option: $1" >&2; usage ;;
    esac
done

# ---- Validate everything before anything is installed ----

# The URL is stored in the env file and put on a command line, so allow no shell metacharacters.
BASE_URL=${URL%/}
case "$BASE_URL" in
    http://*/api/*|https://*/api/*) ;;
    *) die "URL must look like https://host/api/your_org/ (got: $URL)" ;;
esac
case "$BASE_URL" in
    *[!A-Za-z0-9._~:/@%+-]*) die "URL may only contain letters, digits and . _ ~ : / @ % + - (got: $URL)" ;;
esac
case "${BASE_URL##*/api/}" in
    ''|*/*) die "URL must end in /api/your_org/ (got: $URL)" ;;
esac

case "$AUTH_KEY" in
    ''|*[!A-Za-z0-9+/=]*) die "Authorization_Key must be the base64 credential, without the \"Basic \" prefix" ;;
esac

if [ -z "${HOME:-}" ]; then
    die "HOME is not set; it decides where the credentials go"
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
DEST=$BIN_DIR/o2-terraform
CONFIG_DIR=$HOME/.config/openobserve
ENV_FILE=$CONFIG_DIR/terraform.env
ENDPOINT=$BASE_URL/terraform/_multi

MISSING=""
for tool in terraform awk sed tee mktemp mkfifo; do
    command -v "$tool" >/dev/null 2>&1 || MISSING="$MISSING $tool"
done
if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    MISSING="$MISSING curl-or-wget"
fi
if [ -n "$MISSING" ]; then
    die "Missing:$MISSING. Install it and run this again (Terraform: https://developer.hashicorp.com/terraform/install)."
fi
for target in "$DEST" "$ENV_FILE"; do
    if [ -e "$target" ] && [ ! -f "$target" ]; then
        die "$target is not a regular file; remove it or pick another --bin-dir"
    fi
done

TMP=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/o2-terraform-install.XXXXXX") || die "Could not create a temporary directory"
NEW_WRAPPER=""
NEW_ENV=""
trap 'exit 1' INT TERM HUP
trap 'rm -rf "$TMP"; if [ -n "$NEW_WRAPPER" ]; then rm -f "$NEW_WRAPPER"; fi; if [ -n "$NEW_ENV" ]; then rm -f "$NEW_ENV"; fi' EXIT

# An empty body ingests nothing and creates no stream: 200 when the key is accepted,
# 401 when it is not. curl reads the header from stdin; wget has no such option.
check_key() {
    echo "Checking $ENDPOINT"
    if command -v curl >/dev/null 2>&1; then
        code=$(printf 'header = "Authorization: Basic %s"\n' "$AUTH_KEY" |
            curl -q -sS -K - --max-time 15 -o "$TMP/reply" -w '%{http_code}' --data-binary '' "$ENDPOINT") ||
            die "Could not connect to $ENDPOINT (curl exit $?), so nothing was installed"
    elif wget -S -T 15 -O "$TMP/reply" --header "Authorization: Basic $AUTH_KEY" --post-data '' "$ENDPOINT" 2>"$TMP/wget.err"; then
        code=200
    else
        code=$(sed -n 's|.*HTTP/[0-9.]* \([0-9][0-9]*\).*|\1|p' "$TMP/wget.err" | tail -n 1)
        [ -n "$code" ] || die "Could not connect to $ENDPOINT ($(tail -n 1 "$TMP/wget.err")), so nothing was installed"
    fi
    case "$code" in
        2??)
            case "$(cat "$TMP/reply")" in
                *'"successful"'*) ;;
                *) die "$ENDPOINT did not answer like OpenObserve: check the URL, so nothing was installed" ;;
            esac
            ;;
        401|403) die "OpenObserve rejected the Authorization_Key (HTTP $code), so nothing was installed" ;;
        404) die "HTTP 404 from $ENDPOINT: check the URL and organization, so nothing was installed" ;;
        *) die "HTTP $code from $ENDPOINT, so nothing was installed" ;;
    esac
}

# True when $1 was written by this script, which then replaces it without a backup.
ours() {
    [ -f "$1" ] || return 1
    case "$(sed -n 2p "$1")" in
        "# o2-terraform, installed by openobserve/agents terraform/install.sh"|"# Written by openobserve/agents terraform/install.sh") return 0 ;;
    esac
    return 1
}

write_wrapper() {
    cat <<'O2_TERRAFORM_WRAPPER'
#!/bin/sh
# o2-terraform, installed by openobserve/agents terraform/install.sh
# Runs Terraform and sends the events of plan, apply, destroy and refresh to the
# OpenObserve stream "terraform". Any other subcommand runs unchanged.
# Credentials: OPENOBSERVE_URL and OPENOBSERVE_AUTH, else ~/.config/openobserve/terraform.env.
set -u

warn() {
    echo "o2-terraform: $*" >&2
}

command -v terraform >/dev/null 2>&1 || {
    warn "terraform is not on PATH"
    exit 127
}

# Terraform, its providers and provisioners must not inherit the key.
url=${OPENOBSERVE_URL-}
key=${OPENOBSERVE_AUTH-}
unset OPENOBSERVE_AUTH

pre=""
case "${1-}" in
    -chdir=*) pre=$1; shift ;;
esac
sub=${1-}
case "$sub" in
    plan|apply|destroy|refresh) shift ;;
    *) exec terraform ${pre:+"$pre"} "$@" ;;
esac

if [ -z "$url" ] || [ -z "$key" ]; then
    env_file=${HOME:+$HOME/.config/openobserve/terraform.env}
    if [ -n "$env_file" ] && [ -r "$env_file" ]; then
        url=$(sed -n 's/^OPENOBSERVE_URL=//p' "$env_file" | head -n 1)
        key=$(sed -n 's/^OPENOBSERVE_AUTH=//p' "$env_file" | head -n 1)
    fi
fi
url=${url%/}
send=true
if [ -z "$url" ] && [ -z "$key" ]; then
    warn "no OpenObserve credentials, so nothing will be sent: set OPENOBSERVE_URL and OPENOBSERVE_AUTH, or run terraform/install.sh"
    send=false
else
    case "$url" in
        http://?*|https://?*) ;;
        *) send=false ;;
    esac
    case "$url" in
        *[[:space:]]*) send=false ;;
    esac
    case "$key" in
        ''|*[!A-Za-z0-9+/=]*) send=false ;;
    esac
    $send || warn "OPENOBSERVE_URL or OPENOBSERVE_AUTH is not valid, so nothing will be sent"
fi

for arg in "$@"; do
    case "$arg" in
        -h|-help|--help) send=false ;;
    esac
done
if ! $send; then
    exec terraform ${pre:+"$pre"} "$sub" "$@"
fi
dir=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/o2-terraform.XXXXXX") || dir=""
if [ -z "$dir" ] || ! mkfifo "$dir/pipe"; then
    [ -z "$dir" ] || rm -rf "$dir"
    warn "could not create a temporary directory, so nothing will be sent"
    exec terraform ${pre:+"$pre"} "$sub" "$@"
fi
trap 'rm -rf "$dir"' EXIT
set -- -json "$@"

# Prints @message of each event; <, > and & are how Go writes < > and &.
show() {
    LC_ALL=C awk '
function hex(s,   i, c, v) {
    v = 0
    for (i = 1; i <= length(s); i++) {
        c = index("0123456789abcdef", tolower(substr(s, i, 1)))
        if (!c) return -1
        v = v * 16 + c - 1
    }
    return v
}
# Prints t up to the closing quote of the string, which ends the message.
function text(t,   k) {
    k = index(t, "\"")
    if (k) { printf "%s", substr(t, 1, k - 1); done = 1 }
    else printf "%s", t
}
{
    if (substr($0, 1, 1) != "{") { print; fflush(); next }
    i = index($0, "\"@message\":\"")
    if (!i) next
    # Splitting at the backslashes keeps this linear, however long the message is.
    n = split(substr($0, i + 12), a, "\\")
    done = 0
    text(a[1])
    for (j = 2; j <= n && !done; j++) {
        if (a[j] == "") {
            printf "\\"
            j++
            if (j <= n) text(a[j])
            continue
        }
        e = substr(a[j], 1, 1)
        r = substr(a[j], 2)
        if (e == "n") printf "\n"
        else if (e == "t") printf "\t"
        else if (e == "r" || e == "b" || e == "f") e = ""
        else if (e == "u") {
            v = hex(substr(r, 1, 4))
            if (v < 0) printf "\\u"
            else {
                r = substr(r, 5)
                if (v >= 32 && v < 128) printf "%c", v
                else if (v == 8232 || v == 8233) printf " "
                else if (v >= 128) printf "\\u%04x", v
            }
        }
        else printf "%s", e
        text(r)
    }
    printf "\n"
    fflush()
}'
}

# Terraform writes to a fifo so that the exit status is its own and it can be signalled.
# Display and capture are independent: if the display dies (a closed stdout), the events still land.
# The traps are inherited by tee and awk, so a signal to the whole process group leaves them running.
{
    trap '' INT TERM HUP
    tee "$dir/events" <"$dir/pipe" | { show || cat >/dev/null; }
} &
reader=$!
{ exec 3<&0; } 2>/dev/null || exec 3</dev/null
terraform ${pre:+"$pre"} "$sub" "$@" >"$dir/pipe" <&3 &
tf=$!

# Ctrl-C reaches Terraform through the terminal; a signal sent to this script alone is passed on.
# The upload below still runs afterwards, so the events produced so far are kept.
sig=""
trap 'sig=1; [ -t 0 ] || kill -INT "$tf" 2>/dev/null' INT
trap 'sig=1; kill -TERM "$tf" 2>/dev/null' TERM HUP
while :; do
    wait "$tf"
    status=$?
    [ -n "$sig" ] || break
    sig=""
    if ! kill -0 "$tf" 2>/dev/null; then
        wait "$tf" 2>/dev/null
        last=$?
        [ "$last" -eq 127 ] || status=$last
        break
    fi
done
trap '' INT TERM HUP
wait "$reader"

# A stray non-JSON line (a crash trace) would make OpenObserve reject the whole body.
sed -n '/^{/p' "$dir/events" >"$dir/upload"
if [ ! -s "$dir/upload" ]; then
    exit "$status"
fi

endpoint=$url/terraform/_multi
sent=false
if command -v curl >/dev/null 2>&1; then
    # The key goes to curl on stdin, never on its command line.
    code=$(printf 'header = "Authorization: Basic %s"\n' "$key" |
        curl -q -sS -g -K - --max-time 60 -o "$dir/reply" -w '%{http_code}' --data-binary "@$dir/upload" "$endpoint" 2>"$dir/err") || code=""
    case "$code" in
        2??) sent=true ;;
        '') warn "could not reach $endpoint ($(tail -n 1 "$dir/err")); events not sent" ;;
        401|403) warn "OpenObserve rejected the key (HTTP $code); events not sent" ;;
        *) warn "HTTP $code from $endpoint; events not sent" ;;
    esac
elif command -v wget >/dev/null 2>&1; then
    # wget cannot read a header from a file or stdin, so here the key is on its command line.
    if wget -S -T 60 -O "$dir/reply" --header "Authorization: Basic $key" --post-file "$dir/upload" "$endpoint" 2>"$dir/err"; then
        sent=true
    else
        warn "upload to $endpoint failed ($(tail -n 1 "$dir/err")); events not sent"
    fi
else
    warn "neither curl nor wget found; events not sent"
fi
if $sent; then
    ok=$(sed -n 's/.*"successful" *: *\([0-9][0-9]*\).*/\1/p' "$dir/reply" | head -n 1)
    bad=$(sed -n 's/.*"failed" *: *\([0-9][0-9]*\).*/\1/p' "$dir/reply" | head -n 1)
    if [ -n "$ok" ] && [ -n "$bad" ]; then
        echo "o2-terraform: OpenObserve stream terraform: $ok successful, $bad failed" >&2
    else
        warn "unexpected reply from OpenObserve; check that the events arrived"
    fi
fi
exit "$status"
O2_TERRAFORM_WRAPPER
}

# ---- Install ----

check_key

STAMP=$(date +%Y%m%d%H%M%S)
(umask 077 && mkdir -p "$CONFIG_DIR") || die "Could not create $CONFIG_DIR"
chmod 700 "$CONFIG_DIR"
mkdir -p "$BIN_DIR" || die "Could not create $BIN_DIR"
NEW_WRAPPER=$(mktemp "$BIN_DIR/.o2-terraform.XXXXXX") || die "Could not write to $BIN_DIR (run as root, or pass --bin-dir)"
write_wrapper >"$NEW_WRAPPER"
chmod 755 "$NEW_WRAPPER"
if [ -e "$DEST" ] && ! ours "$DEST"; then
    cp -p "$DEST" "$DEST.bak.$STAMP"
    echo "Backed up the existing $DEST to $DEST.bak.$STAMP"
fi
mv -f "$NEW_WRAPPER" "$DEST"
NEW_WRAPPER=""

NEW_ENV=$(umask 077 && mktemp "$CONFIG_DIR/.terraform.env.XXXXXX") || die "Could not write to $CONFIG_DIR"
printf '# Credentials for o2-terraform\n# Written by openobserve/agents terraform/install.sh\nOPENOBSERVE_URL=%s\nOPENOBSERVE_AUTH=%s\n' \
    "$BASE_URL" "$AUTH_KEY" >"$NEW_ENV"
if [ -e "$ENV_FILE" ] && ! ours "$ENV_FILE"; then
    (umask 077 && cp "$ENV_FILE" "$ENV_FILE.bak.$STAMP")
    echo "Backed up the existing $ENV_FILE to $ENV_FILE.bak.$STAMP"
fi
mv -f "$NEW_ENV" "$ENV_FILE"
NEW_ENV=""

echo "Installed $DEST"
echo "Stored the URL and key in $ENV_FILE (readable only by you)"
case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *) echo "WARNING: $BIN_DIR is not on PATH; add it, or call $DEST by its full path" >&2 ;;
esac
echo "Run Terraform through it, for example: o2-terraform plan"
