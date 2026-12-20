# Architecture — `pyinfra-pull` (`@stdio` Reverse-Pull Connector)

> Requirements: [docs/requirements.md](requirements.md). Protocol design note:
> [docs/stdio-pull-connector.md](stdio-pull-connector.md).

## Overview

`pyinfra-pull` implements a reverse-RPC pull-mode deployment model for `pyinfra`.
Target hosts initiate outbound SSH connections to the control host, where an
`authorized_keys` forced command dispatches either a single-run `pyinfra`
invocation using the custom `@stdio` connector or a host-scoped `sftp-server`
subsystem. Target hosts require no Python, `pyinfra`, `paramiko`, or `gevent`
runtime—only a POSIX `sh` shell (with optional OpenSSH `ControlMaster` and
`sftp`) or Windows PowerShell with OpenSSH `ssh.exe`.

The system is organized into five layers:

1. **System Topology & Security Boundary** — outbound SSH transport, forced
   command identity binding and routing, per-host locking, and per-session
   staging isolation.
2. **Wire Protocol** — binary-safe, length-prefixed framing with ASCII headers
   and raw byte payloads.
3. **Control-Side Connector (`connectors/stdio.py`)** — `StdioConnector`,
   `fd 1 -> fd 2` isolation, `_LineDemuxWriter`, `FrameLock`, and dynamic
   inline/SFTP transport selection with fallback.
4. **Target-Side Agents (`pull/pull-agent.sh`, `pull/pull-agent.ps1`)** —
   POSIX `sh` FIFO/`ControlMaster`/SFTP/`dd` agent and Windows PowerShell
   `Process`/`BaseStream` agent.
5. **Packaging & Discovery (`pyproject.toml`)** — setuptools package metadata
   and `pyinfra.connectors` entry point registration.

---

## 1. System Topology & Security Boundary

<!-- @ARC-hofar@ (FROM: @REQ-vukuh@, @REQ-pojon@, @REQ-lujum@) -->
### Reverse-Pull SSH Topology & Channel Separation <a id="ARC-hofar"></a>
- **ID**: ARC-hofar
- **From**:
  - [REQ-vukuh](requirements.md#REQ-vukuh)
  - [REQ-pojon](requirements.md#REQ-pojon)
  - [REQ-lujum](requirements.md#REQ-lujum)

All network connections originate outbound from the target host (running with
`root` or Administrator privileges) to the control host over SSH. No inbound
ports or `sshd` daemon are required on the target.

```mermaid
flowchart LR
    subgraph Target["Target Host (root / Admin, no Python)"]
        Agent["pull-agent.sh / pull-agent.ps1"]
        Demux["stderr Demuxer"]
        CM["OpenSSH ControlMaster (optional)"]
        SftpCli["sftp batch client (optional)"]
    end

    subgraph Control["Control Host"]
        Auth["authorized_keys forced command"]
        Dispatch["pull/ssh-dispatch.sh"]
        Lock["flock -n per-host lock"]
        Pyinfra["pyinfra -y @stdio/host deploy.py"]
        Connector["StdioConnector (fd 1 proto, fd 2 logs)"]
        SftpSrv["sftp-server -d staging/host -u 0077"]
    end

    Agent -->|"Outbound SSH/TCP"| Auth
    Auth --> Dispatch
    Dispatch -->|"pull or empty"| Lock
    Lock --> Pyinfra
    Pyinfra --> Connector
    Connector -->|"stdout: protocol frames"| Agent
    Agent -->|"stdin: protocol responses"| Connector
    Connector -->|"stderr: logs (E: prefixed stderr)"| Demux
    Agent -.->|"Optional multiplexed socket"| CM
    CM -.->|"Channel 2: sftp subsystem"| Dispatch
    Dispatch -->|"sftp / sftp-server"| SftpSrv
    SftpCli -.->|"ControlPath socket"| CM
```

**Channel separation contract:**

| SSH Stream | Direction | Payload |
| :--- | :--- | :--- |
| `stdout` | Control -> Target | Protocol frames only (`OK`, `EXEC`, `PUT_*`, `GET_*`, `BYE`) |
| `stdin` | Target -> Control | Protocol responses only (`HELLO`, `DONE`, `ERR`) |
| `stderr` | Control -> Target | Interleaved line-buffered `pyinfra` `stdout` (unprefixed) and `stderr` (`E: ` prefix) |

Separating control-side diagnostic output onto SSH `stderr` allows target agents
to demultiplex `pyinfra` logs in real time without corrupting binary protocol
frames on `stdout`.

<!-- @ARC-zizuz@ (FROM: @REQ-kobuz@, @REQ-nilig@, @REQ-nuziv@, @REQ-musur@) -->
### Forced-Command Dispatcher (`pull/ssh-dispatch.sh`) <a id="ARC-zizuz"></a>
- **ID**: ARC-zizuz
- **From**:
  - [REQ-kobuz](requirements.md#REQ-kobuz)
  - [REQ-nilig](requirements.md#REQ-nilig)
  - [REQ-nuziv](requirements.md#REQ-nuziv)
  - [REQ-musur](requirements.md#REQ-musur)

Each target's SSH public key in the control host's `~/.ssh/authorized_keys` is
bound to a hardcoded logical hostname with forwarding disabled:

```text
command="/usr/local/sbin/ssh-dispatch.sh host-01.example.internal",no-port-forwarding,no-X11-forwarding,no-agent-forwarding ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExamplePublicKeyPlaceholder alice@example.com
```

Because OpenSSH passes the hardcoded hostname as `$1` and overrides any
client-supplied command (including SFTP subsystem requests), a target cannot
spoof another host's identity or execute arbitrary commands on the control host.

**Environment configuration and defaults:**

| Variable | Default | Purpose |
| :--- | :--- | :--- |
| `PYINFRA_PULL_STAGING_ROOT` | `/var/lib/pyinfra-pull/staging` | Base directory; dispatcher appends `/$HOST` |
| `PYINFRA_PULL_LOCK_DIR` | `/var/lock` | Directory holding `pyinfra-pull-$HOST.lock` |
| `PYINFRA_PULL_DEPLOY_DIR` | `/opt/pyinfra-deploy` | Working directory containing `deploy.py` |

**`SSH_ORIGINAL_COMMAND` routing table:**

| `SSH_ORIGINAL_COMMAND` | Action | Failure Behavior |
| :--- | :--- | :--- |
| `"pull"` or `""` | `cd "$DEPLOY_DIR"` then `exec flock -n "$LOCK_FILE" pyinfra -y "@stdio/$HOST" deploy.py` | `flock -n` exits non-zero immediately if another run holds the host lock |
| `"sftp"`, `"internal-sftp"`, or `*/sftp-server*` | Probes `/usr/lib/openssh/sftp-server`, `/usr/libexec/sftp-server`, `/usr/lib/ssh/sftp-server`; runs first executable with `-d "$STAGING_ROOT" -u 0077` | Prints `"sftp-server binary not found"` to `stderr` and exits `1` |
| Any other value | Denied (no execution) | Prints `"Denied command: ${SSH_ORIGINAL_COMMAND}"` to `stderr` and exits `1` |

Missing `$1` prints usage to `stderr` and exits `1`. The dispatcher creates
`$STAGING_ROOT` and `$(dirname "$LOCK_FILE")` prior to routing. Using `exec`
replaces the shell process so SSH teardown signals propagate directly to
`pyinfra` or `sftp-server`, keeping `stdout` free of wrapper output.

<!-- @ARC-bozoz@ (FROM: @REQ-musur@, @REQ-vokup@) -->
### Per-Session Staging & Secret Isolation Boundary <a id="ARC-bozoz"></a>
- **ID**: ARC-bozoz
- **From**:
  - [REQ-musur](requirements.md#REQ-musur)
  - [REQ-vokup](requirements.md#REQ-vokup)

Secrets and rendered payloads remain isolated per connecting host and per
session:

- **No persistent target inventory or secrets**: Only configuration values
  rendered for the connecting `<host>` cross the wire.
- **Memory-only inline payloads**: Templates and files at or below
  `SFTP_THRESHOLD` (64 KiB) are serialized directly onto the protocol stream
  without hitting the control host's staging filesystem.
- **Scoped SFTP staging directory**: When a target advertises both `sftp=1` and
  `ctrl=1`, `StdioConnector.connect()` allocates a 12-hex-character session
  directory at `<staging_root>/<host>/<session_id>` with individual staged
  files named by random UUID hex strings.
- **Restrictive permissions and cleanup**: `sftp-server` runs with `-u 0077`
  (owner-only permissions). Individual staged files are removed in a `finally`
  block immediately after each `PUT_SFTP` or `GET_SFTP` exchange, and
  `StdioConnector.disconnect()` removes `<staging_root>/<host>/<session_id>`
  via `shutil.rmtree(..., ignore_errors=True)` in its `finally` block.
- **Operational note**: `sftp-server -d "$STAGING_ROOT"` sets the initial SFTP
  working directory rather than a kernel `chroot`. Periodic tmpfiles/cron
  cleanup handles orphaned session directories if the control process is killed
  abruptly (e.g., `SIGKILL`).

---

## 2. Wire Protocol

<!-- @ARC-bazol@ (FROM: @REQ-nuzuk@) -->
### Binary-Safe Length-Prefixed Framing & Handshake <a id="ARC-bazol"></a>
- **ID**: ARC-bazol
- **From**: [REQ-nuzuk](requirements.md#REQ-nuzuk)

Every protocol message consists of a single ASCII header line terminated by
`\n` (`0x0A`), immediately followed by zero or more exact raw byte payloads
whose byte lengths are declared in the header. No escaping, quoting, or base64
encoding is applied to payloads, preserving NUL bytes and arbitrary newlines.

```mermaid
sequenceDiagram
    participant T as Target Agent
    participant C as StdioConnector (Control)

    T->>C: HELLO 1 sftp=1,ctrl=1\n
    Note over C: Validate version == 1<br/>Parse capabilities<br/>Allocate session_id (+ staging dir if sftp & ctrl)
    C->>T: OK <session_id>\n
    loop Deployment operations
        C->>T: EXEC / PUT_* / GET_* header + raw payload
        T->>C: DONE <exit_code> <stdout_len> <stderr_len>\n + raw bytes
    end
    C->>T: BYE <status>\n
    Note over C: Delete session staging dir<br/>Restore sys.stdout / sys.stderr
    Note over T: Close ControlMaster socket<br/>Exit <status>
```

**Handshake contract:**

- **Target -> Control**: `HELLO <version> <flags>\n`, where `<version>` must be
  `1` and `<flags>` is a comma-separated list of `key=value` capability pairs
  (`sftp=1|0`, `ctrl=1|0`, `b64=1|0`). Missing flags default to `False`.
- **Control -> Target**: `OK <session_id>\n` (`session_id` is 12 lowercase hex
  characters generated via `uuid.uuid4().hex[:12]`).
- **Control-side framing primitives (`connectors/stdio.py`)**:
  - `_read_header_line(stream)` calls `readline()`, requires non-empty input
    ending with `b"\n"`, and decodes strictly as ASCII; premature EOF or
    unterminated lines raise `StdioProtocolError`.
  - `_read_exact(stream, n)` loops until exactly `n` bytes are read (short
    circuiting `n == 0` to `b""`); premature EOF raises `StdioProtocolError`.

<!-- @ARC-fojaf@ (FROM: @REQ-hihud@, @REQ-tiluj@, @REQ-vokup@, @REQ-horih@) -->
### Wire Protocol Operations (`EXEC`, `PUT_*`, `GET_*`, `BYE`, `ERR`) <a id="ARC-fojaf"></a>
- **ID**: ARC-fojaf
- **From**:
  - [REQ-hihud](requirements.md#REQ-hihud)
  - [REQ-tiluj](requirements.md#REQ-tiluj)
  - [REQ-vokup](requirements.md#REQ-vokup)
  - [REQ-horih](requirements.md#REQ-horih)

**Control -> Target commands:**

| Command | Header & Payload Format | Target Semantics |
| :--- | :--- | :--- |
| `EXEC` | `EXEC <cmd_len>\n<cmd_bytes>` | Writes `<cmd_bytes>` to a temp file, executes with `/bin/sh` (POSIX) or `powershell.exe` (Windows), returns `DONE` with exit code, raw `stdout`, and raw `stderr` |
| `PUT_INLINE` | `PUT_INLINE <mode> <dest_len> <data_len>\n<dest_bytes><data_bytes>` | Writes `<data_bytes>` to a temp file in the destination's parent directory, applies `<mode>` (octal, POSIX), atomically moves into `<dest>`, returns `DONE 0 0 0\n` |
| `PUT_SFTP` | `PUT_SFTP <mode> <rel_len> <dest_len>\n<staged_rel_bytes><dest_bytes>` | Runs `sftp -b - -o BatchMode=yes -o ControlPath="$CTRL_SOCK"` `get` into a temp file in `dirname "$dest"`, applies `chmod <mode>`, atomically moves into `<dest>` on success (removes temp file on failure), returns `DONE` |
| `GET_INLINE` | `GET_INLINE <src_len>\n<src_bytes>` | Reads `<src>` and returns raw file bytes in `DONE` `stdout` (or exit code `1` with error text in `stderr` if unreadable/missing) |
| `GET_SFTP` | `GET_SFTP <src_len> <rel_len>\n<src_bytes><staged_rel_bytes>` | Runs batch `sftp` `put <src> <staged_rel>` over the `ControlMaster` socket and returns `DONE` |
| `BYE` | `BYE <status>\n` | Closes any `ControlMaster` socket, removes temporary workspace, and exits with `<status>` (`0` on success, `1` if `state.failed_hosts` is non-empty) |

**Target -> Control responses:**

| Response | Header & Payload Format | Control Semantics |
| :--- | :--- | :--- |
| `DONE` | `DONE <exit_code> <stdout_len> <stderr_len>\n<stdout_bytes><stderr_bytes>` | Parsed into `(exit_code, stdout_bytes, stderr_bytes)` |
| `ERR` | `ERR <msg_len>\n<msg_bytes>` | Decoded as UTF-8 (`errors="replace"`) and raised as `StdioProtocolError` |

Writing `EXEC` payloads to temporary files avoids `ARG_MAX` limits and shell
quoting bugs. Writing `PUT_*` payloads to same-directory temporary files before
renaming avoids partial reads on live target files.

---

## 3. Control-Side Connector (`@stdio`)

<!-- @ARC-dokat@ (FROM: @REQ-vukuh@, @REQ-nuzuk@, @REQ-hihud@, @REQ-horih@) -->
### `StdioConnector` Core & Session Lifecycle (`connectors/stdio.py`) <a id="ARC-dokat"></a>
- **ID**: ARC-dokat
- **From**:
  - [REQ-vukuh](requirements.md#REQ-vukuh)
  - [REQ-nuzuk](requirements.md#REQ-nuzuk)
  - [REQ-hihud](requirements.md#REQ-hihud)
  - [REQ-horih](requirements.md#REQ-horih)

`StdioConnector` subclasses `pyinfra.connectors.base.BaseConnector` with
`handles_execution = True`.

- **Inventory hook (`make_names_data(name)`)**: Rejects empty names with
  `ValueError` and returns `[(name, {}, [])]` for `@stdio/<host>`.
- **Dependency injection (`__init__`)**: Accepts optional `proto_in`,
  `proto_out`, `demux_err`, `staging_root` (defaulting to
  `PYINFRA_PULL_STAGING_ROOT` or `/var/lib/pyinfra-pull/staging`), and
  `sftp_threshold` (default `SFTP_THRESHOLD = 65536`). When `proto_in` and
  `proto_out` are omitted in production, the connector duplicates OS file
  descriptors (`0`, `1`, `2`) directly as unbuffered binary streams.
- **Session connect (`connect()`)**: Installs `_LineDemuxWriter` wrappers,
  validates `HELLO 1`, records `capabilities` (`sftp`, `ctrl`, `b64`), assigns
  `session_id`, optionally creates `<staging_root>/<host>/<session_id>`, sends
  `OK <session_id>\n`, and sets `_connected = True`.
- **Command execution (`run_shell_command(...)`)**: UTF-8 encodes
  `str(command)`, exchanges `EXEC <len>\n<bytes>`, splits `stdout` and `stderr`
  lines (`errors="replace"`) into `OutputLine("stdout"|"stderr", line)`, and
  returns `(exit_code == 0, CommandOutput(lines))`.
- **Session disconnect (`disconnect()`)**: Computes `status = 1` if
  `state.failed_hosts` is truthy else `0`, sends `BYE <status>\n` (ignoring
  `OSError` if the peer closed early), and unconditionally cleans up
  `_session_staging_dir` and restores original `sys.stdout`/`sys.stderr` in
  `finally`.

<!-- @ARC-fisok@ (FROM: @REQ-lujum@, @REQ-nikub@) -->
### Stream Isolation (`fd 1 -> fd 2`) & `_LineDemuxWriter` <a id="ARC-fisok"></a>
- **ID**: ARC-fisok
- **From**:
  - [REQ-lujum](requirements.md#REQ-lujum)
  - [REQ-nikub](requirements.md#REQ-nikub)

To prevent Python code, third-party libraries, or native extensions from
corrupting protocol frames on file descriptor `1`:

1. **OS descriptor redirection (`__init__`, production path)**:
   - `proto_fd = os.dup(1)` preserves the original SSH `stdout` channel for
     unbuffered binary protocol writes (`os.fdopen(proto_fd, "wb", buffering=0)`).
   - `os.dup2(2, 1)` redirects descriptor `1` to descriptor `2` so stray writes
     to fd `1` never enter the protocol stream.
   - `os.dup(0)` opens unbuffered binary protocol input (`"rb", buffering=0`),
     and `os.dup(2)` opens the unbuffered binary demux output (`"wb", buffering=0`).
2. **Line-buffered demux wrappers (`_LineDemuxWriter`)**:
   - Subclasses `io.TextIOBase` (`encoding = "utf-8"`, `writable() -> True`).
   - Two instances share one target binary stream (`_demux_target`) and one
     dedicated `_demux_lock`:
     - `sys.stdout` wrapper uses prefix `b""`.
     - `sys.stderr` wrapper uses prefix `b"E: "`.
   - `write(s)` encodes to UTF-8 (`errors="replace"`), appends to an internal
     `bytearray` buffer under `_demux_lock`, and flushes only complete
     `\n`-terminated lines as `<prefix><line>` followed by `.flush()`.
   - `flush()` emits any remaining buffered partial bytes with a trailing `\n`
     so no final log line is lost.
3. **Lifecycle scoping**: `_install_demux()` activates the wrappers on
   `connect()`; `_restore_demux()` flushes both writers and restores the saved
   `sys.stdout`/`sys.stderr` references in `disconnect()`.

<!-- @ARC-vilur@ (FROM: @REQ-nikub@) -->
### Greenlet-Safe Frame Serialization (`FrameLock`) <a id="ARC-vilur"></a>
- **ID**: ARC-vilur
- **From**: [REQ-nikub](requirements.md#REQ-nikub)

`pyinfra` executes operations concurrently using `gevent` greenlets. To ensure
wire-protocol atomicity without deadlocking diagnostic output:

- **`FrameLock` resolution**: Imports `gevent.lock.RLock as FrameLock`, with a
  fallback to `threading.RLock` if `gevent` is unavailable.
- **Two independent locks**:
  - `self._lock`: Guards the handshake (`connect()`), each full
    request/response exchange (`_send_and_recv()`: write header + payload ->
    flush -> read `DONE`/`ERR` header + exact payload bytes), and `BYE`
    transmission (`disconnect()`). Concurrent greenlets cannot interleave
    frames on the pipe.
  - `self._demux_lock`: Guards `_LineDemuxWriter` buffering and writes to
    `_demux_target` (fd `2`). Because `_lock` and `_demux_lock` are never
    nested in opposite orders, lock inversion cannot occur between frame I/O
    and logging.

<!-- @ARC-rudah@ (FROM: @REQ-tiluj@, @REQ-vokup@, @REQ-tonun@, @REQ-musur@) -->
### Dynamic Transport Selection & SFTP Fallback <a id="ARC-rudah"></a>
- **ID**: ARC-rudah
- **From**:
  - [REQ-tiluj](requirements.md#REQ-tiluj)
  - [REQ-vokup](requirements.md#REQ-vokup)
  - [REQ-tonun](requirements.md#REQ-tonun)
  - [REQ-musur](requirements.md#REQ-musur)

`StdioConnector` dynamically routes file transfers between inline wire framing
and multiplexed SFTP offload using `SFTP_THRESHOLD = 64 * 1024` (64 KiB,
overridable via the `sftp_threshold` constructor parameter).

- **`put_file(...)`**:
  - Loads raw bytes from a filesystem path or file-like stream (preserving the
    stream position when `seekable()`, UTF-8 encoding `str` streams), defaulting
    `mode` to `"0644"`.
  - `_can_use_sftp(len(data))` returns `True` only when
    `size > self._sftp_threshold`, `capabilities["sftp"]` is `True`,
    `capabilities["ctrl"]` is `True`, and `_session_staging_dir` is allocated.
  - **SFTP path**: Writes `<data>` to `<session_staging_dir>/<uuid4.hex>`, sends
    `PUT_SFTP` referencing `<session_id>/<uuid4.hex>`, removes the staged file
    in `finally`, and returns `True` if `exit_code == 0`.
  - **Inline path & automatic fallback**: If `_can_use_sftp` is `False` **or**
    `PUT_SFTP` returns a non-zero exit code, the connector automatically sends
    `PUT_INLINE` with the in-memory bytes and returns `exit_code == 0`.
- **`get_file(...)`**:
  - **SFTP-first path (when capable)**: When `capabilities["sftp"]`,
    `capabilities["ctrl"]`, and `_session_staging_dir` are active, allocates a
    staged file name and attempts `GET_SFTP` first (cleaning up the staged file
    in `finally`). If the transfer succeeds and the staged file exists, reads it
    and writes to the local target.
  - **Inline fallback**: Otherwise (or if `GET_SFTP` fails / leaves no staged
    file), falls back to `GET_INLINE` and writes `stdout_bytes` to the local
    target via `_write_local_target()` (binary write for paths/binary streams,
    UTF-8 decode with `errors="replace"` for `io.TextIOBase`).

| Operation | `sftp=0` or `ctrl=0` | `sftp=1, ctrl=1`, `size <= SFTP_THRESHOLD` | `sftp=1, ctrl=1`, `size > SFTP_THRESHOLD` | SFTP returns non-zero |
| :--- | :--- | :--- | :--- | :--- |
| `put_file()` | `PUT_INLINE` | `PUT_INLINE` (memory-only) | `PUT_SFTP` | Auto-fallback to `PUT_INLINE` |
| `get_file()` | `GET_INLINE` | `GET_SFTP` (see note below) | `GET_SFTP` | Auto-fallback to `GET_INLINE` |

> **Implementation alignment note**: Because the remote file size is not queried
> before `get_file()`, the current implementation attempts `GET_SFTP` whenever
> `sftp=1` and `ctrl=1` regardless of `SFTP_THRESHOLD`, differing slightly from
> [REQ-tonun](requirements.md#REQ-tonun).

---

## 4. Target-Side Agents

<!-- @ARC-nisur@ (FROM: @REQ-pojon@, @REQ-nipom@, @REQ-hihud@, @REQ-tiluj@, @REQ-vokup@, @REQ-horih@, @REQ-lujum@) -->
### POSIX `sh` Agent (`pull/pull-agent.sh`) <a id="ARC-nisur"></a>
- **ID**: ARC-nisur
- **From**:
  - [REQ-pojon](requirements.md#REQ-pojon)
  - [REQ-nipom](requirements.md#REQ-nipom)
  - [REQ-hihud](requirements.md#REQ-hihud)
  - [REQ-tiluj](requirements.md#REQ-tiluj)
  - [REQ-vokup](requirements.md#REQ-vokup)
  - [REQ-horih](requirements.md#REQ-horih)
  - [REQ-lujum](requirements.md#REQ-lujum)

A self-contained POSIX `sh` script (`set -eu`, `export LC_ALL=C`) accepting
`<user@control_host> [ssh_key]` and passing `-o BatchMode=yes` (plus optional
`-i <ssh_key>`).

- **Workspace & FIFOs**: Creates `WORK_DIR` via
  `mktemp -d /tmp/pyinfra-pull.XXXXXX` containing `ctrl.sock` and three named
  pipes: `cmd.fifo` (SSH stdout -> agent fd `3`), `resp.fifo` (agent fd `4` ->
  SSH stdin), and `err.fifo` (SSH stderr -> background `demux_stderr`).
  Backgrounding `ssh` before opening fd `4` (`> resp.fifo`) and fd `3`
  (`< cmd.fifo`) prevents FIFO open deadlocks.
- **Capability probing & `ControlMaster` fallback**:
  - Sets `HAS_SFTP=1` when `command -v sftp` succeeds, else `0`.
  - Sets `HAS_CTRL=1` only when `ssh -V` identifies OpenSSH and
    `ssh -fNM -S "$CTRL_SOCK" -o ServerAliveInterval=30 -o ServerAliveCountMax=3`
    succeeds. On Dropbear or OpenWrt targets (or if master creation fails),
    `HAS_CTRL` stays `0` and the agent invokes a single plain `ssh` connection
    advertising `sftp=<0|1>,ctrl=0`, causing the connector to use inline
    transfers exclusively.
- **`stderr` demultiplexing**: `demux_stderr` reads lines from `err.fifo`; lines
  matching `"E: "*` have the prefix stripped and go to `stderr`, while all other
  lines go to `stdout`.
- **Binary-safe payload I/O**: Never stores binary payloads in shell variables
  or `$(...)` command substitutions (which strip trailing newlines and cannot
  hold NUL bytes). `read_exact_to_file(len, out_file)` writes directly to disk:
  - Length `0` truncates `out_file`.
  - Prefers `head -c "$len" <&3 > "$out_file"` (GNU, BusyBox, BSD).
  - Falls back to chunked `dd`: `dd bs=4096 count=$((len / 4096))` followed by
    `dd bs=1 count=$((len % 4096))`.
  - `send_done` and `send_err` compute exact lengths via `wc -c`, write ASCII
    headers via `printf`, and stream payload files via `cat` to fd `4`.
- **Command dispatch & cleanup**: Handles `EXEC`, `PUT_INLINE`, `PUT_SFTP`,
  `GET_INLINE`, `GET_SFTP`, `BYE`, and emits `ERR` (exit `1`) on unknown
  commands. `trap cleanup EXIT` closes the `ControlMaster` socket (`-O exit`)
  if active and removes `$WORK_DIR`. After loop exit, closes fds `3` and `4`,
  waits for `SSH_PID` and `DEMUX_PID`, and exits with `EXIT_STATUS`.

<!-- @ARC-linuz@ (FROM: @REQ-pojon@, @REQ-zavop@, @REQ-hihud@, @REQ-tiluj@, @REQ-horih@, @REQ-lujum@) -->
### Windows PowerShell Agent (`pull/pull-agent.ps1`) <a id="ARC-linuz"></a>
- **ID**: ARC-linuz
- **From**:
  - [REQ-pojon](requirements.md#REQ-pojon)
  - [REQ-zavop](requirements.md#REQ-zavop)
  - [REQ-hihud](requirements.md#REQ-hihud)
  - [REQ-tiluj](requirements.md#REQ-tiluj)
  - [REQ-horih](requirements.md#REQ-horih)
  - [REQ-lujum](requirements.md#REQ-lujum)

Targets Windows hosts with OpenSSH `ssh.exe` (which does not support
`ControlMaster` multiplexing) and PowerShell (`$ErrorActionPreference = "Stop"`).
Accepts mandatory `-ControlHost` and optional `-SshKey`.

- **Process & stream setup**: Spawns `ssh.exe` via
  `System.Diagnostics.Process` with `UseShellExecute = $false`,
  `CreateNoWindow = $true`, and `RedirectStandardInput`,
  `RedirectStandardOutput`, and `RedirectStandardError` set to `$true`.
  Arguments pass `-o BatchMode=yes` (plus optional `-i <SshKey>`),
  `<ControlHost>`, and `pull`.
- **Handshake**: Sends `HELLO 1 sftp=0,ctrl=0\n` so all file transfers remain
  inline over the single SSH pipe.
- **Raw `byte[]` frame I/O**: Operates directly on `StandardOutput.BaseStream`
  and `StandardInput.BaseStream` (bypassing PowerShell's text pipeline) with
  `.Flush()` after every outgoing frame:
  - `Read-HeaderLine`: reads single bytes until `0x0A` (`\n`), ignores `0x0D`
    (`\r`), and ASCII-decodes.
  - `Read-ExactBytes`: loops `Stream.Read` into a pre-allocated `byte[]` until
    all requested bytes arrive, throwing on premature EOF.
  - `Send-Done`: writes ASCII header plus raw stdout and stderr `byte[]` arrays
    and flushes.
- **Asynchronous `stderr` demuxing**: Registers an `ErrorDataReceived` event
  handler and calls `BeginErrorReadLine()`; strips leading `"E: "` to
  `[Console]::Error.WriteLine(...)` and writes all other lines to
  `[Console]::Out.WriteLine(...)`.
- **Command handling**:
  - `EXEC`: writes `<cmd_bytes>` to a temp `.ps1` file, invokes
    `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "<tmpCmd>"`,
    captures `ExitCode`, UTF-8 encodes `stdout`/`stderr`, sends `DONE`, and
    removes the temp `.ps1` in `finally`.
  - `PUT_INLINE`: ensures parent directory exists, writes raw bytes via
    `[System.IO.File]::WriteAllBytes` to `.pyinfra-tmp-<guid>` in the target
    directory, and atomically replaces via `Move-Item -Force`.
  - `GET_INLINE`: returns raw bytes via `[System.IO.File]::ReadAllBytes` or exit
    code `1` with an error message when missing.
  - `BYE` / `default`: captures exit status (or sends `ERR` and sets status `1`),
    waits for `ssh.exe` exit, and exits with `$exitStatus`.

---

## 5. Packaging & Discovery

<!-- @ARC-nosun@ (FROM: @REQ-nimig@) -->
### Python Packaging & Connector Entry Point (`pyproject.toml`) <a id="ARC-nosun"></a>
- **ID**: ARC-nosun
- **From**: [REQ-nimig](requirements.md#REQ-nimig)

`pyproject.toml` packages the control-side Python connector for automatic
discovery by `pyinfra`:

- **Build backend**: `setuptools.build_meta` (`requires = ["setuptools"]`).
- **Distribution metadata**: `name = "pyinfra-pull"`, `version = "0.1.0"`,
  runtime dependency `pyinfra`.
- **Package scope**: `[tool.setuptools.packages.find]` sets
  `include = ["connectors*"]`, keeping target-side scripts (`pull/`) and tests
  (`tests/`) out of the installed Python wheel.
- **Connector plugin entry point**:

```toml
[project.entry-points."pyinfra.connectors"]
stdio = "connectors.stdio:StdioConnector"
```

`connectors/__init__.py` re-exports `StdioConnector` in `__all__`. When
installed, invoking `pyinfra "@stdio/host-01.example.internal" deploy.py`
resolves the `@stdio` scheme to `connectors.stdio:StdioConnector`.

---

## 6. Key Trade-offs & Implementation Notes

| Topic | Decision / Trade-off | Notes |
| :--- | :--- | :--- |
| **ControlMaster multiplexing vs. Dropbear/Windows** | Prefer multiplexed SFTP for large files on OpenSSH; fall back to single-pipe inline transfers everywhere else | Keeps minimal routers and Windows targets supported without external dependencies. |
| **Length-prefixed binary framing vs. JSON/base64** | Raw byte payloads preceded by `\n`-terminated ASCII headers | Eliminates escaping overhead and ~33% base64 expansion; requires exact byte readers (`_read_exact`, `head -c`/`dd`, `BaseStream`). |
| **Dual locks (`_lock` vs. `_demux_lock`)** | Separate `RLock`s for wire framing and `stderr` log demuxing | Prevents frame interleaving across greenlets while avoiding lock contention or inversion with logging. |
| **`get_file()` vs. `SFTP_THRESHOLD`** | Current `get_file()` attempts `GET_SFTP` whenever `sftp=1,ctrl=1`, without a remote stat pre-flight | Avoids an extra round-trip before fetching; falls back to `GET_INLINE` on failure. Differs slightly from [REQ-tonun](requirements.md#REQ-tonun)'s threshold rule for small downloads. |
| **`b64` capability flag** | Defined in protocol and connector `capabilities` dict (defaults `False`), not currently emitted by `pull-agent.sh` or `pull-agent.ps1` | Reserved for environments lacking binary-safe `head -c` and `dd`. |
| **`sftp-server -d` isolation** | Restricts initial directory and umask (`-u 0077`) per host without requiring root-owned chroot setup | Easier deployment across standard user accounts; not a kernel-enforced filesystem jail. |
| **Windows `PUT_INLINE` mode & `switch` exit** | `pull-agent.ps1` ignores POSIX octal `<mode>`, joins `ssh.exe` args with spaces, and uses `break` inside `switch` | `break` inside PowerShell `switch` exits the `switch` block rather than the outer `while` loop, relying on SSH EOF after `BYE` to terminate; consider a labeled loop (`:main while`) and proper argument quoting if hardened later. |

---

## 7. Coverage Matrix (Requirements -> Architecture)

| Requirement | Covering Architecture Element(s) | Notes |
| :--- | :--- | :--- |
| [REQ-vukuh](requirements.md#REQ-vukuh) | [ARC-hofar](#ARC-hofar), [ARC-dokat](#ARC-dokat) | Outbound-only SSH reverse-pull model and `@stdio` connector |
| [REQ-pojon](requirements.md#REQ-pojon) | [ARC-hofar](#ARC-hofar), [ARC-nisur](#ARC-nisur), [ARC-linuz](#ARC-linuz) | No Python/`pyinfra`/`paramiko`/`gevent` required on targets |
| [REQ-lujum](requirements.md#REQ-lujum) | [ARC-hofar](#ARC-hofar), [ARC-fisok](#ARC-fisok), [ARC-nisur](#ARC-nisur), [ARC-linuz](#ARC-linuz) | Strict `stdout`/`stdin`/`stderr` channel separation and `E: ` demux |
| [REQ-kobuz](requirements.md#REQ-kobuz) | [ARC-zizuz](#ARC-zizuz) | Hardcoded hostname binding in `authorized_keys` forced command |
| [REQ-nilig](requirements.md#REQ-nilig) | [ARC-zizuz](#ARC-zizuz) | `SSH_ORIGINAL_COMMAND` routing and default-deny exit `1` |
| [REQ-nuziv](requirements.md#REQ-nuziv) | [ARC-zizuz](#ARC-zizuz) | Non-blocking per-host `flock -n` lock before `pyinfra` |
| [REQ-musur](requirements.md#REQ-musur) | [ARC-zizuz](#ARC-zizuz), [ARC-bozoz](#ARC-bozoz), [ARC-rudah](#ARC-rudah) | Host-scoped staging, memory-only inline transfers, `finally` cleanup |
| [REQ-nuzuk](requirements.md#REQ-nuzuk) | [ARC-bazol](#ARC-bazol), [ARC-dokat](#ARC-dokat) | ASCII header + raw byte framing and `HELLO`/`OK` handshake |
| [REQ-hihud](requirements.md#REQ-hihud) | [ARC-fojaf](#ARC-fojaf), [ARC-dokat](#ARC-dokat), [ARC-nisur](#ARC-nisur), [ARC-linuz](#ARC-linuz) | `EXEC` temp-file execution and `DONE` response |
| [REQ-tiluj](requirements.md#REQ-tiluj) | [ARC-fojaf](#ARC-fojaf), [ARC-rudah](#ARC-rudah), [ARC-nisur](#ARC-nisur), [ARC-linuz](#ARC-linuz) | Inline `PUT_INLINE`/`GET_INLINE` with atomic target replacement |
| [REQ-vokup](requirements.md#REQ-vokup) | [ARC-bozoz](#ARC-bozoz), [ARC-fojaf](#ARC-fojaf), [ARC-rudah](#ARC-rudah), [ARC-nisur](#ARC-nisur) | SFTP-offloaded `PUT_SFTP`/`GET_SFTP` over `ControlMaster` |
| [REQ-horih](requirements.md#REQ-horih) | [ARC-fojaf](#ARC-fojaf), [ARC-dokat](#ARC-dokat), [ARC-nisur](#ARC-nisur), [ARC-linuz](#ARC-linuz) | `BYE <status>` teardown/cleanup and `ERR` reporting |
| [REQ-nimig](requirements.md#REQ-nimig) | [ARC-nosun](#ARC-nosun) | `pyproject.toml` packaging and `pyinfra.connectors` entry point |
| [REQ-nikub](requirements.md#REQ-nikub) | [ARC-fisok](#ARC-fisok), [ARC-vilur](#ARC-vilur) | `fd 1 -> fd 2`, `_LineDemuxWriter`, and `FrameLock` serialization |
| [REQ-tonun](requirements.md#REQ-tonun) | [ARC-rudah](#ARC-rudah) | `SFTP_THRESHOLD` policy and SFTP->inline fallback (note `get_file()` behavior) |
| [REQ-nipom](requirements.md#REQ-nipom) | [ARC-nisur](#ARC-nisur) | POSIX `sh` agent with FIFOs, `ControlMaster` fallback, `head -c`/`dd` |
| [REQ-zavop](requirements.md#REQ-zavop) | [ARC-linuz](#ARC-linuz) | Windows PowerShell agent with `Process`, `BaseStream`, async `stderr` demux |
