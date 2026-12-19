# Agents

Scripts that configure and install the Open Observe agent on various platforms.

The Linux and Windows scripts work on plain hosts and auto-detect AWS EC2, GCP Compute
Engine and Azure VMs, adding cloud resource attributes. On EC2, `host.name` is set from
the instance `Name` tag when the instance has an IAM role with `ec2:DescribeTags` and
can reach the EC2 API; otherwise `host.name` is the OS hostname.

## Linux

### Install

```bash
wget https://raw.githubusercontent.com/openobserve/agents/main/linux/install.sh && chmod +x install.sh && sudo ./install.sh {URL} {authorization_token}
```

e.g.

```bash
wget https://raw.githubusercontent.com/openobserve/agents/main/linux/install.sh && chmod +x install.sh && sudo ./install.sh https://api.openobserve.com/api/your_org/ cm9vdEBleGFtcGxlLmNvbTpDb21wbGV4cGFzcyMxMjM=
```

### Tracing (optional)

Add `--trace-*` flags to also trace selected processes with eBPF, without code
changes. This runs the collector as root and needs Linux 5.8+ (or RHEL-family
4.18 with the eBPF backports) with BTF. If the host can't run it, the install fails
without touching the running collector. If tracing fails right after the collector restarts, the install
stops and disables the collector (logs and metrics too) and exits with an error;
re-run without the flags to recover.

```bash
sudo ./install.sh {URL} {authorization_token} --trace-ports 8080
sudo ./install.sh {URL} {authorization_token} --trace-exe '/opt/checkout/*' --service-name checkout
# Interpreted apps (python3, node, java) are matched by command line
sudo ./install.sh {URL} {authorization_token} --trace-cmd '*reports.py*'
```

`--trace-ports` takes ports and ranges; `--trace-exe` (executable path) and
`--trace-cmd` (command line) take globs. All three can be repeated. `--service-name`
reports every traced process under one name. Traced processes add a W3C
`traceparent` header to their outgoing plain-text HTTP requests, so traces continue
across hosts. Re-run without the flags to turn tracing off. See [obi.md](obi.md)
for details.

### Network flows (optional)

Add `--network-flows` to also report the bytes each host sends to and receives from
other hosts and networks, over any TCP or UDP protocol, as the
`obi_network_flow_bytes` metric. It takes the networks to report on, as `CIDR` or
`CIDR=NAME` entries; flows are labelled `src_cidr` and `dst_cidr` with the names, so
give every host the same list. Like tracing, it needs Linux 5.8+ (or RHEL-family 4.18)
with BTF and runs the collector as root. It works with or without the `--trace-*`
flags, and doesn't trace anything on its own.

```bash
sudo ./install.sh {URL} {authorization_token} --network-flows '10.0.1.5/32=web1,10.0.1.6/32=db1,0.0.0.0/0=other'
```

See [obi.md](obi.md#network-flows) for the labels and caveats.

### Uninstall

```bash
wget https://raw.githubusercontent.com/openobserve/agents/main/linux/uninstall.sh && chmod +x uninstall.sh && sudo ./uninstall.sh
```

## SNMP

Polls network devices over SNMP (v2c or v3) and receives SNMP traps, sending interface
and uptime metrics and an `snmp_traps` logs stream to OpenObserve. Runs as a Linux
service, in Docker or in Kubernetes. See [snmp/README.md](snmp/README.md) for the
metrics, Docker and Kubernetes steps, mixed credentials and troubleshooting.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/snmp/install.sh && chmod +x install.sh && sudo ./install.sh {URL} {authorization_token} --devices 10.0.0.1,10.0.0.2 --community public
```

## gNMI

Subscribes to gNMI streaming telemetry on network devices (the collector dials in) and
sends interface traffic, error, discard and status metrics to OpenObserve, labelled with
the device's host name and each port's LLDP neighbor. Runs as a Linux service, in Docker
or in Kubernetes. See [gnmi/README.md](gnmi/README.md) for the metrics, TLS options,
Docker and Kubernetes steps, mixed credentials and troubleshooting.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/gnmi/install.sh && chmod +x install.sh && sudo ./install.sh {URL} {authorization_token} --devices 10.0.0.1:6030,10.0.0.2:57400 --username monitor --password 'secret'
```

## Redfish

Polls server management controllers (BMCs) over Redfish and sends temperature, fan,
power and component health metrics to OpenObserve. Runs as a Linux service, in Docker or
in Kubernetes. See [redfish/README.md](redfish/README.md) for the metrics, TLS and system id,
Docker and Kubernetes steps, mixed logins and troubleshooting.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/redfish/install.sh && chmod +x install.sh && sudo ./install.sh {URL} {authorization_token} --devices 10.0.0.11,10.0.0.12 --username monitor --password 'change-me' --system-id 1 --insecure-skip-verify
```

## VMware vSphere

Collects metrics from a vCenter Server or ESXi host, and ESXi syslog, with the
OpenTelemetry Collector and sends them to OpenObserve. Runs as a Linux service, in Docker or
in Kubernetes. See [vmware/README.md](vmware/README.md) for the metrics, the vCenter user, TLS,
the ESXi syslog setup, Docker and Kubernetes steps and troubleshooting.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/vmware/install.sh && chmod +x install.sh && sudo ./install.sh {URL} {authorization_token} --vcenter https://vcenter.example.com --username readonly@vsphere.local
```

## Ansible

Sends a trace of each Ansible playbook run to OpenObserve, with the
`community.general.opentelemetry` callback plugin. Run it on the machine that runs
`ansible-playbook`, from the directory you run playbooks from; no root needed. See
[ansible/README.md](ansible/README.md) for what it changes, CI use and troubleshooting.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/ansible/install.sh && chmod +x install.sh && ./install.sh {URL} {authorization_token}
```

To undo it, see the Uninstall section of [ansible/README.md](ansible/README.md#uninstall).

## Terraform

Installs `o2-terraform`, a wrapper that runs Terraform and sends its plan and apply events,
also when the run fails, to the `terraform` logs stream in OpenObserve. Works on a workstation
or a CI runner, on Linux and macOS, without root. See [terraform/README.md](terraform/README.md)
for the credentials, CI use and troubleshooting.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/terraform/install.sh && chmod +x install.sh && ./install.sh {URL} {authorization_token}
```

## Mac OS X

Collects host metrics, log files from the standard macOS locations, and the macOS
unified log. See [mac/README.md](mac/README.md) for details and tuning.

### Install

macOS does not ship `wget`, so these use `curl`.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/mac/install.sh && chmod +x install.sh && sudo ./install.sh {URL} {authorization_token}
```

e.g.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/mac/install.sh && chmod +x install.sh && sudo ./install.sh https://api.openobserve.com/api/your_org/ cm9vdEBleGFtcGxlLmNvbTpDb21wbGV4cGFzcyMxMjM=
```

### Uninstall

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/mac/uninstall.sh && chmod +x uninstall.sh && sudo ./uninstall.sh
```

## Windows

### Install

Requires Windows 10 1803+ or Windows Server 2019+ (for the built-in `tar`). From powershell terminal:

```powershell
Invoke-WebRequest -Uri https://raw.githubusercontent.com/openobserve/agents/main/windows/install.ps1 -OutFile install.ps1 ; .\install.ps1 -URL <URL> -AUTH_KEY <Authorization_Key>
```

e.g.

```powershell
Invoke-WebRequest -Uri https://raw.githubusercontent.com/openobserve/agents/main/windows/install.ps1 -OutFile install.ps1 ; .\install.ps1 -URL http://localhost:5080/api/default -AUTH_KEY cm9vdEBowWjJSanhscWtSbVB5S0VE
```

The script installs and starts the `otel-collector` Windows service.

![Windows logs](screenshots/windows_logs.png)

### Uninstall

```powershell
Invoke-WebRequest -Uri https://raw.githubusercontent.com/openobserve/agents/main/windows/uninstall.ps1 -OutFile uninstall.ps1 ; .\uninstall.ps1
```

