# Ansible

Sends a trace of each Ansible playbook run to OpenObserve, with the
`community.general.opentelemetry` callback plugin. `install.sh` sets the plugin up on the
machine that runs `ansible-playbook`: a workstation, a control node or a CI runner. No
collector is needed; the plugin exports straight to OpenObserve.

## What gets collected

| Signal | Stream | Notes |
| --- | --- | --- |
| Traces | `ansible` | One trace per playbook run: a root span named after the playbook file, and a child span per task and host, named after the task |

Spans are sent when the run ends, so a run that is killed or interrupted sends nothing, and
a run with a failed task still sends its trace. The `ansible.task.*` attributes arrive as
`ansible_task_*` fields (`ansible_task_module`, `ansible_task_host_name`,
`ansible_task_host_status`), and the task result is a span event.

Task arguments and results are sent. Under `[callback_opentelemetry]` in `ansible.cfg`,
`hide_task_arguments = true` drops the arguments and `disable_logs = true` drops the result
events. Task names, modules, hosts, statuses, return codes and the error text of a failed task
are still sent. A task with `no_log: true` has its arguments and result hidden either way.

## Install

Needs ansible-core 2.13 or later, installed with pip, with pipx or in a virtual
environment, and `curl`. Run it as the user who runs the playbooks, from the directory you
run them from, since a project `ansible.cfg` there is the file Ansible reads. No root needed.
Only run it in a project you trust: the test playbook and every later run use that project's
`ansible.cfg` and plugins, with the credential in their environment.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/ansible/install.sh && chmod +x install.sh && ./install.sh {URL} {authorization_token}
```

| Option | Default | |
| --- | --- | --- |
| `--config PATH` | the `ansible.cfg` Ansible reads here, else `~/.ansible.cfg` | edit this file instead; Ansible reads it only if `ANSIBLE_CONFIG` points to it or it is the one in effect |
| `--no-profile` | | do not edit a shell startup file; load the credential file yourself (see [CI](#ci)) |
| `--no-test` | | do not run the test playbook |

While the installer runs, its command line, including the key, is visible in `ps`, and it
stays in shell history. The installer itself never puts the key on another command line.

Before it changes anything, the installer sends one empty request to
`<URL>/v1/traces` and stops if OpenObserve rejects the URL or key. The request ingests
nothing and creates no stream. It then checks, with Ansible's own `ansible-config`, that the
edited `ansible.cfg` enables the callback, and changes nothing if it does not.

Then, in order, it:

1. Finds `ansible-playbook`, its ansible-core version, the Python that runs it and the
   `ansible.cfg` in effect.
2. Installs `opentelemetry-api`, `opentelemetry-sdk` and `opentelemetry-exporter-otlp` into
   that Python, unless they already import: with `pipx inject` for a pipx install, else
   `pip`. It never uses `--break-system-packages`; for a system Python that pip refuses to
   change (PEP 668, such as the `ansible` apt package on Debian and Ubuntu) it stops and
   tells you to install Ansible with pipx or in a virtual environment.
3. Installs `community.general` with `ansible-galaxy` when it is missing or older than
   9.0.0 (the first release with the HTTP exporter), choosing the newest release your
   ansible-core supports.
4. Adds `community.general.opentelemetry` to `callbacks_enabled` under `[defaults]`, keeping
   the plugins already listed, and sets `otel_service_name = ansible` and
   `otel_exporter_otlp_traces_protocol = http/protobuf` under `[callback_opentelemetry]`.
   Comments, ordering and other settings stay as they were.
5. Writes the endpoint and the credential to `~/.config/openobserve/ansible.env` (directory
   mode 700, file mode 600), because the plugin reads them only from the environment. It adds
   one line that loads the file to the startup file of your login shell: `~/.zshrc` (zsh, or
   `$ZDOTDIR/.zshrc`), `~/.bashrc` (bash on Linux, which a login shell reads only if your `~/.profile` loads it) or the first of `~/.bash_profile`,
   `~/.bash_login` and `~/.profile` (bash on macOS).
6. Runs a two-task playbook against `localhost` (it changes nothing) with these settings, so
   the first trace lands. It uses the `ansible.cfg` from step 4, so callbacks you already
   enable run too. If the export fails it prints the plugin's error and exits with an error.

Open a new shell, or run `. ~/.config/openobserve/ansible.env`, for your playbook runs to
send traces. Every process started from that shell then has the endpoint and the credential in
its environment, and only a shell that reads the startup file loads them: a script or cron job
needs `. ~/.config/openobserve/ansible.env` itself, and Debian's stock `~/.bashrc` stops early
in non-interactive shells.

Every file the installer changes that it did not create (`ansible.cfg`, the shell startup
file) is copied to `<file>.bak.<timestamp>` first. Files that pip, pipx and `ansible-galaxy`
write are not backed up. A re-run leaves the files as they were (it rewrites
`ansible.env` with the same content, and sends another test trace unless you pass `--no-test`);
with a new key, it replaces the old one.

An `otel_service_name` or protocol already set in `[callback_opentelemetry]` is replaced;
the backup has the old value. On ansible-core 2.13 and 2.14, a file that sets only the old `callback_whitelist` has that key
edited instead, since those versions still read it. The installer
stops without changing anything if the file has Windows (CRLF) line endings, if
`callbacks_enabled` or one of those keys has a value that spans several lines, if an
indented line follows a section header directly, or if Ansible would not enable the callback
with the edited file (for example, `ANSIBLE_CALLBACKS_ENABLED` is set).

### CI

A runner has no shell startup file to edit and starts clean. In the job, run the installer
and load the file before the playbooks:

```bash
./install.sh {URL} {authorization_token} --no-profile
. ~/.config/openobserve/ansible.env
ansible-playbook site.yml
```

Or skip the installer and set `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` and
`OTEL_EXPORTER_OTLP_TRACES_HEADERS` from CI secrets; see the Manual tab of the Ansible card.

## Verify

Open **Traces** in OpenObserve and select the `ansible` stream. The test playbook is the
trace named `test.yml`.

## Uninstall

Run it from the directory you ran the installer from.

```bash
curl -O https://raw.githubusercontent.com/openobserve/agents/main/ansible/uninstall.sh && chmod +x uninstall.sh && ./uninstall.sh
```

`uninstall.sh [--config PATH]` removes the callback from `callbacks_enabled`, the two
`[callback_opentelemetry]` keys (even if you set them yourself), a section left empty,
`~/.config/openobserve/ansible.env` and the startup file line, backing up each file it edits first. It leaves the OpenTelemetry Python packages and
the `community.general` collection installed, and any value the installer replaced stays
replaced (see the backup).

## Troubleshooting

| Message | Cause |
| --- | --- |
| `OpenObserve rejected the Authorization_Key or the URL (HTTP 401)` | Wrong key, or a URL that is not `https://host/api/your_org/` |
| `is an externally managed Python (PEP 668)` | Ansible came from the system package manager. Install it with pipx or in a virtual environment, or use the Manual tab of the Ansible card |
| `ansible-playbook is not on PATH` | Run the installer where Ansible is installed, in the shell that finds it |
| `Failed to export spans batch code: 401` | The key or the endpoint in `ansible.env` is wrong; run the installer again |
| `Failed to load callback plugin` or `Skipping callback` | The OpenTelemetry packages are missing from the Python that runs Ansible, or are too old for it |
| Playbooks run, no traces | Open a new shell, or load `ansible.env`; check the file in use with `ansible-config dump --only-changed`, and that `ANSIBLE_CALLBACKS_ENABLED` is not set |
