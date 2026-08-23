#!/usr/bin/env python3
"""Encode a .cif.zst tree one-to-one as standalone archive .zaf.zst files."""

from __future__ import annotations

import argparse
from concurrent.futures import FIRST_COMPLETED, Future, ThreadPoolExecutor, wait
from dataclasses import dataclass
import fcntl
import hashlib
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import time
import uuid


INPUT_SUFFIX = ".cif.zst"
OUTPUT_SUFFIX = ".zaf.zst"
REQUIRED_INSPECT_LINES = {
    "format: ZAF v1",
    "wire_preset: archive",
    "base_preset: archive",
    "omission_manifest: 0x0",
}
CHECKPOINT_FORMAT = "zbcif-standalone-archive-zaf-v1"


@dataclass(frozen=True)
class WorkItem:
    source: Path
    output: Path
    relative_source: str
    relative_output: str
    source_size: int
    source_mtime_ns: int


@dataclass(frozen=True)
class ItemResult:
    item: WorkItem
    status: str
    input_bytes: int = 0
    zaf_bytes: int = 0
    output_bytes: int = 0
    output_sha256: str = ""
    error: str = ""


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input_directory", type=Path)
    parser.add_argument("output_directory", type=Path)
    parser.add_argument(
        "--jobs",
        type=int,
        default=max(1, os.cpu_count() or 1),
        help=(
            "concurrent end-to-end file workers (default: logical CPU count); "
            "explicit values are not CPU-clamped and may overcommit"
        ),
    )
    parser.add_argument("--zstd-level", type=int, default=19, choices=range(1, 20))
    parser.add_argument(
        "--binary",
        type=Path,
        default=Path(__file__).resolve().parents[1] / "zig-out/bin/zbcif",
    )
    parser.add_argument("--zstd", default="zstd", help="zstd executable (default: zstd on PATH)")
    parser.add_argument(
        "--verify-only",
        action="store_true",
        help="verify the exact expected output set without encoding",
    )
    parser.add_argument(
        "--trust-existing",
        action="store_true",
        help="skip archive inspection when resuming (faster but unsafe for untrusted outputs)",
    )
    parser.add_argument(
        "--max-files",
        type=int,
        help="operate on only the first N sorted inputs (for a pilot)",
    )
    parser.add_argument(
        "--progress-every",
        type=int,
        default=1000,
        help="print progress every N completed files (default: 1000)",
    )
    return parser.parse_args()


def fail(message: str) -> None:
    raise RuntimeError(message)


def command_error(command: list[str], result: subprocess.CompletedProcess[str]) -> str:
    detail = result.stderr.strip() or result.stdout.strip()
    if len(detail) > 4000:
        detail = detail[-4000:]
    return f"exit {result.returncode}: {' '.join(command)}" + (f": {detail}" if detail else "")


def run_command(command: list[str], *, capture_stdout: bool = False) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        command,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE if capture_stdout else subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
        timeout=600,
        check=False,
    )


def inspect_archive(binary: Path, path: Path) -> str | None:
    command = [str(binary), "zaf-inspect", str(path)]
    try:
        result = run_command(command, capture_stdout=True)
    except (OSError, subprocess.TimeoutExpired) as error:
        return str(error)
    if result.returncode:
        return command_error(command, result)
    lines = set(result.stdout.splitlines())
    missing = sorted(REQUIRED_INSPECT_LINES - lines)
    if missing:
        return f"not a complete archive ZAF ({', '.join(missing)})"
    return None


def map_output(input_root: Path, output_root: Path, source: Path) -> WorkItem:
    relative = source.relative_to(input_root)
    if not relative.name.endswith(INPUT_SUFFIX):
        fail(f"unsupported input suffix: {source}")
    output_name = relative.name[: -len(INPUT_SUFFIX)] + OUTPUT_SUFFIX
    output_relative = relative.with_name(output_name)
    source_stat = source.stat()
    return WorkItem(
        source=source,
        output=output_root / output_relative,
        relative_source=relative.as_posix(),
        relative_output=output_relative.as_posix(),
        source_size=source_stat.st_size,
        source_mtime_ns=source_stat.st_mtime_ns,
    )


def discover(input_root: Path, output_root: Path, max_files: int | None) -> list[WorkItem]:
    sources = sorted(
        (path for path in input_root.rglob(f"*{INPUT_SUFFIX}") if path.is_file()),
        key=lambda path: os.fsencode(path.relative_to(input_root).as_posix()),
    )
    if max_files is not None:
        sources = sources[:max_files]
    items = [map_output(input_root, output_root, source) for source in sources]
    output_names = [item.relative_output for item in items]
    if len(output_names) != len(set(output_names)):
        fail("multiple inputs map to the same output path")
    return items


def sync_file(path: Path) -> None:
    with path.open("rb") as handle:
        os.fsync(handle.fileno())


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def sync_directory(path: Path) -> None:
    descriptor = os.open(path, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def encode_one(item: WorkItem, binary: Path, zstd: str, level: int) -> ItemResult:
    item.output.parent.mkdir(parents=True, exist_ok=True)
    nonce = uuid.uuid4().hex
    raw_temporary = item.output.parent / f".{item.output.stem}.tmp.{nonce}.zaf"
    compressed_temporary = item.output.parent / f".{item.output.stem}.tmp.{nonce}.zaf.zst"
    try:
        source_stat = item.source.stat()
        if (
            source_stat.st_size != item.source_size
            or source_stat.st_mtime_ns != item.source_mtime_ns
        ):
            return ItemResult(item, "failed", error="source changed after inventory")
        input_bytes = source_stat.st_size
        encode = [
            str(binary),
            "zaf-encode",
            "--preset",
            "archive",
            str(item.source),
            str(raw_temporary),
        ]
        result = run_command(encode)
        if result.returncode:
            return ItemResult(item, "failed", input_bytes=input_bytes, error=command_error(encode, result))
        zaf_bytes = raw_temporary.stat().st_size

        compress = [
            zstd,
            "-q",
            "-T1",
            "--check",
            f"-{level}",
            "-f",
            str(raw_temporary),
            "-o",
            str(compressed_temporary),
        ]
        result = run_command(compress)
        if result.returncode:
            return ItemResult(
                item,
                "failed",
                input_bytes=input_bytes,
                zaf_bytes=zaf_bytes,
                error=command_error(compress, result),
            )
        output_bytes = compressed_temporary.stat().st_size
        if output_bytes == 0:
            return ItemResult(item, "failed", error="zstd produced an empty output")
        output_sha256 = sha256_file(compressed_temporary)
        sync_file(compressed_temporary)
        try:
            os.link(compressed_temporary, item.output)
        except FileExistsError:
            return ItemResult(item, "failed", error=f"output appeared during conversion: {item.output}")
        compressed_temporary.unlink()
        return ItemResult(
            item,
            "converted",
            input_bytes=input_bytes,
            zaf_bytes=zaf_bytes,
            output_bytes=output_bytes,
            output_sha256=output_sha256,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        return ItemResult(item, "failed", error=str(error))
    finally:
        raw_temporary.unlink(missing_ok=True)
        compressed_temporary.unlink(missing_ok=True)


def verify_one(
    item: WorkItem,
    binary: Path,
    receipt: tuple[int, int, str, int, str] | None = None,
    inspect: bool = True,
) -> ItemResult:
    if not item.output.is_file():
        return ItemResult(item, "failed", error="missing output")
    output_size = item.output.stat().st_size
    if receipt is not None:
        source_size, source_mtime_ns, relative_output, expected_size, expected_sha256 = receipt
        if (
            source_size != item.source_size
            or source_mtime_ns != item.source_mtime_ns
            or relative_output != item.relative_output
        ):
            return ItemResult(item, "failed", error="checkpoint source/output binding mismatch")
        if output_size != expected_size:
            return ItemResult(item, "failed", output_bytes=output_size, error="checkpoint size mismatch")
        if sha256_file(item.output) != expected_sha256:
            return ItemResult(item, "failed", output_bytes=output_size, error="checkpoint SHA-256 mismatch")
    if inspect:
        error = inspect_archive(binary, item.output)
        if error:
            return ItemResult(item, "failed", output_bytes=output_size, error=error)
    return ItemResult(item, "verified", output_bytes=output_size)


def bounded_parallel(items: list[WorkItem], jobs: int, operation):
    if not items:
        return
    iterator = iter(items)
    executor = ThreadPoolExecutor(max_workers=min(jobs, len(items)))
    pending: set[Future[ItemResult]] = set()

    def fill() -> None:
        while len(pending) < jobs * 2:
            try:
                item = next(iterator)
            except StopIteration:
                return
            pending.add(executor.submit(operation, item))

    try:
        fill()
        while pending:
            completed, pending_now = wait(pending, return_when=FIRST_COMPLETED)
            pending = set(pending_now)
            for future in completed:
                yield future.result()
            fill()
    finally:
        executor.shutdown(wait=True, cancel_futures=True)


def verify_exact_output_set(output_root: Path, items: list[WorkItem]) -> None:
    expected = {item.relative_output for item in items}
    actual = {
        path.relative_to(output_root).as_posix()
        for path in output_root.rglob(f"*{OUTPUT_SUFFIX}")
        if path.is_file()
    }
    missing = expected - actual
    extra = actual - expected
    if missing or extra:
        fail(f"output set mismatch: missing={len(missing)} extra={len(extra)}")


def inventory_sha256(items: list[WorkItem]) -> str:
    digest = hashlib.sha256()
    for item in items:
        digest.update(os.fsencode(item.relative_source))
        digest.update(b"\0")
        digest.update(str(item.source_size).encode())
        digest.update(b"\0")
        digest.update(str(item.source_mtime_ns).encode())
        digest.update(b"\n")
    return digest.hexdigest()


def open_checkpoint(
    path: Path,
    input_root: Path,
    output_root: Path,
    items: list[WorkItem],
    zstd_level: int,
    verify_only: bool,
) -> sqlite3.Connection:
    existed = path.is_file()
    if verify_only and not existed:
        fail(f"checkpoint database not found: {path}")
    connection = sqlite3.connect(path)
    connection.execute("PRAGMA journal_mode=WAL")
    connection.execute("PRAGMA synchronous=NORMAL")
    connection.execute("CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS files (
            relative_source TEXT PRIMARY KEY,
            source_size INTEGER NOT NULL,
            source_mtime_ns INTEGER NOT NULL,
            relative_output TEXT NOT NULL UNIQUE,
            output_size INTEGER NOT NULL,
            output_sha256 TEXT NOT NULL
        )
        """
    )
    expected_metadata = {
        "format": CHECKPOINT_FORMAT,
        "input_root": str(input_root),
        "input_count": str(len(items)),
        "inventory_sha256": inventory_sha256(items),
        "zstd_level": str(zstd_level),
    }
    current_metadata = dict(connection.execute("SELECT key, value FROM metadata"))
    if current_metadata:
        compared_keys = expected_metadata.keys() if not verify_only else (
            "format",
            "input_root",
            "input_count",
            "inventory_sha256",
        )
        for key in compared_keys:
            if current_metadata.get(key) != expected_metadata[key]:
                fail(
                    f"checkpoint metadata mismatch for {key}: "
                    f"expected={expected_metadata[key]!r} actual={current_metadata.get(key)!r}"
                )
    else:
        existing_outputs = next(output_root.rglob(f"*{OUTPUT_SUFFIX}"), None)
        if existing_outputs is not None:
            fail(f"untracked output exists without a checkpoint receipt: {existing_outputs}")
        connection.executemany(
            "INSERT INTO metadata(key, value) VALUES (?, ?)", expected_metadata.items()
        )
        connection.commit()
    return connection


def load_receipts(connection: sqlite3.Connection) -> dict[str, tuple[int, int, str, int, str]]:
    return {
        row[0]: (int(row[1]), int(row[2]), str(row[3]), int(row[4]), str(row[5]))
        for row in connection.execute(
            "SELECT relative_source, source_size, source_mtime_ns, relative_output, "
            "output_size, output_sha256 FROM files"
        )
    }


def record_receipt(connection: sqlite3.Connection, result: ItemResult) -> None:
    connection.execute(
        """
        INSERT INTO files(
            relative_source, source_size, source_mtime_ns,
            relative_output, output_size, output_sha256
        ) VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(relative_source) DO UPDATE SET
            source_size=excluded.source_size,
            source_mtime_ns=excluded.source_mtime_ns,
            relative_output=excluded.relative_output,
            output_size=excluded.output_size,
            output_sha256=excluded.output_sha256
        """,
        (
            result.item.relative_source,
            result.item.source_size,
            result.item.source_mtime_ns,
            result.item.relative_output,
            result.output_bytes,
            result.output_sha256,
        ),
    )


def cleanup_owned_temporaries(output_root: Path) -> int:
    removed = 0
    for path in output_root.rglob(".*"):
        if not path.is_file():
            continue
        name = path.name
        if not re.search(
            r"\.tmp\.[0-9a-f]{32}\.zaf(?:\.zst)?(?:\.tmp\.[0-9a-f]+)?$",
            name,
        ):
            continue
        path.unlink()
        removed += 1
    return removed


def revalidate_sources(input_root: Path, output_root: Path, items: list[WorkItem], max_files: int | None) -> None:
    current = discover(input_root, output_root, max_files)
    if len(current) != len(items):
        fail(f"source inventory changed: expected={len(items)} actual={len(current)}")
    for expected, observed in zip(items, current, strict=True):
        if (
            expected.relative_source != observed.relative_source
            or expected.source_size != observed.source_size
            or expected.source_mtime_ns != observed.source_mtime_ns
        ):
            fail(f"source inventory changed: {expected.relative_source}")


def sync_published_directories(output_root: Path, directories: set[Path]) -> None:
    all_directories = {output_root}
    for directory in directories:
        current = directory
        while True:
            all_directories.add(current)
            if current == output_root:
                break
            current = current.parent
    for directory in sorted(all_directories, key=lambda path: len(path.parts), reverse=True):
        sync_directory(directory)


def main() -> int:
    args = parse_args()
    if args.jobs < 1 or args.progress_every < 1:
        fail("--jobs and --progress-every must be positive")
    if args.max_files is not None and args.max_files < 1:
        fail("--max-files must be positive")

    input_root = args.input_directory.resolve()
    output_root = args.output_directory.resolve()
    binary = args.binary.resolve()
    if not input_root.is_dir():
        fail(f"input directory not found: {input_root}")
    if output_root == input_root or output_root in input_root.parents:
        fail("output directory must not contain the input directory")
    if input_root in output_root.parents:
        fail("output directory must not be inside the input directory")
    if not binary.is_file() or not os.access(binary, os.X_OK):
        fail(f"zbcif executable not found: {binary}")
    zstd = shutil.which(args.zstd) if os.path.sep not in args.zstd else args.zstd
    if not args.verify_only and (not zstd or not os.access(zstd, os.X_OK)):
        fail(f"zstd executable not found: {args.zstd}")

    output_root.mkdir(parents=True, exist_ok=True)
    lock_path = output_root.parent / f".{output_root.name}.archive-zaf.lock"
    checkpoint_path = output_root / "_zbcif_archive_zaf_manifest.sqlite3"
    with lock_path.open("a+") as lock:
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            fail(f"another archive-zaf-tree process holds {lock_path}")
        lock.seek(0)
        lock.truncate()
        lock.write(f"pid={os.getpid()}\n")
        lock.flush()

        removed_temporaries = cleanup_owned_temporaries(output_root)
        if removed_temporaries:
            print(f"removed_stale_temporaries={removed_temporaries}", flush=True)

        items = discover(input_root, output_root, args.max_files)
        if not items:
            fail(f"no *{INPUT_SUFFIX} inputs found")
        checkpoint = open_checkpoint(
            checkpoint_path,
            input_root,
            output_root,
            items,
            args.zstd_level,
            args.verify_only,
        )
        receipts = load_receipts(checkpoint)
        expected_receipts = {item.relative_source for item in items}
        if args.verify_only and set(receipts) != expected_receipts:
            fail(
                f"checkpoint receipt set mismatch: expected={len(expected_receipts)} "
                f"actual={len(receipts)}"
            )
        print(
            f"input={input_root} output={output_root} files={len(items)} jobs={args.jobs} "
            f"zstd_level={args.zstd_level} mode={'verify' if args.verify_only else 'encode'} "
            f"checkpoint={checkpoint_path}",
            flush=True,
        )

        if args.verify_only:
            def operation(item: WorkItem) -> ItemResult:
                return verify_one(item, binary, receipts[item.relative_source])

            scheduled = items
            skipped = 0
        else:
            scheduled = []
            existing = []
            startup_dirty_directories: set[Path] = set()
            removed_untracked = 0
            for item in items:
                if not item.output.exists():
                    scheduled.append(item)
                    continue
                if not item.output.is_file():
                    fail(f"output path is not a regular file: {item.output}")
                if item.relative_source not in receipts:
                    item.output.unlink()
                    startup_dirty_directories.add(item.output.parent)
                    removed_untracked += 1
                    scheduled.append(item)
                    continue
                existing.append(item)
            if removed_untracked:
                print(f"removed_untracked_outputs={removed_untracked}", flush=True)
            checked = 0
            for result in bounded_parallel(
                existing,
                args.jobs,
                lambda item: verify_one(
                    item,
                    binary,
                    receipts[item.relative_source],
                    inspect=not args.trust_existing,
                ),
            ):
                checked += 1
                if result.status == "failed":
                    fail(f"invalid existing output {result.item.relative_output}: {result.error}")
                if checked % args.progress_every == 0 or checked == len(existing):
                        print(f"resume_verified={checked}/{len(existing)}", flush=True)
            skipped = len(existing)

            def operation(item: WorkItem) -> ItemResult:
                return encode_one(item, binary, str(zstd), args.zstd_level)

        start = time.monotonic()
        completed = 0
        failed = 0
        converted = 0
        verified = 0
        input_bytes = 0
        zaf_bytes = 0
        output_bytes = 0
        dirty_directories: set[Path] = (
            set() if args.verify_only else set(startup_dirty_directories)
        )
        for result in bounded_parallel(scheduled, args.jobs, operation):
            completed += 1
            input_bytes += result.input_bytes
            zaf_bytes += result.zaf_bytes
            output_bytes += result.output_bytes
            if result.status == "failed":
                failed += 1
                print(f"FAIL {result.item.relative_source}: {result.error}", file=sys.stderr, flush=True)
            elif result.status == "converted":
                converted += 1
                dirty_directories.add(result.item.output.parent)
                record_receipt(checkpoint, result)
            elif result.status == "verified":
                verified += 1
            else:
                fail(f"unknown worker status: {result.status}")
            if completed % args.progress_every == 0 or completed == len(scheduled):
                checkpoint.commit()
                elapsed = time.monotonic() - start
                rate = completed / elapsed if elapsed else 0.0
                print(
                    f"progress={completed}/{len(scheduled)} converted={converted} verified={verified} "
                    f"failed={failed} rate={rate:.2f}/s",
                    flush=True,
                )

        sync_published_directories(output_root, dirty_directories)
        checkpoint.commit()
        if failed:
            print(
                f"FAILED files={len(items)} scheduled={len(scheduled)} skipped={skipped} "
                f"converted={converted} verified={verified} failed={failed}",
                file=sys.stderr,
            )
            checkpoint.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            checkpoint.close()
            return 1
        verify_exact_output_set(output_root, items)
        if not args.verify_only:
            expected_accounted = skipped + converted
            if expected_accounted != len(items):
                fail(f"accounting mismatch: {expected_accounted} of {len(items)}")
        revalidate_sources(input_root, output_root, items, args.max_files)
        final_receipts = {
            row[0] for row in checkpoint.execute("SELECT relative_source FROM files")
        }
        if final_receipts != expected_receipts:
            fail(
                f"checkpoint receipt set mismatch: expected={len(expected_receipts)} "
                f"actual={len(final_receipts)}"
            )
        checkpoint.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        checkpoint.close()
        elapsed = time.monotonic() - start
        print(
            f"COMPLETE files={len(items)} scheduled={len(scheduled)} skipped={skipped} "
            f"converted={converted} verified={verified} input_bytes={input_bytes} "
            f"zaf_bytes={zaf_bytes} output_bytes={output_bytes} elapsed_seconds={elapsed:.3f}",
            flush=True,
        )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"archive-zaf-tree: {error}", file=sys.stderr)
        raise SystemExit(1)
