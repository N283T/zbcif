#!/usr/bin/env python3
"""Build resumable, transfer-ready archive ZAFC shards from an AF CIF directory."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


FORMAT = "zbcif-archive-zafc-transfer-v1"


def atomic_write(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
        directory_fd = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
    except BaseException:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
        raise


def json_bytes(value: object) -> bytes:
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def discover(input_directory: Path) -> list[str]:
    names = [
        entry.name
        for entry in os.scandir(input_directory)
        if entry.is_file(follow_symlinks=False) and entry.name.endswith(".cif.zst")
    ]
    names.sort()
    if not names:
        raise RuntimeError(f"no .cif.zst inputs in {input_directory}")
    if len(names) != len(set(names)):
        raise RuntimeError("duplicate input names")
    return names


def source_stat_sha256(input_directory: Path, names: list[str]) -> str:
    digest = hashlib.sha256(b"zbcif-source-stat-v1\0")
    for name in names:
        stat = (input_directory / name).stat()
        digest.update(name.encode())
        digest.update(b"\0")
        digest.update(stat.st_size.to_bytes(8, "little"))
        digest.update(stat.st_mtime_ns.to_bytes(8, "little"))
    return digest.hexdigest()


def load_or_create_inventory(
    input_directory: Path, output_directory: Path
) -> tuple[list[str], str, str]:
    inventory = output_directory / "inventory.txt"
    metadata = output_directory / "inventory.json"
    if inventory.exists() != metadata.exists():
        raise RuntimeError("inventory.txt and inventory.json must either both exist or both be absent")
    if inventory.exists():
        names = inventory.read_text().splitlines()
        details = json.loads(metadata.read_text())
        digest = sha256_file(inventory)
        if details.get("format") != FORMAT or details.get("sha256") != digest:
            raise RuntimeError("saved input inventory metadata does not match inventory.txt")
        if details.get("input_count") != len(names):
            raise RuntimeError("saved input inventory count does not match inventory.txt")
        if details.get("input_directory") != str(input_directory):
            raise RuntimeError("saved inventory belongs to a different input directory")
        current_source_stat = source_stat_sha256(input_directory, names)
        if details.get("source_stat_sha256") != current_source_stat:
            raise RuntimeError("source files changed after the saved inventory was created")
        return names, digest, current_source_stat

    names = discover(input_directory)
    inventory_data = ("\n".join(names) + "\n").encode()
    digest = hashlib.sha256(inventory_data).hexdigest()
    source_stat = source_stat_sha256(input_directory, names)
    atomic_write(inventory, inventory_data)
    atomic_write(
        metadata,
        json_bytes(
            {
                "format": FORMAT,
                "input_directory": str(input_directory),
                "input_count": len(names),
                "sha256": digest,
                "source_stat_sha256": source_stat,
            }
        ),
    )
    return names, digest, source_stat


def run_logged(command: list[str], log_path: Path) -> subprocess.CompletedProcess[str]:
    started = time.monotonic()
    result = subprocess.run(command, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    header = f"command: {json.dumps(command)}\nelapsed_seconds: {time.monotonic() - started:.6f}\nexit_code: {result.returncode}\n\n"
    atomic_write(log_path, (header + result.stdout).encode())
    return result


def collection_record_count(binary: Path, collection: Path) -> int:
    result = subprocess.run(
        [str(binary), "zaf-collect", "list", str(collection)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode:
        raise RuntimeError(f"cannot read {collection}: {result.stderr.strip()}")
    lines = result.stdout.splitlines()
    count = next(
        (int(line.split(":", 1)[1]) for line in lines if line.startswith("record_count:")),
        None,
    )
    if count is None:
        raise RuntimeError(f"record count not reported for {collection}")
    return count


def receipt_for(collection: Path, shard: int, names: list[str], inventory_sha256: str) -> dict[str, object]:
    stat = collection.stat()
    return {
        "format": FORMAT,
        "shard": shard,
        "input_count": len(names),
        "first_input": names[0],
        "last_input": names[-1],
        "inventory_sha256": inventory_sha256,
        "collection": collection.name,
        "collection_bytes": stat.st_size,
        "collection_mtime_ns": stat.st_mtime_ns,
        "collection_sha256": sha256_file(collection),
        "verification": "zaf-collect verify --full",
    }


def verified_receipt(
    binary: Path,
    collection: Path,
    receipt_path: Path,
    shard: int,
    names: list[str],
    inventory_sha256: str,
    log_directory: Path,
    reverify: bool,
) -> dict[str, object] | None:
    if not collection.exists():
        if receipt_path.exists():
            raise RuntimeError(f"receipt exists without collection: {receipt_path}")
        return None
    if not receipt_path.exists():
        raise RuntimeError(
            f"uncommitted collection exists without a receipt: {collection}; "
            "inspect it, then remove it before retrying"
        )
    actual = json.loads(receipt_path.read_text())
    stat = collection.stat()
    expected_fields = {
        "format": FORMAT,
        "shard": shard,
        "input_count": len(names),
        "first_input": names[0],
        "last_input": names[-1],
        "inventory_sha256": inventory_sha256,
        "collection": collection.name,
        "collection_bytes": stat.st_size,
        "collection_mtime_ns": stat.st_mtime_ns,
        "verification": "zaf-collect verify --full",
    }
    if any(actual.get(key) != value for key, value in expected_fields.items()) or not isinstance(
        actual.get("collection_sha256"), str
    ):
        raise RuntimeError(f"collection receipt mismatch: {collection}")
    if sha256_file(collection) != actual["collection_sha256"]:
        raise RuntimeError(f"collection SHA-256 does not match its receipt: {collection}")
    if not reverify:
        return actual
    verify = run_logged(
        [str(binary), "zaf-collect", "verify", "--full", str(collection)],
        log_directory / f"shard-{shard:06d}.verify.log",
    )
    if verify.returncode:
        raise RuntimeError(f"existing collection failed full verification: {collection}")
    if collection_record_count(binary, collection) != len(names):
        raise RuntimeError(f"existing collection has the wrong record count: {collection}")
    return actual


def update_manifest(
    output_directory: Path,
    input_directory: Path,
    inventory_sha256: str,
    names: list[str],
    shard_size: int,
    total_shards: int,
    source_revalidated: bool = False,
) -> None:
    receipts = []
    for path in sorted((output_directory / "receipts").glob("shard-*.json")):
        receipt = json.loads(path.read_text())
        shard = int(receipt.get("shard", -1))
        expected_names = names[shard * shard_size : (shard + 1) * shard_size]
        collection = output_directory / "shards" / f"shard-{shard:06d}.zafc"
        if (
            receipt.get("format") != FORMAT
            or receipt.get("inventory_sha256") != inventory_sha256
            or shard < 0
            or shard >= total_shards
            or not expected_names
            or receipt.get("input_count") != len(expected_names)
            or receipt.get("first_input") != expected_names[0]
            or receipt.get("last_input") != expected_names[-1]
            or receipt.get("collection") != collection.name
            or not collection.is_file()
            or receipt.get("collection_bytes") != collection.stat().st_size
            or receipt.get("collection_mtime_ns") != collection.stat().st_mtime_ns
        ):
            raise RuntimeError(f"invalid or stale shard receipt: {path}")
        receipts.append(receipt)
    value = {
        "format": FORMAT,
        "coordinate_fidelity": "exact",
        "metadata_preset": "archive",
        "input_directory": str(input_directory),
        "input_count": len(names),
        "inventory_sha256": inventory_sha256,
        "shard_size": shard_size,
        "total_shards": total_shards,
        "completed_shards": len(receipts),
        "completed_inputs": sum(int(receipt["input_count"]) for receipt in receipts),
        "source_snapshot_revalidated": source_revalidated,
        "shards": receipts,
    }
    atomic_write(output_directory / "manifest.json", json_bytes(value))


def process_shard(
    *,
    shard: int,
    names: list[str],
    shard_size: int,
    input_directory: Path,
    output_directory: Path,
    binary: Path,
    jobs: int,
    inventory_sha256: str,
    reverify_existing: bool,
) -> tuple[str, int, dict[str, object]]:
    shard_names = names[shard * shard_size : (shard + 1) * shard_size]
    collection = output_directory / "shards" / f"shard-{shard:06d}.zafc"
    receipt_path = output_directory / "receipts" / f"shard-{shard:06d}.json"
    prior = verified_receipt(
        binary,
        collection,
        receipt_path,
        shard,
        shard_names,
        inventory_sha256,
        output_directory / "logs",
        reverify_existing,
    )
    if prior is not None:
        return "SKIP", shard, prior

    plan = output_directory / "plans" / f"shard-{shard:06d}.txt"
    plan_data = "".join(f"{input_directory / name}\n" for name in shard_names).encode()
    atomic_write(plan, plan_data)
    print(f"START shard={shard:06d} records={len(shard_names)}", flush=True)
    result = run_logged(
        [
            str(binary),
            "zaf-archive-shard",
            "--jobs",
            str(jobs),
            "--input-list",
            str(plan),
            str(collection),
        ],
        output_directory / "logs" / f"shard-{shard:06d}.encode.log",
    )
    if result.returncode:
        raise RuntimeError(f"archive encoding failed for shard {shard:06d}")
    directory_fd = os.open(output_directory / "shards", os.O_RDONLY)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)
    verify = run_logged(
        [str(binary), "zaf-collect", "verify", "--full", str(collection)],
        output_directory / "logs" / f"shard-{shard:06d}.verify.log",
    )
    if verify.returncode:
        raise RuntimeError(f"full verification failed for shard {shard:06d}")
    if collection_record_count(binary, collection) != len(shard_names):
        raise RuntimeError(f"record count mismatch for shard {shard:06d}")
    receipt = receipt_for(collection, shard, shard_names, inventory_sha256)
    atomic_write(receipt_path, json_bytes(receipt))
    return "DONE", shard, receipt


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input_directory", type=Path)
    parser.add_argument("output_directory", type=Path)
    parser.add_argument("--binary", type=Path, default=Path(__file__).resolve().parents[1] / "zig-out/bin/zbcif")
    parser.add_argument("--jobs", type=int, default=min(os.cpu_count() or 1, 12))
    parser.add_argument("--shard-jobs", type=int, default=1)
    parser.add_argument("--shard-size", type=int, default=1000)
    parser.add_argument("--start-shard", type=int, default=0)
    parser.add_argument("--max-shards", type=int)
    parser.add_argument("--reverify-existing", action="store_true")
    parser.add_argument("--plan-only", action="store_true")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    input_directory = args.input_directory.resolve()
    output_directory = args.output_directory.resolve()
    binary = args.binary.resolve()
    if args.jobs < 1 or args.shard_jobs < 1 or args.shard_size < 1 or args.start_shard < 0:
        raise RuntimeError(
            "jobs, shard-jobs, and shard-size must be positive; start-shard must be non-negative"
        )
    if args.max_shards is not None and args.max_shards < 1:
        raise RuntimeError("max-shards must be positive")
    if not input_directory.is_dir():
        raise RuntimeError(f"input directory not found: {input_directory}")
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise RuntimeError(f"zbcif executable not found: {binary}")
    output_directory.mkdir(parents=True, exist_ok=True)
    for name in ("shards", "receipts", "logs", "plans"):
        (output_directory / name).mkdir(exist_ok=True)

    lock = (output_directory / ".archive-zafc.lock").open("a+")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError as error:
        raise RuntimeError("another archive transfer process holds the output lock") from error
    lock.seek(0)
    lock.truncate()
    lock.write(f"pid={os.getpid()}\n")
    lock.flush()

    names, inventory_sha256, source_stat = load_or_create_inventory(input_directory, output_directory)
    total_shards = math.ceil(len(names) / args.shard_size)
    update_manifest(
        output_directory, input_directory, inventory_sha256, names, args.shard_size, total_shards
    )
    print(
        f"inputs={len(names)} shards={total_shards} shard_size={args.shard_size} "
        f"jobs={args.jobs} shard_jobs={args.shard_jobs} output={output_directory}",
        flush=True,
    )
    if args.plan_only:
        return 0

    stop = total_shards
    if args.max_shards is not None:
        stop = min(stop, args.start_shard + args.max_shards)
    per_shard_jobs = max(1, args.jobs // args.shard_jobs)
    with ThreadPoolExecutor(max_workers=args.shard_jobs) as executor:
        futures = {
            executor.submit(
                process_shard,
                shard=shard,
                names=names,
                shard_size=args.shard_size,
                input_directory=input_directory,
                output_directory=output_directory,
                binary=binary,
                jobs=per_shard_jobs,
                inventory_sha256=inventory_sha256,
                reverify_existing=args.reverify_existing,
            ): shard
            for shard in range(args.start_shard, stop)
        }
        try:
            for future in as_completed(futures):
                action, shard, receipt = future.result()
                update_manifest(
                    output_directory,
                    input_directory,
                    inventory_sha256,
                    names,
                    args.shard_size,
                    total_shards,
                )
                print(
                    f"{action} shard={shard:06d} records={receipt['input_count']} "
                    f"bytes={receipt['collection_bytes']} sha256={receipt['collection_sha256']}",
                    flush=True,
                )
        except BaseException:
            for future in futures:
                future.cancel()
            raise
    if source_stat_sha256(input_directory, names) != source_stat:
        raise RuntimeError("source files changed while the archive transfer was running")
    update_manifest(
        output_directory,
        input_directory,
        inventory_sha256,
        names,
        args.shard_size,
        total_shards,
        source_revalidated=True,
    )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as error:
        print(f"archive-zafc-tree: {error}", file=sys.stderr)
        raise SystemExit(1)
