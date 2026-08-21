"""Small Unix subprocess helper with concurrent, bounded pipe draining."""

from __future__ import annotations

import os
import selectors
import signal
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any


@dataclass(frozen=True)
class BoundedResult:
    returncode: int
    stdout: bytes
    stderr: bytes
    timed_out: bool
    output_limit_exceeded: bool


def run_bounded(
    command: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    timeout_seconds: float,
    stdout_limit: int,
    stderr_limit: int,
) -> BoundedResult:
    """Run without a shell, draining both pipes and killing on time/size limits."""
    process = subprocess.Popen(
        command,
        cwd=cwd,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE if stdout_limit else subprocess.DEVNULL,
        stderr=subprocess.PIPE if stderr_limit else subprocess.DEVNULL,
        start_new_session=True,
    )
    selector = selectors.DefaultSelector()
    buffers = {"stdout": bytearray(), "stderr": bytearray()}
    limits = {"stdout": stdout_limit, "stderr": stderr_limit}
    for name, stream in (("stdout", process.stdout), ("stderr", process.stderr)):
        if stream is not None:
            os.set_blocking(stream.fileno(), False)
            selector.register(stream, selectors.EVENT_READ, name)
    deadline = time.monotonic() + timeout_seconds
    timed_out = False
    exceeded = False

    def terminate_group() -> None:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass

    while selector.get_map():
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            timed_out = True
            terminate_group()
            remaining = 0.1
        events = selector.select(min(max(remaining, 0.0), 0.1))
        if not events and process.poll() is not None:
            events = [(key, selectors.EVENT_READ) for key in list(selector.get_map().values())]
        for key, _ in events:
            try:
                chunk = os.read(key.fd, 1 << 16)
            except BlockingIOError:
                continue
            if not chunk:
                selector.unregister(key.fileobj)
                key.fileobj.close()
                continue
            name = key.data
            buffer = buffers[name]
            if len(buffer) + len(chunk) > limits[name]:
                exceeded = True
                terminate_group()
                allowed = max(0, limits[name] - len(buffer))
                buffer.extend(chunk[:allowed])
            else:
                buffer.extend(chunk)
    try:
        returncode = process.wait(timeout=1.0)
    except subprocess.TimeoutExpired:
        terminate_group()
        returncode = process.wait()
    return BoundedResult(returncode, bytes(buffers["stdout"]), bytes(buffers["stderr"]), timed_out, exceeded)
