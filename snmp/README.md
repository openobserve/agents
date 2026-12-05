# SNMP

Polls network devices over SNMP and receives SNMP traps with
[Telegraf](https://github.com/influxdata/telegraf), and sends both to OpenObserve.
`install.sh` installs it as a Linux service, or prints a `telegraf.conf` to run in
Docker or Kubernetes.

## What gets collected

| Signal | Stream | Notes |
| --- | --- | --- |
| Metrics | `snmp_uptime` | Device uptime in timeticks (1/100 s). The first data to appear. |
| Metrics | `interface_ifhcinoctets`, `interface_ifhcoutoctets` | Interface bytes in/out (64-bit counters) |
| Metrics | `interface_ifhighspeed` | Interface speed in Mbit/s |
| Metrics | `interface_ifoperstatus` | 1 = up, 2 = down |
| Metrics | `interface_ifadminstatus` | 1 = up, 2 = down (shut down by an admin, so not an outage) |
| Metrics | `interface_ifinerrors`, `interface_ifouterrors` | Interface errors |
| Logs | `snmp_traps` | One record per trap: `trap_oid`, `trap_name`, `mib`, `source` (sender address), `version`, `varbinds` |

Metrics carry the labels `agent_host` (the device address, without port), `sysname`
and, for interfaces, `ifname`. OpenObserve lowercases metric and label names.

OIDs are numeric, so no MIB files or net-snmp tools are needed. Traps are received as
SNMP v1/v2c on UDP 162. A trap's variables are stored together in `varbinds` as one JSON
string, so the stream keeps the same columns whatever the device sends. `trap_name`, `mib`
and the `varbinds` keys are names where the collector has MIB files, numeric OIDs otherwise.

## Linux

Needs systemd and root. Installs Telegraf from the InfluxData package repository (apt,
dnf or yum) if it isn't installed, writes `/etc/openobserve-snmp/telegraf.conf` and
runs it as the `openobserve-snmp` service. It never touches `/etc/telegraf/`; when it
installs the package itself, it disables the package's own `telegraf` service.

Before it changes a running collector, the installer (Linux or `--docker`) sends one empty
request to the OpenObserve metrics endpoint and stops if the URL or key is rejected.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/snmp/install.sh && chmod +x install.sh && sudo ./install.sh {URL} {authorization_token} --devices 10.0.0.1,10.0.0.2 --community public
```

SNMP v3 (authPriv) for polling; traps are still received as SNMP v1/v2c only:

```bash
sudo ./install.sh {URL} {authorization_token} --devices 10.0.0.1 --snmp-version 3 \
  --v3-user monitor --v3-auth-pass 'auth-secret' --v3-priv-pass 'priv-secret' \
  --v3-auth-protocol SHA256 --v3-priv-protocol AES256
```

| Option | Default | |
| --- | --- | --- |
| `--devices LIST` | required | `host` or `host:port`, comma-separated; repeatable |
| `--devices-file PATH` | | devices and credentials from a file, instead of `--devices`, `--community` and `--v3-*` (see [Many devices](#many-devices)) |
| `--snmp-version V` | `3` with `--v3-user`, else `2c` | `2c` or `3`; with `3`, missing v3 flags or `--community` fail instead of falling back to v2c; with `2c`, any `--v3-*` flag fails; not allowed with `--devices-file` |
| `--community STR` | `public` | v2c community; ignored with `--v3-user` |
| `--v3-user STR` | | switches to SNMP v3 authPriv |
| `--v3-auth-pass`, `--v3-priv-pass` | | required with `--v3-user`, at least 8 characters |
| `--v3-auth-protocol` | `SHA` | `SHA`, `SHA256`, `SHA512`, `MD5` |
| `--v3-priv-protocol` | `AES` | `AES`, `AES256`, `DES` |
| `--no-traps` | | don't listen for traps |
| `--interval DUR` | `60s` | poll interval |
| `--docker` | | run as the `openobserve-snmp` Docker container with `./snmp-telegraf.conf`; no root needed (see [Docker](#docker)) |
| `--config-only` | | print `telegraf.conf` and exit; no root needed, runs on macOS too |

While the installer runs, its command line, including the token and v3 passwords, is
visible in `ps`, and it stays in shell history and sudo logs.

Before starting the service the installer polls every device once and prints how many
answered, listing up to 20 that didn't. If none answers, it exits with an error and
leaves the service as it was. Re-running with an unchanged config doesn't restart the
service. If the new config fails to start (for example, UDP 162 is taken), the previous
config is restored and the previous service started again, and the installer exits
with an error.

### Several devices

```bash
# a comma-separated list
sudo ./install.sh {URL} {authorization_token} --devices 10.0.0.1,10.0.0.2,core-sw1:1161
# or repeat --devices
sudo ./install.sh {URL} {authorization_token} --devices 10.0.0.1 --devices 10.0.0.2
```

To add devices later, re-run the installer with the full list. It replaces the config
and restarts the service. `--devices` uses one set of credentials; for devices with
different credentials, use a devices file.

### Many devices

A devices file keeps the device list and all SNMP credentials off the command line, and
lets groups of devices use different credentials (profiles). The first run of these
commands creates `snmp-devices.conf` with examples and stops; edit it, then run the same
command again, and again whenever the file changes.

Linux:

```bash
if [ ! -f snmp-devices.conf ]; then
  (umask 077 && cat > snmp-devices.conf <<'EOF'
[profile default]
version = 2c
community = public

[profile core-v3]
version = 3
user = monitor
auth_pass = change-me-auth
priv_pass = change-me-priv
# optional: auth_protocol = SHA|SHA256|SHA512|MD5, priv_protocol = AES|AES256|DES

[devices]
10.0.0.1
10.0.0.2:1161
10.0.1.0/28            core-v3
[2001:db8::1]          core-v3
EOF
  ) && echo "Created snmp-devices.conf. Add your devices and credentials, then run this command again."
else
  curl -O https://raw.githubusercontent.com/openobserve/agents/main/snmp/install.sh \
    && chmod +x install.sh \
    && sudo ./install.sh {URL} {authorization_token} --devices-file snmp-devices.conf
fi
```

Docker:

```bash
if [ ! -f snmp-devices.conf ]; then
  (umask 077 && cat > snmp-devices.conf <<'EOF'
[profile default]
version = 2c
community = public

[profile core-v3]
version = 3
user = monitor
auth_pass = change-me-auth
priv_pass = change-me-priv
# optional: auth_protocol = SHA|SHA256|SHA512|MD5, priv_protocol = AES|AES256|DES

[devices]
10.0.0.1
10.0.0.2:1161
10.0.1.0/28            core-v3
[2001:db8::1]          core-v3
EOF
  ) && echo "Created snmp-devices.conf. Add your devices and credentials, then run this command again."
else
  curl -O https://raw.githubusercontent.com/openobserve/agents/main/snmp/install.sh \
    && chmod +x install.sh \
    && ./install.sh {URL} {authorization_token} --docker --devices-file snmp-devices.conf
fi
```

Kubernetes:

```bash
if [ ! -f snmp-devices.conf ]; then
  (umask 077 && cat > snmp-devices.conf <<'EOF'
[profile default]
version = 2c
community = public

[profile core-v3]
version = 3
user = monitor
auth_pass = change-me-auth
priv_pass = change-me-priv
# optional: auth_protocol = SHA|SHA256|SHA512|MD5, priv_protocol = AES|AES256|DES

[devices]
10.0.0.1
10.0.0.2:1161
10.0.1.0/28            core-v3
[2001:db8::1]          core-v3
EOF
  ) && echo "Created snmp-devices.conf. Add your devices and credentials, then run this command again."
else
  curl -O https://raw.githubusercontent.com/openobserve/agents/main/snmp/install.sh \
    && (umask 077 && rm -f snmp-telegraf.conf.new && bash install.sh {URL} {authorization_token} --config-only --devices-file snmp-devices.conf > snmp-telegraf.conf.new) \
    && mv snmp-telegraf.conf.new snmp-telegraf.conf \
    && kubectl create namespace openobserve-snmp --dry-run=client -o yaml | kubectl apply -f - \
    && kubectl -n openobserve-snmp create secret generic openobserve-snmp --from-file=telegraf.conf=snmp-telegraf.conf \
      --dry-run=client -o yaml | kubectl apply --server-side -f - \
    && kubectl apply -f https://raw.githubusercontent.com/openobserve/agents/main/snmp/kubernetes.yaml \
    && kubectl -n openobserve-snmp rollout restart deploy/openobserve-snmp \
    && rm snmp-telegraf.conf
fi
```

- A device line is `host`, `host:port`, `[ipv6]`, `[ipv6]:port` or an IPv4 network,
  then an optional profile name; without one it uses `default`.
- A network expands to its host addresses, up to a /22 (1024 addresses) per line.
  Devices listed twice are polled once, with the first profile given.
- `#` starts a comment line. Profile values follow the same rules as the flags.
- The installer warns if other users can read the file. It replaces `--devices`,
  `--community` and the `--v3-*` flags; combining them is an error.

## Scale

Run one collector per site or network segment, close to its devices. For a large site,
split the devices file across several collectors. Point each device's traps at one
collector (or more, for redundancy).

Measured with Telegraf 1.40.4 polling simulated devices (8 interfaces each, so 57
series per device) every 60 s, on a 14-core Linux VM:

| Devices | Poll time | Telegraf CPU | Telegraf memory (RSS) | Samples sent |
| --- | --- | --- | --- | --- |
| 1,000 | 2 s | 1.5% of one core | 300-360 MB | 950/s |
| 3,000 | 2.5 s | 4.5% of one core | 580-800 MB | 2,850/s |

No poll overran the interval and no samples were dropped. Memory grows with the number
of devices, about 0.3 GB per 1,000 devices here; the Kubernetes manifest allows 1 GiB, so
raise its limit for more than about 3,000 devices. Devices are polled
concurrently, so slow or unreachable devices add little to the poll time. Devices with
more interfaces send more samples and need more memory; the config buffers up to 100
metrics per device for each poll. The pre-start device check took 2-3 s at both sizes.

## Docker

With `--docker` the installer runs Telegraf as the `openobserve-snmp` container instead
of a systemd service. It needs a working `docker` command but not root, and runs on
Linux and macOS. It takes the same options as on Linux:

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/snmp/install.sh && chmod +x install.sh && ./install.sh {URL} {authorization_token} --docker --devices 10.0.0.1,10.0.0.2 --community public
```

The config is written to `snmp-telegraf.conf` in the current directory, readable only by
you, and the container runs as your user to read it; run the installer from the same
directory each time. It pulls `telegraf:1.40.4`, checks every device once with a
throwaway container, then stops the running collector and starts the new one. If the
new container does not start or stops within 10 seconds, the installer prints its log,
restores the previous `snmp-telegraf.conf` and starts the previous container again. Re-running
with an unchanged config leaves the container alone. Invalid options, a rejected URL or key, a failed pull or
no answering device leave the running container and `snmp-telegraf.conf` as they were.

## Kubernetes

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/snmp/install.sh \
  && (umask 077 && rm -f snmp-telegraf.conf.new && bash install.sh {URL} {authorization_token} --config-only --devices 10.0.0.1,10.0.0.2 --community public > snmp-telegraf.conf.new) \
  && mv snmp-telegraf.conf.new snmp-telegraf.conf \
  && kubectl create namespace openobserve-snmp --dry-run=client -o yaml | kubectl apply -f - \
  && kubectl -n openobserve-snmp create secret generic openobserve-snmp --from-file=telegraf.conf=snmp-telegraf.conf \
    --dry-run=client -o yaml | kubectl apply --server-side -f - \
  && kubectl apply -f https://raw.githubusercontent.com/openobserve/agents/main/snmp/kubernetes.yaml \
  && kubectl -n openobserve-snmp rollout restart deploy/openobserve-snmp \
  && rm snmp-telegraf.conf
```

[kubernetes.yaml](kubernetes.yaml) runs one Telegraf replica and a `snmp-traps`
LoadBalancer Service on UDP 162. Point device traps at the Service's external IP.
The config lives only in the `openobserve-snmp` Secret; the local `snmp-telegraf.conf` is
deleted once the Secret is created. To change devices, run it again with the new options.
The `snmp-traps` Service is created even with `--no-traps`; delete it if you don't want
it. The pod starts as root (the image's entrypoint grants the trap-port capability and then
drops to the `telegraf` user), so it does not run under the `restricted` Pod Security Standard.

## Traps

Devices send traps to UDP 162 on the collector. Open that port in the host firewall.
Docker replaces each trap's sender IP (`source`) with its gateway address; to keep
sender IPs, run the Linux script on the host instead. In Kubernetes the manifest sets
`externalTrafficPolicy: Local` to keep the device address. The trap's own variables
are unaffected.

## Manual config

Write the Telegraf config yourself, for example to mix credentials: one
`[[inputs.snmp]]` block per set of credentials, each with as many devices as you like.
Replace `your_org` and `{authorization_token}`.

```toml
[agent]
  interval = "60s"
  flush_interval = "10s"
  omit_hostname = true
  ## Numeric OIDs + gosmi: no MIB files and no net-snmp tools needed on the host.
  snmp_translator = "gosmi"

# ---- SNMP v2c: every device that shares this community ----
[[inputs.snmp]]
  agents = ["udp://10.0.0.1:161", "udp://10.0.0.2:161", "udp://core-sw1:1161"]
  version = 2
  community = "public"
  agent_host_tag = "agent_host"
  timeout = "5s"
  retries = 1

  [[inputs.snmp.field]]
    name = "sysName"
    oid = ".1.3.6.1.2.1.1.5.0"
    is_tag = true
  [[inputs.snmp.field]]
    name = "uptime"
    oid = ".1.3.6.1.2.1.1.3.0"

  # No table oid: only these fields are collected, even where MIB files are installed.
  [[inputs.snmp.table]]
    name = "interface"
    inherit_tags = ["sysName"]
    [[inputs.snmp.table.field]]
      name = "ifName"
      oid = ".1.3.6.1.2.1.31.1.1.1.1"
      is_tag = true
    [[inputs.snmp.table.field]]
      name = "ifHCInOctets"
      oid = ".1.3.6.1.2.1.31.1.1.1.6"
    [[inputs.snmp.table.field]]
      name = "ifHCOutOctets"
      oid = ".1.3.6.1.2.1.31.1.1.1.10"
    [[inputs.snmp.table.field]]
      name = "ifHighSpeed"
      oid = ".1.3.6.1.2.1.31.1.1.1.15"
    [[inputs.snmp.table.field]]
      name = "ifOperStatus"
      oid = ".1.3.6.1.2.1.2.2.1.8"
    [[inputs.snmp.table.field]]
      name = "ifAdminStatus"
      oid = ".1.3.6.1.2.1.2.2.1.7"
    [[inputs.snmp.table.field]]
      name = "ifInErrors"
      oid = ".1.3.6.1.2.1.2.2.1.14"
    [[inputs.snmp.table.field]]
      name = "ifOutErrors"
      oid = ".1.3.6.1.2.1.2.2.1.20"

# ---- SNMP v3 (authPriv): devices with their own user ----
[[inputs.snmp]]
  agents = ["udp://10.0.1.1:161", "udp://10.0.1.2:161"]
  version = 3
  sec_name = "monitor"
  sec_level = "authPriv"
  auth_protocol = "SHA"
  auth_password = "auth-secret"
  priv_protocol = "AES"
  priv_password = "priv-secret"
  agent_host_tag = "agent_host"
  timeout = "5s"
  retries = 1

  [[inputs.snmp.field]]
    name = "sysName"
    oid = ".1.3.6.1.2.1.1.5.0"
    is_tag = true
  [[inputs.snmp.field]]
    name = "uptime"
    oid = ".1.3.6.1.2.1.1.3.0"

  # No table oid: only these fields are collected, even where MIB files are installed.
  [[inputs.snmp.table]]
    name = "interface"
    inherit_tags = ["sysName"]
    [[inputs.snmp.table.field]]
      name = "ifName"
      oid = ".1.3.6.1.2.1.31.1.1.1.1"
      is_tag = true
    [[inputs.snmp.table.field]]
      name = "ifHCInOctets"
      oid = ".1.3.6.1.2.1.31.1.1.1.6"
    [[inputs.snmp.table.field]]
      name = "ifHCOutOctets"
      oid = ".1.3.6.1.2.1.31.1.1.1.10"
    [[inputs.snmp.table.field]]
      name = "ifHighSpeed"
      oid = ".1.3.6.1.2.1.31.1.1.1.15"
    [[inputs.snmp.table.field]]
      name = "ifOperStatus"
      oid = ".1.3.6.1.2.1.2.2.1.8"
    [[inputs.snmp.table.field]]
      name = "ifAdminStatus"
      oid = ".1.3.6.1.2.1.2.2.1.7"
    [[inputs.snmp.table.field]]
      name = "ifInErrors"
      oid = ".1.3.6.1.2.1.2.2.1.14"
    [[inputs.snmp.table.field]]
      name = "ifOutErrors"
      oid = ".1.3.6.1.2.1.2.2.1.20"

# ---- SNMP traps ----
[[inputs.snmp_trap]]
  service_address = "udp://:162"
  tagexclude = ["community"]

# ---- Metrics -> OpenObserve Prometheus remote write ----
[[outputs.http]]
  namepass = ["snmp", "interface"]
  url = "https://api.openobserve.com/api/your_org/prometheus/api/v1/write"
  data_format = "prometheusremotewrite"
  [outputs.http.headers]
    Content-Type = "application/x-protobuf"
    Content-Encoding = "snappy"
    X-Prometheus-Remote-Write-Version = "0.1.0"
    Authorization = "Basic {authorization_token}"

# ---- Traps -> OpenObserve logs stream ----
[[outputs.http]]
  namepass = ["snmp_trap"]
  url = "https://api.openobserve.com/api/your_org/snmp_traps/_json"
  data_format = "json"
  use_batch_format = false
  ## One fixed set of columns per trap; the varbinds go into one JSON string.
  json_transformation = '''
    {
      "trap_oid": tags.oid,
      "trap_name": tags.name,
      "mib": tags.mib,
      "source": tags.source,
      "version": tags.version,
      "varbinds": $string(fields)
    }
  '''
  [outputs.http.headers]
    Content-Type = "application/json"
    Authorization = "Basic {authorization_token}"
```

The file holds credentials, so keep it readable only by Telegraf. Save it as
`snmp-telegraf.conf` and run it with one of the following.

Docker:

```bash
docker pull telegraf:1.40.4 \
  && docker run --rm --user "$(id -u):$(id -g)" -v "$PWD/snmp-telegraf.conf:/etc/telegraf/telegraf.conf:ro" \
    telegraf:1.40.4 telegraf --config /etc/telegraf/telegraf.conf --test >/dev/null \
  && (docker rm -f openobserve-snmp >/dev/null 2>&1 || true) \
  && docker run -d --name openobserve-snmp --restart unless-stopped --user "$(id -u):$(id -g)" \
    -p 162:162/udp -v "$PWD/snmp-telegraf.conf:/etc/telegraf/telegraf.conf:ro" telegraf:1.40.4
```

Kubernetes:

```bash
kubectl create namespace openobserve-snmp --dry-run=client -o yaml | kubectl apply -f - \
  && kubectl -n openobserve-snmp create secret generic openobserve-snmp --from-file=telegraf.conf=snmp-telegraf.conf \
    --dry-run=client -o yaml | kubectl apply --server-side -f - \
  && kubectl apply -f https://raw.githubusercontent.com/openobserve/agents/main/snmp/kubernetes.yaml \
  && kubectl -n openobserve-snmp rollout restart deploy/openobserve-snmp
```

Linux, with the Telegraf package's own service, no script needed:

```bash
# Install Telegraf first: https://docs.influxdata.com/telegraf/v1/install/
sudo install -m 640 -g telegraf snmp-telegraf.conf /etc/telegraf/telegraf.conf

# Port 162 is privileged; let the telegraf user bind it for traps
sudo mkdir -p /etc/systemd/system/telegraf.service.d
printf '[Service]\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n' \
  | sudo tee /etc/systemd/system/telegraf.service.d/snmp-traps.conf
sudo systemctl daemon-reload
sudo systemctl restart telegraf
sudo systemctl status telegraf
```

This replaces the package's default `telegraf.conf` (host inputs only, no outputs); if
this host's Telegraf already has a config you want to keep, use the script, which runs a
separate `openobserve-snmp` service.

## Uninstall

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/snmp/uninstall.sh && chmod +x uninstall.sh && sudo ./uninstall.sh
```

Removes the `openobserve-snmp` service and `/etc/openobserve-snmp`. Telegraf, the
InfluxData package repository and the `telegraf` user stay in place; remove them with
your package manager if nothing else uses them. For Docker,
`docker rm -f openobserve-snmp`, then delete `snmp-telegraf.conf`; for Kubernetes, `kubectl delete namespace openobserve-snmp`.

## Troubleshooting

Test a config by hand; `--test` polls once and prints the results. It exits 0 even
when a device fails, so read the `E!` lines:

```bash
sudo telegraf --config /etc/openobserve-snmp/telegraf.conf --test --input-filter snmp
```

| Error | Cause |
| --- | --- |
| `request timeout (after 1 retries)` | Wrong v2c community (devices silently drop it), device unreachable, or UDP 161 blocked |
| `incoming packet is not authentic` | Wrong v3 user, passwords or auth protocol |
| `bind: permission denied` on 162 | Telegraf can't bind the trap port; the service grants `CAP_NET_BIND_SERVICE`, so check it runs from the `openobserve-snmp` unit |
| `bind: address already in use` on 162 | Another trap receiver (such as `snmptrapd`) holds the port; stop it or use `--no-traps` |

Service logs: `journalctl -u openobserve-snmp -n 50`.
