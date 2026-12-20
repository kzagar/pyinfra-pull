from __future__ import annotations

import io
import os
import shutil
import sys
import threading
import uuid
from typing import Any, BinaryIO

from pyinfra.api.command import StringCommand
from pyinfra.connectors.base import BaseConnector
from pyinfra.connectors.util import CommandOutput, OutputLine

try:
    from gevent.lock import RLock as FrameLock
except ImportError:  # pragma: no cover
    FrameLock = threading.RLock  # type: ignore[misc,assignment]


SFTP_THRESHOLD = 64 * 1024  # 64 KiB
DEFAULT_STAGING_ROOT = "/var/lib/pyinfra-pull/staging"


class StdioProtocolError(RuntimeError):
    """Raised when the @stdio wire protocol encounters an error or EOF."""


class _LineDemuxWriter(io.TextIOBase):
    """Line-buffered writer that forwards complete lines to a target binary stream.

    Lines from stderr are prefixed with ``E: `` so the target-side pull-agent
    can demultiplex pyinfra's stdout and stderr back into its own streams.
    """

    def __init__(self, target: BinaryIO, prefix: bytes, lock: Any) -> None:
        self._target = target
        self._prefix = prefix
        self._lock = lock
        self._buf = bytearray()

    @property
    def encoding(self) -> str:
        return "utf-8"

    def writable(self) -> bool:
        return True

    def write(self, s: str) -> int:
        if not s:
            return 0
        data = s.encode("utf-8", errors="replace")
        with self._lock:
            self._buf.extend(data)
            self._flush_complete_lines()
        return len(s)

    def _flush_complete_lines(self) -> None:
        while True:
            idx = self._buf.find(b"\n")
            if idx == -1:
                break
            line = bytes(self._buf[: idx + 1])
            del self._buf[: idx + 1]
            self._target.write(self._prefix + line)
            self._target.flush()

    def flush(self) -> None:
        with self._lock:
            self._flush_complete_lines()
            if self._buf:
                self._target.write(self._prefix + bytes(self._buf) + b"\n")
                self._buf.clear()
                self._target.flush()


def _read_exact(stream: BinaryIO, n: int) -> bytes:
    """Read exactly ``n`` bytes from ``stream``, raising on premature EOF."""
    if n == 0:
        return b""
    chunks: list[bytes] = []
    remaining = n
    while remaining > 0:
        chunk = stream.read(remaining)
        if not chunk:
            raise StdioProtocolError(
                f"Unexpected EOF while reading {n} bytes ({remaining} remaining)"
            )
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def _read_header_line(stream: BinaryIO) -> str:
    """Read a single ``\\n``-terminated ASCII header line from ``stream``."""
    raw = stream.readline()
    if not raw:
        raise StdioProtocolError("Unexpected EOF while reading protocol header")
    if not raw.endswith(b"\n"):
        raise StdioProtocolError(f"Unterminated protocol header: {raw!r}")
    return raw[:-1].decode("ascii")


class StdioConnector(BaseConnector):
    """Reverse-pull @stdio connector for pyinfra with optional SFTP offload."""

    handles_execution = True

    def __init__(
        self,
        state: Any,
        host: Any,
        proto_in: BinaryIO | None = None,
        proto_out: BinaryIO | None = None,
        demux_err: BinaryIO | None = None,
        staging_root: str | None = None,
        sftp_threshold: int = SFTP_THRESHOLD,
    ) -> None:
        super().__init__(state, host)
        self._lock = FrameLock()
        self._demux_lock = FrameLock()
        self._sftp_threshold = sftp_threshold
        self._staging_root = staging_root or os.environ.get(
            "PYINFRA_PULL_STAGING_ROOT", DEFAULT_STAGING_ROOT
        )

        if proto_in is not None and proto_out is not None:
            self._in = proto_in
            self._out = proto_out
            self._demux_target = demux_err
        else:  # pragma: no cover
            # Duplicate fd 1 for binary protocol frames and redirect fd 1 -> fd 2
            proto_fd = os.dup(1)
            os.dup2(2, 1)
            self._in = os.fdopen(os.dup(0), "rb", buffering=0)
            self._out = os.fdopen(proto_fd, "wb", buffering=0)
            self._demux_target = os.fdopen(os.dup(2), "wb", buffering=0)

        self._orig_stdout = sys.stdout
        self._orig_stderr = sys.stderr
        if self._demux_target is not None:
            self._stdout_demux = _LineDemuxWriter(
                self._demux_target, b"", self._demux_lock
            )
            self._stderr_demux = _LineDemuxWriter(
                self._demux_target, b"E: ", self._demux_lock
            )
        else:
            self._stdout_demux = None
            self._stderr_demux = None

        self.session_id: str = ""
        self.capabilities: dict[str, bool] = {
            "sftp": False,
            "ctrl": False,
            "b64": False,
        }
        self._session_staging_dir: str | None = None
        self._connected = False

    @staticmethod
    def make_names_data(name: str | None = None) -> list[tuple[str, dict[str, Any], list[str]]]:
        if not name:
            raise ValueError("@stdio connector requires a target hostname (e.g. @stdio/web01)")
        return [(name, {}, [])]

    def _install_demux(self) -> None:
        if self._stdout_demux is not None and self._stderr_demux is not None:
            sys.stdout = self._stdout_demux  # type: ignore[assignment]
            sys.stderr = self._stderr_demux  # type: ignore[assignment]

    def _restore_demux(self) -> None:
        if self._stdout_demux is not None:
            self._stdout_demux.flush()
        if self._stderr_demux is not None:
            self._stderr_demux.flush()
        sys.stdout = self._orig_stdout
        sys.stderr = self._orig_stderr

    def connect(self) -> None:
        self._install_demux()
        with self._lock:
            line = _read_header_line(self._in)
            parts = line.split(" ")
            if len(parts) < 2 or parts[0] != "HELLO":
                raise StdioProtocolError(f"Expected HELLO frame, got: {line!r}")

            version = parts[1]
            if version != "1":
                raise StdioProtocolError(f"Unsupported protocol version: {version!r}")

            if len(parts) >= 3 and parts[2]:
                for item in parts[2].split(","):
                    if "=" in item:
                        k, v = item.split("=", 1)
                        self.capabilities[k] = v == "1"

            self.session_id = uuid.uuid4().hex[:12]
            if self.capabilities.get("sftp") and self.capabilities.get("ctrl"):
                host_name = getattr(self.host, "name", "unknown")
                self._session_staging_dir = os.path.join(
                    self._staging_root, host_name, self.session_id
                )
                os.makedirs(self._session_staging_dir, exist_ok=True)

            self._out.write(f"OK {self.session_id}\n".encode("ascii"))
            self._out.flush()
            self._connected = True

    def disconnect(self) -> None:
        try:
            if self._connected:
                with self._lock:
                    status = 1 if getattr(self.state, "failed_hosts", None) else 0
                    try:
                        self._out.write(f"BYE {status}\n".encode("ascii"))
                        self._out.flush()
                    except OSError:
                        pass
                self._connected = False
        finally:
            if self._session_staging_dir and os.path.exists(self._session_staging_dir):
                shutil.rmtree(self._session_staging_dir, ignore_errors=True)
            self._restore_demux()

    def _send_and_recv(
        self, header: str, payload: bytes = b""
    ) -> tuple[int, bytes, bytes]:
        with self._lock:
            self._out.write(header.encode("ascii") + payload)
            self._out.flush()

            resp_header = _read_header_line(self._in)
            parts = resp_header.split(" ")
            if parts[0] == "ERR" and len(parts) == 2:
                msg_len = int(parts[1])
                msg = _read_exact(self._in, msg_len).decode("utf-8", errors="replace")
                raise StdioProtocolError(f"Target agent error: {msg}")
            if parts[0] != "DONE" or len(parts) != 4:
                raise StdioProtocolError(f"Unexpected response header: {resp_header!r}")

            exit_code = int(parts[1])
            stdout_len = int(parts[2])
            stderr_len = int(parts[3])
            stdout_bytes = _read_exact(self._in, stdout_len)
            stderr_bytes = _read_exact(self._in, stderr_len)
            return exit_code, stdout_bytes, stderr_bytes

    def run_shell_command(
        self,
        command: StringCommand | str,
        print_output: bool = False,
        print_input: bool = False,
        **arguments: Any,
    ) -> tuple[bool, CommandOutput]:
        cmd_str = str(command)
        cmd_bytes = cmd_str.encode("utf-8")
        exit_code, stdout_bytes, stderr_bytes = self._send_and_recv(
            f"EXEC {len(cmd_bytes)}\n", cmd_bytes
        )
        lines: list[OutputLine] = []
        for raw_line in stdout_bytes.decode("utf-8", errors="replace").splitlines():
            lines.append(OutputLine("stdout", raw_line))
        for raw_line in stderr_bytes.decode("utf-8", errors="replace").splitlines():
            lines.append(OutputLine("stderr", raw_line))
        return exit_code == 0, CommandOutput(lines)

    def _can_use_sftp(self, size: int) -> bool:
        return (
            size > self._sftp_threshold
            and self.capabilities.get("sftp", False)
            and self.capabilities.get("ctrl", False)
            and self._session_staging_dir is not None
        )

    def put_file(
        self,
        filename_or_io: str | io.IOBase,
        remote_filename: str,
        remote_temp_filename: str | None = None,
        print_output: bool = False,
        print_input: bool = False,
        **arguments: Any,
    ) -> bool:
        if isinstance(filename_or_io, str):
            with open(filename_or_io, "rb") as f:
                data = f.read()
        else:
            pos = filename_or_io.tell() if filename_or_io.seekable() else None
            raw = filename_or_io.read()
            data = raw.encode("utf-8") if isinstance(raw, str) else raw
            if pos is not None:
                filename_or_io.seek(pos)

        mode = arguments.get("mode") or "0644"
        dest_bytes = remote_filename.encode("utf-8")

        if self._can_use_sftp(len(data)):
            assert self._session_staging_dir is not None
            staged_name = uuid.uuid4().hex
            staged_path = os.path.join(self._session_staging_dir, staged_name)
            staged_rel = f"{self.session_id}/{staged_name}".encode("utf-8")
            with open(staged_path, "wb") as f:
                f.write(data)
            try:
                exit_code, _, _ = self._send_and_recv(
                    f"PUT_SFTP {mode} {len(staged_rel)} {len(dest_bytes)}\n",
                    staged_rel + dest_bytes,
                )
                if exit_code == 0:
                    return True
            finally:
                if os.path.exists(staged_path):
                    os.remove(staged_path)

        exit_code, _, _ = self._send_and_recv(
            f"PUT_INLINE {mode} {len(dest_bytes)} {len(data)}\n",
            dest_bytes + data,
        )
        return exit_code == 0

    def get_file(
        self,
        remote_filename: str,
        filename_or_io: str | io.IOBase,
        remote_temp_filename: str | None = None,
        print_output: bool = False,
        print_input: bool = False,
        **arguments: Any,
    ) -> bool:
        src_bytes = remote_filename.encode("utf-8")

        if (
            self.capabilities.get("sftp", False)
            and self.capabilities.get("ctrl", False)
            and self._session_staging_dir is not None
        ):
            staged_name = uuid.uuid4().hex
            staged_path = os.path.join(self._session_staging_dir, staged_name)
            staged_rel = f"{self.session_id}/{staged_name}".encode("utf-8")
            try:
                exit_code, _, _ = self._send_and_recv(
                    f"GET_SFTP {len(src_bytes)} {len(staged_rel)}\n",
                    src_bytes + staged_rel,
                )
                if exit_code == 0 and os.path.exists(staged_path):
                    with open(staged_path, "rb") as f:
                        data = f.read()
                    self._write_local_target(filename_or_io, data)
                    return True
            finally:
                if os.path.exists(staged_path):
                    os.remove(staged_path)

        exit_code, stdout_bytes, _ = self._send_and_recv(
            f"GET_INLINE {len(src_bytes)}\n", src_bytes
        )
        if exit_code != 0:
            return False
        self._write_local_target(filename_or_io, stdout_bytes)
        return True

    @staticmethod
    def _write_local_target(filename_or_io: str | io.IOBase, data: bytes) -> None:
        if isinstance(filename_or_io, str):
            with open(filename_or_io, "wb") as f:
                f.write(data)
        elif isinstance(filename_or_io, io.TextIOBase):
            filename_or_io.write(data.decode("utf-8", errors="replace"))
        else:
            filename_or_io.write(data)
