# gNMI

Subscribes to gNMI streaming telemetry on network devices with
[Telegraf](https://github.com/influxdata/telegraf) and sends interface metrics to
OpenObserve. The collector dials in: it connects to each device's gNMI port and the
device streams samples back. `install.sh` installs it as a Linux service, or prints a
`telegraf.conf` to run in Docker or Kubernetes. Dial-out (the device connecting to the
collector) is not supported.

## What gets collected

The collector subscribes in SAMPLE mode, once per `--interval`, to these OpenConfig
paths under `/interfaces/interface/state`:

| Stream | Path | Notes |
| --- | --- | --- |
| `gnmi_interface_oper_status` | `oper-status` | 1 = up, 2 = down, 3 = testing, 4 = unknown, 5 = dormant, 6 = not present, 7 = lower layer down. The first data to appear. |
| `gnmi_interface_admin_status` | `admin-status` | 1 = up, 2 = down, 3 = testing (down by an admin, so not an outage) |
| `gnmi_interface_in_octets`, `gnmi_interface_out_octets` | `counters/in-octets`, `counters/out-octets` | Interface bytes in/out |
| `gnmi_interface_in_errors`, `gnmi_interface_out_errors` | `counters/in-errors`, `counters/out-errors` | Interface errors |
| `gnmi_interface_in_discards`, `gnmi_interface_out_discards` | `counters/in-discards`, `counters/out-discards` | Interface discards |

Metrics carry the labels `source` (the device address as you wrote it, without the
port) and `name` (the interface name). Devices send the status leaves as OpenConfig names
such as `UP`; the config maps them to the numbers above. The paths are vendor-neutral, so
a device must serve the OpenConfig interfaces model.

The collector also subscribes to the device's host name and LLDP neighbors, every
`--interval` but at most once a minute, and adds them as labels to every interface
series, so an alert on a port can name the device and what is cabled to it:

| Label | Holds |
| --- | --- |
| `hostname` | the device's host name (`/system/state/hostname`) |
| `chassis_id` | the device's own LLDP chassis ID (`/lldp/state/chassis-id`), the value its neighbors report as `neighbor_chassis_id` |
| `neighbor_system_name` | the neighbor's system name |
| `neighbor_port_id` | the neighbor's port ID: the port the cable ends at |
| `neighbor_chassis_id` | the neighbor's chassis ID |
| `neighbor_port_description` | the neighbor's port description |

The neighbor labels are the last neighbor seen on that port. They stay on the port's
series after the link goes down, so a port-down alert still names what was cabled there,
until a different neighbor (another LLDP id, chassis ID or port ID) shows up on that port
or the collector restarts. On a port with several LLDP neighbors the labels switch between
them and can be incomplete. A port that never had a neighbor has no neighbor labels. A
device that sends a neighbor's fields one at a time and reuses the LLDP id for a new
neighbor can show a mix of the two for one sample after the port is re-cabled.

Every time the collector starts, a port's first samples can arrive with only some of
these labels, or none, before the device's answers do. Each label set is a separate
series, so for a few minutes queries and alerts can count such a port twice, and an
upgrade from a collector without these labels starts new series for every port.

`hostname` needs the device to serve the OpenConfig system model, and the other labels the
OpenConfig LLDP model. Each is a subscription of its own, separate from the interface
paths, so a device that refuses one keeps its interface metrics and the other labels. The
installer warns when a device refuses one (not in Kubernetes, where it checks no device),
and the collector then retries it every 5 minutes. A device that accepts a subscription but
has nothing to send, such as a port without an LLDP neighbor, just lacks that label.

Devices that share a host name or address but differ in port have the same `source`,
so their metrics mix, and so do their host name and neighbor labels.

The dashboard's traffic, error and discard panels use 5-minute rate windows, so keep
`--interval` at 2 minutes or less.

## Linux

Needs systemd and root. Installs Telegraf from the InfluxData package repository (apt,
dnf or yum) if it isn't installed, writes `/etc/openobserve-gnmi/telegraf.conf` and
runs it as the `openobserve-gnmi` service. It never touches `/etc/telegraf/`; when it
installs the package itself, it disables the package's own `telegraf` service.

Before it changes a running collector, the installer (Linux or `--docker`) sends one empty
request to the OpenObserve metrics endpoint and stops if the URL or key is rejected.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/gnmi/install.sh && chmod +x install.sh && sudo ./install.sh {URL} {authorization_token} --devices 10.0.0.1:6030,10.0.0.2:57400 --username monitor --password 'secret'
```

| Option | Default | |
| --- | --- | --- |
| `--devices LIST` | required | `host:port`, comma-separated; repeatable. The port is required: gNMI listens on a different port per platform (for example 6030, 9339 or 57400), so there is no safe default. IPv6 is written `[addr]:port` |
| `--username STR`, `--password STR` | required with `--devices` | gNMI credentials shared by every device in the command |
| `--tls-ca FILE` | system trust store | PEM file with the CA that signed the devices' certificates |
| `--insecure-skip-verify` | | do not verify the devices' certificates (self-signed certificates) |
| `--no-tls` | | connect without TLS; the username and password travel unencrypted |
| `--devices-file PATH` | | devices and credentials from a file, instead of `--devices`, `--username`, `--password` and the TLS flags (see [Many devices](#many-devices)) |
| `--interval DUR` | `60s` | sample interval |
| `--docker` | | run as the `openobserve-gnmi` Docker container with `./gnmi-telegraf.conf`; no root needed (see [Docker](#docker)) |
| `--config-only` | | print `telegraf.conf` and exit; no root needed, runs on macOS too |
| `--ca-dir DIR` | | with `--config-only`: copy the CA files the config refers to into `DIR` |

TLS is on by default and the certificates are verified. `--tls-ca` and
`--insecure-skip-verify` cannot be combined, and neither can be used with `--no-tls`.
The installer copies a CA file next to its config (`/etc/openobserve-gnmi/ca-<hash>.pem`),
so the file can be deleted afterwards.

While the installer runs, its command line, including the token and the password, is
visible in `ps`, and it stays in shell history and sudo logs.

Before starting the service the installer subscribes to every device for about 10
seconds and prints how many answered, listing up to 20 that didn't. A device counts as
answering when its samples arrive. If none answers, it exits with an error and leaves
the service as it was. Re-running with an unchanged config doesn't restart the service.
If the new config fails to start, the previous config is restored and the previous
service started again, and the installer exits with an error.

### Several devices

```bash
# a comma-separated list
sudo ./install.sh {URL} {authorization_token} --username monitor --password 'secret' --devices 10.0.0.1:6030,10.0.0.2:57400,core-sw1:9339
# or repeat --devices
sudo ./install.sh {URL} {authorization_token} --username monitor --password 'secret' --devices 10.0.0.1:6030 --devices 10.0.0.2:57400
```

To add devices later, re-run the installer with the full list. It replaces the config
and restarts the service. `--devices` uses one set of credentials and TLS settings; for
devices that differ, use a devices file.

### Many devices

A devices file keeps the device list and all credentials off the command line, and lets
groups of devices use different credentials and TLS settings (profiles). The first run
of these commands creates `gnmi-devices.conf` with examples and stops; edit it, then run
the same command again, and again whenever the file changes.

Linux:

```bash
if [ ! -f gnmi-devices.conf ]; then
  (umask 077 && cat > gnmi-devices.conf <<'EOF'
[profile default]
username = monitor
password = change-me

[profile lab]
username = admin
password = change-me
insecure_skip_verify = true
# or, for a private CA: tls_ca = ./lab-ca.pem  (and remove insecure_skip_verify)

[devices]
10.0.0.1:6030
10.0.0.2:57400         lab
[2001:db8::1]:6030     lab
EOF
  ) && echo "Created gnmi-devices.conf. Add your devices and credentials, then run this command again."
else
  curl -O https://raw.githubusercontent.com/openobserve/agents/main/gnmi/install.sh \
    && chmod +x install.sh \
    && sudo ./install.sh {URL} {authorization_token} --devices-file gnmi-devices.conf
fi
```

Docker:

```bash
if [ ! -f gnmi-devices.conf ]; then
  (umask 077 && cat > gnmi-devices.conf <<'EOF'
[profile default]
username = monitor
password = change-me

[profile lab]
username = admin
password = change-me
insecure_skip_verify = true
# or, for a private CA: tls_ca = ./lab-ca.pem  (and remove insecure_skip_verify)

[devices]
10.0.0.1:6030
10.0.0.2:57400         lab
[2001:db8::1]:6030     lab
EOF
  ) && echo "Created gnmi-devices.conf. Add your devices and credentials, then run this command again."
else
  curl -O https://raw.githubusercontent.com/openobserve/agents/main/gnmi/install.sh \
    && chmod +x install.sh \
    && ./install.sh {URL} {authorization_token} --docker --devices-file gnmi-devices.conf
fi
```

Kubernetes:

```bash
if [ ! -f gnmi-devices.conf ]; then
  (umask 077 && cat > gnmi-devices.conf <<'EOF'
[profile default]
username = monitor
password = change-me

[profile lab]
username = admin
password = change-me
insecure_skip_verify = true
# or, for a private CA: tls_ca = ./lab-ca.pem  (and remove insecure_skip_verify)

[devices]
10.0.0.1:6030
10.0.0.2:57400         lab
[2001:db8::1]:6030     lab
EOF
  ) && echo "Created gnmi-devices.conf. Add your devices and credentials, then run this command again."
else
  curl -O https://raw.githubusercontent.com/openobserve/agents/main/gnmi/install.sh \
    && GNMI_CFG=$(mktemp -d) \
    && (umask 077 && bash install.sh {URL} {authorization_token} --config-only --ca-dir "$GNMI_CFG" --devices-file gnmi-devices.conf > "$GNMI_CFG/telegraf.conf") \
    && kubectl create namespace openobserve-gnmi --dry-run=client -o yaml | kubectl apply -f - \
    && kubectl -n openobserve-gnmi create secret generic openobserve-gnmi --from-file="$GNMI_CFG" \
      --dry-run=client -o yaml | kubectl apply --server-side -f - \
    && kubectl apply -f https://raw.githubusercontent.com/openobserve/agents/main/gnmi/kubernetes.yaml \
    && kubectl -n openobserve-gnmi rollout restart deploy/openobserve-gnmi \
    && rm -rf "$GNMI_CFG"
fi
```

- A profile sets `username` and `password` (both required) and optionally `tls`
  (`true` by default, `false` for no TLS), `tls_ca` (path to a PEM file) and
  `insecure_skip_verify` (`true` or `false`). `tls_ca` cannot be combined with
  `insecure_skip_verify` or `tls = false`.
- A device line is `host:port` or `[ipv6]:port`, then an optional profile name; without
  one it uses `default`. Devices listed twice are subscribed once, with the first
  profile given.
- `#` starts a comment line. Profile values follow the same rules as the flags.
- The installer warns if other users can read the file. It replaces `--devices`,
  `--username`, `--password` and the TLS flags; combining them is an error.

## Scale

Run one collector per site or network segment, close to its devices, and split a large
site's devices file across several collectors. The collector holds three gRPC connections
per device (interface metrics, host name, LLDP), and a re-run's device check briefly opens
three more beside the running collector's; a device that limits gNMI sessions below that
can refuse some of them. Each sample of every interface is buffered until it is sent; the
config buffers up to 500 metrics per device. The Kubernetes manifest limits memory to
1 GiB; raise it for large device lists. No sizing measurements have been made for gNMI.

## Docker

With `--docker` the installer runs Telegraf as the `openobserve-gnmi` container instead
of a systemd service. It needs a working `docker` command but not root, and runs on
Linux and macOS. It takes the same options as on Linux, and publishes no ports:

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/gnmi/install.sh && chmod +x install.sh && ./install.sh {URL} {authorization_token} --docker --devices 10.0.0.1:6030,10.0.0.2:57400 --username monitor --password 'secret'
```

The config is written to `gnmi-telegraf.conf` in the current directory, readable only by
you, and the container runs as your user to read it; run the installer from the same
directory each time. A `--tls-ca` file is copied to `gnmi-ca/` in the same directory,
which the installer manages (it removes `ca-*.pem` files the config no longer uses), and
mounted read-only into the container. It pulls `telegraf:1.40.4`, checks every device
once with a throwaway container, then stops the running collector and starts the new
one. If the new container does not start or stops within 10 seconds, the installer
prints its log, restores the previous `gnmi-telegraf.conf` and starts the previous container
again. Re-running with an unchanged config leaves the container alone. Invalid options,
a rejected URL or key, a failed pull or no answering device leave the running container and `gnmi-telegraf.conf` as
they were.

## Kubernetes

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/gnmi/install.sh \
  && GNMI_CFG=$(mktemp -d) \
  && (umask 077 && bash install.sh {URL} {authorization_token} --config-only --ca-dir "$GNMI_CFG" --devices 10.0.0.1:6030,10.0.0.2:57400 --username monitor --password 'secret' > "$GNMI_CFG/telegraf.conf") \
  && kubectl create namespace openobserve-gnmi --dry-run=client -o yaml | kubectl apply -f - \
  && kubectl -n openobserve-gnmi create secret generic openobserve-gnmi --from-file="$GNMI_CFG" \
    --dry-run=client -o yaml | kubectl apply --server-side -f - \
  && kubectl apply -f https://raw.githubusercontent.com/openobserve/agents/main/gnmi/kubernetes.yaml \
  && kubectl -n openobserve-gnmi rollout restart deploy/openobserve-gnmi \
  && rm -rf "$GNMI_CFG"
```

[kubernetes.yaml](kubernetes.yaml) runs one Telegraf replica. The config, and any CA
file the script copied with `--ca-dir`, live only in the `openobserve-gnmi` Secret,
mounted at `/etc/openobserve-gnmi`; the temporary directory the command builds them in is
deleted once the Secret is created. To change devices, run it again with the new options. The pod
starts as root (the image's entrypoint drops to the `telegraf` user), so it does not run
under the `restricted` Pod Security Standard.

## Manual config

Write the Telegraf config yourself, for example to mix credentials: one
`[[inputs.gnmi]]` block per set of credentials, each with as many devices as you like,
and, for each, two more with the same devices and credentials: one for the host name and
one for LLDP. Keep their `sample_interval` at 60s or more even when the interface paths
sample faster. The Starlark processor adds them to the interface metrics. Replace
`your_org` and `{authorization_token}`.

```toml
[agent]
  flush_interval = "10s"
  omit_hostname = true

# ---- gNMI: every device that shares these credentials ----
[[inputs.gnmi]]
  addresses = ["10.0.0.1:6030", "10.0.0.2:57400"]
  username = "monitor"
  password = "change-me"
  tls_enable = true
  ## Certificates are checked against the system trust store. For a private CA, set tls_ca
  ## to its PEM file; for a self-signed certificate, set insecure_skip_verify instead.
  # tls_ca = "/etc/openobserve-gnmi/ca.pem"
  # insecure_skip_verify = true
  encoding = "proto"
  redial = "10s"

  [[inputs.gnmi.subscription]]
    name = "gnmi_interface"
    origin = "openconfig"
    path = "/interfaces/interface/state/counters/in-octets"
    subscription_mode = "sample"
    sample_interval = "60s"

  [[inputs.gnmi.subscription]]
    name = "gnmi_interface"
    origin = "openconfig"
    path = "/interfaces/interface/state/counters/out-octets"
    subscription_mode = "sample"
    sample_interval = "60s"

  [[inputs.gnmi.subscription]]
    name = "gnmi_interface"
    origin = "openconfig"
    path = "/interfaces/interface/state/counters/in-errors"
    subscription_mode = "sample"
    sample_interval = "60s"

  [[inputs.gnmi.subscription]]
    name = "gnmi_interface"
    origin = "openconfig"
    path = "/interfaces/interface/state/counters/out-errors"
    subscription_mode = "sample"
    sample_interval = "60s"

  [[inputs.gnmi.subscription]]
    name = "gnmi_interface"
    origin = "openconfig"
    path = "/interfaces/interface/state/counters/in-discards"
    subscription_mode = "sample"
    sample_interval = "60s"

  [[inputs.gnmi.subscription]]
    name = "gnmi_interface"
    origin = "openconfig"
    path = "/interfaces/interface/state/counters/out-discards"
    subscription_mode = "sample"
    sample_interval = "60s"

  [[inputs.gnmi.subscription]]
    name = "gnmi_interface"
    origin = "openconfig"
    path = "/interfaces/interface/state/oper-status"
    subscription_mode = "sample"
    sample_interval = "60s"

  [[inputs.gnmi.subscription]]
    name = "gnmi_interface"
    origin = "openconfig"
    path = "/interfaces/interface/state/admin-status"
    subscription_mode = "sample"
    sample_interval = "60s"

# ---- gNMI: host name, then LLDP, of the same devices ----
## Own Subscribe each, so a device without the system or LLDP model keeps its other metrics.
## The alias names their errors apart; the slow redial limits their repeats.
[[inputs.gnmi]]
  alias = "system"
  addresses = ["10.0.0.1:6030", "10.0.0.2:57400"]
  username = "monitor"
  password = "change-me"
  tls_enable = true
  # tls_ca = "/etc/openobserve-gnmi/ca.pem"
  # insecure_skip_verify = true
  encoding = "proto"
  redial = "5m"

  [[inputs.gnmi.subscription]]
    name = "gnmi_device"
    origin = "openconfig"
    path = "/system/state/hostname"
    subscription_mode = "sample"
    sample_interval = "60s"

[[inputs.gnmi]]
  alias = "lldp"
  addresses = ["10.0.0.1:6030", "10.0.0.2:57400"]
  username = "monitor"
  password = "change-me"
  tls_enable = true
  # tls_ca = "/etc/openobserve-gnmi/ca.pem"
  # insecure_skip_verify = true
  encoding = "proto"
  redial = "5m"

  [[inputs.gnmi.subscription]]
    name = "gnmi_device"
    origin = "openconfig"
    path = "/lldp/state/chassis-id"
    subscription_mode = "sample"
    sample_interval = "60s"

  ## The whole neighbor container, so a neighbor's fields arrive together.
  [[inputs.gnmi.subscription]]
    name = "gnmi_lldp_neighbor"
    origin = "openconfig"
    path = "/lldp/interfaces/interface/neighbors/neighbor/state"
    subscription_mode = "sample"
    sample_interval = "60s"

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
        port = src + "\n" + metric.tags.get("name", "")
        nid = metric.tags.get("id", "")
        new = {"neighbor_" + k: str(v) for k, v in metric.fields.items()
               if k in ("system_name", "port_id", "chassis_id", "port_description")}
        nbr = state.get(port, {})
        for k in ("neighbor_chassis_id", "neighbor_port_id"):
            if k in new and k in nbr and new[k] != nbr[k]:
                nbr = {}
        if state.get(port + "\nid") != nid:
            nbr = {}
        nbr.update(new)
        state[port] = nbr
        state[port + "\nid"] = nid
        return None
    for key in (src, src + "\n" + metric.tags.get("name", "")):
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

# ---- Metrics -> OpenObserve Prometheus remote write ----
[[outputs.http]]
  namepass = ["gnmi_interface"]
  url = "https://api.openobserve.com/api/your_org/prometheus/api/v1/write"
  data_format = "prometheusremotewrite"
  [outputs.http.headers]
    Content-Type = "application/x-protobuf"
    Content-Encoding = "snappy"
    X-Prometheus-Remote-Write-Version = "0.1.0"
    Authorization = "Basic {authorization_token}"
```

The file holds credentials, so keep it readable only by Telegraf. Save it as
`gnmi-telegraf.conf` and run it with one of the following.

Docker (for a `tls_ca` file, add a `-v` option to both `docker run` commands that mounts it at
the path the config names):

```bash
docker pull telegraf:1.40.4 \
  && docker run --rm --user "$(id -u):$(id -g)" -v "$PWD/gnmi-telegraf.conf:/etc/telegraf/telegraf.conf:ro" \
    telegraf:1.40.4 telegraf --config /etc/telegraf/telegraf.conf --test >/dev/null \
  && (docker rm -f openobserve-gnmi >/dev/null 2>&1 || true) \
  && docker run -d --name openobserve-gnmi --restart unless-stopped --user "$(id -u):$(id -g)" \
    -v "$PWD/gnmi-telegraf.conf:/etc/telegraf/telegraf.conf:ro" telegraf:1.40.4
```

Kubernetes (for a `tls_ca` file, save it as `ca.pem` next to `gnmi-telegraf.conf`; the
command adds it to the Secret, which the manifest mounts at `/etc/openobserve-gnmi`):

```bash
kubectl create namespace openobserve-gnmi --dry-run=client -o yaml | kubectl apply -f - \
  && kubectl -n openobserve-gnmi create secret generic openobserve-gnmi --from-file=telegraf.conf=gnmi-telegraf.conf \
    $([ -f ca.pem ] && echo --from-file=ca.pem) --dry-run=client -o yaml | kubectl apply --server-side -f - \
  && kubectl apply -f https://raw.githubusercontent.com/openobserve/agents/main/gnmi/kubernetes.yaml \
  && kubectl -n openobserve-gnmi rollout restart deploy/openobserve-gnmi
```

Linux, with the Telegraf package's own service, no script needed:

```bash
# Install Telegraf first: https://docs.influxdata.com/telegraf/v1/install/
sudo install -m 640 -g telegraf gnmi-telegraf.conf /etc/telegraf/telegraf.conf
sudo systemctl restart telegraf
sudo systemctl status telegraf
```

This replaces the package's default `telegraf.conf` (host inputs only, no outputs); if
this host's Telegraf already has a config you want to keep, use the script, which runs a
separate `openobserve-gnmi` service.

## Uninstall

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/gnmi/uninstall.sh && chmod +x uninstall.sh && sudo ./uninstall.sh
```

Removes the `openobserve-gnmi` service and `/etc/openobserve-gnmi`. Telegraf, the
InfluxData package repository and the `telegraf` user stay in place; remove them with
your package manager if nothing else uses them. For Docker,
`docker rm -f openobserve-gnmi`, then delete `gnmi-telegraf.conf` and `gnmi-ca`; for
Kubernetes, `kubectl delete namespace openobserve-gnmi`.

## Troubleshooting

Test a config by hand; `--test` subscribes for the given number of seconds and prints
the samples. It exits 0 even when a device fails, so read the `E!` lines:

```bash
sudo telegraf --config /etc/openobserve-gnmi/telegraf.conf --test --test-wait 10 --input-filter gnmi
```

| Error | Cause |
| --- | --- |
| `code = Unauthenticated` | Wrong username or password, or the user may not use gNMI |
| `dial tcp ...: connect: connection refused` or `i/o timeout` | gNMI is not enabled on the device, the port is wrong, or a firewall blocks it |
| `x509: certificate signed by unknown authority` | Self-signed or private-CA certificate: use `--insecure-skip-verify`, or `--tls-ca` with the CA file |
| `tls: first record does not look like a TLS handshake` | The device speaks plain gRPC: use `--no-tls` |
| `error reading server preface: EOF` | The device requires TLS but the collector connects without it |
| `[inputs.gnmi::system]` or `[inputs.gnmi::lldp] Error in plugin: aborted gNMI subscription: rpc error: code = ...`, for example `Unimplemented`, `NotFound` or `InvalidArgument` | The device does not serve the OpenConfig system model (no `hostname` label) or LLDP model (no `chassis_id` or neighbor labels). Its interface metrics are not affected |

Telegraf's errors do not name the device. The installer finds the ones that did not
answer by checking which devices' samples arrived. Service logs:
`journalctl -u openobserve-gnmi -n 50`.
