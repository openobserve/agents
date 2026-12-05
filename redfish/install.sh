#!/bin/bash
# Polls server BMCs over Redfish with Telegraf and sends hardware health metrics to
# OpenObserve. Config-only and --docker modes must keep working on macOS /bin/bash 3.2.
set -euo pipefail

CONF_DIR=/etc/openobserve-redfish
CONF_FILE=$CONF_DIR/telegraf.conf
UNIT_NAME=openobserve-redfish
UNIT_FILE=/etc/systemd/system/$UNIT_NAME.service
INFLUX_KEY_FPR=24C975CBA61A024EE1B631787C3D57159FC2F927
MAX_LISTED_FAILURES=20
DOCKER_NAME=openobserve-redfish
DOCKER_IMAGE=telegraf:1.40.4

usage() {
    cat >&2 <<EOF
Usage: $0 <URL> <Authorization_Key> (--devices LIST | --devices-file PATH) [options]

  <URL>                 e.g. https://api.openobserve.com/api/your_org/
  <Authorization_Key>   base64 Basic credential, without "Basic "

  --devices LIST        BMCs to poll over HTTPS, host or host:port (default port 443),
                        comma-separated, e.g. 10.0.0.1,bmc2.example.com:8443 (repeatable)
  --username STR        BMC user; needs read access to the system, chassis, thermal and power data
  --password STR        BMC password
  --system-id ID        the ComputerSystem id on the BMC, the last part of its
                        /redfish/v1/Systems/<id> path, such as 1 or System.Embedded.1;
                        list it with curl -sk -u USER https://BMC/redfish/v1/Systems
  --insecure-skip-verify
                        do not verify the BMC's TLS certificate (default: verify), for BMCs
                        with self-signed certificates
  --devices-file PATH   devices and credential profiles from a file, for many devices;
                        replaces --devices, --username, --password, --system-id and
                        --insecure-skip-verify (see redfish/README.md)
  --interval DUR        poll interval (default: 60s)
  --docker              run the collector as the openobserve-redfish Docker container, with its
                        config in ./redfish-telegraf.conf; no root needed
  --config-only         print the Telegraf config to stdout and exit, without installing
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

DEVICES=""
DEVICES_FILE=""
USERNAME=""
PASSWORD=""
SYSTEM_ID=""
INSECURE=false
INTERVAL=60s
CONFIG_ONLY=false
DOCKER=false

while [ "$#" -gt 0 ]; do
    case "$1" in
        --insecure-skip-verify) INSECURE=true; shift; continue ;;
        --config-only) CONFIG_ONLY=true; shift; continue ;;
        --docker) DOCKER=true; shift; continue ;;
        --devices|--devices-file|--username|--password|--system-id|--interval) ;;
        -h|--help) usage ;;
        *) echo "ERROR: Unknown option: $1" >&2; usage ;;
    esac
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        die "$1 needs a value"
    fi
    case "$1" in
        --devices)      DEVICES="${DEVICES:+$DEVICES,}$2" ;;
        --devices-file) DEVICES_FILE=$2 ;;
        --username)     USERNAME=$2 ;;
        --password)     PASSWORD=$2 ;;
        --system-id)    SYSTEM_ID=$2 ;;
        --interval)     INTERVAL=$2 ;;
    esac
    shift 2
done

# ---- Validate everything before anything is installed ----

if $DOCKER && $CONFIG_ONLY; then
    die "--docker and --config-only cannot be combined"
fi

URL_RE='^https?://[^/[:space:]"\\]+(/[^[:space:]"\\]*)?/api/[^/[:space:]"\\]+/?$'
if [[ ! "$URL" =~ $URL_RE ]]; then
    die "URL must look like https://host/api/your_org/ (got: $URL)"
fi
BASE_URL=${URL%/}
METRICS_URL=$BASE_URL/prometheus/api/v1/write

if [[ ! "$AUTH_KEY" =~ ^[A-Za-z0-9+/=]+$ ]]; then
    die "Authorization_Key must be the base64 credential, without the \"Basic \" prefix"
fi

if [[ ! "$INTERVAL" =~ ^[1-9][0-9]*(ms|s|m|h)$ ]]; then
    die "--interval takes a duration such as 30s, 60s or 5m (got: $INTERVAL)"
fi

# Telegraf replaces both ${NAME} and $NAME in its config with environment variables.
check_value() {
    case "$2" in
        *[[:cntrl:]]*) die "$1 may not contain control characters such as newlines or tabs" ;;
        *'$'['{'A-Za-z_]*) die "$1 may not contain '\${' or '\$' before a letter or '_', which Telegraf reads as an environment variable" ;;
    esac
}

check_value URL "$URL"

# Telegraf reads @{store:key} in credentials as a secret-store reference and fails on it.
check_credential() {
    check_value "$1" "$2"
    case "$2" in
        *'@{'*) die "$1 may not contain '@{', which Telegraf reads as a secret-store reference" ;;
    esac
}

SYSTEM_ID_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'
check_system_id() {
    [[ "$2" =~ $SYSTEM_ID_RE ]] || die "$1 must be the id from /redfish/v1/Systems/<id>, letters, digits, '.', '_' or '-' (got: $2)"
}

# Credential profiles; every device in one gets the same login. Parallel arrays, since bash 3.2 has no maps.
P_NAME=()
P_USER=()
P_PASS=()
P_SYSTEM=()
P_INSECURE=()
P_LINE=()

# Sets PIDX to the index of profile $1, or -1.
find_profile() {
    local i
    PIDX=-1
    for i in "${!P_NAME[@]}"; do
        if [ "${P_NAME[$i]}" = "$1" ]; then
            PIDX=$i
            return
        fi
    done
}

# Device entries as "address profile line". An array, since growing one long string is
# quadratic in bash.
DEVICE_ENTRIES=()
HOST_RE='^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$'
IPV4_RE='^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$'
V6_RE='^\[([0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*)\](:([0-9]+))?$'

# Appends device $1 with profile $2; $3 names it in errors, $4 is its line number.
add_device() {
    local dev=$1 host port o
    if [[ "$dev" =~ $V6_RE ]]; then
        host="[${BASH_REMATCH[1]}]"
        port=${BASH_REMATCH[3]:-443}
    else
        case "$dev" in
            '['*) die "$3: '$dev' is not a valid IPv6 address; write it as [addr] or [addr]:port" ;;
            *:*:*) die "$3: '$dev' is not host or host:port (write IPv6 as [addr] or [addr]:port)" ;;
            *:*) host=${dev%:*}; port=${dev##*:} ;;
            *) host=$dev; port=443 ;;
        esac
        if [[ ! "$host" =~ $HOST_RE ]]; then
            die "$3: '$dev' is not a valid host or host:port"
        fi
        if [[ "$host" =~ $IPV4_RE ]]; then
            for o in 1 2 3 4; do
                if [ "${#BASH_REMATCH[$o]}" -gt 3 ] || [ "$((10#${BASH_REMATCH[$o]}))" -gt 255 ] ||
                    { [ "${#BASH_REMATCH[$o]}" -gt 1 ] && [ "${BASH_REMATCH[$o]:0:1}" = 0 ]; }; then
                    die "$3: '$dev' is not a valid IPv4 address"
                fi
            done
        fi
    fi
    if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || [ "$((10#$port))" -lt 1 ] || [ "$((10#$port))" -gt 65535 ]; then
        die "$3: '$dev' has a port that is not between 1 and 65535"
    fi
    DEVICE_ENTRIES[${#DEVICE_ENTRIES[@]}]="https://$host:$((10#$port)) $2 $4"
}

# Sets and checks one key of the profile being read from the devices file.
set_profile_key() {
    local i=$1 key=$2 val=$3 where=$4
    case "$key" in
        username)
            check_credential "$where: username" "$val"
            P_USER[i]=$val ;;
        password)
            check_credential "$where: password" "$val"
            P_PASS[i]=$val ;;
        system_id)
            check_system_id "$where: system_id" "$val"
            P_SYSTEM[i]=$val ;;
        insecure_skip_verify)
            case "$val" in
                true|false) P_INSECURE[i]=$val ;;
                *) die "$where: insecure_skip_verify must be true or false (got: $val)" ;;
            esac ;;
        *) die "$where: unknown key '$key' (use username, password, system_id or insecure_skip_verify)" ;;
    esac
}

read_devices_file() {
    local f=$1 n=0 line section="" i key val dev prof where perms hdr
    [ -f "$f" ] && [ -r "$f" ] || die "--devices-file: cannot read $f"
    perms=$(find -L "$f" -prune \( -perm -040 -o -perm -004 -o -perm -020 -o -perm -002 \))
    if [ -n "$perms" ]; then
        echo "WARNING: $f holds BMC credentials but other users can read it; run: chmod 600 $f" >&2
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        where="$f line $n"
        line=${line%$'\r'}
        [ "$n" -gt 1 ] || line=${line#$'\xef\xbb\xbf'}
        if [[ "$line" =~ ^[[:space:]]*(.*[^[:space:]])[[:space:]]*$ ]]; then
            line=${BASH_REMATCH[1]}
        else
            continue
        fi
        case "$line" in
            '#'*) continue ;;
            '[devices]') section=devices; continue ;;
            '[profile'*)
                if [[ "$line" =~ ^\[profile[[:space:]]+([A-Za-z0-9._-]+)\]$ ]]; then
                    find_profile "${BASH_REMATCH[1]}"
                    [ "$PIDX" -lt 0 ] || die "$where: profile '${BASH_REMATCH[1]}' is defined twice"
                    i=${#P_NAME[@]}
                    P_NAME[i]=${BASH_REMATCH[1]}
                    P_USER[i]=""
                    P_PASS[i]=""
                    P_SYSTEM[i]=""
                    P_INSECURE[i]=false
                    P_LINE[i]=$n
                    section=profile
                    continue
                fi
                die "$where: expected [profile NAME] (got: $line)" ;;
            # An IPv6 device also starts with '['.
            '['*) [ "$section" = devices ] || die "$where: expected [profile NAME] or [devices] (got: $line)" ;;
        esac
        case "$section" in
            profile)
                [[ "$line" =~ ^([a-z_]+)[[:space:]]*=[[:space:]]*(.*)$ ]] ||
                    die "$where: expected key = value"
                key=${BASH_REMATCH[1]}
                val=${BASH_REMATCH[2]}
                # One pair of matching quotes around a value is not part of it.
                if [[ "$val" =~ ^\"(.*)\"$ ]] || [[ "$val" =~ ^\'(.*)\'$ ]]; then
                    val=${BASH_REMATCH[1]}
                fi
                [ -n "$val" ] || die "$where: $key has no value"
                set_profile_key "$i" "$key" "$val" "$where" ;;
            devices)
                [[ "$line" =~ ^([^[:space:]]+)([[:space:]]+([^[:space:]]+))?$ ]] ||
                    die "$where: expected a device and an optional profile name (only whole-line # comments are supported)"
                dev=${BASH_REMATCH[1]}
                prof=${BASH_REMATCH[3]:-default}
                add_device "$dev" "$prof" "$where" "$n" ;;
            *) die "$where: put settings under [profile NAME] and devices under [devices]" ;;
        esac
    done <"$f"
    for i in "${!P_NAME[@]}"; do
        hdr="$f line ${P_LINE[$i]}: profile '${P_NAME[$i]}'"
        [ -n "${P_USER[$i]}" ] || die "$hdr needs username"
        [ -n "${P_PASS[$i]}" ] || die "$hdr needs password"
        [ -n "${P_SYSTEM[$i]}" ] || die "$hdr needs system_id"
    done
    while read -r prof n; do
        find_profile "$prof"
        [ "$PIDX" -ge 0 ] || die "$f line $n: profile '$prof' is not defined"
    done < <(printf '%s\n' ${DEVICE_ENTRIES[@]+"${DEVICE_ENTRIES[@]}"} | awk 'NF && !seen[$2]++ { print $2, $3 }')
}

if [ -n "$DEVICES_FILE" ]; then
    if [ -n "$DEVICES$USERNAME$PASSWORD$SYSTEM_ID" ] || $INSECURE; then
        die "--devices-file replaces --devices, --username, --password, --system-id and --insecure-skip-verify; put devices and credentials in the file"
    fi
    read_devices_file "$DEVICES_FILE"
else
    if [ -z "$DEVICES" ]; then
        die "--devices or --devices-file is required, e.g. --devices 10.0.0.1,10.0.0.2"
    fi
    [ -n "$USERNAME" ] || die "--username is required"
    [ -n "$PASSWORD" ] || die "--password is required"
    [ -n "$SYSTEM_ID" ] || die "--system-id is required; list the ids with: curl -sk -u USER https://BMC/redfish/v1/Systems"
    check_credential --username "$USERNAME"
    check_credential --password "$PASSWORD"
    check_system_id --system-id "$SYSTEM_ID"
    P_NAME=(default)
    P_LINE=(0)
    P_USER=("$USERNAME")
    P_PASS=("$PASSWORD")
    P_SYSTEM=("$SYSTEM_ID")
    P_INSECURE=("$INSECURE")
    IFS=, read -r -a DEVICE_LIST <<<"${DEVICES//$'\n'/,},"
    for dev in "${DEVICE_LIST[@]}"; do
        dev=$(printf '%s' "$dev" | tr -d '[:blank:]')
        [ -z "$dev" ] && continue
        add_device "$dev" default "--devices" 0
    done
fi

# Drops repeated devices; the first profile given for a device wins.
DEVICE_LINES=$(printf '%s\n' ${DEVICE_ENTRIES[@]+"${DEVICE_ENTRIES[@]}"} | awk 'NF && !seen[tolower($1)]++')
DEVICE_COUNT=0
if [ -n "$DEVICE_LINES" ]; then
    DEVICE_COUNT=$(printf '%s\n' "$DEVICE_LINES" | wc -l | tr -d ' ')
fi
if [ "$DEVICE_COUNT" -eq 0 ]; then
    if [ -n "$DEVICES_FILE" ]; then
        die "$DEVICES_FILE lists no devices under [devices]"
    fi
    die "--devices is empty, e.g. --devices 10.0.0.1,10.0.0.2"
fi

# Prints a TOML basic string.
toml_quote() {
    printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
}

# ---- Telegraf config ----

# Prints one [[inputs.redfish]] block per device of profile $1; the plugin polls one BMC each.
write_input() {
    local i=$1 addr user pass system
    user=$(toml_quote "${P_USER[$i]}")
    pass=$(toml_quote "${P_PASS[$i]}")
    system=$(toml_quote "${P_SYSTEM[$i]}")
    while read -r addr; do
        printf '\n[[inputs.redfish]]\n  address = "%s"\n  username = %s\n  password = %s\n  computer_system_id = %s\n  timeout = "10s"\n' \
            "$addr" "$user" "$pass" "$system"
        if [ "${P_INSECURE[$i]}" = true ]; then
            printf '  insecure_skip_verify = true\n'
        fi
    done < <(printf '%s\n' "$DEVICE_LINES" | awk -v p="${P_NAME[$i]}" '$2 "" == p "" { print $1 }')
}

write_config() {
    local i buffer=$((DEVICE_COUNT * 200))
    [ "$buffer" -ge 10000 ] || buffer=10000
    cat <<EOF
# Generated by https://github.com/openobserve/agents/blob/main/redfish/install.sh
[agent]
  interval = "$INTERVAL"
  flush_interval = "10s"
  ## A poll of every BMC lands at once; the buffer holds it (200 metrics per BMC).
  metric_batch_size = 5000
  metric_buffer_limit = $buffer
  omit_hostname = true
EOF
    for i in "${!P_NAME[@]}"; do
        write_input "$i"
    done
    cat <<EOF

[[outputs.http]]
  namepass = ["redfish_*"]
  url = "$METRICS_URL"
  data_format = "prometheusremotewrite"
  [outputs.http.headers]
    Content-Type = "application/x-protobuf"
    Content-Encoding = "snappy"
    X-Prometheus-Remote-Write-Version = "0.1.0"
    Authorization = "Basic $AUTH_KEY"
EOF
}

# Runs telegraf --test (the command after $1) and sets FAILED_COUNT. Unreachable BMCs
# show as E! lines; a non-zero exit with none of those means the config was rejected.
check_devices() {
    local unchanged=$1 line msg why host
    shift
    echo "Checking $DEVICE_COUNT device(s)"
    TEST_RC=0
    TEST_LOG=$("$@" 2>&1 >/dev/null) || TEST_RC=$?
    ERRORS=$(printf '%s\n' "$TEST_LOG" | sed -n 's/.* E! \[inputs\.redfish\] //p')
    FAILED=""
    while IFS= read -r line; do
        [[ "$line" =~ ^Error\ in\ plugin:\ (.*)$ ]] || continue
        msg=${BASH_REMATCH[1]}
        [[ "$msg" =~ https://([^/\"]+)/ ]] || continue
        host=${BASH_REMATCH[1]}
        case "$msg" in
            *'status code 401'*|*'status code 403'*) why="wrong username or password, or the user may not read it" ;;
            *'status code 404'*) why="no such system id, or not a Redfish endpoint" ;;
            *'x509:'*) why="TLS certificate not trusted; for a self-signed one use --insecure-skip-verify" ;;
            *) why=${msg#*: } ;;
        esac
        FAILED="$FAILED$host  ($why)"$'\n'
    done <<<"$ERRORS"
    FAILED=$(printf '%s' "$FAILED" | sort -u -t' ' -k1,1)
    if [ "$TEST_RC" -ne 0 ] && [ -z "$FAILED" ]; then
        echo "$TEST_LOG" >&2
        die "Telegraf rejected the generated config"
    fi
    if [ -n "$ERRORS" ] && [ -z "$FAILED" ]; then
        echo "$ERRORS" >&2
        die "Telegraf could not poll the devices (see the error above)"
    fi
    FAILED_COUNT=0
    if [ -n "$FAILED" ]; then
        FAILED_COUNT=$(printf '%s\n' "$FAILED" | wc -l | tr -d ' ')
    fi
    echo "$((DEVICE_COUNT - FAILED_COUNT)) of $DEVICE_COUNT devices answered"
    if [ "$FAILED_COUNT" -gt 0 ]; then
        echo "These devices did not answer:" >&2
        # sed reads all of its input; head would exit early and fail the pipe under pipefail.
        printf '%s\n' "$FAILED" | sed -n "1,${MAX_LISTED_FAILURES}s/^/  - /p" >&2
        if [ "$FAILED_COUNT" -gt "$MAX_LISTED_FAILURES" ]; then
            echo "  and $((FAILED_COUNT - MAX_LISTED_FAILURES)) more" >&2
        fi
    fi
    if [ "$FAILED_COUNT" -ge "$DEVICE_COUNT" ]; then
        die "No device answered, so $unchanged. Check the devices, the credentials, the system id and that HTTPS to the BMCs is allowed"
    fi
}

# telegraf --test never runs outputs, so a wrong URL or key would otherwise pass and replace
# a working collector. An empty body gets 400 when the key is accepted.
check_output() {
    local code
    command -v curl >/dev/null || die "curl is needed to check $METRICS_URL; $1"
    echo "Checking $METRICS_URL"
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 -X POST \
        -H "Authorization: Basic $AUTH_KEY" --data-binary '' "$METRICS_URL") ||
        die "Could not connect to $METRICS_URL, so $1"
    case "$code" in
        401|403) die "OpenObserve rejected the Authorization_Key (HTTP $code), so $1" ;;
        404) die "HTTP 404 from $METRICS_URL: check the URL and organization, so $1" ;;
    esac
}

report_started() {
    echo "$1 started, polling $((DEVICE_COUNT - FAILED_COUNT)) of $DEVICE_COUNT device(s) every $INTERVAL."
    echo "To confirm, look for the redfish_thermal_temperatures_reading_celsius metric in OpenObserve within a minute or two."
}

if $CONFIG_ONLY; then
    write_config
    exit 0
fi

# ---- Docker install ----

docker_running() {
    [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]
}

# Undoes the swap: the new container goes, the previous config and container come back.
docker_failed() {
    if docker inspect "$DOCKER_NAME" >/dev/null 2>&1; then
        docker logs --tail 50 "$DOCKER_NAME" 1>&2 || true
        docker rm -f "$DOCKER_NAME" >/dev/null 2>&1 || true
    fi
    if $HAD_CONF; then
        mv -f "$PREV_CONF" "$DOCKER_CONF"
    else
        rm -f "$DOCKER_CONF"
    fi
    if ! $HAD_CONTAINER; then
        die "$1 No collector was running before, and nothing was left behind."
    fi
    if docker rename "$DOCKER_NAME-previous" "$DOCKER_NAME" && docker start "$DOCKER_NAME" >/dev/null; then
        die "$1 The previous collector is running again with its previous config."
    fi
    die "$1 The previous config was restored, but the previous container did not start. Check: docker ps -a"
}

if $DOCKER; then
    command -v docker >/dev/null || die "--docker needs the docker CLI"
    docker info >/dev/null 2>&1 || die "Docker is not running, or this user cannot use it (docker info failed)"
    echo "Pulling $DOCKER_IMAGE"
    docker pull -q "$DOCKER_IMAGE" >/dev/null || die "Could not pull $DOCKER_IMAGE; nothing was changed"

    DOCKER_CONF=$PWD/redfish-telegraf.conf
    NEW_CONF=$DOCKER_CONF.new
    PREV_CONF=$DOCKER_CONF.previous
    # rm first so an existing file or symlink at that name is never written through.
    rm -f "$NEW_CONF"
    trap 'rm -f "$NEW_CONF"' EXIT
    (umask 077 && write_config >"$NEW_CONF")
    if [ -f "$DOCKER_CONF" ] && cmp -s "$NEW_CONF" "$DOCKER_CONF" && docker_running "$DOCKER_NAME" &&
        [ "$(docker inspect -f '{{.Config.Image}}' "$DOCKER_NAME")" = "$DOCKER_IMAGE" ]; then
        echo "No changes; the $DOCKER_NAME container keeps running with its current config."
        exit 0
    fi

    check_output "the $DOCKER_NAME container was not started or changed"
    check_devices "the $DOCKER_NAME container was not started or changed" \
        docker run --rm --user "$(id -u):$(id -g)" -v "$NEW_CONF:/etc/telegraf/telegraf.conf:ro" \
        "$DOCKER_IMAGE" telegraf --test --input-filter redfish

    # Backed up while the old collector still runs, so nothing after the stop is outside the rollback.
    HAD_CONF=false
    if [ -f "$DOCKER_CONF" ]; then
        { rm -f "$PREV_CONF" && cp -p "$DOCKER_CONF" "$PREV_CONF"; } ||
            die "Could not back up $DOCKER_CONF to $PREV_CONF; nothing was changed"
        HAD_CONF=true
    fi
    HAD_CONTAINER=false
    if docker inspect "$DOCKER_NAME" >/dev/null 2>&1; then
        docker stop "$DOCKER_NAME" >/dev/null || die "Could not stop $DOCKER_NAME; nothing was changed"
        if ! docker rename "$DOCKER_NAME" "$DOCKER_NAME-previous"; then
            docker start "$DOCKER_NAME" >/dev/null || true
            die "Could not rename $DOCKER_NAME; it was started again unchanged"
        fi
        HAD_CONTAINER=true
    fi
    mv -f "$NEW_CONF" "$DOCKER_CONF" || docker_failed "Could not write $DOCKER_CONF."

    RUN_ARGS=(-d --name "$DOCKER_NAME" --restart unless-stopped --user "$(id -u):$(id -g)")
    RUN_ARGS+=(-v "$DOCKER_CONF:/etc/telegraf/telegraf.conf:ro" "$DOCKER_IMAGE")
    docker run "${RUN_ARGS[@]}" >/dev/null || docker_failed "$DOCKER_NAME failed to start with the new config."
    # A crash on start shows only as a stopped container or a restart a few seconds later.
    sleep 10
    [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$DOCKER_NAME" 2>/dev/null)" = "true 0" ] ||
        docker_failed "$DOCKER_NAME stopped or restarted after starting with the new config."

    docker rm -f "$DOCKER_NAME-previous" >/dev/null 2>&1 || true
    rm -f "$PREV_CONF"
    report_started "$DOCKER_NAME container"
    exit 0
fi

# ---- Linux install ----

[ "$(uname -s)" = Linux ] || die "Installing needs Linux with systemd; use --docker or --config-only elsewhere"
[ "$(id -u)" -eq 0 ] || die "Run as root (sudo), or use --docker or --config-only"
command -v systemctl >/dev/null || die "systemd is required; use --config-only and run Telegraf in Docker instead"

# Exact whole-line match; reads all input so pipefail never sees a broken pipe.
has_line() {
    local line found=1
    while IFS= read -r line; do
        [ "$line" = "$1" ] && found=0
    done
    return $found
}

install_telegraf() {
    local tmpkey
    if command -v apt-get >/dev/null; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -q
        apt-get install -y -q ca-certificates curl gnupg
        tmpkey=$(mktemp)
        curl -fsSL https://repos.influxdata.com/influxdata-archive.key -o "$tmpkey"
        if ! gpg --show-keys --with-fingerprint --with-colons "$tmpkey" 2>/dev/null |
            awk -F: '$1 == "fpr" { print $10 }' | has_line "$INFLUX_KEY_FPR"; then
            rm -f "$tmpkey"
            die "The InfluxData signing key did not have the expected fingerprint $INFLUX_KEY_FPR"
        fi
        mkdir -p /etc/apt/keyrings
        gpg --dearmor <"$tmpkey" >/etc/apt/keyrings/influxdata-archive.gpg
        rm -f "$tmpkey"
        chmod 0644 /etc/apt/keyrings/influxdata-archive.gpg
        echo 'deb [signed-by=/etc/apt/keyrings/influxdata-archive.gpg] https://repos.influxdata.com/debian stable main' \
            >/etc/apt/sources.list.d/influxdata.list
        apt-get update -q
        apt-get install -y -q telegraf
    elif command -v dnf >/dev/null || command -v yum >/dev/null; then
        cat >/etc/yum.repos.d/influxdata.repo <<'EOF'
[influxdata]
name = InfluxData Repository - Stable
baseurl = https://repos.influxdata.com/stable/$basearch/main
enabled = 1
gpgcheck = 1
gpgkey = https://repos.influxdata.com/influxdata-archive.key
EOF
        if command -v dnf >/dev/null; then
            dnf install -y telegraf
        else
            yum install -y telegraf
        fi
    else
        die "No apt-get, dnf or yum found. Install Telegraf yourself, then re-run this script"
    fi
}

INSTALLED_TELEGRAF=false
if ! command -v telegraf >/dev/null; then
    echo "Installing Telegraf from the InfluxData package repository"
    install_telegraf
    INSTALLED_TELEGRAF=true
fi
TELEGRAF_BIN=$(command -v telegraf)

if ! getent group telegraf >/dev/null; then
    groupadd --system telegraf
fi
if ! id -u telegraf >/dev/null 2>&1; then
    useradd --system --gid telegraf --no-create-home --shell /usr/sbin/nologin telegraf
fi

# The package starts its own telegraf.service with a sample config; this install
# runs only its own unit.
if $INSTALLED_TELEGRAF && systemctl list-unit-files telegraf.service >/dev/null 2>&1; then
    systemctl disable --now telegraf.service >/dev/null 2>&1 || true
fi

mkdir -p "$CONF_DIR"
chown root:telegraf "$CONF_DIR"
chmod 0750 "$CONF_DIR"
NEW_CONF=$CONF_DIR/telegraf.conf.new
trap 'rm -f "$NEW_CONF"' EXIT
(umask 077 && write_config >"$NEW_CONF")
chown root:telegraf "$NEW_CONF"
chmod 0640 "$NEW_CONF"

# The unit is part of the comparison, so a changed Telegraf path still restarts.
UNIT_TEXT="[Unit]
Description=OpenObserve Redfish collector (Telegraf)
After=network-online.target
Wants=network-online.target

[Service]
User=telegraf
Group=telegraf
ExecStart=$TELEGRAF_BIN --config $CONF_FILE
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target"
if [ -f "$CONF_FILE" ] && cmp -s "$NEW_CONF" "$CONF_FILE" &&
    printf '%s\n' "$UNIT_TEXT" | cmp -s - "$UNIT_FILE" && systemctl is-active --quiet "$UNIT_NAME"; then
    echo "No changes; $UNIT_NAME keeps running with its current config."
    exit 0
fi

check_output "the openobserve-redfish service was not started or changed"
check_devices "the openobserve-redfish service was not started or changed" \
    "$TELEGRAF_BIN" --config "$NEW_CONF" --test --input-filter redfish

# A re-run keeps the previous config and unit, to bring the old service back if the new one fails.
CONF_BAK=$CONF_FILE.bak
UNIT_BAK=$CONF_DIR/$UNIT_NAME.service.bak
HAVE_BACKUP=false
trap 'rm -f "$NEW_CONF" "$CONF_BAK" "$UNIT_BAK"' EXIT
if [ -f "$CONF_FILE" ] && [ -f "$UNIT_FILE" ]; then
    cp -p "$CONF_FILE" "$CONF_BAK"
    cp -p "$UNIT_FILE" "$UNIT_BAK"
    HAVE_BACKUP=true
fi

# Undoes every change below: a re-run gets the previous service back, a first install
# leaves no unit and no config holding credentials.
install_failed() {
    journalctl -u "$UNIT_NAME" -n 20 -o cat --no-pager >&2 || true
    if ! $HAVE_BACKUP; then
        systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
        rm -f "$UNIT_FILE" "$CONF_FILE"
        systemctl daemon-reload || true
        systemctl reset-failed "$UNIT_NAME" >/dev/null 2>&1 || true
        die "$1 Nothing was left installed. Inspect logs with: journalctl -u $UNIT_NAME -n 50"
    fi
    mv -f "$CONF_BAK" "$CONF_FILE"
    mv -f "$UNIT_BAK" "$UNIT_FILE"
    if systemctl daemon-reload && systemctl enable --quiet "$UNIT_NAME" &&
        systemctl restart "$UNIT_NAME" && sleep 5 && systemctl is-active --quiet "$UNIT_NAME"; then
        die "$1 The previous config was restored and the previous service is running again. Inspect logs with: journalctl -u $UNIT_NAME -n 50"
    fi
    die "$1 The previous config was restored, but it did not start either. Inspect logs with: journalctl -u $UNIT_NAME -n 50"
}

mv -f "$NEW_CONF" "$CONF_FILE" || install_failed "Could not write $CONF_FILE."
printf '%s\n' "$UNIT_TEXT" >"$UNIT_FILE" || install_failed "Could not write $UNIT_FILE."
systemctl daemon-reload || install_failed "systemctl daemon-reload failed."
systemctl enable --quiet "$UNIT_NAME" || install_failed "Could not enable $UNIT_NAME."
systemctl restart "$UNIT_NAME" || install_failed "$UNIT_NAME failed to start with the new config."
sleep 5
systemctl is-active --quiet "$UNIT_NAME" ||
    install_failed "$UNIT_NAME stopped after starting with the new config."

report_started "$UNIT_NAME service"
