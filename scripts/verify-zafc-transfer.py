#!/usr/bin/env python3
"""Verify transferred archive-ZAFC shards without access to the source CIFs."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import sys


FORMAT = "zbcif-archive-zafc-transfer-v1"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("transfer_directory", type=Path)
    parser.add_argument("--binary", type=Path, default=Path(__file__).resolve().parents[1] / "zig-out/bin/zbcif")
    parser.add_argument("--checksums-only", action="store_true")
    parser.add_argument(
        "--jobs",
        type=int,
        default=min(8, os.cpu_count() or 1),
        help="number of shards to verify concurrently (default: up to 8)",
    )
    return parser.parse_args()


def verify_shard(
    root: Path,
    binary: Path,
    receipt: dict,
    expected_inputs: list[str],
    inventory_sha256: str,
    checksums_only: bool,
) -> tuple[int, int, int]:
    shard = int(receipt["shard"])
    expected_collection = f"shard-{shard:06d}.zafc"
    if receipt.get("collection") != expected_collection:
        raise RuntimeError(f"noncanonical collection name for shard {shard:06d}")
    collection = root / "shards" / expected_collection
    if receipt.get("format") != FORMAT or receipt.get("inventory_sha256") != inventory_sha256 or (
        receipt.get("input_count") != len(expected_inputs)
        or receipt.get("first_input") != expected_inputs[0]
        or receipt.get("last_input") != expected_inputs[-1]
    ):
        raise RuntimeError(f"invalid receipt for shard {shard:06d}")
    sidecar_path = root / "receipts" / f"shard-{shard:06d}.json"
    if not sidecar_path.is_file() or json.loads(sidecar_path.read_text()) != receipt:
        raise RuntimeError(f"receipt sidecar mismatch for shard {shard:06d}")
    if not collection.is_file() or collection.stat().st_size != receipt.get("collection_bytes"):
        raise RuntimeError(f"missing or incorrectly sized shard: {collection}")
    digest = sha256_file(collection)
    if digest != receipt.get("collection_sha256"):
        raise RuntimeError(f"SHA-256 mismatch: {collection}")
    if not checksums_only:
        listed = subprocess.run(
            [str(binary), "zaf-collect", "list", str(collection)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        record_count_line = next(
            (line for line in listed.stdout.splitlines() if line.startswith("record_count:")),
            None,
        )
        if listed.returncode or record_count_line is None or int(
            record_count_line.split(":", 1)[1]
        ) != len(expected_inputs):
            raise RuntimeError(f"record count mismatch for {collection}")
        verified = subprocess.run(
            [str(binary), "zaf-collect", "verify", "--full", str(collection)],
            text=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        if verified.returncode:
            raise RuntimeError(
                f"semantic verification failed for {collection}: {verified.stderr.strip()}"
            )
    return shard, int(receipt["input_count"]), collection.stat().st_size


def main() -> int:
    args = parse_args()
    if args.jobs < 1:
        raise RuntimeError("--jobs must be at least 1")
    root = args.transfer_directory.resolve()
    binary = args.binary.resolve()
    manifest = json.loads((root / "manifest.json").read_text())
    if manifest.get("format") != FORMAT:
        raise RuntimeError("unsupported or missing transfer manifest")
    inventory_path = root / "inventory.txt"
    inventory_metadata_path = root / "inventory.json"
    inventory = inventory_path.read_text().splitlines()
    inventory_metadata = json.loads(inventory_metadata_path.read_text())
    inventory_sha256 = sha256_file(inventory_path)
    if (
        inventory_metadata.get("format") != FORMAT
        or inventory_metadata.get("sha256") != inventory_sha256
        or manifest.get("inventory_sha256") != inventory_sha256
        or inventory_metadata.get("input_count") != len(inventory)
        or manifest.get("input_count") != len(inventory)
    ):
        raise RuntimeError("transfer inventory is missing, corrupt, or inconsistent")
    total_shards = int(manifest["total_shards"])
    shard_size = int(manifest["shard_size"])
    if shard_size < 1 or total_shards != math.ceil(len(inventory) / shard_size):
        raise RuntimeError("manifest shard geometry does not match the inventory")
    shards = manifest.get("shards")
    if (
        not isinstance(shards, list)
        or manifest.get("completed_shards") != total_shards
        or len(shards) != total_shards
        or manifest.get("completed_inputs") != manifest.get("input_count")
        or manifest.get("source_snapshot_revalidated") is not True
    ):
        raise RuntimeError("transfer is incomplete")
    if not args.checksums_only and (not binary.is_file() or not os.access(binary, os.X_OK)):
        raise RuntimeError(f"zbcif executable not found: {binary}")

    expected_shards = set(range(total_shards))
    actual_shards = {int(receipt["shard"]) for receipt in shards}
    if actual_shards != expected_shards:
        raise RuntimeError("transfer manifest has missing or duplicate shard numbers")
    expected_collection_names = {f"shard-{shard:06d}.zafc" for shard in expected_shards}
    actual_collection_names = {path.name for path in (root / "shards").glob("*.zafc")}
    if actual_collection_names != expected_collection_names:
        raise RuntimeError("shard directory has missing or unexpected ZAFC files")
    expected_receipt_names = {f"shard-{shard:06d}.json" for shard in expected_shards}
    actual_receipt_names = {path.name for path in (root / "receipts").glob("*.json")}
    if actual_receipt_names != expected_receipt_names:
        raise RuntimeError("receipt directory has missing or unexpected JSON files")

    ordered_shards = sorted(shards, key=lambda value: int(value["shard"]))
    work = [
        (
            root,
            binary,
            receipt,
            inventory[
                int(receipt["shard"]) * shard_size : (int(receipt["shard"]) + 1) * shard_size
            ],
            manifest["inventory_sha256"],
            args.checksums_only,
        )
        for receipt in ordered_shards
    ]
    total_bytes = 0
    total_records = 0
    with ThreadPoolExecutor(max_workers=args.jobs) as executor:
        results = executor.map(lambda values: verify_shard(*values), work)
        for shard, record_count, collection_bytes in results:
            total_bytes += collection_bytes
            total_records += record_count
            print(
                f"OK shard={shard:06d} records={record_count} bytes={collection_bytes}",
                flush=True,
            )
    if total_records != int(manifest["input_count"]):
        raise RuntimeError("verified record total does not match the manifest")
    print(
        f"VERIFIED shards={total_shards} records={total_records} bytes={total_bytes} "
        f"mode={'checksums' if args.checksums_only else 'checksums+full'}"
    )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, KeyError, TypeError, ValueError, RuntimeError, json.JSONDecodeError) as error:
        print(f"verify-zafc-transfer: {error}", file=sys.stderr)
        raise SystemExit(1)
