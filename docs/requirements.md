# Requirements: `pyinfra-pull` (`@stdio` Reverse-Pull Connector)

This document defines the functional, non-functional, and security requirements for `pyinfra-pull`, a reverse-RPC pull-mode connector (`@stdio`) and target-side agent suite for `pyinfra`.

---

## 1. System Architecture & Reverse-Pull Model

<!-- @REQ-vukuh@ -->
### Reverse-Pull SSH Connection Model <a id="REQ-vukuh"></a>
- **ID**: REQ-vukuh

The system SHALL establish all SSH connections outbound from the target host to the control host, requiring no inbound network ports or `sshd` daemon on the target host, while executing target-side operations with `root` (or Administrator) privileges.

**Rationale**: Targets behind NAT, firewalls, or running minimal firmware cannot accept inbound SSH connections; outbound connections eliminate inbound attack surface and `sudo` wrapping overhead.

**Acceptance**:
  - **Given** a target host with no listening `sshd` service and an outbound-only firewall policy
  - **When** the target-side agent initiates an SSH connection to the control host
  - **Then** the control host executes `pyinfra` against the target over the established SSH `stdio` pipes with target-side `root` privileges.

<!-- @REQ-pojon@ (FROM: @REQ-vukuh@) -->
### Minimal Target Dependencies <a id="REQ-pojon"></a>
- **ID**: REQ-pojon
- **From**: REQ-vukuh

The target-side agent SHALL NOT require Python, `pyinfra`, `paramiko`, or `gevent` on the target host, depending only on a POSIX `sh` shell and an SSH client (with optional `sftp` and `base64` on POSIX targets, or PowerShell and OpenSSH `ssh.exe` on Windows targets).

**Rationale**: Embedded routers, minimal containers, and Windows hosts cannot easily host a full Python `pyinfra` runtime.

**Acceptance**:
  - **Given** a POSIX target host with only `/bin/sh` and an SSH client installed (no Python)
  - **When** `pull-agent.sh` runs against the control host
  - **Then** the deployment session completes without error.

<!-- @REQ-lujum@ (FROM: @REQ-vukuh@) -->
### Stream Isolation & Channel Separation <a id="REQ-lujum"></a>
- **ID**: REQ-lujum
- **From**: REQ-vukuh

The control-side connector and target-side agent SHALL strictly separate protocol framing from diagnostic logs: `stdout` (Control to Target) SHALL carry only protocol frames, `stdin` (Target to Control) SHALL carry only protocol responses, and `stderr` (Control to Target) SHALL carry `pyinfra` `stdout` and `stderr` interleaved line-by-line with `stderr` lines prefixed by `E: `.

**Rationale**: Mixing human-readable `pyinfra` logs into the binary protocol stream would corrupt frame parsing.

**Acceptance**:
  - **Given** an active `@stdio` session where `pyinfra` writes to both `sys.stdout` and `sys.stderr`
  - **When** the target agent receives data over SSH
  - **Then** protocol frames on `stdout` remain uncorrupted, `stderr` lines prefixed with `E: ` are demuxed to the agent's `stderr`, and unprefixed lines are demuxed to the agent's `stdout`.

---

## 2. Control-Host Dispatch & Security

<!-- @REQ-kobuz@ -->
### Forced-Command Identity Binding <a id="REQ-kobuz"></a>
- **ID**: REQ-kobuz

The control host's `authorized_keys` configuration SHALL bind each target SSH key to a hardcoded logical hostname via `command="/usr/local/sbin/ssh-dispatch.sh <host>"` with port, X11, and agent forwarding disabled.

**Rationale**: Hardcoding the hostname on the control side prevents a compromised target from spoofing another host's identity.

**Acceptance**:
  - **Given** a target host authenticating with the SSH key bound to `web01`
  - **When** the target connects to the control host
  - **Then** `ssh-dispatch.sh` receives `web01` as `$1` regardless of any client-supplied arguments.

<!-- @REQ-nilig@ (FROM: @REQ-kobuz@) -->
### Forced-Command Routing <a id="REQ-nilig"></a>
- **ID**: REQ-nilig
- **From**: REQ-kobuz

`ssh-dispatch.sh` SHALL inspect `SSH_ORIGINAL_COMMAND` and route `"pull"` or empty commands to `pyinfra "@stdio/$HOST" deploy.py`, route `"sftp"`, `"internal-sftp"`, or `*/sftp-server*` to a restricted `sftp-server -d "$STAGING_ROOT" -u 0077`, and reject all other commands with a non-zero exit code.

**Rationale**: Restricting the forced command prevents arbitrary shell execution on the control host while permitting both the `@stdio` protocol channel and scoped SFTP staging.

**Acceptance**:
  - **Given** a target SSH key bound to `ssh-dispatch.sh web01`
  - **When** the target requests `SSH_ORIGINAL_COMMAND="uname -a"`
  - **Then** `ssh-dispatch.sh` prints `"Denied command: uname -a"` to `stderr` and exits with status `1`.

<!-- @REQ-nuziv@ (FROM: @REQ-nilig@) -->
### Single-Run Locking <a id="REQ-nuziv"></a>
- **ID**: REQ-nuziv
- **From**: REQ-nilig

`ssh-dispatch.sh` SHALL acquire a non-blocking per-host exclusive lock via `flock -n` before invoking `pyinfra` so overlapping pull runs for the same host are prevented.

**Rationale**: Concurrent `pyinfra` runs against the same target host can cause race conditions and corrupt state.

**Acceptance**:
  - **Given** an active `pyinfra "@stdio/web01"` session holding the per-host lock
  - **When** a second `pull` connection arrives for `web01`
  - **Then** `flock -n` fails immediately and the second run exits without starting `pyinfra`.

<!-- @REQ-musur@ -->
### No Persistent Secrets on Target <a id="REQ-musur"></a>
- **ID**: REQ-musur

The system SHALL transmit only rendered configuration values for the connecting host over the wire, SHALL keep inline payloads in memory on the control host without writing them to disk, and SHALL remove the per-session SFTP staging directory `<STAGING_ROOT>/<session_id>` upon session termination.

**Rationale**: Minimizes secret exposure on both the target host and the control host's staging filesystem.

**Acceptance**:
  - **Given** a deployment with host-specific secrets and a staged SFTP file in `<STAGING_ROOT>/<session_id>`
  - **When** the `@stdio` session completes (or raises an exception)
  - **Then** `<STAGING_ROOT>/<session_id>` is deleted by the control host's cleanup handler.

---

## 3. Wire Protocol

<!-- @REQ-nuzuk@ -->
### Binary-Safe Framing & Handshake <a id="REQ-nuzuk"></a>
- **ID**: REQ-nuzuk

All wire protocol messages SHALL use an ASCII header line terminated by `\n` followed by exact raw byte payloads whose lengths are declared in the header; upon connection, the target SHALL send `HELLO <version> <flags>\n` (advertising `sftp=1|0`, `ctrl=1|0`, and `b64=1|0`) and the control host SHALL respond with `OK <session_id>\n`.

**Rationale**: Length-prefixed binary framing avoids JSON escaping overhead, base64 bloat, and newline/NUL mangling.

**Acceptance**:
  - **Given** a newly connected target agent supporting `sftp` and `ControlMaster`
  - **When** the agent sends `HELLO 1 sftp=1,ctrl=1\n`
  - **Then** the control connector responds with `OK <session_id>\n` and records the target's capabilities.

<!-- @REQ-hihud@ (FROM: @REQ-nuzuk@) -->
### Remote Command Execution (`EXEC`) <a id="REQ-hihud"></a>
- **ID**: REQ-hihud
- **From**: REQ-nuzuk

The control host SHALL send `EXEC <cmd_len>\n<cmd_bytes>` to execute a command; the target agent SHALL write `<cmd_bytes>` to a temporary file, execute it with the target shell (`/bin/sh` on POSIX, `powershell.exe` on Windows), and return `DONE <exit_code> <stdout_len> <stderr_len>\n<stdout_bytes><stderr_bytes>`.

**Rationale**: Writing commands to a temporary file avoids `ARG_MAX` limits and shell-quoting edge cases.

**Acceptance**:
  - **Given** an `EXEC` frame containing a multi-line script with special characters and quotes
  - **When** the target agent processes the frame
  - **Then** it executes the script from a temporary file and returns a `DONE` frame with exact `exit_code`, `stdout`, and `stderr` byte lengths.

<!-- @REQ-tiluj@ (FROM: @REQ-nuzuk@) -->
### Inline File Transfer (`PUT_INLINE` & `GET_INLINE`) <a id="REQ-tiluj"></a>
- **ID**: REQ-tiluj
- **From**: REQ-nuzuk

For inline transfers, the control host SHALL send `PUT_INLINE <mode> <dest_len> <data_len>\n<dest_bytes><data_bytes>` (which the target SHALL write to a temporary file in `$(dirname "$dest")`, `chmod <mode>`, and atomically `mv` into place) or `GET_INLINE <src_len>\n<src_bytes>` (for which the target SHALL return the file's raw bytes in `DONE`).

**Rationale**: Atomic same-filesystem `mv` prevents partial file reads on the target, and inline framing handles small files and rendered templates without disk staging.

**Acceptance**:
  - **Given** a `PUT_INLINE 0644` frame for `/path/to/file`
  - **When** the target agent processes the frame
  - **Then** `/path/to/file` exists with mode `0644` and exact payload bytes, and the agent returns `DONE 0 0 0\n`.

<!-- @REQ-vokup@ (FROM: @REQ-nuzuk@) -->
### SFTP Offloaded File Transfer (`PUT_SFTP` & `GET_SFTP`) <a id="REQ-vokup"></a>
- **ID**: REQ-vokup
- **From**: REQ-nuzuk

For SFTP-offloaded transfers, the control host SHALL stage or retrieve files under `<STAGING_ROOT>/<session_id>/<staged_rel_path>` and send `PUT_SFTP <mode> <staged_rel_path_len> <dest_len>\n<staged_rel_path_bytes><dest_bytes>` or `GET_SFTP <src_len> <staged_rel_path_len>\n<src_bytes><staged_rel_path_bytes>`, which the target SHALL transfer via `sftp -b - -o BatchMode=yes -o ControlPath="$CTRL_SOCK"`.

**Rationale**: Offloading large files to a multiplexed SFTP channel avoids buffering large payloads in shell/protocol pipes.

**Acceptance**:
  - **Given** a file larger than `SFTP_THRESHOLD` and a target advertising `sftp=1,ctrl=1`
  - **When** `put_file()` is invoked on the `@stdio` connector
  - **Then** the connector stages the file, sends `PUT_SFTP`, and the target fetches it over the `ControlMaster` SFTP channel and atomically moves it to the destination.

<!-- @REQ-horih@ (FROM: @REQ-nuzuk@) -->
### Session Termination & Error Reporting (`BYE` & `ERR`) <a id="REQ-horih"></a>
- **ID**: REQ-horih
- **From**: REQ-nuzuk

Upon completion, the control host SHALL send `BYE <status>\n` and clean up `<STAGING_ROOT>/<session_id>`, and the target SHALL close any `ControlMaster` socket and exit with `<status>`; on protocol or agent failure, the target SHALL send `ERR <msg_len>\n<msg_bytes>`.

**Rationale**: Explicit termination ensures clean socket teardown and accurate exit status propagation back to the target scheduler.

**Acceptance**:
  - **Given** a completed `pyinfra` run with exit status `0`
  - **When** the control connector sends `BYE 0\n`
  - **Then** the target agent closes its `ControlMaster` socket and exits with code `0`.

---

## 4. Control-Side Connector (`@stdio`)

<!-- @REQ-nimig@ -->
### Packaging & Entry Point <a id="REQ-nimig"></a>
- **ID**: REQ-nimig

`pyproject.toml` SHALL package `connectors*` and register the `pyinfra.connectors` entry point `stdio = "connectors.stdio:StdioConnector"`.

**Rationale**: Registering the standard `pyinfra.connectors` entry point allows `pyinfra "@stdio/<host>"` to discover and load `StdioConnector` automatically.

**Acceptance**:
  - **Given** `pyinfra-pull` is installed in the Python environment
  - **When** `pyinfra "@stdio/web01" deploy.py` is invoked
  - **Then** `pyinfra` resolves `@stdio` to `connectors.stdio:StdioConnector`.

<!-- @REQ-nikub@ (FROM: @REQ-lujum@) -->
### Greenlet-Safe Frame Serialization & Stream Demuxing <a id="REQ-nikub"></a>
- **ID**: REQ-nikub
- **From**: REQ-lujum

`StdioConnector` SHALL duplicate fd 1 for unbuffered binary protocol output, replace `sys.stdout` and `sys.stderr` with lock-guarded line-buffered wrappers forwarding to fd 2 (prefixing `sys.stderr` lines with `E: `), and serialize every request/response frame exchange with a `gevent.lock.RLock`.

**Rationale**: `pyinfra` uses `gevent` greenlets; without an `RLock` and fd 1 duplication, concurrent greenlets would interleave frames and corrupt the protocol stream.

**Acceptance**:
  - **Given** two `gevent` greenlets concurrently calling `run_shell_command` on `StdioConnector`
  - **When** both greenlets write frames to `proto_out`
  - **Then** the `RLock` serializes each request/response pair so frames never interleave.

<!-- @REQ-tonun@ (FROM: @REQ-vokup@) -->
### Dynamic Transport Selection & SFTP Fallback <a id="REQ-tonun"></a>
- **ID**: REQ-tonun
- **From**: REQ-vokup

`StdioConnector` SHALL select `PUT_INLINE`/`GET_INLINE` when `sftp=0`, `ctrl=0`, or file size `<= SFTP_THRESHOLD` (default 64 KiB), SHALL select `PUT_SFTP`/`GET_SFTP` when file size `> SFTP_THRESHOLD` and `sftp=1` and `ctrl=1`, and SHALL automatically fall back to `PUT_INLINE` if `PUT_SFTP` fails with a non-zero exit code.

**Rationale**: Keeps small files fast and memory-only while offloading large files to SFTP when supported, with automatic resilience if SFTP fails.

**Acceptance**:
  - **Given** a target advertising `sftp=1,ctrl=1` and a 128 KiB file where `PUT_SFTP` returns a non-zero exit code
  - **When** `put_file()` executes
  - **Then** `StdioConnector` automatically retries the transfer using `PUT_INLINE`.

---

## 5. Target-Side Agents

<!-- @REQ-nipom@ (FROM: @REQ-pojon@) -->
### POSIX `sh` Agent (`pull-agent.sh`) <a id="REQ-nipom"></a>
- **ID**: REQ-nipom
- **From**: REQ-pojon

`pull-agent.sh` SHALL establish an OpenSSH `ControlMaster` connection when supported (falling back to a single plain `ssh` invocation advertising `sftp=0,ctrl=0` on Dropbear/minimal targets), demultiplex `stderr` (`E: ` to `stderr`, other lines to `stdout`), and read exact byte payloads using `head -c` or chunked `dd` without storing binary data in shell variables.

**Rationale**: POSIX `sh` variables strip trailing newlines and cannot hold NUL bytes; `head -c` and chunked `dd` preserve arbitrary binary payloads.

**Acceptance**:
  - **Given** a POSIX target without `ControlMaster` support
  - **When** `pull-agent.sh` connects to the control host
  - **Then** it advertises `sftp=0,ctrl=0` over a single `ssh` connection and handles all transfers inline.

<!-- @REQ-zavop@ (FROM: @REQ-pojon@) -->
### Windows PowerShell Agent (`pull-agent.ps1`) <a id="REQ-zavop"></a>
- **ID**: REQ-zavop
- **From**: REQ-pojon

`pull-agent.ps1` SHALL advertise `ctrl=0,sftp=0`, spawn `ssh.exe` with redirected `stdin`/`stdout`/`stderr` streams, perform raw `byte[]` frame I/O on `BaseStream` with `.Flush()` after every frame, demux `stderr` asynchronously via `ErrorDataReceived`, execute `EXEC` payloads via temporary `.ps1` files, and perform atomic `PUT_INLINE` via `WriteAllBytes` + `Move-Item -Force`.

**Rationale**: PowerShell's text pipeline mangles binary payloads and newlines; raw `BaseStream` `byte[]` I/O guarantees binary fidelity on Windows.

**Acceptance**:
  - **Given** a Windows target running `pull-agent.ps1`
  - **When** the control host sends `HELLO` response, `EXEC`, and `PUT_INLINE` frames
  - **Then** `pull-agent.ps1` processes binary payloads without newline/encoding corruption and demuxes `stderr` in real time.
