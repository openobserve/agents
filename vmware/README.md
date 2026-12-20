# VMware vSphere

Collects metrics from a vCenter Server or an ESXi host, and ESXi syslog, with the
[OpenTelemetry Collector](https://github.com/open-telemetry/opentelemetry-collector-contrib)
(`otelcol-contrib` 0.167.0) and sends them to OpenObserve. `install.sh` installs it as a Linux
service or in Docker, or prints a collector config to run in Kubernetes.

## What gets collected

The collector's [`vcenter` receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/main/receiver/vcenterreceiver)
(stability: alpha, metrics only) reads the vSphere API once a minute.

| Stream prefix | Notes |
| --- | --- |
| `vcenter_datacenter_*`, `vcenter_cluster_*` | Counts of hosts, VMs, datastores; CPU and memory limits and effective capacity |
| `vcenter_host_*` | CPU, memory, disk, network and (with vSAN) `vcenter_host_vsan_*` metrics per ESXi host |
| `vcenter_vm_*` | CPU, memory, disk and network per virtual machine |
| `vcenter_datastore_*`, `vcenter_resource_pool_*` | Datastore capacity and usage; resource pool shares |
| `vmware_syslog` (logs) | ESXi syslog, see [ESXi syslog](#esxi-syslog) |

OpenObserve stores the receiver's metric names with underscores, for example
`vcenter_host_cpu_usage`. Metrics carry labels such as `vcenter_cluster_name`,
`vcenter_host_name` and `vcenter_vm_name`.

Some disk metrics need a higher statistics level in vCenter:
host disk latency average needs level 2 and maximum level 3, host disk throughput level 4;
VM disk latency average and throughput need level 2.

The endpoint can be a vCenter Server or a standalone ESXi host (`https://host`); a standalone
host gives no cluster or vSAN metrics. The receiver lists vSphere 7.0 and 8 as supported;
vSphere 7 reached the end of general support on 2025-10-02.

### vCenter user

Create a vCenter user with the built-in **Read-only** role, assigned on the vCenter server,
the cluster and everything below it (propagate to children).

The installer pins collector 0.167.0. Versions before 0.166.0 log in again on every scrape
when the user has the Read-only role, which leaves vCenter sessions behind
([upstream issue 52202](https://github.com/open-telemetry/opentelemetry-collector-contrib/issues/52202)).
If you run your own collector, use 0.166.0 or later.

## Linux

Needs systemd, root, `curl` and `tar`. Downloads `otelcol-contrib` 0.167.0 to
`/opt/openobserve-vmware`, writes `/etc/openobserve-vmware/config.yaml` and runs it as the
`openobserve-vmware` service under a system user of the same name.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/vmware/install.sh && chmod +x install.sh && sudo ./install.sh {URL} {authorization_token} \
  --vcenter https://vcenter.example.com --username readonly@vsphere.local
```

The installer asks for the password without echoing it. To run it unattended, set
`VCENTER_PASSWORD` instead, read from a prompt or a secret manager rather than typed into a
command line; `sudo` drops the variable unless you keep it:

```bash
IFS= read -rs VCENTER_PASSWORD && export VCENTER_PASSWORD
sudo --preserve-env=VCENTER_PASSWORD ./install.sh {URL} {authorization_token} --vcenter https://vcenter.example.com --username readonly@vsphere.local
```

| Option | Default | |
| --- | --- | --- |
| `--vcenter URL` | required | the vCenter Server or ESXi host, `https://host` or `https://host:port` |
| `--username USER` | required | the vCenter user, see [vCenter user](#vcenter-user) |
| `--ca-file PATH` | | PEM file with the CA that signed the vCenter certificate |
| `--insecure-skip-verify` | verify | do not verify the vCenter certificate (see [TLS](#tls)) |
| `--syslog-port PORT` | `1514` | TCP port that receives ESXi syslog; before ESXi 8.0 Update 2b the host's `syslog` firewall ruleset opens only 514 and 1514, and custom ports are opened automatically from 8.0 U2b |
| `--no-syslog` | | do not receive ESXi syslog |
| `--docker` | | run as the `openobserve-vmware` Docker container with `./vmware-otelcol.yaml`; no root needed (see [Docker](#docker)) |
| `--config-only` | | print the collector config and exit; no root needed, runs on macOS too (see [Kubernetes](#kubernetes)) |

The password is never an option, so it stays out of `ps` and sudo logs
(typing it into a command line would still put it in shell history). It is
written only to the collector config, which `--config-only` refuses to print to a terminal;
the config is readable by root and the service user only. The installer's own command line
shows the token in `ps` while it runs.

Before changing anything the installer sends one empty request to OpenObserve and logs in to
the vCenter once, and stops if the URL, token, address, certificate or login is rejected.
Re-running with an unchanged config doesn't restart the service. If the new config fails to
start, the previous config is restored and the previous service started again, and the
installer exits with an error.

### TLS

vCenter certificates are verified by default, so a self-signed one fails with
`The certificate of ... is not trusted`. Pass the CA that signed it with `--ca-file`
(copied to `/etc/openobserve-vmware/ca.pem`), or on a network you trust use
`--insecure-skip-verify`.

## ESXi syslog

The collector listens for syslog on TCP port 1514 (`--syslog-port`), RFC 5424 with octet-counting
framing, and writes it to the `vmware_syslog` logs stream with the message, host name, app name,
severity and timestamp parsed. The installer prints these commands at the end with this host's
address filled in; run them on each ESXi host, keeping the quotes (the string contains `?` and `&`):

`--loghost` replaces the host's whole list of remote log hosts, so a host that already sends logs
elsewhere stops doing so. Check the current value with `esxcli system syslog config get`, and to
keep the existing targets pass them and the new one together, comma-separated, in the one quoted string
(`--loghost='udp://old.example.com:514,tcp://COLLECTOR:1514?formatter=...'`).

```bash
esxcli system syslog config set --loghost='tcp://COLLECTOR:1514?formatter=RFC_5424&framing=octet_counting'
esxcli network firewall ruleset set -r syslog -e true
esxcli system syslog reload
```

RFC 5424 output needs ESXi 8.0 or later; ESXi 7 sends only RFC 3164, which this listener does
not parse. Don't use UDP: ESXi caps UDP syslog messages at 480 bytes on IPv4. ESXi cuts
messages at `Syslog.global.remoteHost.maxMsgLen` (default 1 KiB); the collector accepts up to 8192 bytes.
Open the port in the collector host's firewall. Use `--no-syslog` to collect metrics only.

## Docker

With `--docker` the installer runs the collector as the `openobserve-vmware` container instead
of a systemd service. It needs a working `docker` command but not root, and runs on Linux and
macOS. It takes the same options as on Linux and publishes the syslog port:

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/vmware/install.sh && chmod +x install.sh && ./install.sh {URL} {authorization_token} --docker \
  --vcenter https://vcenter.example.com --username readonly@vsphere.local
```

The config is written to `vmware-otelcol.yaml` in the current directory, readable only by you,
and the container runs as your user to read it; run the installer from the same directory each
time. It pulls `otel/opentelemetry-collector-contrib:0.167.0`, validates the config, then stops
the running collector and starts the new one. If the new container does not start or stops
within 10 seconds, the installer prints its log, restores the previous `vmware-otelcol.yaml` and
starts the previous container again. Re-running with an unchanged config leaves the container
alone. A rejected URL, token or login, a failed pull or an invalid config leave the running
container and `vmware-otelcol.yaml` as they were. The container must be able to reach the vCenter.

## Kubernetes

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/vmware/install.sh \
  && (VMWARE_CFG=$(mktemp -d) && trap 'rm -rf "$VMWARE_CFG"' EXIT \
  && (umask 077 && bash install.sh {URL} {authorization_token} --config-only \
    --vcenter https://vcenter.example.com --username readonly@vsphere.local > "$VMWARE_CFG/config.yaml") \
  && kubectl create namespace openobserve-vmware --dry-run=client -o yaml | kubectl apply -f - \
  && kubectl -n openobserve-vmware create secret generic openobserve-vmware --from-file=config.yaml="$VMWARE_CFG/config.yaml" \
    --dry-run=client -o yaml | kubectl apply --server-side -f - \
  && kubectl apply -f https://raw.githubusercontent.com/openobserve/agents/main/vmware/kubernetes.yaml \
  && kubectl -n openobserve-vmware rollout restart deploy/openobserve-vmware)
```

With `--config-only` the password comes from `VCENTER_PASSWORD` or the prompt, as above, and
the installer does not contact OpenObserve or the vCenter. [kubernetes.yaml](kubernetes.yaml)
runs one collector replica and a `vmware-syslog` LoadBalancer Service on TCP 1514; point the ESXi
hosts at the Service's external IP. The cluster needs to reach the vCenter over HTTPS. The
config lives only in the `openobserve-vmware` Secret; the command writes it to a temporary
directory that is removed when the command ends, whether or not it succeeded. To change options, run it again. The Service accepts unauthenticated
syslog from anywhere that can reach it, so restrict it with `loadBalancerSourceRanges` or use an
internal load balancer.

The manifest expects the default syslog port; if you pass `--syslog-port`, change the Service and
`containerPort` to match. For `--ca-file`, add `--from-file=ca.pem=/path/to/ca.pem` to the
`kubectl create secret` command; the config refers to it as `/etc/openobserve-vmware/ca.pem`.

## Uninstall

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/vmware/uninstall.sh && chmod +x uninstall.sh && sudo ./uninstall.sh
```

Removes the `openobserve-vmware` service, `/etc/openobserve-vmware`, `/opt/openobserve-vmware`
and the `openobserve-vmware` user. For Docker, `docker rm -f openobserve-vmware`, then
`rm vmware-otelcol.yaml` in the directory the installer ran in; for Kubernetes, `kubectl delete namespace openobserve-vmware`.

## Troubleshooting

| Message | Cause |
| --- | --- |
| `rejected the username or password` | Wrong login. Check it in the vSphere Client; a locked account also fails |
| `The certificate of ... is not trusted` | Self-signed or private-CA certificate; see [TLS](#tls) |
| `Could not connect to ... (curl exit 6)` or `(curl exit 7)` | The name does not resolve, or HTTPS to the vCenter is blocked |
| `did not answer like a vCenter or ESXi API` | The address is not a vCenter or ESXi host, or a proxy is in the way |

Service logs: `journalctl -u openobserve-vmware -n 50`; Docker: `docker logs openobserve-vmware`;
Kubernetes: `kubectl -n openobserve-vmware logs deploy/openobserve-vmware`.
