# Terraform

Installs `o2-terraform`, a small wrapper that runs Terraform and sends its machine-readable
output to OpenObserve as the `terraform` logs stream. It works on a workstation or a CI
runner, on Linux and macOS, and needs no root.

## Install

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/terraform/install.sh && chmod +x install.sh && ./install.sh {URL} {authorization_token}
```

e.g.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/terraform/install.sh && chmod +x install.sh && ./install.sh https://api.openobserve.com/api/your_org/ cm9vdEBleGFtcGxlLmNvbTpDb21wbGV4cGFzcyMxMjM=
```

Needs `terraform` on the PATH, `curl` or `wget`, and the usual `sh`, `awk`, `sed`, `tee`,
`mktemp` and `mkfifo`. The script is POSIX `sh`, so it also runs in the `hashicorp/terraform`
image. The token can be an organization ingestion token: it can write data but not read it.

| Option | Default | |
| --- | --- | --- |
| `--bin-dir DIR` | `~/.local/bin`, or `/usr/local/bin` when run as root | where `o2-terraform` goes; the installer warns if `DIR` is not on your PATH |

Before changing anything the installer sends one empty request to
`<URL>/terraform/_multi`. OpenObserve answers it without ingesting anything or creating the
stream, and the installer stops if the URL or token is rejected. It then:

1. writes `o2-terraform` to the bin directory, mode 755;
2. stores the URL and token in `~/.config/openobserve/terraform.env`: the directory is mode
   700 and the file mode 600, created so that it is never readable by others.

The config directory is set to mode 700 even if it already existed. Run the installer as the user who
runs Terraform: under `sudo` with the user's `HOME`, the files end up owned by root.

Every file the installer replaces that it did not write itself is first copied to
`<file>.bak.<timestamp>` (an `o2-terraform` of yours, or a `terraform.env` it did not write).
Running it again, also with a new token, replaces its own files and leaves the same result,
with no duplicate entries and no new backups. The installer's own command line shows the
token in `ps` while it runs, and so does its credential check when it has to use `wget`.

## Use

Run Terraform through the wrapper, with the arguments you would give Terraform:

```bash
o2-terraform plan -out=tfplan
o2-terraform apply tfplan
o2-terraform apply -auto-approve
```

For `plan`, `apply`, `destroy` and `refresh` it runs `terraform <subcommand> -json ...`,
keeps the events, and prints one readable line per event, so the terminal and CI logs read like
Terraform's normal output. Any other subcommand (`init`, `fmt`, `output`, `validate`, ...) runs
unchanged and sends nothing.

When Terraform ends, whatever the result, and also when the wrapper gets SIGINT or SIGTERM, it
posts the events to `<URL>/terraform/_multi` and prints one line:

```
o2-terraform: OpenObserve stream terraform: 12 successful, 0 failed
```

`successful` and `failed` are OpenObserve's counts of the events it stored and rejected. A failed
upload prints a warning and never changes the exit code: `o2-terraform` always exits with
Terraform's exit code, and passes stdin through.

`apply -json` and `destroy -json` do not ask for approval, so Terraform refuses them unless you give a
saved plan (`apply` only) or `-auto-approve`. The wrapper passes Terraform's own error through (`Error: Plan file or
auto-approve required`) and still sends it. A saved plan can hold secrets in clear text, so keep
`tfplan` out of CI artifacts.

The events contain resource addresses and actions, resource IDs, provisioner output, the values
of outputs not marked sensitive, and diagnostics, which can quote your configuration. A
`planned_change` carries the address and the action, not attribute values.

### Credentials

The wrapper reads `OPENOBSERVE_URL` (for example `https://api.openobserve.com/api/your_org`) and
`OPENOBSERVE_AUTH` (the token, without `Basic `) from the environment when both are set, and
otherwise from `~/.config/openobserve/terraform.env`. With neither, it runs Terraform as usual
and warns that nothing was sent. Terraform itself does not see `OPENOBSERVE_AUTH`. `http://` URLs
send the token in clear text, so use `https://` outside local tests.

The token goes to `curl` on stdin, so it is not in any command line. Without `curl`, the wrapper
falls back to `wget`, which cannot read a header from a file or stdin, so there the token is on
`wget`'s command line while the upload runs: visible to other processes in the same container.
BusyBox `wget` also follows redirects with the header. Put `curl` in the image to avoid both.

### In CI

Install the wrapper in the job, then call it instead of `terraform`. In the official
`hashicorp/terraform` image (Alpine: no bash, no `curl`) use `wget`:

```bash
wget -qO install.sh https://raw.githubusercontent.com/openobserve/agents/main/terraform/install.sh
sh install.sh "$OPENOBSERVE_URL" "$OPENOBSERVE_AUTH"
o2-terraform init
o2-terraform apply -auto-approve
```

Keep the URL and token in your CI system's secrets. Run `install.sh` in the job, not while
building an image: it stores the token in the image. Pull requests from forks get no secrets, so
there the installer stops at its credential check.

## Verify in OpenObserve

In **Logs**, select the `terraform` stream and run:

```sql
SELECT * FROM "terraform" WHERE type = 'apply_errored'
```

Each event is one record. `type` names it (`version`, `planned_change`, `change_summary`,
`apply_start`, `apply_complete`, `apply_errored`, `diagnostic`, `outputs`, ...). `_level`,
`_message` and `_module` are Terraform's `@level`, `@message` and `@module`, and `_timestamp` is
its `@timestamp`, so an event keeps the time Terraform gave it. Nested objects are flattened with
underscores, for example `changes_add` and `diagnostic_summary`. Runs executed by HCP Terraform
or Terraform Enterprise are not covered.

## Uninstall

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/terraform/uninstall.sh && chmod +x uninstall.sh && ./uninstall.sh
```

Removes `o2-terraform` and `~/.config/openobserve/terraform.env`, only if the installer wrote
them, and the config directory if that leaves it empty. Pass the same `--bin-dir` you gave the
installer if it was not the default. Terraform, the `*.bak.<timestamp>` backups and the data
already in OpenObserve stay. Revoke the ingestion token in OpenObserve if nothing else uses it.

## Troubleshooting

| Message | Cause |
| --- | --- |
| `rejected the Authorization_Key (HTTP 401)` | Wrong token or user, or the organization in the URL does not exist. Use the base64 of `<email>:<token>` |
| `HTTP 404 from ...` | The path in the URL is wrong |
| `Missing: ...` | Install what is listed, then run the installer again |
| `no OpenObserve credentials, so nothing will be sent` | Set `OPENOBSERVE_URL` and `OPENOBSERVE_AUTH`, or run the installer |
| `OpenObserve rejected the key (HTTP 401); events not sent` | The stored or exported token is wrong; run the installer again |
| `<DIR> is not on PATH` | Add the bin directory to your PATH, or call `o2-terraform` by its full path |
