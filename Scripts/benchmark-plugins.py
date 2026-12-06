#!/usr/bin/env python3
"""Report cold-start, ping, RSS, and thread counts for standalone Protocol v1 plugins."""

from __future__ import annotations

import argparse
import json
import os
import queue
import socket
import statistics
import struct
import subprocess
import tempfile
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parent.parent
PLUGINS = ROOT / "Plugins"
PROTOCOL_VERSION = 1
HEADER_STRUCT = struct.Struct("<IHBBQ")
FRAME_CALL = 1
FRAME_REPLY_OK = 2
FRAME_REPLY_UNHANDLED = 3
FRAME_REPLY_ERROR = 4
METHOD_PLUGIN_MOUNT = 1
METHOD_PING = 2
MAX_FRAME_BYTES = 10 * 1024 * 1024
ENV_ALLOWLIST = (
    "HOME",
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "LOGNAME",
    "PATH",
    "SHELL",
    "TERM",
    "TMPDIR",
    "USER",
    "__CF_USER_TEXT_ENCODING",
)


@dataclass(frozen=True)
class Target:
    label: str
    binary: Path


def arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--plugin",
        action="append",
        default=[],
        help="plugin id (repeatable)",
    )
    parser.add_argument("--samples", type=int, default=3, help="cold launches per target")
    parser.add_argument("--timeout", type=float, default=5.0, help="reply deadline in seconds")
    parser.add_argument("--settle-ms", type=int, default=25, help="delay before memory sampling")
    parser.add_argument("--build", action="store_true", help="build selected targets first")
    parser.add_argument("--json", action="store_true", help="emit machine-readable JSON")
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("--samples must be positive")
    return args


def discover_targets(selected: list[str]) -> list[Target]:
    discovered: dict[str, Path] = {}
    for manifest_path in sorted(PLUGINS.glob("*/manifest.json")):
        manifest = json.loads(manifest_path.read_text())
        plugin_id = manifest["id"]
        binary = manifest.get("binary")
        if binary:
            discovered[plugin_id] = manifest_path.parent / binary

    if not selected:
        return [Target(label=pid, binary=path) for pid, path in sorted(discovered.items())]

    targets = []
    seen: set[str] = set()
    unknown: list[str] = []
    for raw in selected:
        if raw in discovered:
            if raw not in seen:
                seen.add(raw)
                targets.append(Target(label=raw, binary=discovered[raw]))
        else:
            unknown.append(raw)
    if unknown:
        raise SystemExit(f"unknown plugin(s): {', '.join(sorted(unknown))}")
    return targets


def encode_call_frame(request_id: int, method_tag: int, params: bytes) -> bytes:
    # CallPayload: deadline_ms=None (0x00), trace=None (0x00), params=[u32 len][bytes]
    body = b"\x00\x00" + struct.pack("<I", len(params)) + params
    header = HEADER_STRUCT.pack(len(body), 0, FRAME_CALL, method_tag, request_id)
    return header + body


def encode_mount_params(protocol_version: int = PROTOCOL_VERSION, log_level: int = 2) -> bytes:
    # PluginMountParams: protocol_version(u32 LE), log_level(u8; 2=warn),
    # config=None(0x00), snapshot=None(0x00), host_context=None(0x00)
    return struct.pack("<IBBBB", protocol_version, log_level, 0, 0, 0)


def recv_exact(sock: socket.socket, count: int) -> bytes | None:
    chunks = bytearray()
    while len(chunks) < count:
        chunk = sock.recv(count - len(chunks))
        if not chunk:
            return None
        chunks.extend(chunk)
    return bytes(chunks)


def plugin_environment(target: Target, data_dir: Path, sock_path: str) -> dict[str, str]:
    env = {key: os.environ[key] for key in ENV_ALLOWLIST if key in os.environ}
    env.update(
        {
            "FLASH_PLUGIN_SOCK": sock_path,
            "FLASH_PLUGIN_ID": target.label,
            "FLASH_PLUGIN_VERSION": "benchmark",
            "FLASH_PLUGIN_DATA_DIR": str(data_dir),
        }
    )
    return env


class Child:
    def __init__(self, target: Target, data_dir: Path, timeout: float):
        self.frames: queue.Queue[tuple[int, int, int, bytes]] = queue.Queue()
        self._closed = False
        sock_path = f"/tmp/flp-bench-{os.getpid()}-{time.monotonic_ns()}.sock"
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(sock_path)
        os.chmod(sock_path, 0o600)
        listener.listen(1)
        listener.settimeout(timeout)
        try:
            self.process = subprocess.Popen(
                [str(target.binary)],
                cwd=target.binary.parent,
                env=plugin_environment(target, data_dir, sock_path),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            self.sock, _ = listener.accept()
        finally:
            listener.close()
            try:
                os.unlink(sock_path)
            except OSError:
                pass
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self) -> None:
        while True:
            try:
                header = recv_exact(self.sock, HEADER_STRUCT.size)
                if header is None:
                    return
                length, flags, kind, method_tag, call_id = HEADER_STRUCT.unpack(header)
                if flags != 0 or length > MAX_FRAME_BYTES:
                    return
                payload = b"" if length == 0 else recv_exact(self.sock, length)
                if payload is None:
                    return
            except OSError:
                return
            self.frames.put((kind, method_tag, call_id, payload))

    def call(self, request_id: int, method_tag: int, params: bytes, timeout: float) -> float:
        started = time.perf_counter_ns()
        self.sock.sendall(encode_call_frame(request_id, method_tag, params))
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"method tag {method_tag} timed out")
            try:
                kind, _, call_id, payload = self.frames.get(timeout=remaining)
            except queue.Empty as error:
                raise TimeoutError(f"method tag {method_tag} timed out") from error
            if call_id != request_id:
                continue
            if kind == FRAME_REPLY_OK:
                if not payload or payload[0] != 1:
                    raise RuntimeError(f"method tag {method_tag} returned ok=false: {payload!r}")
                return (time.perf_counter_ns() - started) / 1_000_000
            if kind == FRAME_REPLY_ERROR:
                msg_len = struct.unpack_from("<I", payload, 0)[0] if len(payload) >= 4 else 0
                msg = payload[4 : 4 + msg_len].decode("utf-8", errors="replace")
                raise RuntimeError(f"method tag {method_tag} failed: {msg}")
            if kind == FRAME_REPLY_UNHANDLED:
                raise RuntimeError(f"method tag {method_tag} returned unhandled")

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        try:
            self.sock.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        try:
            self.process.wait(timeout=1.5)
        except subprocess.TimeoutExpired:
            self.process.terminate()
            try:
                self.process.wait(timeout=0.5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        finally:
            try:
                self.sock.close()
            except OSError:
                pass


def process_footprint(pid: int) -> tuple[int, int | None]:
    completed = subprocess.run(
        ["/bin/ps", "-o", "rss=", "-o", "thcount=", "-p", str(pid)],
        check=False,
        capture_output=True,
        text=True,
    )
    fields = completed.stdout.split()
    if completed.returncode == 0 and fields:
        return int(fields[0]), int(fields[1]) if len(fields) > 1 else None
    completed = subprocess.run(
        ["/bin/ps", "-o", "rss=", "-p", str(pid)],
        check=True,
        capture_output=True,
        text=True,
    )
    threads = subprocess.run(
        ["/bin/ps", "-M", "-p", str(pid), "-o", "pid="],
        check=False,
        capture_output=True,
        text=True,
    )
    thread_count = len(threads.stdout.splitlines()) if threads.returncode == 0 else None
    return int(completed.stdout.strip()), thread_count


def percentile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    index = min(len(ordered) - 1, max(0, round((len(ordered) - 1) * fraction)))
    return ordered[index]


def summarize(samples: list[dict[str, Any]]) -> dict[str, Any]:
    startup = [sample["startup_ms"] for sample in samples]
    ping = [sample["ping_ms"] for sample in samples]
    rss = [sample["rss_kib"] for sample in samples]
    threads = [sample["threads"] for sample in samples if sample["threads"] is not None]
    return {
        "samples": len(samples),
        "startup_ms": {"p50": statistics.median(startup), "p95": percentile(startup, 0.95)},
        "ping_ms": {"p50": statistics.median(ping), "p95": percentile(ping, 0.95)},
        "rss_kib": {"p50": statistics.median(rss), "max": max(rss)},
        "threads_p50": statistics.median(threads) if threads else None,
    }


def measure(target: Target, args: argparse.Namespace) -> dict[str, Any]:
    if not os.access(target.binary, os.X_OK):
        raise SystemExit(f"missing executable {target.binary}; rerun with --build")
    samples: list[dict[str, Any]] = []
    mount_params = encode_mount_params()
    with tempfile.TemporaryDirectory(prefix=f"flash-bench-{target.label}-") as temporary:
        for sample_number in range(args.samples):
            data_dir = Path(temporary) / str(sample_number)
            data_dir.mkdir()
            started = time.perf_counter_ns()
            child = Child(target, data_dir, args.timeout)
            try:
                child.call(1, METHOD_PLUGIN_MOUNT, mount_params, args.timeout)
                startup_ms = (time.perf_counter_ns() - started) / 1_000_000
                time.sleep(args.settle_ms / 1000)
                ping_ms = child.call(2, METHOD_PING, b"", args.timeout)
                rss_kib, threads = process_footprint(child.process.pid)
                samples.append(
                    {
                        "startup_ms": startup_ms,
                        "ping_ms": ping_ms,
                        "rss_kib": rss_kib,
                        "threads": threads,
                    }
                )
            finally:
                child.close()
    return {
        "id": target.label,
        "summary": summarize(samples),
        "raw": samples,
    }


def print_table(results: list[dict[str, Any]]) -> None:
    print("target\tstart p50/p95 ms\tping p50/p95 ms\tRSS p50 KiB\tthreads")
    for result in results:
        summary = result["summary"]
        threads = summary["threads_p50"]
        print(
            f"{result['id']}\t"
            f"{summary['startup_ms']['p50']:.2f}/{summary['startup_ms']['p95']:.2f}\t"
            f"{summary['ping_ms']['p50']:.2f}/{summary['ping_ms']['p95']:.2f}\t"
            f"{summary['rss_kib']['p50']:.0f}\t"
            f"{threads if threads is not None else '-'}"
        )
    total_rss = sum(result["summary"]["rss_kib"]["p50"] for result in results)
    print(f"total\t-\t-\t{total_rss:.0f}\t-")


def main() -> None:
    args = arguments()
    targets = discover_targets(args.plugin)
    if args.build:
        build_args = [target.label for target in targets]
        subprocess.run(
            [str(ROOT / "Scripts/build-plugins.sh"), "dev", *build_args],
            cwd=ROOT,
            check=True,
        )
    results = [measure(target, args) for target in targets]
    report = {
        "schema_version": 1,
        "protocol_version": PROTOCOL_VERSION,
        "generated_at_unix": int(time.time()),
        "results": results,
    }
    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print_table(results)


if __name__ == "__main__":
    main()
