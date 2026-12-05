# Redfish

Polls server management controllers (BMCs) over Redfish with
[Telegraf](https://github.com/influxdata/telegraf) and sends their temperature, fan, power
and health readings to OpenObserve. `install.sh` installs it as a Linux service, or
prints a `telegraf.conf` to run in Docker or Kubernetes.

## What gets collected

Telegraf's `redfish` input reads each BMC's system, its chassis, and the chassis'
`Thermal` and `Power` resources, once per interval.

| Stream | Notes |
| --- | --- |
| `redfish_thermal_temperatures_reading_celsius` | Temperature sensors. The first data to appear. |
| `redfish_thermal_temperatures_upper_threshold_critical`, `..._upper_threshold_fatal`, `..._lower_threshold_critical`, `..._lower_threshold_fatal` | Sensor thresholds, where the BMC reports them |
| `redfish_thermal_fans_reading_rpm` | Fans that report RPM (with the same four thresholds, e.g. `redfish_thermal_fans_lower_threshold_fatal`) |
| `redfish_thermal_fans_reading_percent` | Fans that report a percentage instead |
| `redfish_power_powercontrol_power_consumed_watts` | Power drawn by the server; the same group has `power_capacity_watts`, `power_allocated_watts`, `power_available_watts`, `power_requested_watts` and `average_consumed_watts`, `min_consumed_watts`, `max_consumed_watts` |
| `redfish_power_powersupplies_last_power_output_watts` | Power supply output; the same group has `power_capacity_watts` and `line_input_voltage`, and `power_input_watts` and `power_output_watts` where the BMC reports them |
| `redfish_power_voltages_reading_volts` | Voltage rails, with `..._upper_threshold_*` and `..._lower_threshold_*` |

Which streams appear depends on what each BMC reports: a reading the BMC leaves out is not sent.

Metrics carry the labels `address` (the BMC address, without port), `source` (the
system's host name), `name`, `member_id`, `state` and `health` (`OK`, `Warning` or
`Critical`; absent when the BMC reports none, for example for a disabled sensor). When the
chassis reports a location, `datacenter`, `room`, `rack` and `row` are added.
OpenObserve lowercases metric and label names.

## Linux

Needs systemd and root. Installs Telegraf from the InfluxData package repository (apt,
dnf or yum) if it isn't installed, writes `/etc/openobserve-redfish/telegraf.conf` and
runs it as the `openobserve-redfish` service. It never touches `/etc/telegraf/`; when it
installs the package itself, it disables the package's own `telegraf` service.

Before it changes a running collector, the installer (Linux or `--docker`) sends one empty
request to the OpenObserve metrics endpoint and stops if the URL or key is rejected.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/redfish/install.sh && chmod +x install.sh && sudo ./install.sh {URL} {authorization_token} \
  --devices 10.0.0.11,10.0.0.12 --username monitor --password 'change-me' --system-id 1 --insecure-skip-verify
```

| Option | Default | |
| --- | --- | --- |
| `--devices LIST` | required | BMC `host` or `host:port` (default port 443), comma-separated; repeatable. Always HTTPS |
| `--username STR`, `--password STR` | required | the BMC login; every BMC in `--devices` uses it |
| `--system-id ID` | required | the id that ends the BMC's `/redfish/v1/Systems/<id>` path (see [System id](#system-id)) |
| `--insecure-skip-verify` | verify | don't verify the BMC's TLS certificate (see [TLS](#tls)) |
| `--devices-file PATH` | | devices and logins from a file, instead of the four options above (see [Many devices](#many-devices)) |
| `--interval DUR` | `60s` | poll interval |
| `--docker` | | run as the `openobserve-redfish` Docker container with `./redfish-telegraf.conf`; no root needed (see [Docker](#docker)) |
| `--config-only` | | print `telegraf.conf` and exit; no root needed, runs on macOS too |

While the installer runs, its command line, including the token and the BMC password, is
visible in `ps`, and it stays in shell history and sudo logs. A password may not contain
`$` followed by a letter, `_` or `{`, or `@{`, which Telegraf would read as an environment
variable or secret-store reference.

Before starting the service the installer polls every BMC once and prints how many
answered, listing up to 20 that didn't with the reason. If none answers, it exits with an
error and leaves the service as it was. Re-running with an unchanged config doesn't restart
the service. If the new config fails to start, the previous config is restored and the
previous service started again, and the installer exits with an error.

### System id

Telegraf requires the id of the `ComputerSystem` to read, and it differs between
manufacturers and models (for example `1` or `System.Embedded.1`), so there is no default.
List it with:

```bash
curl -sk -u USER https://BMC/redfish/v1/Systems
```

Use the last part of the `@odata.id` it shows. A wrong id makes every poll of that BMC fail
with `received status code 404`, and the installer reports it. BMCs of different makers
need different ids, so give each kind its own profile in a devices file.

### TLS

BMCs mostly ship self-signed certificates. The installer verifies certificates by default,
so a login is never sent to an unverified address, and a BMC with a self-signed certificate
then fails with `certificate signed by unknown authority`. On a network you trust, add
`--insecure-skip-verify` (or `insecure_skip_verify = true` in a profile) to skip the check.
To keep verification, use the [manual config](#manual-config) with `tls_ca` pointing at your CA file.

### Several devices

```bash
# a comma-separated list
sudo ./install.sh {URL} {authorization_token} --devices 10.0.0.11,10.0.0.12,bmc3.example.com:8443 \
  --username monitor --password 'change-me' --system-id 1 --insecure-skip-verify
# or repeat --devices
sudo ./install.sh {URL} {authorization_token} --devices 10.0.0.11 --devices 10.0.0.12 \
  --username monitor --password 'change-me' --system-id 1 --insecure-skip-verify
```

To add BMCs later, re-run the installer with the full list. It replaces the config and
restarts the service. `--devices` uses one login and one system id; for BMCs that differ,
use a devices file.

### Many devices

A devices file keeps the BMC list and every login off the command line, and lets groups of
BMCs use different logins, system ids and TLS settings (profiles). The first run of these
commands creates `redfish-devices.conf` with examples and stops; edit it, then run the same
command again, and again whenever the file changes.

Linux:

```bash
if [ ! -f redfish-devices.conf ]; then
  (umask 077 && cat > redfish-devices.conf <<'EOF'
[profile default]
username = monitor
password = change-me
system_id = System.Embedded.1
# BMCs usually have self-signed certificates; this skips verifying them
insecure_skip_verify = true

[profile other-model]
username = monitor
password = change-me
system_id = 1
insecure_skip_verify = true

[devices]
10.0.0.11
10.0.0.12:8443
10.0.1.21              other-model
[2001:db8::1]          other-model
EOF
  ) && echo "Created redfish-devices.conf. Add your BMCs and logins, then run this command again."
else
  curl -O https://raw.githubusercontent.com/openobserve/agents/main/redfish/install.sh \
    && chmod +x install.sh \
    && sudo ./install.sh {URL} {authorization_token} --devices-file redfish-devices.conf
fi
```

Docker:

```bash
if [ ! -f redfish-devices.conf ]; then
  (umask 077 && cat > redfish-devices.conf <<'EOF'
[profile default]
username = monitor
password = change-me
system_id = System.Embedded.1
# BMCs usually have self-signed certificates; this skips verifying them
insecure_skip_verify = true

[profile other-model]
username = monitor
password = change-me
system_id = 1
insecure_skip_verify = true

[devices]
10.0.0.11
10.0.0.12:8443
10.0.1.21              other-model
[2001:db8::1]          other-model
EOF
  ) && echo "Created redfish-devices.conf. Add your BMCs and logins, then run this command again."
else
  curl -O https://raw.githubusercontent.com/openobserve/agents/main/redfish/install.sh \
    && chmod +x install.sh \
    && ./install.sh {URL} {authorization_token} --docker --devices-file redfish-devices.conf
fi
```

Kubernetes:

```bash
if [ ! -f redfish-devices.conf ]; then
  (umask 077 && cat > redfish-devices.conf <<'EOF'
[profile default]
username = monitor
password = change-me
system_id = System.Embedded.1
# BMCs usually have self-signed certificates; this skips verifying them
insecure_skip_verify = true

[profile other-model]
username = monitor
password = change-me
system_id = 1
insecure_skip_verify = true

[devices]
10.0.0.11
10.0.0.12:8443
10.0.1.21              other-model
[2001:db8::1]          other-model
EOF
  ) && echo "Created redfish-devices.conf. Add your BMCs and logins, then run this command again."
else
  curl -O https://raw.githubusercontent.com/openobserve/agents/main/redfish/install.sh \
    && (umask 077 && rm -f redfish-telegraf.conf.new && bash install.sh {URL} {authorization_token} --config-only --devices-file redfish-devices.conf > redfish-telegraf.conf.new) \
    && mv redfish-telegraf.conf.new redfish-telegraf.conf \
    && kubectl create namespace openobserve-redfish --dry-run=client -o yaml | kubectl apply -f - \
    && kubectl -n openobserve-redfish create secret generic openobserve-redfish --from-file=telegraf.conf=redfish-telegraf.conf \
      --dry-run=client -o yaml | kubectl apply --server-side -f - \
    && kubectl apply -f https://raw.githubusercontent.com/openobserve/agents/main/redfish/kubernetes.yaml \
    && kubectl -n openobserve-redfish rollout restart deploy/openobserve-redfish \
    && rm redfish-telegraf.conf
fi
```

- A device line is `host`, `host:port`, `[ipv6]` or `[ipv6]:port`, then an optional profile
  name; without one it uses `default`. Devices listed twice are polled once, with the first
  profile given.
- A profile needs `username`, `password` and `system_id`; `insecure_skip_verify = true` is
  optional. Values follow the same rules as the flags.
- `#` starts a comment line.
- The installer warns if other users can read the file. It replaces `--devices`,
  `--username`, `--password`, `--system-id` and `--insecure-skip-verify`; combining them is an error.

## Docker

With `--docker` the installer runs Telegraf as the `openobserve-redfish` container instead
of a systemd service. It needs a working `docker` command but not root, and runs on
Linux and macOS. It takes the same options as on Linux and publishes no ports:

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/redfish/install.sh && chmod +x install.sh && ./install.sh {URL} {authorization_token} --docker \
  --devices 10.0.0.11,10.0.0.12 --username monitor --password 'change-me' --system-id 1 --insecure-skip-verify
```

The config is written to `redfish-telegraf.conf` in the current directory, readable only by
you, and the container runs as your user to read it; run the installer from the same
directory each time. It pulls `telegraf:1.40.4`, checks every BMC once with a
throwaway container, then stops the running collector and starts the new one. If the
new container does not start or stops within 10 seconds, the installer prints its log,
restores the previous `redfish-telegraf.conf` and starts the previous container again. Re-running
with an unchanged config leaves the container alone. Invalid options, a rejected URL or key, a failed pull or
no answering BMC leave the running container and `redfish-telegraf.conf` as they were.

## Kubernetes

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/redfish/install.sh \
  && (umask 077 && rm -f redfish-telegraf.conf.new && bash install.sh {URL} {authorization_token} --config-only \
    --devices 10.0.0.11,10.0.0.12 --username monitor --password 'change-me' --system-id 1 --insecure-skip-verify > redfish-telegraf.conf.new) \
  && mv redfish-telegraf.conf.new redfish-telegraf.conf \
  && kubectl create namespace openobserve-redfish --dry-run=client -o yaml | kubectl apply -f - \
  && kubectl -n openobserve-redfish create secret generic openobserve-redfish --from-file=telegraf.conf=redfish-telegraf.conf \
    --dry-run=client -o yaml | kubectl apply --server-side -f - \
  && kubectl apply -f https://raw.githubusercontent.com/openobserve/agents/main/redfish/kubernetes.yaml \
  && kubectl -n openobserve-redfish rollout restart deploy/openobserve-redfish \
  && rm redfish-telegraf.conf
```

[kubernetes.yaml](kubernetes.yaml) runs one Telegraf replica; the cluster needs to reach
the BMCs over HTTPS. The config lives only in the `openobserve-redfish` Secret; the local
`redfish-telegraf.conf` is deleted once the Secret is created. To change BMCs, run it again with the
new options.

## Manual config

Write the Telegraf config yourself, for example to verify certificates against your own CA.
One `[[inputs.redfish]]` block per BMC. Replace `your_org` and `{authorization_token}`.

```toml
[agent]
  interval = "60s"
  flush_interval = "10s"
  omit_hostname = true

# ---- One block per BMC; computer_system_id is the id in its /redfish/v1/Systems/ path ----
[[inputs.redfish]]
  address = "https://10.0.0.11"
  username = "monitor"
  password = "change-me"
  computer_system_id = "System.Embedded.1"
  timeout = "10s"
  ## BMCs usually have self-signed certificates; this skips verifying them.
  insecure_skip_verify = true

[[inputs.redfish]]
  address = "https://10.0.0.12:8443"
  username = "monitor"
  password = "change-me"
  computer_system_id = "1"
  timeout = "10s"
  ## BMCs usually have self-signed certificates; this skips verifying them.
  insecure_skip_verify = true

# ---- Metrics -> OpenObserve Prometheus remote write ----
[[outputs.http]]
  namepass = ["redfish_*"]
  url = "https://api.openobserve.com/api/your_org/prometheus/api/v1/write"
  data_format = "prometheusremotewrite"
  [outputs.http.headers]
    Content-Type = "application/x-protobuf"
    Content-Encoding = "snappy"
    X-Prometheus-Remote-Write-Version = "0.1.0"
    Authorization = "Basic {authorization_token}"
```

The file holds credentials, so keep it readable only by Telegraf. To verify certificates,
replace `insecure_skip_verify = true` with `tls_ca = "/path/to/ca.pem"` (mount the file into the
container or pod when running there). Save it as `redfish-telegraf.conf` and run it with one of the following.

Docker:

```bash
docker pull telegraf:1.40.4 \
  && docker run --rm --user "$(id -u):$(id -g)" -v "$PWD/redfish-telegraf.conf:/etc/telegraf/telegraf.conf:ro" \
    telegraf:1.40.4 telegraf --config /etc/telegraf/telegraf.conf --test >/dev/null \
  && (docker rm -f openobserve-redfish >/dev/null 2>&1 || true) \
  && docker run -d --name openobserve-redfish --restart unless-stopped --user "$(id -u):$(id -g)" \
    -v "$PWD/redfish-telegraf.conf:/etc/telegraf/telegraf.conf:ro" telegraf:1.40.4
```

Kubernetes:

```bash
kubectl create namespace openobserve-redfish --dry-run=client -o yaml | kubectl apply -f - \
  && kubectl -n openobserve-redfish create secret generic openobserve-redfish --from-file=telegraf.conf=redfish-telegraf.conf \
    --dry-run=client -o yaml | kubectl apply --server-side -f - \
  && kubectl apply -f https://raw.githubusercontent.com/openobserve/agents/main/redfish/kubernetes.yaml \
  && kubectl -n openobserve-redfish rollout restart deploy/openobserve-redfish
```

Linux, with the Telegraf package's own service, no script needed:

```bash
# Install Telegraf first: https://docs.influxdata.com/telegraf/v1/install/
sudo install -m 640 -g telegraf redfish-telegraf.conf /etc/telegraf/telegraf.conf
sudo systemctl restart telegraf
sudo systemctl status telegraf
```

This replaces the package's default `telegraf.conf` (host inputs only, no outputs); if
this host's Telegraf already has a config you want to keep, use the script, which runs a
separate `openobserve-redfish` service.

## Uninstall

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/redfish/uninstall.sh && chmod +x uninstall.sh && sudo ./uninstall.sh
```

Removes the `openobserve-redfish` service and `/etc/openobserve-redfish`. Telegraf, the
InfluxData package repository and the `telegraf` user stay in place; remove them with
your package manager if nothing else uses them. For Docker,
`docker rm -f openobserve-redfish`, then delete `redfish-telegraf.conf`; for Kubernetes, `kubectl delete namespace openobserve-redfish`.

## Troubleshooting

Test a config by hand; `--test` polls once and prints the results. It exits 0 even
when a BMC fails, so read the `E!` lines:

```bash
sudo telegraf --config /etc/openobserve-redfish/telegraf.conf --test --input-filter redfish
```

| Error | Cause |
| --- | --- |
| `received status code 401` | Wrong username or password, or the user may not read Redfish data. Some BMCs lock an account after repeated failures, and each poll is a new attempt, so fix the login promptly |
| `received status code 404` | The system id does not exist on that BMC; see [System id](#system-id) |
| `certificate signed by unknown authority` | Self-signed BMC certificate; see [TLS](#tls) |
| `connection refused`, `i/o timeout`, `no such host` | The address is wrong or unreachable, or HTTPS to the BMC is blocked |

Service logs: `journalctl -u openobserve-redfish -n 50`.
