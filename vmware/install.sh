#!/bin/bash
# Collects VMware vSphere metrics and ESXi syslog with the OpenTelemetry Collector and sends
# them to OpenObserve. Config-only and --docker modes must keep working on macOS /bin/bash 3.2.
set -euo pipefail

OTEL_VERSION="0.167.0"
CONF_DIR=/etc/openobserve-vmware
CONF_FILE=$CONF_DIR/config.yaml
CA_PATH=$CONF_DIR/ca.pem
BIN_DIR=/opt/openobserve-vmware
BIN=$BIN_DIR/otelcol-contrib
SVC_USER=openobserve-vmware
UNIT_NAME=openobserve-vmware
UNIT_FILE=/etc/systemd/system/$UNIT_NAME.service
DOCKER_NAME=openobserve-vmware
DOCKER_IMAGE=otel/opentelemetry-collector-contrib:$OTEL_VERSION

# Scratch files, set later; they may hold the password or a session cookie.
JAR="" NEW_CONF="" WORKDIR=""
trap 'rm -rf "$JAR" "$NEW_CONF" "$WORKDIR"' EXIT

usage() {
    cat >&2 <<EOF
Usage: $0 <URL> <Authorization_Key> --vcenter URL --username USER [options]

  <URL>                 e.g. https://api.openobserve.com/api/your_org/
  <Authorization_Key>   base64 Basic credential, without "Basic "

  --vcenter URL         vCenter Server or ESXi host to collect from, https://host[:port]
  --username USER       vCenter user with the Read-only role on the vCenter, the cluster and
                        everything below it
                        The password is read from the VCENTER_PASSWORD environment variable, or
                        asked for on the terminal.
  --ca-file PATH        PEM file with the CA that signed the vCenter certificate
  --insecure-skip-verify
                        do not verify the vCenter certificate (default: verify)
  --syslog-port PORT    TCP port for ESXi syslog, RFC 5424 with octet counting (default: 1514)
  --no-syslog           do not receive ESXi syslog
  --docker              run the collector as the openobserve-vmware Docker container, with its
                        config in ./vmware-otelcol.yaml; no root needed
  --config-only         print the collector config to stdout and exit, without installing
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

VCENTER=""
USERNAME=""
CA_FILE=""
INSECURE=false
SYSLOG=true
SYSLOG_PORT=1514
CONFIG_ONLY=false
DOCKER=false

while [ "$#" -gt 0 ]; do
    case "$1" in
        --insecure-skip-verify) INSECURE=true; shift; continue ;;
        --no-syslog) SYSLOG=false; shift; continue ;;
        --config-only) CONFIG_ONLY=true; shift; continue ;;
        --docker) DOCKER=true; shift; continue ;;
        --vcenter|--username|--ca-file|--syslog-port) ;;
        -h|--help) usage ;;
        *) echo "ERROR: Unknown option: $1" >&2; usage ;;
    esac
    if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        die "$1 needs a value"
    fi
    case "$1" in
        --vcenter)      VCENTER=${2%/} ;;
        --username)     USERNAME=$2 ;;
        --ca-file)      CA_FILE=$2 ;;
        --syslog-port)  SYSLOG_PORT=$2 ;;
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

if [[ ! "$AUTH_KEY" =~ ^[A-Za-z0-9+/=]+$ ]]; then
    die "Authorization_Key must be the base64 credential, without the \"Basic \" prefix"
fi

[ -n "$VCENTER" ] || die "--vcenter is required, e.g. --vcenter https://vcenter.example.com"
[ -n "$USERNAME" ] || die "--username is required"
if [[ ! "$VCENTER" =~ ^https://[^/[:space:]\"\\]+$ ]]; then
    die "--vcenter must look like https://host or https://host:port (got: $VCENTER)"
fi
if $INSECURE && [ -n "$CA_FILE" ]; then
    die "--ca-file and --insecure-skip-verify cannot be combined"
fi
if [ -n "$CA_FILE" ]; then
    [ -f "$CA_FILE" ] && [ -r "$CA_FILE" ] || die "--ca-file: cannot read $CA_FILE"
    [[ "$(cat "$CA_FILE")" == *'-----BEGIN CERTIFICATE-----'* ]] || die "--ca-file: $CA_FILE is not a PEM certificate"
fi
if [[ ! "$SYSLOG_PORT" =~ ^[0-9]{1,5}$ ]] || [ "$((10#$SYSLOG_PORT))" -lt 1 ] || [ "$((10#$SYSLOG_PORT))" -gt 65535 ]; then
    die "--syslog-port must be a port between 1 and 65535 (got: $SYSLOG_PORT)"
fi
SYSLOG_PORT=$((10#$SYSLOG_PORT))

# The values go into quoted YAML, which a newline or tab would break.
check_value() {
    case "$2" in
        *[[:cntrl:]]*) die "$1 may not contain control characters such as newlines or tabs" ;;
    esac
}
check_value URL "$URL"
check_value --vcenter "$VCENTER"
check_value --username "$USERNAME"

# Before the password prompt, so a missing prerequisite is not found after typing it.
if ! $DOCKER && ! $CONFIG_ONLY; then
    [ "$(uname -s)" = Linux ] || die "Installing needs Linux with systemd; use --docker or --config-only elsewhere"
    [ "$(id -u)" -eq 0 ] || die "Run as root (sudo), or use --docker or --config-only"
    command -v systemctl >/dev/null || die "systemd is required; use --config-only and run the collector in Docker instead"
    command -v tar >/dev/null || die "tar is needed to unpack the collector"
fi

if [ -z "${VCENTER_PASSWORD:-}" ]; then
    [ -t 0 ] || die "Set the VCENTER_PASSWORD environment variable (there is no terminal to ask on)"
    IFS= read -r -s -p "Password for $USERNAME on $VCENTER: " VCENTER_PASSWORD
    echo >&2
    [ -n "$VCENTER_PASSWORD" ] || die "The password is empty"
fi
check_value VCENTER_PASSWORD "$VCENTER_PASSWORD"

# Prints a YAML double-quoted string; $ is doubled because the collector expands it.
yaml_quote() {
    printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\$/$$/g')"
}

# ---- Collector config ----

write_config() {
    cat <<EOF
# Generated by https://github.com/openobserve/agents/blob/main/vmware/install.sh for otelcol-contrib $OTEL_VERSION
receivers:
  vcenter:
    endpoint: $(yaml_quote "$VCENTER")
    username: $(yaml_quote "$USERNAME")
    password: $(yaml_quote "$VCENTER_PASSWORD")
    collection_interval: 60s
EOF
    if $INSECURE; then
        printf '    tls:\n      insecure_skip_verify: true\n'
    elif [ -n "$CA_FILE" ]; then
        printf '    tls:\n      ca_file: %s\n' "$(yaml_quote "${CA_REF:-$CA_PATH}")"
    fi
    if $SYSLOG; then
        cat <<EOF
  syslog:
    tcp:
      listen_address: "0.0.0.0:$SYSLOG_PORT"
    protocol: rfc5424
    enable_octet_counting: true
processors:
  # The receiver leaves the octet count in front of the raw line in the body.
  transform/syslog:
    log_statements:
      - set(log.body, log.attributes["message"]) where log.attributes["message"] != nil
      - delete_key(log.attributes, "message")
EOF
    fi
    cat <<EOF
exporters:
  otlp_http/metrics:
    endpoint: $(yaml_quote "$BASE_URL")
    headers:
      Authorization: "Basic $AUTH_KEY"
EOF
    if $SYSLOG; then
        cat <<EOF
  otlp_http/logs:
    endpoint: $(yaml_quote "$BASE_URL")
    headers:
      Authorization: "Basic $AUTH_KEY"
      stream-name: vmware_syslog
    # Limited in bytes, because log lines vary in length and the container in kubernetes.yaml
    # may use 512 MiB. Batches being sent or retried count too.
    sending_queue:
      sizer: bytes
      queue_size: 33554432
      batch:
        sizer: items
EOF
    fi
    cat <<EOF
service:
  telemetry:
    # Its default metrics port, 8888, would clash with another collector on this host.
    metrics:
      level: none
  pipelines:
    metrics:
      receivers: [vcenter]
      exporters: [otlp_http/metrics]
EOF
    if $SYSLOG; then
        cat <<EOF
    logs:
      receivers: [syslog]
      processors: [transform/syslog]
      exporters: [otlp_http/logs]
EOF
    fi
}

if $CONFIG_ONLY; then
    [ ! -t 1 ] || die "The config holds the vCenter password; redirect the output to a file"
    write_config
    exit 0
fi

# ---- Checks ----

# An empty OTLP request gets 200 when the key is accepted.
check_output() {
    local code
    command -v curl >/dev/null || die "curl is needed to check $BASE_URL; $1"
    echo "Checking $BASE_URL"
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 -X POST -H 'Content-Type: application/x-protobuf' \
        -H "Authorization: Basic $AUTH_KEY" --data-binary '' "$BASE_URL/v1/metrics") ||
        die "Could not connect to $BASE_URL, so $1"
    case "$code" in
        401|403) die "OpenObserve rejected the Authorization_Key (HTTP $code), so $1" ;;
        404) die "HTTP 404 from $BASE_URL: check the URL and organization, so $1" ;;
    esac
}

xml_escape() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# Logs in to the vCenter or ESXi API and out again; the password goes to curl on stdin.
check_vcenter() {
    local resp sm rc=0 envelope tls=()
    echo "Checking $VCENTER"
    command -v curl >/dev/null || die "curl is needed to check $VCENTER; $1"
    if $INSECURE; then tls=(-k); elif [ -n "$CA_FILE" ]; then tls=(--cacert "$CA_FILE"); fi
    JAR=$(mktemp)
    envelope='<soapenv:Envelope xmlns:soapenv="http://schemas.xmlsoap.org/soap/envelope/"><soapenv:Body>'
    call() {
        curl -sS --max-time 20 ${tls[@]+"${tls[@]}"} -b "$JAR" -c "$JAR" -H 'Content-Type: text/xml' \
            -H 'SOAPAction: "urn:vim25/6.5"' --data-binary @- "$VCENTER/sdk"
    }
    # The session manager is SessionManager on a vCenter and ha-sessionmgr on an ESXi host.
    sm=$(printf '%s<RetrieveServiceContent xmlns="urn:vim25"><_this type="ServiceInstance">ServiceInstance</_this></RetrieveServiceContent></soapenv:Body></soapenv:Envelope>' \
        "$envelope" | call | sed -n 's/.*<sessionManager[^>]*>\([^<]*\)<.*/\1/p') || rc=$?
    case "$rc:$sm" in
        0:?*) ;;
        0:*) die "$VCENTER did not answer like a vCenter or ESXi API, so $1" ;;
        60:*|35:*) die "The certificate of $VCENTER is not trusted; use --ca-file, or --insecure-skip-verify for a self-signed one. $1" ;;
        *) die "Could not connect to $VCENTER (curl exit $rc), so $1" ;;
    esac
    resp=$(printf '%s<Login xmlns="urn:vim25"><_this type="SessionManager">%s</_this><userName>%s</userName><password>%s</password></Login></soapenv:Body></soapenv:Envelope>' \
        "$envelope" "$sm" "$(xml_escape "$USERNAME")" "$(xml_escape "$VCENTER_PASSWORD")" | call) || true
    case "$resp" in
        *'<LoginResponse'*)
            printf '%s<Logout xmlns="urn:vim25"><_this type="SessionManager">%s</_this></Logout></soapenv:Body></soapenv:Envelope>' "$envelope" "$sm" | call >/dev/null || true ;;
        *InvalidLogin*) die "$VCENTER rejected the username or password, so $1" ;;
        *) die "Could not log in to $VCENTER, so $1" ;;
    esac
    rm -f "$JAR"
}

report_started() {
    echo "$1 started, collecting from $VCENTER every 60s."
    echo "To confirm, look for the vcenter_host_cpu_usage metric in OpenObserve within a minute or two."
    if $SYSLOG; then
        cat <<EOF

To send ESXi syslog here, run on each ESXi host (8.0 or later for RFC 5424). --loghost replaces the
host's whole list of remote log hosts: check it with "esxcli system syslog config get" first, and to
keep the existing ones pass them and this one together, comma-separated, inside the one quoted string.
  esxcli system syslog config set --loghost='tcp://${COLLECTOR_ADDR:-<this-host>}:$SYSLOG_PORT?formatter=RFC_5424&framing=octet_counting'
  esxcli network firewall ruleset set -r syslog -e true
  esxcli system syslog reload
It lands in the vmware_syslog logs stream. Open TCP $SYSLOG_PORT in this host's firewall.
EOF
    fi
}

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

    DOCKER_CONF=$PWD/vmware-otelcol.yaml
    NEW_CONF=$DOCKER_CONF.new
    PREV_CONF=$DOCKER_CONF.previous
    CONF_TEXT=$(write_config)
    # rm first so an existing file or symlink at that name is never written through.
    rm -f "$NEW_CONF"
    if [ -z "$CA_FILE" ] && [ -f "$DOCKER_CONF" ] && printf '%s\n' "$CONF_TEXT" | cmp -s - "$DOCKER_CONF" &&
        docker_running "$DOCKER_NAME" && [ "$(docker inspect -f '{{.Config.Image}}' "$DOCKER_NAME")" = "$DOCKER_IMAGE" ]; then
        echo "No changes; the $DOCKER_NAME container keeps running with its current config."
        exit 0
    fi

    check_output "the $DOCKER_NAME container was not started or changed"
    check_vcenter "the $DOCKER_NAME container was not started or changed"
    echo "Pulling $DOCKER_IMAGE"
    docker pull -q "$DOCKER_IMAGE" >/dev/null || die "Could not pull $DOCKER_IMAGE; nothing was changed"
    (umask 077 && printf '%s\n' "$CONF_TEXT" >"$NEW_CONF")
    CA_MOUNT=()
    if [ -n "$CA_FILE" ]; then
        CA_MOUNT=(-v "$(cd "$(dirname "$CA_FILE")" && pwd)/$(basename "$CA_FILE"):$CA_PATH:ro")
    fi
    docker run --rm --user "$(id -u):$(id -g)" ${CA_MOUNT[@]+"${CA_MOUNT[@]}"} -v "$NEW_CONF:$CONF_FILE:ro" "$DOCKER_IMAGE" validate --config "$CONF_FILE" ||
        die "The collector rejected the generated config; the $DOCKER_NAME container was not started or changed"

    # Backed up while the old collector still runs, so nothing after the stop is outside the rollback.
    HAD_CONF=false
    if [ -f "$DOCKER_CONF" ]; then
        { rm -f "$PREV_CONF" && cp -p "$DOCKER_CONF" "$PREV_CONF"; } ||
            die "Could not back up $DOCKER_CONF to $PREV_CONF; nothing was changed"
        HAD_CONF=true
    fi
    HAD_CONTAINER=false
    # The old collector must stop first: both bind the syslog port.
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
    if $SYSLOG; then
        RUN_ARGS+=(-p "$SYSLOG_PORT:$SYSLOG_PORT")
    fi
    RUN_ARGS+=(${CA_MOUNT[@]+"${CA_MOUNT[@]}"})
    RUN_ARGS+=(-v "$DOCKER_CONF:$CONF_FILE:ro" "$DOCKER_IMAGE" --config "$CONF_FILE")
    docker run "${RUN_ARGS[@]}" >/dev/null || docker_failed "$DOCKER_NAME failed to start with the new config."
    # A crash on start shows only as a stopped container or a restart a few seconds later.
    sleep 10
    [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$DOCKER_NAME" 2>/dev/null)" = "true 0" ] ||
        docker_failed "$DOCKER_NAME stopped or restarted after starting with the new config (is TCP $SYSLOG_PORT already in use?)."

    docker rm -f "$DOCKER_NAME-previous" >/dev/null 2>&1 || true
    rm -f "$PREV_CONF"
    report_started "$DOCKER_NAME container"
    exit 0
fi

# ---- Linux install ----

# The unit is part of the comparison, so a changed collector path still restarts.
UNIT_TEXT="[Unit]
Description=OpenObserve VMware vSphere collector (OpenTelemetry Collector)
After=network-online.target
Wants=network-online.target

[Service]
User=$SVC_USER
Group=$SVC_USER
ExecStart=$BIN --config $CONF_FILE
# Lets a --syslog-port below 1024 bind.
AmbientCapabilities=CAP_NET_BIND_SERVICE
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target"
CONF_TEXT=$(write_config)

# True when the installed collector is the pinned version.
bin_ok() {
    [ -x "$BIN" ] && [[ "$("$BIN" --version 2>/dev/null)" == *" $OTEL_VERSION" ]]
}

if [ -f "$CONF_FILE" ] && bin_ok && printf '%s\n' "$CONF_TEXT" | cmp -s - "$CONF_FILE" &&
    printf '%s\n' "$UNIT_TEXT" | cmp -s - "$UNIT_FILE" && { [ -z "$CA_FILE" ] || cmp -s "$CA_FILE" "$CA_PATH"; } &&
    systemctl is-active --quiet "$UNIT_NAME"; then
    echo "No changes; $UNIT_NAME keeps running with its current config."
    exit 0
fi

check_output "the $UNIT_NAME service was not started or changed"
check_vcenter "the $UNIT_NAME service was not started or changed"

WORKDIR=$(mktemp -d)

# A re-run with the same version keeps the installed binary; another version is staged here
# and only replaces it just before the restart.
NEW_BIN=$BIN
if ! bin_ok; then
    case "$(uname -m)" in
        x86_64)  ARCH=amd64 ;;
        aarch64) ARCH=arm64 ;;
        *) die "Unsupported architecture: $(uname -m)" ;;
    esac
    DOWNLOAD_URL="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${OTEL_VERSION}/otelcol-contrib_${OTEL_VERSION}_linux_${ARCH}.tar.gz"
    echo "Downloading $DOWNLOAD_URL"
    curl -fsSL "$DOWNLOAD_URL" -o "$WORKDIR/otelcol-contrib.tar.gz" || die "Failed to download the collector from $DOWNLOAD_URL"
    tar -xzf "$WORKDIR/otelcol-contrib.tar.gz" -C "$WORKDIR" otelcol-contrib || die "Could not unpack the collector archive"
    NEW_BIN=$WORKDIR/otelcol-contrib
fi

# The collector reads the CA file while validating, before it is installed.
(umask 077 && CA_REF=$CA_FILE write_config >"$WORKDIR/validate.yaml")
"$NEW_BIN" validate --config "$WORKDIR/validate.yaml" || die "The collector rejected the generated config; the $UNIT_NAME service was not started or changed"

# What this run creates, for install_failed to remove again on a first install.
MADE_GROUP=false MADE_USER=false MADE_BIN=false MADE_BIN_DIR=false
if ! getent group "$SVC_USER" >/dev/null; then
    groupadd --system "$SVC_USER"
    MADE_GROUP=true
fi
if ! id -u "$SVC_USER" >/dev/null 2>&1; then
    useradd --system --gid "$SVC_USER" --no-create-home --shell /usr/sbin/nologin "$SVC_USER"
    MADE_USER=true
fi

# A re-run keeps the previous config and unit, to bring the old service back if the new one fails.
BACKUP=$WORKDIR/backup
HAVE_BACKUP=false
if [ -f "$CONF_FILE" ] && [ -f "$UNIT_FILE" ]; then
    mkdir "$BACKUP"
    cp -a "$CONF_DIR/." "$BACKUP/"
    cp -p "$UNIT_FILE" "$WORKDIR/unit.bak"
    HAVE_BACKUP=true
    if [ "$NEW_BIN" != "$BIN" ] && [ -x "$BIN" ]; then
        cp -p "$BIN" "$BIN.bak"
    fi
fi

# Undoes every change below: a re-run gets the previous service back, a first install
# leaves no unit and no config holding credentials.
install_failed() {
    journalctl -u "$UNIT_NAME" -n 20 -o cat --no-pager >&2 || true
    if ! $HAVE_BACKUP; then
        systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
        rm -rf "$UNIT_FILE" "$CONF_DIR"
        systemctl daemon-reload || true
        systemctl reset-failed "$UNIT_NAME" >/dev/null 2>&1 || true
        if $MADE_BIN; then rm -f "$BIN"; fi
        if $MADE_BIN_DIR; then rmdir "$BIN_DIR" 2>/dev/null || true; fi
        if $MADE_USER; then userdel "$SVC_USER" 2>/dev/null || true; fi
        if $MADE_GROUP && getent group "$SVC_USER" >/dev/null; then groupdel "$SVC_USER" || true; fi
        die "$1 Nothing was left installed. Inspect logs with: journalctl -u $UNIT_NAME -n 50"
    fi
    rm -rf "$CONF_DIR"
    mkdir "$CONF_DIR"
    cp -a "$BACKUP/." "$CONF_DIR/"
    cp -p "$WORKDIR/unit.bak" "$UNIT_FILE"
    if [ -f "$BIN.bak" ]; then
        mv -f "$BIN.bak" "$BIN"
    fi
    if systemctl daemon-reload && systemctl enable --quiet "$UNIT_NAME" &&
        systemctl restart "$UNIT_NAME" && sleep 5 && systemctl is-active --quiet "$UNIT_NAME"; then
        die "$1 The previous config was restored and the previous service is running again. Inspect logs with: journalctl -u $UNIT_NAME -n 50"
    fi
    die "$1 The previous config was restored, but it did not start either. Inspect logs with: journalctl -u $UNIT_NAME -n 50"
}

{ mkdir -p "$CONF_DIR" && chown root:"$SVC_USER" "$CONF_DIR" && chmod 0750 "$CONF_DIR" && rm -f "$CA_PATH"; } ||
    install_failed "Could not set up $CONF_DIR."
if [ -n "$CA_FILE" ]; then
    install -m 0640 -o root -g "$SVC_USER" "$CA_FILE" "$CA_PATH" || install_failed "Could not write $CA_PATH."
fi
(umask 077 && printf '%s\n' "$CONF_TEXT" >"$WORKDIR/config.yaml") || install_failed "Could not write the config."
install -m 0640 -o root -g "$SVC_USER" "$WORKDIR/config.yaml" "$CONF_FILE" || install_failed "Could not write $CONF_FILE."
printf '%s\n' "$UNIT_TEXT" >"$UNIT_FILE" || install_failed "Could not write $UNIT_FILE."
systemctl daemon-reload || install_failed "systemctl daemon-reload failed."
systemctl enable --quiet "$UNIT_NAME" || install_failed "Could not enable $UNIT_NAME."
if [ "$NEW_BIN" != "$BIN" ]; then
    [ -e "$BIN_DIR" ] || MADE_BIN_DIR=true
    [ -e "$BIN" ] || MADE_BIN=true
    mkdir -p "$BIN_DIR" || install_failed "Could not create $BIN_DIR."
    install -m 0755 "$NEW_BIN" "$BIN.new" || install_failed "Could not install $BIN."
    mv -f "$BIN.new" "$BIN" || install_failed "Could not install $BIN."
fi
systemctl restart "$UNIT_NAME" || install_failed "$UNIT_NAME failed to start with the new config."
# A bind failure on the syslog port only shows a few seconds after start.
sleep 5
systemctl is-active --quiet "$UNIT_NAME" ||
    install_failed "$UNIT_NAME stopped after starting with the new config (is TCP $SYSLOG_PORT already in use?)."
rm -f "$BIN.bak"

COLLECTOR_ADDR=$(hostname -I 2>/dev/null | awk '{print $1}') || true
report_started "$UNIT_NAME service"
