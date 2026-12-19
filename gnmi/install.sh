#!/bin/bash
# Subscribes to gNMI streaming telemetry on network devices with Telegraf, sending interface
# metrics to OpenObserve. Config-only and --docker modes must keep working on macOS /bin/bash 3.2.
set -euo pipefail

CONF_DIR=/etc/openobserve-gnmi
CONF_FILE=$CONF_DIR/telegraf.conf
UNIT_NAME=openobserve-gnmi
UNIT_FILE=/etc/systemd/system/$UNIT_NAME.service
INFLUX_KEY_FPR=24C975CBA61A024EE1B631787C3D57159FC2F927
MAX_LISTED_FAILURES=20
TEST_WAIT=10
DOCKER_NAME=openobserve-gnmi
DOCKER_IMAGE=telegraf:1.40.4
# Where the config finds CA files in every runtime: copied here on Linux, mounted in Docker and Kubernetes.
CA_RUNTIME_DIR=/etc/openobserve-gnmi

usage() {
    cat >&2 <<EOF
Usage: $0 <URL> <Authorization_Key> (--devices LIST | --devices-file PATH) [options]

  <URL>                 e.g. https://api.openobserve.com/api/your_org/
  <Authorization_Key>   base64 Basic credential, without "Basic "

  --devices LIST        devices to subscribe to, as host:port, comma-separated, e.g.
                        10.0.0.1:6030,10.0.0.2:57400 (repeatable); gNMI ports differ per
                        platform, so the port is required
  --username STR        gNMI username (required with --devices)
  --password STR        gNMI password (required with --devices)
  --tls-ca FILE         PEM file with the CA that signed the devices' certificates
                        (default: the system trust store)
  --insecure-skip-verify  do not verify the devices' certificates (self-signed certificates)
  --no-tls              connect without TLS; the username and password travel unencrypted
  --devices-file PATH   devices and credential profiles from a file, for many devices;
                        replaces --devices, --username, --password and the TLS flags
                        (see gnmi/README.md)
  --interval DUR        sample interval (default: 60s)
  --docker              run the collector as the openobserve-gnmi Docker container, with its
                        config in ./gnmi-telegraf.conf; no root needed
  --config-only         print the Telegraf config to stdout and exit, without installing
  --ca-dir DIR          with --config-only: copy the CA files the config refers to into DIR,
                        to be mounted at $CA_RUNTIME_DIR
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
TLS_CA=""
TLS_FLAGS_SET=false
SKIP_VERIFY=false
NO_TLS=false
INTERVAL=60s
CONFIG_ONLY=false
CA_DIR=""
DOCKER=false

while [ "$#" -gt 0 ]; do
    case "$1" in
        --insecure-skip-verify) SKIP_VERIFY=true; TLS_FLAGS_SET=true; shift; continue ;;
        --no-tls) NO_TLS=true; TLS_FLAGS_SET=true; shift; continue ;;
        --config-only) CONFIG_ONLY=true; shift; continue ;;
        --docker) DOCKER=true; shift; continue ;;
        --devices|--devices-file|--username|--password|--tls-ca|--ca-dir|--interval) ;;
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
        --tls-ca)       TLS_CA=$2; TLS_FLAGS_SET=true ;;
        --ca-dir)       CA_DIR=$2 ;;
        --interval)     INTERVAL=$2 ;;
    esac
    shift 2
done

# ---- Validate everything before anything is installed ----

if $DOCKER && $CONFIG_ONLY; then
    die "--docker and --config-only cannot be combined"
fi
if [ -n "$CA_DIR" ] && ! $CONFIG_ONLY; then
    die "--ca-dir only goes with --config-only"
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

# First 8 hex digits of the SHA-256 of file $1.
file_hash() {
    { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi; } | cut -c1-8
}

# Credential profiles, one Telegraf input each. Parallel arrays, since bash 3.2 has no maps.
# P_CA is the CA file as given; P_CA_NAME is its name in the runtime's CA directory.
P_NAME=()
P_USER=()
P_PASS=()
P_TLS=()
P_CA=()
P_CA_NAME=()
P_SKIP=()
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
V6_RE='^\[([0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*)\]:([0-9]+)$'
PORT_HINT="gNMI listens on a different port per platform, so write host:port"

# Appends device $1 with profile $2; $3 names it in errors, $4 is its line number.
add_device() {
    local dev=$1 host port o
    if [[ "$dev" =~ $V6_RE ]]; then
        host="[${BASH_REMATCH[1]}]"
        port=${BASH_REMATCH[2]}
    else
        case "$dev" in
            '['*) die "$3: '$dev' is not a valid IPv6 address; write it as [addr]:port" ;;
            *:*:*) die "$3: '$dev' is not host:port (write IPv6 as [addr]:port)" ;;
            *:*) host=${dev%:*}; port=${dev##*:} ;;
            *) die "$3: '$dev' has no port. $PORT_HINT" ;;
        esac
        if [[ ! "$host" =~ $HOST_RE ]]; then
            die "$3: '$dev' is not a valid host:port"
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
    DEVICE_ENTRIES[${#DEVICE_ENTRIES[@]}]="$host:$((10#$port)) $2 $4"
}

# Checks CA file $1 and sets CA_NAME to its name in the runtime's CA directory.
check_ca() {
    local f=$1 where=$2
    [ -f "$f" ] && [ -r "$f" ] || die "$where: cannot read the CA file $f"
    awk '/^-----BEGIN CERTIFICATE-----/ { found = 1 } END { exit !found }' "$f" ||
        die "$where: $f is not a PEM certificate file"
    CA_NAME=ca-$(file_hash "$f").pem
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
        tls)
            case "$val" in
                true|false) P_TLS[i]=$val ;;
                *) die "$where: tls must be true or false (got: $val)" ;;
            esac ;;
        tls_ca)
            check_ca "$val" "$where"
            P_CA[i]=$val
            P_CA_NAME[i]=$CA_NAME ;;
        insecure_skip_verify)
            case "$val" in
                true|false) P_SKIP[i]=$val ;;
                *) die "$where: insecure_skip_verify must be true or false (got: $val)" ;;
            esac ;;
        *) die "$where: unknown key '$key' (use username, password, tls, tls_ca or insecure_skip_verify)" ;;
    esac
}

read_devices_file() {
    local f=$1 n=0 line section="" i key val dev prof where perms hdr
    [ -f "$f" ] && [ -r "$f" ] || die "--devices-file: cannot read $f"
    perms=$(find -L "$f" -prune \( -perm -040 -o -perm -004 -o -perm -020 -o -perm -002 \))
    if [ -n "$perms" ]; then
        echo "WARNING: $f holds gNMI credentials but other users can read it; run: chmod 600 $f" >&2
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
                    P_TLS[i]=true
                    P_CA[i]=""
                    P_CA_NAME[i]=""
                    P_SKIP[i]=false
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
        [ -n "${P_USER[$i]}" ] || die "$hdr needs a username"
        [ -n "${P_PASS[$i]}" ] || die "$hdr needs a password"
        if [ "${P_TLS[$i]}" = false ]; then
            [ -z "${P_CA[$i]}" ] || die "$hdr has tls = false, so tls_ca does nothing"
            [ "${P_SKIP[$i]}" = false ] || die "$hdr has tls = false, so insecure_skip_verify does nothing"
        elif [ -n "${P_CA[$i]}" ] && [ "${P_SKIP[$i]}" = true ]; then
            die "$hdr sets both tls_ca and insecure_skip_verify; the CA would not be used"
        fi
    done
    while read -r prof n; do
        find_profile "$prof"
        [ "$PIDX" -ge 0 ] || die "$f line $n: profile '$prof' is not defined"
    done < <(printf '%s\n' ${DEVICE_ENTRIES[@]+"${DEVICE_ENTRIES[@]}"} | awk 'NF && !seen[$2]++ { print $2, $3 }')
}

if [ -n "$DEVICES_FILE" ]; then
    if [ -n "$DEVICES$USERNAME$PASSWORD" ] || $TLS_FLAGS_SET; then
        die "--devices-file replaces --devices, --username, --password and the TLS flags; put devices and credentials in the file"
    fi
    read_devices_file "$DEVICES_FILE"
else
    if [ -z "$DEVICES" ]; then
        die "--devices or --devices-file is required, e.g. --devices 10.0.0.1:6030,10.0.0.2:57400"
    fi
    [ -n "$USERNAME" ] || die "--username is required with --devices"
    [ -n "$PASSWORD" ] || die "--password is required with --devices"
    check_credential --username "$USERNAME"
    check_credential --password "$PASSWORD"
    if $NO_TLS && { $SKIP_VERIFY || [ -n "$TLS_CA" ]; }; then
        die "--no-tls cannot be combined with --tls-ca or --insecure-skip-verify"
    fi
    if $SKIP_VERIFY && [ -n "$TLS_CA" ]; then
        die "--tls-ca and --insecure-skip-verify cannot be combined; the CA would not be used"
    fi
    CA_NAME=""
    [ -z "$TLS_CA" ] || check_ca "$TLS_CA" --tls-ca
    P_NAME=(default)
    P_LINE=(0)
    P_USER=("$USERNAME")
    P_PASS=("$PASSWORD")
    if $NO_TLS; then P_TLS=(false); else P_TLS=(true); fi
    P_CA=("$TLS_CA")
    P_CA_NAME=("$CA_NAME")
    P_SKIP=("$SKIP_VERIFY")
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
    die "--devices is empty, e.g. --devices 10.0.0.1:6030,10.0.0.2:57400"
fi

for i in "${!P_NAME[@]}"; do
    if [ "${P_TLS[$i]}" = false ]; then
        echo "WARNING: profile '${P_NAME[$i]}' connects without TLS; its username and password travel unencrypted" >&2
        break
    fi
done

SHARED_HOSTS=$(printf '%s\n' "$DEVICE_LINES" | awk '{ h = $1; sub(/:[0-9]+$/, "", h); n[tolower(h)]++ } END { for (h in n) if (n[h] > 1) print h }' | tr '\n' ' ')
if [ -n "$SHARED_HOSTS" ]; then
    echo "WARNING: more than one port on the same host ($SHARED_HOSTS); their metrics get the same source label and mix, host names and neighbors too" >&2
fi

# Distinct CA file names of all profiles, one per line.
ca_names() {
    printf '%s\n' ${P_CA_NAME[@]+"${P_CA_NAME[@]}"} | awk 'NF && !seen[$0]++'
}

# Copies each profile's CA file into directory $1 under its content-hashed name, so a re-run
# never changes a file the running collector reads. New files are listed in STAGED_NEW.
STAGED_NEW=()
stage_cas() {
    local dest=$1 i
    for i in "${!P_NAME[@]}"; do
        [ -n "${P_CA_NAME[$i]}" ] || continue
        [ ! -f "$dest/${P_CA_NAME[$i]}" ] || continue
        if ! { (umask 077 && cp "${P_CA[$i]}" "$dest/${P_CA_NAME[$i]}.new") &&
            mv -f "$dest/${P_CA_NAME[$i]}.new" "$dest/${P_CA_NAME[$i]}"; }; then
            die "Could not copy ${P_CA[$i]} to $dest"
        fi
        STAGED_NEW[${#STAGED_NEW[@]}]=$dest/${P_CA_NAME[$i]}
    done
}

# Removes CA files in $1 that the config no longer refers to.
prune_cas() {
    local f keep
    keep=$(ca_names)
    for f in "$1"/ca-*.pem; do
        [ -f "$f" ] || continue
        printf '%s\n' "$keep" | awk -v n="${f##*/}" '$0 == n { found = 1 } END { exit !found }' || rm -f "$f"
    done
}

# Prints a TOML basic string.
toml_quote() {
    printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
}

# ---- Telegraf config ----

# Subscriptions as name:path, per [[inputs.gnmi]] block.
SUBS_INTERFACE=""
for leaf in counters/in-octets counters/out-octets counters/in-errors counters/out-errors \
    counters/in-discards counters/out-discards oper-status admin-status; do
    SUBS_INTERFACE="$SUBS_INTERFACE gnmi_interface:/interfaces/interface/state/$leaf"
done
SUBS_SYSTEM="gnmi_device:/system/state/hostname"
# The whole neighbor container, so a device sends a neighbor's fields together and a new
# neighbor never borrows the old one's; the join keeps only four of them.
SUBS_LLDP="gnmi_device:/lldp/state/chassis-id gnmi_lldp_neighbor:/lldp/interfaces/interface/neighbors/neighbor/state"
# Host name and neighbors rarely change: sample them at most once a minute, whatever --interval is.
LABEL_INTERVAL=$INTERVAL
case "$INTERVAL" in
    *ms) LABEL_INTERVAL=60s ;;
    *s) if [ "${INTERVAL%s}" -lt 60 ]; then LABEL_INTERVAL=60s; fi ;;
esac

# Prints the [[inputs.gnmi]] blocks for profile $1, if it has devices: interface metrics, the
# host name, and LLDP.
write_input() {
    local i=$1 agents sub subs block iv
    agents=$(printf '%s\n' "$DEVICE_LINES" | awk -v p="${P_NAME[$i]}" '$2 "" == p "" { printf "    \"%s\",\n", $1 }')
    [ -n "$agents" ] || return 0
    for block in interface system lldp; do
        cat <<EOF

[[inputs.gnmi]]
  addresses = [
$agents
  ]
  username = $(toml_quote "${P_USER[$i]}")
  password = $(toml_quote "${P_PASS[$i]}")
  tls_enable = ${P_TLS[$i]}
EOF
        if [ -n "${P_CA_NAME[$i]}" ]; then
            echo "  tls_ca = $(toml_quote "$CA_RUNTIME_DIR/${P_CA_NAME[$i]}")"
        fi
        if [ "${P_SKIP[$i]}" = true ]; then
            echo "  insecure_skip_verify = true"
        fi
        case "$block" in
            interface)
                subs=$SUBS_INTERFACE iv=$INTERVAL
                printf '  encoding = "proto"\n  redial = "10s"\n'
                ;;
            *)
                # Own Subscribe each: a device without the system or LLDP model keeps its other metrics.
                # The alias keeps their errors out of the answered count; the slow redial limits repeats.
                if [ "$block" = system ]; then subs=$SUBS_SYSTEM; else subs=$SUBS_LLDP; fi
                iv=$LABEL_INTERVAL
                printf '  alias = "%s"\n  encoding = "proto"\n  redial = "5m"\n' "$block"
                ;;
        esac
        for sub in $subs; do
            cat <<EOF

  [[inputs.gnmi.subscription]]
    name = "${sub%%:*}"
    origin = "openconfig"
    path = "${sub#*:}"
    subscription_mode = "sample"
    sample_interval = "$iv"
EOF
        done
    done
}

write_config() {
    local i buffer=$((DEVICE_COUNT * 500))
    [ "$buffer" -ge 10000 ] || buffer=10000
    cat <<EOF
# Generated by https://github.com/openobserve/agents/blob/main/gnmi/install.sh
[agent]
  flush_interval = "10s"
  ## A sample of every device lands at once; the buffer holds it (500 metrics per device).
  metric_batch_size = 5000
  metric_buffer_limit = $buffer
  omit_hostname = true
EOF
    for i in "${!P_NAME[@]}"; do
        write_input "$i"
    done
    cat <<EOF

## Joins host name and LLDP neighbor onto each interface metric by device (source) and port (name).
## A new neighbor id, chassis ID or port ID drops the port's old labels; other LLDP fields are ignored.
[[processors.starlark]]
  namepass = ["gnmi_interface", "gnmi_device", "gnmi_lldp_neighbor"]
  source = '''
def apply(metric):
    src = metric.tags.get("source", "")
    if metric.name == "gnmi_device":
        state.setdefault(src, {}).update({k: str(v) for k, v in metric.fields.items()})
        return None
    if metric.name == "gnmi_lldp_neighbor":
        port = src + "\\n" + metric.tags.get("name", "")
        nid = metric.tags.get("id", "")
        new = {"neighbor_" + k: str(v) for k, v in metric.fields.items()
               if k in ("system_name", "port_id", "chassis_id", "port_description")}
        nbr = state.get(port, {})
        for k in ("neighbor_chassis_id", "neighbor_port_id"):
            if k in new and k in nbr and new[k] != nbr[k]:
                nbr = {}
        if state.get(port + "\\nid") != nid:
            nbr = {}
        nbr.update(new)
        state[port] = nbr
        state[port + "\\nid"] = nid
        return None
    for key in (src, src + "\\n" + metric.tags.get("name", "")):
        for k, v in state.get(key, {}).items():
            metric.tags[k] = v
    return metric
'''

## Devices send status as OpenConfig enum names; metrics need numbers (the same codes as SNMP).
[[processors.enum]]
  namepass = ["gnmi_interface"]
  [[processors.enum.mapping]]
    fields = ["oper_status"]
    [processors.enum.mapping.value_mappings]
      UP = 1
      DOWN = 2
      TESTING = 3
      UNKNOWN = 4
      DORMANT = 5
      NOT_PRESENT = 6
      LOWER_LAYER_DOWN = 7
  [[processors.enum.mapping]]
    fields = ["admin_status"]
    [processors.enum.mapping.value_mappings]
      UP = 1
      DOWN = 2
      TESTING = 3

[[outputs.http]]
  namepass = ["gnmi_interface"]
  url = "$METRICS_URL"
  data_format = "prometheusremotewrite"
  [outputs.http.headers]
    Content-Type = "application/x-protobuf"
    Content-Encoding = "snappy"
    X-Prometheus-Remote-Write-Version = "0.1.0"
    Authorization = "Basic $AUTH_KEY"
EOF
}

# Runs telegraf --test (the command after $1) and sets FAILED_COUNT. Telegraf's errors do not
# name the device, so a device answered when its address shows up as the source of a sample.
check_devices() {
    local unchanged=$1 seen
    shift
    echo "Checking $DEVICE_COUNT device(s); this takes about $TEST_WAIT seconds"
    TEST_RC=0
    TEST_LOG=$("$@" 2>&1 | awk '
        /^> / && match($0, /,source=[^, ]+/) { seen[tolower(substr($0, RSTART + 8, RLENGTH - 8))] = 1; next }
        { print }
        END { for (s in seen) print "SEEN " s }') || TEST_RC=$?
    ERRORS=$(printf '%s\n' "$TEST_LOG" | sed -n 's/.* E! \[inputs\.gnmi\] //p' | sort -u)
    seen=$(printf '%s\n' "$TEST_LOG" | sed -n '/^SEEN /p')
    if [ "$TEST_RC" -ne 0 ] && [ -z "$ERRORS" ]; then
        printf '%s\n' "$TEST_LOG" >&2
        die "Telegraf rejected the generated config"
    fi
    FAILED=$({ printf '%s\n' "$seen"; printf '%s\n' "$DEVICE_LINES"; } | awk '
        $1 == "SEEN" { seen[$2] = 1; next }
        NF {
            host = $1
            sub(/:[0-9]+$/, "", host)
            gsub(/\[|\]/, "", host)
            if (!(tolower(host) in seen)) print $1
        }')
    FAILED_COUNT=0
    if [ -n "$FAILED" ]; then
        FAILED_COUNT=$(printf '%s\n' "$FAILED" | wc -l | tr -d ' ')
    fi
    echo "$((DEVICE_COUNT - FAILED_COUNT)) of $DEVICE_COUNT devices answered"
    if [ "$FAILED_COUNT" -gt 0 ]; then
        echo "These devices did not answer: wrong username/password, TLS settings or gNMI port, or device unreachable" >&2
        # sed reads all of its input; head would exit early and fail the pipe under pipefail.
        printf '%s\n' "$FAILED" | sed -n "1,${MAX_LISTED_FAILURES}s/^/  - /p" >&2
        if [ "$FAILED_COUNT" -gt "$MAX_LISTED_FAILURES" ]; then
            echo "  and $((FAILED_COUNT - MAX_LISTED_FAILURES)) more" >&2
        fi
        if [ -n "$ERRORS" ]; then
            echo "Telegraf reported:" >&2
            printf '%s\n' "$ERRORS" | sed -n '1,5s/^/  /p' >&2
        fi
    fi
    if [ "$FAILED_COUNT" -ge "$DEVICE_COUNT" ]; then
        die "No device answered, so $unchanged. Check the devices, the username and password, the TLS settings, and that the gNMI ports are reachable"
    fi
    LABEL_ERRORS=$(printf '%s\n' "$TEST_LOG" | sed -n -E 's/.* E! \[inputs\.gnmi::(system|lldp)\] /\1: /p' | sort -u)
    if [ -n "$LABEL_ERRORS" ]; then
        echo "WARNING: the host name or LLDP subscription failed for some devices, so their metrics lack those labels (devices that did not answer show here too). Telegraf reported:" >&2
        printf '%s\n' "$LABEL_ERRORS" | sed -n '1,5s/^/  /p' >&2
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
    echo "$1 started, subscribed to $((DEVICE_COUNT - FAILED_COUNT)) of $DEVICE_COUNT device(s), sampling every $INTERVAL."
    echo "To confirm, look for the gnmi_interface_oper_status metric in OpenObserve within a minute or two."
}

if $CONFIG_ONLY; then
    if [ -n "$(ca_names)" ] && [ -z "$CA_DIR" ]; then
        die "A CA file needs --ca-dir DIR with --config-only, to copy it where the container can mount it at $CA_RUNTIME_DIR"
    fi
    if [ -n "$CA_DIR" ]; then
        [ -d "$CA_DIR" ] && [ -w "$CA_DIR" ] || die "--ca-dir: $CA_DIR is not a writable directory"
        stage_cas "$CA_DIR"
    fi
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

    DOCKER_CONF=$PWD/gnmi-telegraf.conf
    NEW_CONF=$DOCKER_CONF.new
    PREV_CONF=$DOCKER_CONF.previous
    DOCKER_CA_DIR=$PWD/gnmi-ca
    # rm first so an existing file or symlink at that name is never written through.
    rm -f "$NEW_CONF"
    trap 'rm -f "$NEW_CONF" ${STAGED_NEW[@]+"${STAGED_NEW[@]}"}' EXIT
    CA_MOUNT=()
    if [ -n "$(ca_names)" ]; then
        (umask 077 && mkdir -p "$DOCKER_CA_DIR") || die "Could not create $DOCKER_CA_DIR"
        stage_cas "$DOCKER_CA_DIR"
        CA_MOUNT=(-v "$DOCKER_CA_DIR:$CA_RUNTIME_DIR:ro")
    fi
    (umask 077 && write_config >"$NEW_CONF")
    if [ -f "$DOCKER_CONF" ] && cmp -s "$NEW_CONF" "$DOCKER_CONF" && docker_running "$DOCKER_NAME" &&
        [ "$(docker inspect -f '{{.Config.Image}}' "$DOCKER_NAME")" = "$DOCKER_IMAGE" ]; then
        echo "No changes; the $DOCKER_NAME container keeps running with its current config."
        STAGED_NEW=()
        exit 0
    fi

    check_output "the $DOCKER_NAME container was not started or changed"
    check_devices "the $DOCKER_NAME container was not started or changed" \
        docker run --rm --user "$(id -u):$(id -g)" -v "$NEW_CONF:/etc/telegraf/telegraf.conf:ro" \
        ${CA_MOUNT[@]+"${CA_MOUNT[@]}"} "$DOCKER_IMAGE" telegraf --test --test-wait "$TEST_WAIT" --input-filter gnmi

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
    RUN_ARGS+=(-v "$DOCKER_CONF:/etc/telegraf/telegraf.conf:ro")
    RUN_ARGS+=(${CA_MOUNT[@]+"${CA_MOUNT[@]}"} "$DOCKER_IMAGE")
    docker run "${RUN_ARGS[@]}" >/dev/null || docker_failed "$DOCKER_NAME failed to start with the new config."
    # A crash on start shows only as a stopped container or a restart a few seconds later.
    sleep 10
    [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$DOCKER_NAME" 2>/dev/null)" = "true 0" ] ||
        docker_failed "$DOCKER_NAME stopped or restarted after starting with the new config."

    docker rm -f "$DOCKER_NAME-previous" >/dev/null 2>&1 || true
    rm -f "$PREV_CONF"
    STAGED_NEW=()
    if [ -d "$DOCKER_CA_DIR" ]; then
        prune_cas "$DOCKER_CA_DIR"
        rmdir "$DOCKER_CA_DIR" 2>/dev/null || true
    fi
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
trap 'rm -f "$NEW_CONF" ${STAGED_NEW[@]+"${STAGED_NEW[@]}"}' EXIT
stage_cas "$CONF_DIR"
for f in $(ca_names); do
    chown root:telegraf "$CONF_DIR/$f"
    chmod 0640 "$CONF_DIR/$f"
done
(umask 077 && write_config >"$NEW_CONF")
chown root:telegraf "$NEW_CONF"
chmod 0640 "$NEW_CONF"

# The unit is part of the comparison, so a changed Telegraf path still restarts.
UNIT_TEXT="[Unit]
Description=OpenObserve gNMI collector (Telegraf)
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
    STAGED_NEW=()
    exit 0
fi

check_output "the openobserve-gnmi service was not started or changed"
check_devices "the openobserve-gnmi service was not started or changed" \
    "$TELEGRAF_BIN" --config "$NEW_CONF" --test --test-wait "$TEST_WAIT" --input-filter gnmi

# A re-run keeps the previous config and unit, to bring the old service back if the new one fails.
CONF_BAK=$CONF_FILE.bak
UNIT_BAK=$CONF_DIR/$UNIT_NAME.service.bak
HAVE_BACKUP=false
trap 'rm -f "$NEW_CONF" "$CONF_BAK" "$UNIT_BAK" ${STAGED_NEW[@]+"${STAGED_NEW[@]}"}' EXIT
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
# A failure to connect or to read the config only shows a few seconds after start.
sleep 5
systemctl is-active --quiet "$UNIT_NAME" ||
    install_failed "$UNIT_NAME stopped after starting with the new config."

STAGED_NEW=()
prune_cas "$CONF_DIR"
report_started "$UNIT_NAME service"
