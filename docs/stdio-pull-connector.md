# Specification: `@stdio` Reverse-Pull Connector for `pyinfra` (with Optional SFTP Offload)

## 1. Overview

This specification defines a **reverse-RPC pull-mode architecture** for `pyinfra`:

* **Control host** runs `pyinfra` with a custom `@stdio` connector and holds inventory, templates, secrets, and deployment logic.
* **Target host** requires no Python, `pyinfra`, `paramiko`, or `gevent`—only a POSIX `sh` shell, an SSH client, and optionally an `sftp` client (for large file offload) and `base64` (if base64 fallback is used).
* **Execution privilege**: `pull-agent.sh` runs as `root` (via `sudo`, `systemd`, or `cron`) on the target host, so `EXEC`, `PUT_*`, and `GET_*` execute directly with root privileges without `sudo` wrapping.
* **Connection direction** is outbound from **Target → Control** over SSH. No inbound ports or `sshd` daemon are required on the target.
* **Hybrid file transfer**: The `@stdio` connector dynamically chooses between inline binary framing over the existing `stdin`/`stdout` pipe (for small files/templates) and `sftp` transfer over a multiplexed OpenSSH `ControlMaster` connection (for large files, when supported by the target).

---

## 2. Architecture

```text
+-----------------------------------+                +------------------------------------+
|           Target Host             |                |            Control Host            |
|                                   |                |                                    |
|  pull-agent.sh (POSIX sh, root)   |                |  authorized_keys forced command    |
|    |-- SSH ControlMaster (-M -S) ====(SSH/TCP)====>    -> ssh-dispatch.sh              |
|    |-- Channel 1: exec (protocol) |<-- stdout -----|       -> flock + pyinfra @stdio    |
|    |                              |--- stdin ----->|          (logs -> stderr demuxed)  |
|    |-- Channel 2: sftp (optional) |<== sftp sub ===|       -> sftp-server -d <staging>  |
+-----------------------------------+                +------------------------------------+
```

### Channel Separation
* **`stdout` (Control → Target):** Strictly protocol frames only.
* **`stdin` (Target → Control):** Strictly protocol responses only.
* **`stderr` (Control → Target):** `pyinfra`'s `stdout` and `stderr` interleaved **line-by-line** (never partial lines). Lines originating from `pyinfra`'s `stderr` are prefixed (`E: `), while `stdout` lines are unprefixed. `pull-agent.sh` / `pull-agent.ps1` demultiplexes this stream back into its own `stdout` and `stderr`.

---

## 3. Authentication & Control-Host Dispatch

### 3.1 `authorized_keys` Entry
Each target host has a dedicated SSH key bound to its logical hostname in the control host's `~/.ssh/authorized_keys`:

```text
command="/usr/local/sbin/ssh-dispatch.sh web01",no-port-forwarding,no-X11-forwarding,no-agent-forwarding ssh-ed25519 AAAA... web01
```

Because the hostname (`web01`) is hardcoded on the control side, a target cannot spoof another host's identity.

### 3.2 Dispatcher Script (`ssh-dispatch.sh`)
OpenSSH overrides all requested commands—including `sftp` subsystem requests—with the `command="..."` directive. The dispatcher inspects `SSH_ORIGINAL_COMMAND` to route either the `@stdio` runner (guarded by a non-blocking `flock`) or a restricted `sftp-server`:

```sh
#!/bin/sh
set -eu

HOST="$1"
STAGING_ROOT="/var/lib/pyinfra-pull/staging/$HOST"
LOCK_FILE="/var/lock/pyinfra-pull-$HOST.lock"
DEPLOY_DIR="/opt/pyinfra-deploy"

mkdir -p "$STAGING_ROOT" "$(dirname "$LOCK_FILE")"

case "${SSH_ORIGINAL_COMMAND:-}" in
    "sftp"|"internal-sftp"|*/sftp-server*)
        # Restrict SFTP access strictly to this host's staging directory
        exec /usr/lib/openssh/sftp-server -d "$STAGING_ROOT" -u 0077
        ;;
    "pull"|"")
        # Prevent overlapping runs for the same host; keep stdout clean for protocol frames
        cd "$DEPLOY_DIR"
        exec flock -n "$LOCK_FILE" pyinfra "@stdio/$HOST" deploy.py
        ;;
    *)
        echo "Denied command: ${SSH_ORIGINAL_COMMAND}" >&2
        exit 1
        ;;
esac
```

> **Note:** On some OpenSSH builds, the path to `sftp-server` may be `/usr/libexec/sftp-server` or `/usr/lib/ssh/sftp-server`.

---

## 4. Wire Protocol Specification

All messages use a simple **ASCII header line terminated by `\n`**, followed by **exact raw byte payloads** whose lengths are declared in the header. This avoids JSON escaping overhead and supports arbitrary binary data safely without base64 bloat.

### 4.1 Handshake (Target → Control)
Immediately after connecting, the target sends a `HELLO` frame advertising its capabilities:

```text
HELLO <version> <flags>\n
```

Example:
```text
HELLO 1 sftp=1,ctrl=1\n
```

Flags (comma-separated `key=value`):
* `sftp=1|0` — Target has a working `sftp` client binary.
* `ctrl=1|0` — Target supports OpenSSH `ControlMaster` multiplexing (typically `0` on Dropbear/OpenWrt and Windows).
* `b64=1|0` — Target has `base64` available (optional fallback if raw binary `dd`/`head -c` handling is limited).

Control responds with:
```text
OK <session_id>\n
```
(Where `<session_id>` is a unique token used to scope the per-run SFTP staging subdirectory `<STAGING_ROOT>/<session_id>`.)

---

### 4.2 Commands (Control → Target)

#### 1. `EXEC` — Execute Shell Command
```text
EXEC <cmd_len>\n
<cmd_bytes (exactly cmd_len bytes)>
```
* Target writes `<cmd_bytes>` to a temporary file and executes `/bin/sh "$cmd_file"` (avoiding `ARG_MAX` limits and shell-quoting issues).
* Captures `exit_code`, `stdout`, and `stderr`.

#### 2. `PUT_INLINE` — Inline File Upload (Small Files)
```text
PUT_INLINE <mode> <dest_len> <data_len>\n
<dest_bytes><data_bytes>
```
* Target writes `<data_bytes>` to a temp file in `$(dirname "$dest")`, sets permissions to `<mode>` (octal, e.g. `0644`), and atomically `mv`s it into place on the same filesystem.

#### 3. `PUT_SFTP` — Offloaded File Upload (Large Files)
```text
PUT_SFTP <mode> <staged_rel_path_len> <dest_len>\n
<staged_rel_path_bytes><dest_bytes>
```
* Control stages the file at `<STAGING_ROOT>/<session_id>/<staged_rel_path>`.
* Target runs `sftp -b - -o BatchMode=yes -o ControlPath="$CTRL_SOCK"` to `get` the file into a temp path in `$(dirname "$dest")`, applies `chmod <mode>`, and atomically `mv`s it into place.

#### 4. `GET_INLINE` — Inline File Download (Small Files)
```text
GET_INLINE <src_len>\n
<src_bytes>
```
* Target reads `<src>` and returns its raw bytes in the `DONE` response frame.

#### 5. `GET_SFTP` — Offloaded File Download (Large Files)
```text
GET_SFTP <src_len> <staged_rel_path_len>\n
<src_bytes><staged_rel_path_bytes>
```
* Target runs `sftp -b - -o BatchMode=yes -o ControlPath="$CTRL_SOCK"` to `put <src>` into `<STAGING_ROOT>/<session_id>/<staged_rel_path>`.

#### 6. `BYE` — Clean Session Termination
```text
BYE <status>\n
```
* Sent by Control when `pyinfra` finishes (`0` = success, non-zero = failure).
* Control cleans up `<STAGING_ROOT>/<session_id>` immediately.
* Target closes the `ControlMaster` socket and exits with `<status>`.

---

### 4.3 Responses (Target → Control)

#### 1. `DONE` — Standard Command / Transfer Result
```text
DONE <exit_code> <stdout_len> <stderr_len>\n
<stdout_bytes><stderr_bytes>
```

#### 2. `ERR` — Protocol / Agent Error
```text
ERR <msg_len>\n
<msg_bytes>
```

---

## 5. Control-Side Connector (`@stdio`)

### 5.1 Stream Isolation, Demuxing & Concurrency
* **Protect protocol `stdout`:** On connector initialization, duplicate fd 1 for the protocol stream (`proto_out = os.fdopen(os.dup(1), "wb", buffering=0)`) and keep fd 2 (`real_err`) for log forwarding.
* **Line-buffered `stdout`/`stderr` forwarding:** Replace `sys.stdout` and `sys.stderr` with thread/greenlet-safe line-buffered wrappers guarded by a lock:
  * Complete lines written to `sys.stdout` are flushed to `real_err` as-is (`<line>\n`).
  * Complete lines written to `sys.stderr` are flushed to `real_err` with the prefix (`E: <line>\n`).
  * Partial writes are buffered per stream until `\n` (or flushed on `BYE`), ensuring lines never interleave.
* **Serialize frame I/O:** `pyinfra` uses `gevent` greenlets. Guard every request/response exchange (`write frame` → `flush` → `read DONE/ERR`) with a `gevent.lock.RLock` so concurrent greenlets cannot interleave frames.

### 5.2 Dynamic Transport Selection Policy
Inside the connector's `put_file()` and `get_file()` implementations:

| Condition | Selected Method |
| :--- | :--- |
| `sftp=0` OR `ctrl=0` | `PUT_INLINE` / `GET_INLINE` |
| File size `<= SFTP_THRESHOLD` (default: **64 KiB**) | `PUT_INLINE` / `GET_INLINE` |
| File size `> SFTP_THRESHOLD` AND `sftp=1` AND `ctrl=1` | `PUT_SFTP` / `GET_SFTP` |
| `PUT_SFTP` fails with non-zero exit | Optional automatic fallback to `PUT_INLINE` (for resilience) |

*Note:* Rendered templates (`StringIO` / `BytesIO`) are typically under 64 KiB and stay inline in memory without touching disk on the control host.

---

## 6. Target-Side Considerations

### 6.1 POSIX `sh` Connection Setup & `stderr` Demuxing (`pull-agent.sh`)
```sh
export LC_ALL=C

CTRL_SOCK="$(mktemp -u /tmp/pyinfra-ctrl.XXXXXX)"
cleanup() {
    ssh -S "$CTRL_SOCK" -O exit "$CONTROL_HOST" 2>/dev/null || true
    rm -f "$CTRL_SOCK" "$TMP_FILES"
}
trap cleanup EXIT

# Establish master connection in background with keepalives
ssh -fNM -S "$CTRL_SOCK" -i "$SSH_KEY" \
    -o BatchMode=yes \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    "$CONTROL_HOST"

demux_stderr() {
    while IFS= read -r line; do
        case "$line" in
            "E: "*) printf '%s\n' "${line#E: }" >&2 ;;
            *)      printf '%s\n' "$line" ;;
        esac
    done
}

# Run the protocol loop on a multiplexed exec channel, demuxing SSH stderr
demux_stderr < "$ERR_FIFO" &
ssh -S "$CTRL_SOCK" -o BatchMode=yes "$CONTROL_HOST" pull \
    < "$RESP_FIFO" > "$CMD_FIFO" 2> "$ERR_FIFO"
```

### 6.2 Minimal Target Fallback (No `ControlMaster` / Dropbear)
When running on OpenWrt or minimal systems without `ControlMaster` or `sftp`, the agent runs a single plain `ssh` invocation advertising `sftp=0,ctrl=0`:
```sh
ssh -i "$SSH_KEY" "$CONTROL_HOST" pull
```
All file transfers automatically fall back to `PUT_INLINE` / `GET_INLINE`.

### 6.3 Exact Byte Reading in POSIX `sh`
Standard `read` in POSIX `sh` strips trailing newlines and struggles with NUL bytes. For binary-safe framing in pure shell/POSIX utilities:
* Prefer `head -c "$len"` (supported by GNU, BusyBox, and BSD) to read exact payload lengths from the input stream.
* When `head -c` is unavailable, use chunked `dd` (`dd bs=4096 count=$((len / 4096))` followed by `dd bs=1 count=$((len % 4096))`) to avoid the syscall overhead of `dd bs=1` on large payloads.
* Always flush writes immediately (`printf` writes directly without stdio block buffering).
* Avoid command substitutions (`$(...)`) for binary data, as POSIX `sh` strips trailing newlines and cannot store NUL bytes in shell variables; write payloads straight to temp files instead.

### 6.4 Windows / PowerShell Target (`pull-agent.ps1`)
For Windows targets (which include OpenSSH `ssh.exe` but **do not** support OpenSSH `ControlMaster` multiplexing):

* **Capabilities (`HELLO`):** Advertise `ctrl=0,sftp=0` (all transfers use `PUT_INLINE` / `GET_INLINE` over the single `ssh.exe` pipe).
* **Binary-Safe Stream I/O:** Spawn `ssh.exe` via `System.Diagnostics.Process` with `RedirectStandardInput`, `RedirectStandardOutput`, and `RedirectStandardError` set to `$true` (`UseShellExecute = $false`):
  * Read/write protocol frames as raw `byte[]` directly on `StandardOutput.BaseStream` and `StandardInput.BaseStream` (calling `.Flush()` after every frame) so PowerShell's text pipeline never mangles binary payloads or newlines.
  * Read `EXEC` / `PUT_INLINE` / `GET_INLINE` headers by reading bytes up to `0x0A` (`\n`), then read exact payload lengths into `byte[]` buffers.
* **Async `stderr` Demuxing:** Attach an `ErrorDataReceived` handler (`BeginErrorReadLine()`) on the `ssh.exe` process:
  * Lines starting with `E: ` have the prefix stripped and are written to `[Console]::Error.WriteLine(...)`.
  * All other lines are written to `[Console]::Out.WriteLine(...)`.
* **Command Execution (`EXEC`):** Write `<cmd_bytes>` to a temporary `.ps1` file and invoke `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $tmpCmd`, capturing `ExitCode`, `stdout`, and `stderr` bytes.
* **Atomic `PUT_INLINE`:** Write `<data_bytes>` via `[System.IO.File]::WriteAllBytes($tmpPath, $dataBytes)` in `Split-Path -Parent $dest`, then `Move-Item -Force $tmpPath $dest`.

---

## 7. Security & Operational Properties

| Property | Mitigation / Design |
| :--- | :--- |
| **Host spoofing** | Bound per-key in `authorized_keys` via hardcoded hostname argument in `command="..."`. |
| **SFTP path traversal** | `sftp-server -d <STAGING_ROOT>` isolates each host to its own directory; control host deletes `<session_id>` subdir on exit. |
| **Secrets exposure** | Only rendered config values for the *connecting* host cross the wire. Inline payloads never hit disk on the control host. |
| **Stale staging files** | Control-side `finally` block removes `<STAGING_ROOT>/<session_id>`; periodic cron/tmpfiles cleanup handles abruptly dropped connections. |
| **Logging & auditing** | Control host demuxes `pyinfra` `stdout`/`stderr` over SSH `stderr` back to `pull-agent` for real-time visibility. |
| **Buffering deadlocks** | Python connector duplicates fd 1 for binary protocol I/O, forwards `stdout`/`stderr` line-by-line to fd 2, and flushes after every frame write. |
| **Concurrent runs** | Control-side `ssh-dispatch.sh` acquires a non-blocking `flock -n` per host (`/var/lock/pyinfra-pull-<host>.lock`) to prevent overlapping runs. |
