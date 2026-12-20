# pyinfra-pull

Reverse-pull `@stdio` connector and target-side agent suite for [`pyinfra`](https://pyinfra.com/).

## Overview

`pyinfra-pull` enables `pyinfra` deployments where **targets initiate outbound SSH connections to the control host** instead of the control host connecting inbound to targets:

- **NAT & firewall friendly**: Targets need no inbound open ports or `sshd` daemon—only outbound SSH access to the control host.
- **Minimal target dependencies**: Targets do not need Python, `pyinfra`, `paramiko`, or `gevent`. POSIX targets require only `/bin/sh` and an SSH client (with optional `sftp` and OpenSSH `ControlMaster` for large file offload); Windows targets require only PowerShell and OpenSSH `ssh.exe`.
- **No persistent secrets on targets**: Inventory, templates, and deployment scripts stay on the control host. Only rendered values for the connecting host cross the wire; inline payloads (`<= 64 KiB`) remain in memory on the control host, and per-session SFTP staging directories are cleaned up after transfers and on disconnect.
- **Per-host identity & concurrency control**: Each target SSH key is bound to a hardcoded hostname via `authorized_keys` forced commands (`ssh-dispatch.sh`) and guarded by a non-blocking per-host `flock` lock.

## Installation

### Control Host

Install the Python package (requires `pyinfra`; `ssh-dispatch.sh` also uses `flock` from `util-linux` and an OpenSSH `sftp-server` binary when SFTP offload is used):

```bash
pip install .
# Or directly from Git:
pip install git+https://github.com/kzagar/pyinfra-pull.git
```

Installing `pyinfra-pull` packages `connectors` and registers the `@stdio` entry point under `pyinfra.connectors` (`stdio = "connectors.stdio:StdioConnector"`) in `pyproject.toml`, allowing `pyinfra "@stdio/<hostname>" ...` to load `StdioConnector` automatically.

Install the forced-command dispatcher and prepare the deployment directory:

```bash
install -m 0755 pull/ssh-dispatch.sh /usr/local/bin/ssh-dispatch.sh
mkdir -p /opt/pyinfra-deploy /var/lib/pyinfra-pull/staging /var/lock
```

Place your `pyinfra` deployment file (`deploy.py`) in `/opt/pyinfra-deploy` (or set `PYINFRA_PULL_DEPLOY_DIR`).

### Target Hosts

- **POSIX targets** (Linux, OpenWrt/Dropbear, BSD, etc.): Copy `pull/pull-agent.sh` to the target host and make it executable (`chmod +x /usr/local/bin/pull-agent.sh`). Requires POSIX `sh` and `ssh`; if OpenSSH `ControlMaster` and `sftp` are available, files larger than `64 KiB` are offloaded over a multiplexed SFTP channel, otherwise all transfers stay inline over the single SSH stream.
- **Windows targets**: Copy `pull/pull-agent.ps1` to the target host. Requires PowerShell and OpenSSH `ssh.exe` (all transfers run inline over the single `ssh.exe` pipe).

## Usage

### Control Host `authorized_keys`

Bind each target's SSH public key to its logical hostname in the control user's `~/.ssh/authorized_keys` with forwarding disabled:

```text
command="/usr/local/bin/ssh-dispatch.sh web01",no-port-forwarding,no-X11-forwarding,no-agent-forwarding ssh-ed25519 AAAA... web01
```

When a target connects, `ssh-dispatch.sh` inspects `SSH_ORIGINAL_COMMAND`:

- `"pull"` or empty: changes to `PYINFRA_PULL_DEPLOY_DIR` and runs `exec flock -n "$LOCK_FILE" pyinfra -y "@stdio/$HOST" deploy.py`.
- `"sftp"`, `"internal-sftp"`, or `*/sftp-server*`: executes `sftp-server -d "$STAGING_ROOT" -u 0077` scoped to that host's staging directory.
- Anything else: denied with exit code `1`.

### Environment Variables

`ssh-dispatch.sh` (and `StdioConnector` for `PYINFRA_PULL_STAGING_ROOT`) supports the following environment variables on the control host:

| Variable | Default | Description |
| :--- | :--- | :--- |
| `PYINFRA_PULL_STAGING_ROOT` | `/var/lib/pyinfra-pull/staging` | Base directory for SFTP staging; dispatcher appends `/$HOST` and connector creates `/<host>/<session_id>`. |
| `PYINFRA_PULL_LOCK_DIR` | `/var/lock` | Directory for per-host `pyinfra-pull-$HOST.lock` files used by `flock -n`. |
| `PYINFRA_PULL_DEPLOY_DIR` | `/opt/pyinfra-deploy` | Working directory containing `deploy.py` executed by `pyinfra`. |

### Running from a Target Host

Run the agent as `root` (POSIX) or Administrator (Windows) via cron, systemd timer, Task Scheduler, or manually:

**POSIX (`sh` + `ssh`):**

```sh
./pull-agent.sh <user@control_host> [ssh_key]
```

**Windows (PowerShell + `ssh.exe`):**

```powershell
.\pull-agent.ps1 -ControlHost <user@control_host> [-SshKey <path\to\key>]
```

Both agents connect in non-interactive `BatchMode=yes`, stream `pyinfra`'s demultiplexed `stdout`/`stderr` back to the target terminal/logs in real time, and exit with the deployment's exit status.

### Running the Integration Test

An end-to-end Podman integration test exercises `sftp=1,ctrl=1`, `sftp=0,ctrl=1` (inline fallback without `sftp`), `sftp=0,ctrl=0` (Dropbear-style fallback without `ControlMaster`), and standard push mode:

```sh
./tests/integration/run-integration-test.sh
```

Requires `podman` and `ssh-keygen` on the host running the test.

## Documentation

- [Requirements](docs/requirements.md) — Functional, non-functional, and security requirements.
- [Architecture](docs/architecture.md) — Component design, wire protocol, stream isolation, and coverage matrix.
- [Protocol Specification](docs/stdio-pull-connector.md) — Original `@stdio` wire protocol and agent design note.
