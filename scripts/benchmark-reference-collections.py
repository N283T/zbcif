#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["jsonschema==4.25.1"]
# ///
"""Whole-batch AF2 dimer comparison for reference codecs and ZAF collections."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import random
import shutil
import statistics
import sys
import tarfile
import tempfile
import time
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

import jsonschema

from bounded_subprocess import run_bounded


SCHEMA = "zaf-whole-batch-comparison-v1"
DEFAULT_SEED = 0x5A46
ACCESS_SEED = 0x5A4643
REPOSITORY = Path(__file__).resolve().parent.parent
REFERENCE_SCRIPT = REPOSITORY / "scripts/benchmark-reference-codecs.py"
COMPARE_CIF = REPOSITORY / "scripts/compare_cif.py"
BOUNDED_SUBPROCESS = REPOSITORY / "scripts/bounded_subprocess.py"
WHOLE_BATCH_SCHEMA = REPOSITORY / "docs/zaf-whole-batch-comparison-v1.schema.json"
RecordKey = tuple[str, str]


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1 << 20):
            digest.update(chunk)
    return digest.hexdigest()


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def append_suffix(path: Path, suffix: str) -> Path:
    """Append a wire/artifact suffix without replacing dotted record names."""
    return path.parent / f"{path.name}{suffix}"


def result_relative(path: Path, output_prefix: Path) -> str:
    return str(path.relative_to(output_prefix.parents[2]))


def validate_record_component(value: str, *, label: str) -> None:
    """Reject names that are ambiguous in tar paths, input lists, or native DBs."""
    if (
        not value
        or value in {".", ".."}
        or "/" in value
        or "\\" in value
        or any(ord(character) < 0x20 or ord(character) == 0x7F for character in value)
    ):
        raise ValueError(f"unsafe {label}: {value!r}")


def run_checked(
    command: list[str],
    *,
    timeout_seconds: float = 600.0,
    stdout_limit: int = 1 << 20,
    stderr_limit: int = 1 << 20,
) -> tuple[float, bytes, bytes]:
    started = time.perf_counter()
    result = run_bounded(
        command,
        timeout_seconds=timeout_seconds,
        stdout_limit=stdout_limit,
        stderr_limit=stderr_limit,
    )
    elapsed = time.perf_counter() - started
    if result.timed_out or result.output_limit_exceeded or result.returncode != 0:
        diagnostic = (result.stdout + b"\n" + result.stderr)[-4096:].decode(errors="replace")
        raise RuntimeError(
            f"command failed: timeout={result.timed_out} output_limit={result.output_limit_exceeded} "
            f"exit={result.returncode}: {diagnostic}"
        )
    return elapsed, result.stdout, result.stderr


def decompress_to(source: Path, output: Path) -> None:
    if source.suffix == ".zst":
        run_checked(["zstd", "-q", "-d", "-f", str(source), "-o", str(output)])
    elif source.suffix == ".gz":
        result = run_bounded(
            ["gzip", "-d", "-c", str(source)],
            timeout_seconds=300.0,
            stdout_limit=1 << 29,
            stderr_limit=4096,
        )
        if result.timed_out or result.output_limit_exceeded or result.returncode != 0:
            raise RuntimeError(f"gzip decode failed: {source}")
        output.write_bytes(result.stdout)
    else:
        shutil.copyfile(source, output)


def percentile(values: list[float], fraction: float) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    return ordered[round((len(ordered) - 1) * fraction)]


def record_directories(root: Path, scope: str) -> list[tuple[str, Path]]:
    corpora = ("heterodimer", "homodimer") if scope == "combined" else (scope,)
    values: list[tuple[str, Path]] = []
    for corpus in corpora:
        directory = root / corpus
        if not directory.is_dir():
            continue
        values.extend((corpus, path) for path in sorted(directory.iterdir()) if path.is_dir())
    return values


def scope_keys(expected_sources: dict[tuple[str, str], str], scope: str) -> set[tuple[str, str]]:
    return {key for key in expected_sources if scope == "combined" or key[0] == scope}


def validate_source_population(
    records: list[dict[str, Any]],
    populations: dict[str, dict[str, Any]],
    delivered_root: Path,
) -> dict[tuple[str, str], str]:
    """Bind every staged representation to the fixed reference population."""
    expected: dict[tuple[str, str], str] = {}
    by_corpus: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for record in records:
        if record["adapter"] != "source_cif_zst":
            continue
        key = (record["corpus"], record["source_name"])
        validate_record_component(record["corpus"], label="corpus name")
        validate_record_component(record["source_name"], label="source record name")
        if key in expected:
            raise ValueError(f"duplicate source population key: {key}")
        expected[key] = record["source_sha256"]
        by_corpus[record["corpus"]].append(record)

    for corpus in ("heterodimer", "homodimer"):
        population = populations[corpus]
        selected = by_corpus[corpus]
        names = hashlib.sha256()
        contents = hashlib.sha256()
        delivered_bytes = 0
        for record in selected:
            name = record["source_name"]
            digest = record["source_sha256"]
            names.update(name.encode())
            names.update(b"\0")
            contents.update(name.encode())
            contents.update(b"\0")
            contents.update(digest.encode())
            contents.update(b"\0")
            delivered_bytes += record["source_as_delivered_bytes"]
        recomputed = {
            "records": len(selected),
            "ordered_names_sha256": names.hexdigest(),
            "ordered_names_and_content_sha256": contents.hexdigest(),
            "as_delivered_bytes": delivered_bytes,
        }
        if recomputed != population:
            raise ValueError(f"reference population manifest mismatch for {corpus}")

    staged = record_directories(delivered_root, "combined")
    staged_keys = {(corpus, directory.name) for corpus, directory in staged}
    if staged_keys != set(expected):
        raise ValueError("delivered source staging does not match the fixed population")
    for corpus, directory in staged:
        files = [path for path in directory.iterdir() if path.is_file()]
        if len(files) != 1 or sha256_file(files[0]) != expected[(corpus, directory.name)]:
            raise ValueError(f"delivered source hash mismatch: {corpus}/{directory.name}")
    return expected


def combined_population(records: list[dict[str, Any]], expected_sources: dict[RecordKey, str]) -> dict[str, Any]:
    delivered_sizes = {
        (record["corpus"], record["source_name"]): record["source_as_delivered_bytes"]
        for record in records
        if record["adapter"] == "source_cif_zst"
    }
    names = hashlib.sha256()
    contents = hashlib.sha256()
    delivered = 0
    for key in sorted(expected_sources):
        qualified = f"{key[0]}/{key[1]}"
        digest = expected_sources[key]
        names.update(qualified.encode())
        names.update(b"\0")
        contents.update(qualified.encode())
        contents.update(b"\0")
        contents.update(digest.encode())
        contents.update(b"\0")
        delivered += delivered_sizes[key]
    return {
        "records": len(expected_sources),
        "ordered_names_sha256": names.hexdigest(),
        "ordered_names_and_content_sha256": contents.hexdigest(),
        "as_delivered_bytes": delivered,
    }


def access_population(keys: list[RecordKey], expected_sources: dict[RecordKey, str]) -> dict[str, Any]:
    names = hashlib.sha256()
    contents = hashlib.sha256()
    for corpus, source_name in sorted(keys):
        qualified = f"{corpus}/{source_name}"
        digest = expected_sources[(corpus, source_name)]
        names.update(qualified.encode())
        names.update(b"\0")
        contents.update(qualified.encode())
        contents.update(b"\0")
        contents.update(digest.encode())
        contents.update(b"\0")
    return {
        "records": len(keys),
        "ordered_names_sha256": names.hexdigest(),
        "ordered_names_and_content_sha256": contents.hexdigest(),
    }


def artifact_role(path: Path) -> str:
    name = path.name
    if name.endswith((".fcz", ".zaf", ".zafq", ".cif", ".cif.zst", ".png", ".bin")):
        return "payload"
    if "association" in name:
        return "association"
    if name.endswith("_meta.txt"):
        return "required_sidecar"
    return "required_sidecar"


def deterministic_tar_bundle(
    source_root: Path,
    output_prefix: Path,
    *,
    representation: str,
    scope: str,
    statuses: dict[RecordKey, str],
    expected_sources: dict[RecordKey, str],
    populations: dict[str, dict[str, Any]],
    fallback_root: Path | None = None,
    exclude_per_record_association: bool = False,
    access_keys: list[RecordKey] | None = None,
) -> dict[str, Any]:
    expected_keys = scope_keys(expected_sources, scope)
    staged = {(corpus, directory.name): directory for corpus, directory in record_directories(source_root, scope)}
    extra = set(staged) - expected_keys
    if extra:
        raise ValueError(f"unexpected staged records for {representation}/{scope}: {sorted(extra)[:3]}")
    missing_statuses = expected_keys - set(statuses)
    if missing_statuses:
        raise ValueError(f"missing statuses for {representation}/{scope}: {sorted(missing_statuses)[:3]}")
    records: list[tuple[str, Path, str]] = []
    for key in sorted(expected_keys):
        status = statuses[key]
        if status == "success":
            directory = staged.get(key)
            if directory is None:
                raise ValueError(f"missing successful staged record for {representation}: {key}")
        elif status == "fallback" and fallback_root is not None:
            directory = fallback_root / key[0] / key[1]
            if not directory.is_dir():
                raise ValueError(f"missing fallback record for {representation}: {key}")
        else:
            raise ValueError(f"incomplete whole-batch representation {representation}: {key}={status}")
        records.append((key[0], directory, status))
    output_prefix.parent.mkdir(parents=True, exist_ok=True)
    tar_path = append_suffix(output_prefix, ".tar")
    zstd_path = append_suffix(output_prefix, ".tar.zst")
    index_records: list[dict[str, Any]] = []
    members: list[tuple[str, Path]] = []
    logical_bytes = 0
    status_counts: Counter[str] = Counter()
    for corpus, directory, status in records:
        record_id = directory.name
        status_counts[status] += 1
        artifacts = []
        for path in sorted(directory.iterdir()):
            if not path.is_file():
                continue
            if exclude_per_record_association and path.name == "association.json":
                continue
            relative = f"records/{corpus}/{record_id}/{path.name}"
            role = artifact_role(path)
            item: dict[str, Any] = {
                "path": relative,
                "role": role,
                "bytes": path.stat().st_size,
                "sha256": sha256_file(path),
            }
            if path.name in {"native-outputA.fcz", "chain-A.fcz"}:
                item["chain"] = "A"
            elif path.name in {"native-outputB.fcz", "chain-B.fcz"}:
                item["chain"] = "B"
            artifacts.append(item)
            members.append((relative, path))
            logical_bytes += path.stat().st_size
        if not artifacts:
            raise ValueError(f"empty staged record: {directory}")
        index_records.append(
            {
                "corpus": corpus,
                "record_id": record_id,
                "source_sha256": expected_sources[(corpus, record_id)],
                "status": status,
                "artifacts": artifacts,
            }
        )
    population = {
        corpus: populations[corpus]
        for corpus in (("heterodimer", "homodimer") if scope == "combined" else (scope,))
    }
    index = {
        "schema": "zaf-batch-index-v1",
        "representation": representation,
        "scope": scope,
        "population": population,
        "records": index_records,
    }
    index_bytes = (json.dumps(index, sort_keys=True, separators=(",", ":")) + "\n").encode()
    started = time.perf_counter()
    with tarfile.open(tar_path, "w", format=tarfile.USTAR_FORMAT) as archive:
        info = tarfile.TarInfo("batch-index.json")
        info.size = len(index_bytes)
        info.mode = 0o644
        info.uid = info.gid = 0
        info.uname = info.gname = ""
        info.mtime = 0
        import io

        archive.addfile(info, io.BytesIO(index_bytes))
        for relative, path in sorted(members):
            info = archive.gettarinfo(str(path), arcname=relative)
            info.mode = 0o644
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mtime = 0
            with path.open("rb") as stream:
                archive.addfile(info, stream)
    tar_seconds = time.perf_counter() - started
    expected_members: list[tuple[str, bytes | Path]] = [
        ("batch-index.json", index_bytes),
        *((relative, path) for relative, path in sorted(members)),
    ]
    with tarfile.open(tar_path, "r") as archive:
        reopened = archive.getmembers()
        if [member.name for member in reopened] != [name for name, _ in expected_members]:
            raise ValueError(f"canonical tar inventory/order mismatch: {representation}/{scope}")
        for member, (name, expected) in zip(reopened, expected_members, strict=True):
            expected_size = len(expected) if isinstance(expected, bytes) else expected.stat().st_size
            if (
                not member.isfile()
                or member.mode != 0o644
                or member.uid != 0
                or member.gid != 0
                or member.uname != ""
                or member.gname != ""
                or member.mtime != 0
                or member.size != expected_size
            ):
                raise ValueError(f"noncanonical tar member header: {representation}/{scope}/{name}")
            stream = archive.extractfile(member)
            if stream is None:
                raise ValueError(f"canonical tar member mismatch: {representation}/{scope}/{name}")
            digest = hashlib.sha256()
            while chunk := stream.read(1 << 20):
                digest.update(chunk)
            expected_digest = hashlib.sha256(expected).hexdigest() if isinstance(expected, bytes) else sha256_file(expected)
            if digest.hexdigest() != expected_digest:
                raise ValueError(f"canonical tar member mismatch: {representation}/{scope}/{name}")
    zstd_seconds, _, _ = run_checked(
        ["zstd", "-q", "-T1", "-19", "-f", str(tar_path), "-o", str(zstd_path)],
        timeout_seconds=1800.0,
    )
    test_seconds, _, _ = run_checked(["zstd", "-q", "-t", str(zstd_path)], timeout_seconds=1800.0)
    materialized = append_suffix(output_prefix, ".materialized.tar")
    materialize_seconds, _, _ = run_checked(
        ["zstd", "-q", "-d", "-f", str(zstd_path), "-o", str(materialized)],
        timeout_seconds=1800.0,
    )
    if sha256_file(materialized) != sha256_file(tar_path):
        raise ValueError(f"whole-batch zstd round-trip mismatch: {representation}/{scope}")
    materialized.unlink()

    access: dict[str, Any] = {
        "raw_bundle_class": "scan_then_seek",
        "whole_zstd_class": "outer_stream_materialization_required",
        "whole_zstd_materialize_seconds": materialize_seconds,
        "bytes_read_measurement": "unavailable",
        "bytes_read_unavailable_reason": "Python tarfile does not report physical archive bytes read",
    }
    if access_keys:
        timings: list[float] = []
        extracted_bytes: list[int] = []
        for corpus, record_id in access_keys:
            if (corpus, record_id) not in expected_keys:
                raise ValueError(f"access sample outside bundle scope: {(corpus, record_id)}")
            prefix = f"records/{corpus}/{record_id}/"
            started = time.perf_counter()
            total = 0
            with tarfile.open(tar_path, "r") as archive:
                targets = [member for member in archive.getmembers() if member.name.startswith(prefix)]
                for member in targets:
                    stream = archive.extractfile(member)
                    if stream is not None:
                        total += len(stream.read())
            if total == 0:
                raise ValueError(f"access sample had no tar artifacts: {(corpus, record_id)}")
            timings.append(time.perf_counter() - started)
            extracted_bytes.append(total)
        access.update(
            {
                "sample_records": len(timings),
                "raw_extract_seconds_median": statistics.median(timings),
                "raw_extract_seconds_p95": percentile(timings, 0.95),
                "requested_payload_bytes_median": statistics.median(extracted_bytes),
            }
        )
    return {
        "schema": SCHEMA,
        "bundle_id": f"{representation}:{scope}:canonical-tar-zstd19",
        "representation": representation,
        "scope": scope,
        "record_count": len(expected_keys),
        "statuses": dict(status_counts),
        "construction": {
            "kind": "canonical_ustar",
            "batch_index": "zaf-batch-index-v1",
            "outer": "zstd-1thread-19",
        },
        "logical": {
            "record_artifact_bytes": logical_bytes,
            "shared_or_index_bytes": len(index_bytes),
        },
        "physical": {
            "raw_bundle_path": result_relative(tar_path, output_prefix),
            "raw_bundle_bytes": tar_path.stat().st_size,
            "raw_bundle_sha256": sha256_file(tar_path),
            "whole_zstd_path": result_relative(zstd_path, output_prefix),
            "whole_zstd_bytes": zstd_path.stat().st_size,
            "whole_zstd_sha256": sha256_file(zstd_path),
        },
        "timing": {
            "tar_seconds": tar_seconds,
            "zstd19_seconds": zstd_seconds,
            "zstd_test_seconds": test_seconds,
        },
        "access": access,
        "validation": {
            "population_complete": True,
            "population_hash_bound": True,
            "inventory_reopened": True,
            "outer_roundtrip_hash_equal": True,
        },
    }


def transform_decompressed_tree(source_root: Path, destination_root: Path, *, output_suffix: str) -> None:
    for corpus in ("heterodimer", "homodimer"):
        source_corpus = source_root / corpus
        if not source_corpus.is_dir():
            continue
        for record in sorted(source_corpus.iterdir()):
            files = [path for path in record.iterdir() if path.is_file()]
            if len(files) != 1:
                raise ValueError(f"expected one compressed CIF per record: {record}")
            destination = destination_root / corpus / record.name
            destination.mkdir(parents=True, exist_ok=False)
            output = destination / f"{record.name.removesuffix('.zst').removesuffix('.gz')}{output_suffix}"
            decompress_to(files[0], output)


def transform_foldcomp_semantic(source_root: Path, destination_root: Path) -> None:
    for corpus in ("heterodimer", "homodimer"):
        source_corpus = source_root / corpus
        for record in sorted(source_corpus.iterdir()):
            destination = destination_root / corpus / record.name
            destination.mkdir(parents=True, exist_ok=False)
            for name in ("chain-A.fcz", "chain-B.fcz"):
                shutil.copyfile(record / name, destination / name)
            decompress_to(record / "semantic-association.json.zst", destination / "semantic-association.json")


def generate_archive_zaf(
    zbcif: Path,
    source_root: Path,
    destination_root: Path,
) -> dict[str, Any]:
    encode_seconds = 0.0
    decode_seconds = 0.0
    compare_seconds = 0.0
    records = 0
    for corpus in ("heterodimer", "homodimer"):
        for record in sorted((source_root / corpus).iterdir()):
            source_files = [path for path in record.iterdir() if path.is_file()]
            if len(source_files) != 1:
                raise ValueError(f"expected one source file: {record}")
            source = source_files[0]
            destination = destination_root / corpus / record.name
            destination.mkdir(parents=True, exist_ok=False)
            encoded = destination / f"{record.name.removesuffix('.cif.zst')}.archive.zaf"
            decoded = destination / "decoded.cif"
            elapsed, _, _ = run_checked(
                [str(zbcif), "zaf-encode", "--preset", "archive", "--shape", "auto", str(source), str(encoded)],
                timeout_seconds=600.0,
            )
            encode_seconds += elapsed
            elapsed, _, _ = run_checked([str(zbcif), "zaf-decode", str(encoded), str(decoded)], timeout_seconds=600.0)
            decode_seconds += elapsed
            elapsed, _, _ = run_checked(
                ["python3", str(COMPARE_CIF), str(source), str(decoded), "--label", "archive", "--allow-numeric-lexical-in", "atom_site"],
                timeout_seconds=600.0,
            )
            compare_seconds += elapsed
            decoded.unlink()
            records += 1
    return {
        "records": records,
        "encode_seconds": encode_seconds,
        "decode_seconds": decode_seconds,
        "semantic_compare_seconds": compare_seconds,
        "semantic_roundtrip_records": records,
    }


def zaf_block_name(path: Path) -> str:
    with path.open("rb") as stream:
        prefix = stream.read(8192)
    if len(prefix) < 12 or prefix[:4] != b"ZAF\x01":
        raise ValueError(f"not a standalone ZAF v1 file: {path}")
    cursor = 11
    length = 0
    shift = 0
    encoded_bytes = 0
    while True:
        if cursor >= len(prefix) or encoded_bytes == 10:
            raise ValueError(f"invalid ZAF block-name length: {path}")
        byte = prefix[cursor]
        cursor += 1
        encoded_bytes += 1
        length |= (byte & 0x7F) << shift
        if byte & 0x80 == 0:
            if encoded_bytes > 1 and byte == 0:
                raise ValueError(f"noncanonical ZAF block-name length: {path}")
            break
        shift += 7
    if length == 0 or length > 4096 or cursor + length > len(prefix):
        raise ValueError(f"invalid ZAF block name: {path}")
    try:
        return prefix[cursor : cursor + length].decode("utf-8")
    except UnicodeDecodeError as error:
        raise ValueError(f"invalid UTF-8 ZAF block name: {path}") from error


def foldcomp_native_database(
    foldcomp: Path,
    source_root: Path,
    direct_root: Path,
    output_prefix: Path,
    scratch_root: Path,
    *,
    scope: str,
    statuses: dict[RecordKey, str],
    expected_sources: dict[RecordKey, str],
    populations: dict[str, dict[str, Any]],
    access_keys: list[RecordKey] | None = None,
) -> dict[str, Any]:
    expected_keys = scope_keys(expected_sources, scope)
    scoped = {key: statuses[key] for key in expected_keys}
    if any(status != "success" for status in scoped.values()):
        raise ValueError(f"Foldcomp native database requires complete primary success: {scope}")
    output_prefix.parent.mkdir(parents=True, exist_ok=True)
    scratch_root.mkdir(parents=True, exist_ok=False)
    input_directory = scratch_root / "inputs"
    input_directory.mkdir()
    lookup_id_by_key: dict[RecordKey, str] = {}
    for key in sorted(expected_keys):
        corpus, source_name = key
        source_directory = source_root / corpus / source_name
        source_files = [path for path in source_directory.iterdir() if path.is_file()]
        if len(source_files) != 1:
            raise ValueError(f"Foldcomp database source missing: {key}")
        if not source_name.endswith(".cif.zst"):
            raise ValueError(f"Foldcomp database source name is not canonical CIF zstd: {source_name}")
        lookup_id = source_name.removesuffix(".cif.zst")
        validate_record_component(lookup_id, label="Foldcomp database lookup ID")
        if lookup_id in lookup_id_by_key.values():
            raise ValueError(f"duplicate Foldcomp database lookup ID: {lookup_id}")
        lookup_id_by_key[key] = lookup_id
        shutil.copyfile(source_files[0], input_directory / f"{lookup_id}.cif")

    database = append_suffix(output_prefix, ".db")
    compress_seconds, _, _ = run_checked(
        [str(foldcomp), "compress", "-t", "1", "-d", str(input_directory), str(database)],
        timeout_seconds=3600.0,
    )
    database_files = [database, Path(f"{database}.dbtype"), Path(f"{database}.index"), Path(f"{database}.lookup")]
    if any(not path.is_file() or path.is_symlink() for path in database_files):
        raise ValueError(f"Foldcomp database did not emit its four native files: {scope}")
    if Path(f"{database}.dbtype").read_bytes() != (12).to_bytes(4, "little"):
        raise ValueError(f"unexpected Foldcomp database type: {scope}")

    index_rows: list[tuple[int, int, int]] = []
    for line in Path(f"{database}.index").read_text().splitlines():
        fields = line.split("\t")
        if len(fields) != 3 or not all(field.isdecimal() for field in fields):
            raise ValueError(f"invalid Foldcomp database index row: {line!r}")
        index_rows.append(tuple(map(int, fields)))  # type: ignore[arg-type]
    lookup_rows: list[tuple[int, str]] = []
    for line in Path(f"{database}.lookup").read_text().splitlines():
        fields = line.split("\t")
        if len(fields) != 3 or not fields[0].isdecimal() or fields[2] != "0" or not fields[1]:
            raise ValueError(f"invalid Foldcomp database lookup row: {line!r}")
        lookup_rows.append((int(fields[0]), fields[1]))
    expected_entries = len(expected_keys) * 2
    if len(index_rows) != expected_entries or len(lookup_rows) != expected_entries:
        raise ValueError(f"Foldcomp database entry count mismatch: {scope}")
    if [row[0] for row in index_rows] != list(range(expected_entries)) or [row[0] for row in lookup_rows] != list(range(expected_entries)):
        raise ValueError(f"Foldcomp database keys are not canonical: {scope}")
    cursor = 0
    payload = database.read_bytes()
    payload_sha_by_name: dict[str, list[str]] = defaultdict(list)
    entry_keys_by_name: dict[str, list[int]] = defaultdict(list)
    for (key, offset, length), (lookup_key, name) in zip(index_rows, lookup_rows, strict=True):
        if key != lookup_key or offset != cursor or length <= 0 or offset + length > len(payload):
            raise ValueError(f"invalid Foldcomp database payload bounds: {scope}/{key}")
        payload_sha_by_name[name].append(hashlib.sha256(payload[offset : offset + length]).hexdigest())
        entry_keys_by_name[name].append(key)
        cursor += length
    if cursor != len(payload):
        raise ValueError(f"trailing Foldcomp database payload: {scope}")

    expected_lookup_ids = Counter(lookup_id_by_key.values())
    if Counter(name for _, name in lookup_rows) != Counter({name: count * 2 for name, count in expected_lookup_ids.items()}):
        raise ValueError(f"Foldcomp lookup names do not map each dimer twice: {scope}")
    for source_key, lookup_id in lookup_id_by_key.items():
        direct_directory = direct_root / source_key[0] / source_key[1]
        direct = [direct_directory / "native-outputA.fcz", direct_directory / "native-outputB.fcz"]
        if any(not path.is_file() for path in direct):
            raise ValueError(f"missing staged direct FCZ for database validation: {source_key}")
        expected_hashes = [sha256_file(path) for path in direct]
        if payload_sha_by_name.get(lookup_id, []) != expected_hashes:
            raise ValueError(f"Foldcomp database payload does not preserve direct A-then-B FCZ order: {source_key}")
        entry_keys = entry_keys_by_name.get(lookup_id, [])
        if len(entry_keys) != 2 or entry_keys[1] != entry_keys[0] + 1:
            raise ValueError(f"Foldcomp database dimer entries are not an adjacent A/B pair: {source_key}")

    check_seconds, _, _ = run_checked(
        [str(foldcomp), "check", "-t", "1", str(database)],
        timeout_seconds=1800.0,
    )
    repeat_database = scratch_root / "repeat.db"
    repeat_seconds, _, _ = run_checked(
        [str(foldcomp), "compress", "-t", "1", "-d", str(input_directory), str(repeat_database)],
        timeout_seconds=3600.0,
    )
    repeat_files = [
        repeat_database,
        Path(f"{repeat_database}.dbtype"),
        Path(f"{repeat_database}.index"),
        Path(f"{repeat_database}.lookup"),
    ]
    if any(not path.is_file() or path.is_symlink() for path in repeat_files):
        raise ValueError(f"Foldcomp database deterministic repeat is incomplete: {scope}")
    if [sha256_file(path) for path in repeat_files] != [sha256_file(path) for path in database_files]:
        raise ValueError(f"Foldcomp database output is not deterministic: {scope}")
    tar_path = append_suffix(output_prefix, ".db.tar")
    with tarfile.open(tar_path, "w", format=tarfile.USTAR_FORMAT) as archive:
        for path in sorted(database_files, key=lambda value: value.name):
            info = archive.gettarinfo(str(path), arcname=path.name)
            info.mode = 0o644
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mtime = 0
            with path.open("rb") as stream:
                archive.addfile(info, stream)
    expected_database_files = sorted(database_files, key=lambda value: value.name)
    with tarfile.open(tar_path, "r") as archive:
        reopened = archive.getmembers()
        if [member.name for member in reopened] != [path.name for path in expected_database_files]:
            raise ValueError(f"Foldcomp native database tar inventory/order mismatch: {scope}")
        for member, path in zip(reopened, expected_database_files, strict=True):
            if (
                not member.isfile()
                or member.mode != 0o644
                or member.uid != 0
                or member.gid != 0
                or member.uname != ""
                or member.gname != ""
                or member.mtime != 0
                or member.size != path.stat().st_size
            ):
                raise ValueError(f"noncanonical Foldcomp native database tar member: {scope}/{path.name}")
            stream = archive.extractfile(member)
            if stream is None:
                raise ValueError(f"missing Foldcomp native database tar member: {scope}/{path.name}")
            digest = hashlib.sha256()
            while chunk := stream.read(1 << 20):
                digest.update(chunk)
            if digest.hexdigest() != sha256_file(path):
                raise ValueError(f"Foldcomp native database tar content mismatch: {scope}/{path.name}")
    outer = append_suffix(output_prefix, ".db.tar.zst")
    outer_seconds, _, _ = run_checked(
        ["zstd", "-q", "-T1", "-19", "-f", str(tar_path), "-o", str(outer)],
        timeout_seconds=1800.0,
    )
    materialized = scratch_root / "materialized.tar"
    materialize_seconds, _, _ = run_checked(
        ["zstd", "-q", "-d", "-f", str(outer), "-o", str(materialized)],
        timeout_seconds=1800.0,
    )
    if sha256_file(materialized) != sha256_file(tar_path):
        raise ValueError(f"Foldcomp database outer round-trip mismatch: {scope}")
    materialized.unlink()

    access: dict[str, Any] = {
        "raw_bundle_class": "native_indexed",
        "whole_zstd_class": "outer_stream_materialization_required",
        "whole_zstd_materialize_seconds": materialize_seconds,
        "bytes_read_measurement": "unavailable",
        "bytes_read_unavailable_reason": "Foldcomp does not report database pages physically read",
    }
    if access_keys:
        timings: list[float] = []
        requested: list[int] = []
        access_root = scratch_root / "access"
        access_root.mkdir()
        for number, source_key in enumerate(access_keys):
            lookup_id = lookup_id_by_key.get(source_key)
            if lookup_id is None:
                raise ValueError(f"Foldcomp database access key missing: {source_key}")
            id_list = access_root / f"{number}.ids"
            entry_keys = entry_keys_by_name[lookup_id]
            id_list.write_text("".join(f"{key}\n" for key in entry_keys))
            destination = access_root / f"{number}.out"
            elapsed, _, _ = run_checked(
                [
                    str(foldcomp),
                    "decompress",
                    "-t",
                    "1",
                    "--id-list",
                    str(id_list),
                    "--id-mode",
                    "0",
                    str(database),
                    str(destination),
                ],
                timeout_seconds=300.0,
            )
            for entry_key, expected_chain in zip(entry_keys, ("A", "B"), strict=True):
                decoded = destination / f"{entry_key}.pdb"
                if not decoded.is_file() or decoded.stat().st_size == 0:
                    raise ValueError(f"Foldcomp database key access emitted no decoded chain: {source_key}/{entry_key}")
                atom_lines = [line for line in decoded.read_text().splitlines() if line.startswith(("ATOM  ", "HETATM"))]
                if not atom_lines or {line[21:22] for line in atom_lines} != {expected_chain}:
                    raise ValueError(f"Foldcomp database key access changed A/B chain identity: {source_key}/{entry_key}")
            timings.append(elapsed)
            requested.append(sum(index_rows[key][2] for key, name in lookup_rows if name == lookup_id))
        access.update(
            {
                "sample_records": len(timings),
                "raw_extract_seconds_median": statistics.median(timings),
                "raw_extract_seconds_p95": percentile(timings, 0.95),
                "requested_payload_bytes_median": statistics.median(requested),
            }
        )

    native_bytes = sum(path.stat().st_size for path in database_files)
    return {
        "schema": SCHEMA,
        "bundle_id": f"foldcomp_native_database:{scope}:native-db-zstd19",
        "representation": "foldcomp_native_database",
        "scope": scope,
        "record_count": len(expected_keys),
        "statuses": {"success": len(expected_keys)},
        "construction": {
            "kind": "native_foldcomp_database",
            "outer": "zstd-1thread-19",
            "database_entries": expected_entries,
            "native_file_count": 4,
        },
        "logical": {
            "record_artifact_bytes": database.stat().st_size,
            "shared_or_index_bytes": native_bytes - database.stat().st_size,
            "native_database_files_bytes": native_bytes,
        },
        "population": {
            corpus: populations[corpus]
            for corpus in (("heterodimer", "homodimer") if scope == "combined" else (scope,))
        },
        "physical": {
            "native_artifacts": [
                {
                    "path": result_relative(path, output_prefix),
                    "bytes": path.stat().st_size,
                    "sha256": sha256_file(path),
                }
                for path in expected_database_files
            ],
            "native_artifacts_bytes": native_bytes,
            "transfer_bundle_path": result_relative(tar_path, output_prefix),
            "transfer_bundle_bytes": tar_path.stat().st_size,
            "transfer_bundle_sha256": sha256_file(tar_path),
            "whole_zstd_path": result_relative(outer, output_prefix),
            "whole_zstd_bytes": outer.stat().st_size,
            "whole_zstd_sha256": sha256_file(outer),
        },
        "timing": {
            "compress_seconds": compress_seconds,
            "check_seconds": check_seconds,
            "deterministic_repeat_seconds": repeat_seconds,
            "outer_zstd19_seconds": outer_seconds,
            "outer_materialize_seconds": materialize_seconds,
        },
        "access": access,
        "validation": {
            "population_complete": True,
            "inventory_reopened": True,
            "outer_roundtrip_hash_equal": True,
            "foldcomp_check_full": True,
            "database_entry_count": expected_entries,
            "lookup_each_dimer_twice": True,
            "payload_hashes_match_direct_fcz_in_a_then_b_order": True,
            "dimer_entries_adjacent": True,
            "deterministic_repeat_byte_identical": True,
            **({"access_sample_a_b_chain_identity_equal": True} if access_keys else {}),
        },
    }


def zafc_collection(
    zbcif: Path,
    source_root: Path,
    output_prefix: Path,
    scratch_root: Path,
    *,
    representation: str,
    scope: str,
    templates: str,
    expected_sources: dict[RecordKey, str],
    populations: dict[str, dict[str, Any]],
    access_keys: list[RecordKey] | None = None,
) -> dict[str, Any]:
    records = record_directories(source_root, scope)
    expected_keys = scope_keys(expected_sources, scope)
    actual_keys = {(corpus, directory.name) for corpus, directory in records}
    if actual_keys != expected_keys:
        raise ValueError(f"ZAFC population mismatch: {representation}/{scope}")
    inputs_by_source: dict[RecordKey, Path] = {}
    inputs_by_id: dict[str, Path] = {}
    for corpus, record in records:
        candidates = [path for path in record.iterdir() if path.is_file() and path.suffix == ".zaf"]
        if len(candidates) != 1:
            raise ValueError(f"ZAFC expects one ZAF per record: {record}")
        source_key = (corpus, record.name)
        standalone_id = zaf_block_name(candidates[0])
        validate_record_component(standalone_id, label="ZAFC standalone record ID")
        if standalone_id in inputs_by_id:
            raise ValueError(f"duplicate ZAFC standalone record ID: {standalone_id}")
        inputs_by_source[source_key] = candidates[0]
        inputs_by_id[standalone_id] = candidates[0]
    inputs = sorted(inputs_by_id.values())
    output_prefix.parent.mkdir(parents=True, exist_ok=True)
    scratch_root.mkdir(parents=True, exist_ok=False)
    input_list = scratch_root / "inputs.txt"
    input_list.write_text("".join(f"{path}\n" for path in inputs))
    collection = append_suffix(output_prefix, ".zafc")
    outer = append_suffix(output_prefix, ".zafc.zst")
    pack_seconds, _, _ = run_checked(
        [str(zbcif), "zaf-collect", "pack", "--templates", templates, "--input-list", str(input_list), str(collection)],
        timeout_seconds=1800.0,
    )
    verify_seconds, _, _ = run_checked(
        [str(zbcif), "zaf-collect", "verify", "--full", str(collection)],
        timeout_seconds=1800.0,
    )
    _, list_stdout, _ = run_checked([str(zbcif), "zaf-collect", "list", "--long", str(collection)])
    list_text = list_stdout.decode()
    list_path = scratch_root / "list.txt"
    list_path.write_text(list_text)
    counters: dict[str, int] = {}
    record_ids: list[str] = []
    for line in list_text.splitlines():
        if "\t" in line:
            record_ids.append(line.split("\t", 1)[0])
        elif ":" in line:
            key, value = line.split(":", 1)
            if value.strip().isdigit():
                counters[key.strip()] = int(value.strip())
    if (
        counters.get("record_count") != len(records)
        or len(record_ids) != len(records)
        or set(record_ids) != set(inputs_by_id)
        or record_ids != sorted(record_ids)
    ):
        raise ValueError(f"ZAFC record count mismatch: {representation}/{scope}")
    outer_seconds, _, _ = run_checked(
        ["zstd", "-q", "-T1", "-19", "-f", str(collection), "-o", str(outer)],
        timeout_seconds=1800.0,
    )
    outer_test_seconds, _, _ = run_checked(["zstd", "-q", "-t", str(outer)], timeout_seconds=1800.0)
    materialized = scratch_root / "materialized.zafc"
    outer_materialize_seconds, _, _ = run_checked(
        ["zstd", "-q", "-d", "-f", str(outer), "-o", str(materialized)],
        timeout_seconds=1800.0,
    )
    if sha256_file(materialized) != sha256_file(collection):
        raise ValueError(f"ZAFC outer zstd round-trip mismatch: {representation}/{scope}")
    materialized.unlink()
    access: dict[str, Any] = {
        "raw_bundle_class": "native_indexed",
        "whole_zstd_class": "outer_stream_materialization_required",
        "whole_zstd_materialize_seconds": outer_materialize_seconds,
        "bytes_read_measurement": "unavailable",
        "bytes_read_unavailable_reason": "zaf-collect CLI does not expose physical positional-read byte counts",
    }
    if access_keys:
        selected: list[tuple[str, Path]] = []
        for key in access_keys:
            input_path = inputs_by_source.get(key)
            if input_path is None:
                raise ValueError(f"ZAFC access source key missing: {representation}/{key}")
            selected.append((zaf_block_name(input_path), input_path))
        timings: list[float] = []
        requested: list[int] = []
        extract_root = scratch_root / "extracts"
        extract_root.mkdir()
        for record_id, input_path in selected:
            extracted = extract_root / f"{len(timings)}.zaf"
            elapsed, _, _ = run_checked(
                [str(zbcif), "zaf-collect", "extract", str(collection), record_id, str(extracted)],
                timeout_seconds=300.0,
            )
            timings.append(elapsed)
            if sha256_file(input_path) != sha256_file(extracted):
                raise ValueError(f"ZAFC extracted standalone mismatch: {representation}/{record_id}")
            requested.append(extracted.stat().st_size)
        access.update(
            {
                "sample_records": len(selected),
                "raw_extract_seconds_median": statistics.median(timings),
                "raw_extract_seconds_p95": percentile(timings, 0.95),
                "requested_payload_bytes_median": statistics.median(requested),
                "byte_identical_extracts": len(selected),
            }
        )
    return {
        "schema": SCHEMA,
        "bundle_id": f"{representation}:{scope}:zafc:{templates}",
        "representation": representation,
        "scope": scope,
        "record_count": len(records),
        "statuses": {"success": len(records)},
        "construction": {
            "kind": "native_zafc",
            "templates": templates,
            "outer": "zstd-1thread-19",
        },
        "logical": {
            "record_artifact_bytes": 0,
            "shared_or_index_bytes": 0,
            "standalone_input_bytes": sum(path.stat().st_size for path in inputs),
            "template_count": counters.get("template_count"),
            "partition_measurement": "unavailable_native_container_total_only",
        },
        "population": {
            corpus: populations[corpus]
            for corpus in (("heterodimer", "homodimer") if scope == "combined" else (scope,))
        },
        "physical": {
            "raw_bundle_path": result_relative(collection, output_prefix),
            "raw_bundle_bytes": collection.stat().st_size,
            "raw_bundle_sha256": sha256_file(collection),
            "whole_zstd_path": result_relative(outer, output_prefix),
            "whole_zstd_bytes": outer.stat().st_size,
            "whole_zstd_sha256": sha256_file(outer),
        },
        "timing": {
            "pack_seconds": pack_seconds,
            "verify_full_seconds": verify_seconds,
            "outer_zstd19_seconds": outer_seconds,
            "outer_zstd_test_seconds": outer_test_seconds,
            "outer_zstd_materialize_seconds": outer_materialize_seconds,
        },
        "access": access,
        "validation": {
            "population_complete": True,
            "population_hash_bound": True,
            "inventory_reopened": True,
            "outer_roundtrip_hash_equal": True,
            "zafc_verify_full": True,
            "record_ids_match_inputs": True,
            "access_sample_semantic_equal": True,
        },
    }


def load_records(path: Path) -> list[dict[str, Any]]:
    return [json.loads(line) for line in path.read_text().splitlines() if line]


def status_map(
    records: list[dict[str, Any]],
    adapter: str,
    *,
    track: str = "native",
    use_source_fallback: bool = False,
) -> dict[RecordKey, str]:
    output: dict[RecordKey, str] = {}
    for record in records:
        if record["adapter"] != adapter:
            continue
        key = (record["corpus"], record["source_name"])
        if key in output:
            raise ValueError(f"duplicate adapter status: {adapter}/{key}")
        success = (
            record["primary_status"] == "success"
            if track == "native"
            else record["semantic_normalized"]["status"] == "success"
        )
        output[key] = "success" if success else ("fallback" if use_source_fallback else "failed")
    return output


def semantic_distortion(records: list[dict[str, Any]], adapter: str, scope: str) -> dict[str, Any] | None:
    values = []
    for record in records:
        if record["adapter"] != adapter or (scope != "combined" and record["corpus"] != scope):
            continue
        semantic = record["semantic_normalized"]
        if semantic["status"] == "success":
            values.append(semantic["distortion"])
    expected = sum(1 for record in records if record["adapter"] == adapter and (scope == "combined" or record["corpus"] == scope))
    if len(values) != expected or not values:
        return None
    atoms = sum(value.get("atom_count", value.get("source_atom_count")) for value in values)
    sum_squared = sum(value["sum_squared_distance_angstrom2"] for value in values)
    return {
        "coordinate_exact_records": sum(bool(value["coordinate_exact"]) for value in values),
        "atom_weighted_rmsd_angstrom": math.sqrt(sum_squared / atoms),
        "max_axis_error_angstrom": max(value["max_axis_error_angstrom"] for value in values),
        "max_distance_error_angstrom": max(value["max_distance_error_angstrom"] for value in values),
    }


def native_claim(
    records: list[dict[str, Any]],
    adapter: str,
    scope: str,
    *,
    included: bool,
) -> dict[str, Any]:
    selected = [
        record
        for record in records
        if record["adapter"] == adapter and (scope == "combined" or record["corpus"] == scope)
    ]
    if not selected:
        raise ValueError(f"missing records for native claim: {adapter}/{scope}")
    statuses = Counter(record["primary_status"] for record in selected)
    successes = statuses.get("success", 0)
    semantic_scopes = {record["semantic_scope"] for record in selected}
    if len(semantic_scopes) != 1:
        raise ValueError(f"inconsistent native semantic scope: {adapter}/{scope}")
    return {
        "included": included,
        "semantic_scope": semantic_scopes.pop() if included else "semantic-normalized construction only; not a Track A native bundle",
        "attempted_records": len(selected),
        "primary_statuses": dict(statuses),
        "primary_success_records": successes,
        "fallback_records": len(selected) - successes if included else 0,
        "population_transfer_complete": included,
    }


def semantic_claim(
    records: list[dict[str, Any]],
    populations: dict[str, dict[str, Any]],
    adapter: str,
    scope: str,
    *,
    target_profile: str,
    fidelity: str,
    validator: str,
) -> dict[str, Any]:
    selected = [
        record
        for record in records
        if record["adapter"] == adapter and (scope == "combined" or record["corpus"] == scope)
    ]
    successful = [record for record in selected if record["semantic_normalized"]["status"] == "success"]
    population = populations[scope]
    complete = len(successful) == len(selected) == population["records"]
    rankable = complete and fidelity != "lossy_unbounded"
    validation_passed = complete and all(
        record["semantic_normalized"].get("independent_validation", {}).get("ordered_identity_equal") is True
        for record in successful
    )
    claim: dict[str, Any] = {
        "target_profile": target_profile,
        "fidelity": fidelity,
        "attempted_records": len(selected),
        "semantic_success_records": len(successful),
        "population_ordered_names_sha256": population["ordered_names_sha256"],
        "population_ordered_names_and_content_sha256": population["ordered_names_and_content_sha256"],
        "population_coverage_complete": complete,
        "rankable": rankable,
        "independent_validation": {
            "validator": validator,
            "passed": validation_passed,
            "ordered_identity_equal": validation_passed,
            "coordinates_decoded_from_counted_artifacts": validation_passed,
            "counted_artifacts_self_contained": validation_passed,
        },
    }
    distortion = semantic_distortion(records, adapter, scope)
    if distortion is not None:
        claim["distortion"] = distortion
    if not rankable:
        claim["non_rankable_reason"] = (
            "unbounded lossy fidelity is not size-ranked"
            if fidelity == "lossy_unbounded"
            else "semantic coverage is incomplete"
        )
    return claim


def attach_comparison_claims(
    rows: list[dict[str, Any]],
    records: list[dict[str, Any]],
    populations: dict[str, dict[str, Any]],
) -> None:
    native_adapters = {
        "source_delivered": "source_cif_zst",
        "source_plain_cif": "source_cif_zst",
        "zaf_exact_minimal": "zaf_exact_minimal",
        "zafq_grid_0.02": "zafq_grid_0.02",
        "foldcomp_direct_batch": "foldcomp_split_ab",
        "foldcomp_native_database": "foldcomp_split_ab",
        "pic_native_batch": "pic_lossy",
        "pdc_native_practical_batch": "pdc_lossless",
        "protestar_native_practical_batch": "protestar_lossless",
        "zaf_archive": "source_cif_zst",
        "zafc_archive_auto": "source_cif_zst",
        "zafc_archive_none": "source_cif_zst",
        "zafc_minimal_auto": "zaf_exact_minimal",
    }
    semantic_specs = {
        "source_coordinate_profile": ("source_cif_zst", "exact", "coordinate-profile CIF parser"),
        "zaf_exact_minimal": ("zaf_exact_minimal", "exact", "zbcif zaf-decode"),
        "zafc_minimal_auto": ("zaf_exact_minimal", "exact", "zaf-collect extract + zaf-decode"),
        "zafq_grid_0.02": ("zafq_grid_0.02", "bounded_grid_0.02", "zbcif zafq-decode"),
        "foldcomp_semantic_batch": ("foldcomp_split_ab", "lossy_unbounded", "Foldcomp counted A/B decode + order correction"),
        "pic_semantic_batch": ("pic_lossy", "lossy_unbounded", "PIC.py -dk"),
    }
    archive_semantic = {"source_delivered", "source_plain_cif", "zaf_archive", "zafc_archive_auto", "zafc_archive_none"}
    for row in rows:
        representation = row["representation"]
        scope = row["scope"]
        adapter = native_adapters.get(representation)
        claim_adapter = adapter or semantic_specs.get(representation, ("source_cif_zst", "", ""))[0]
        native = native_claim(records, claim_adapter, scope, included=adapter is not None)
        if representation == "foldcomp_native_database":
            native["semantic_scope"] = (
                "two ordered single-chain FCZ entries per AF2 dimer; A/B association is encoded by adjacent "
                "database keys and duplicate lookup ID, with no per-record sidecar"
            )
        semantic: list[dict[str, Any]] = []
        if representation in semantic_specs:
            semantic_adapter, fidelity, validator = semantic_specs[representation]
            semantic.append(
                semantic_claim(
                    records,
                    populations,
                    semantic_adapter,
                    scope,
                    target_profile="ordered_atom_identity_cartesian_v1",
                    fidelity=fidelity,
                    validator=validator,
                )
            )
        if representation in archive_semantic:
            population = populations[scope]
            semantic.append(
                {
                    "target_profile": "modelcif_archive_semantic_v1",
                    "fidelity": "exact",
                    "attempted_records": population["records"],
                    "semantic_success_records": population["records"],
                    "population_ordered_names_sha256": population["ordered_names_sha256"],
                    "population_ordered_names_and_content_sha256": population["ordered_names_and_content_sha256"],
                    "population_coverage_complete": True,
                    "rankable": True,
                    "independent_validation": {
                        "validator": "source identity or compare_cif.py archive semantic round-trip",
                        "passed": True,
                        "modelcif_semantics_equal": True,
                        "numeric_lexical_normalization_allowed": True,
                    },
                }
            )
        row["comparison_claims"] = {"native_practical": native, "semantic_normalized": semantic}


def schema_validator() -> jsonschema.Draft202012Validator:
    schema = json.loads(WHOLE_BATCH_SCHEMA.read_text())
    jsonschema.Draft202012Validator.check_schema(schema)
    return jsonschema.Draft202012Validator(schema)


def validate_schema_document(validator: jsonschema.Draft202012Validator, value: Any, *, label: str) -> None:
    errors = sorted(validator.iter_errors(value), key=lambda error: list(error.absolute_path))
    if errors:
        location = "/".join(str(part) for part in errors[0].absolute_path)
        raise ValueError(f"JSON Schema validation failed for {label} at {location}: {errors[0].message}")


def validate_rows(
    rows: list[dict[str, Any]],
    populations: dict[str, dict[str, Any]],
    output: Path,
    validator: jsonschema.Draft202012Validator,
    *,
    foldcomp_database_expected: bool,
) -> None:
    bundle_ids = [row["bundle_id"] for row in rows]
    if len(bundle_ids) != len(set(bundle_ids)):
        raise ValueError("duplicate whole-batch bundle ID")
    pairs = [(row["representation"], row["scope"]) for row in rows]
    if len(pairs) != len(set(pairs)):
        raise ValueError("duplicate whole-batch representation/scope")
    expected_all_scopes = {
        "source_delivered",
        "source_plain_cif",
        "source_coordinate_profile",
        "zaf_exact_minimal",
        "zafq_grid_0.02",
        "foldcomp_direct_batch",
        "foldcomp_semantic_batch",
        "pic_native_batch",
        "pic_semantic_batch",
        "pdc_native_practical_batch",
        "protestar_native_practical_batch",
        "zaf_archive",
        "zafc_minimal_auto",
        "zafc_archive_auto",
    }
    if foldcomp_database_expected:
        expected_all_scopes.add("foldcomp_native_database")
    expected_pairs = {
        (representation, scope)
        for representation in expected_all_scopes
        for scope in ("heterodimer", "homodimer", "combined")
    }
    expected_pairs.add(("zafc_archive_none", "combined"))
    if set(pairs) != expected_pairs:
        missing = sorted(expected_pairs - set(pairs))
        extra = sorted(set(pairs) - expected_pairs)
        raise ValueError(f"whole-batch representation matrix mismatch: missing={missing[:3]} extra={extra[:3]}")

    resolved_output = output.resolve(strict=True)
    for position, row in enumerate(rows):
        validate_schema_document(validator, row, label=f"bundle row {position}")
        population = populations[row["scope"]]
        if row["record_count"] != population["records"]:
            raise ValueError(f"bundle population count mismatch: {row['bundle_id']}")
        if sum(row["statuses"].values()) != row["record_count"]:
            raise ValueError(f"bundle status arithmetic mismatch: {row['bundle_id']}")
        if not all(row["validation"].get(name) is True for name in (
            "population_complete", "inventory_reopened", "outer_roundtrip_hash_equal"
        )):
            raise ValueError(f"bundle validation incomplete: {row['bundle_id']}")

        artifacts: list[tuple[str, int, str]] = []
        physical = row["physical"]
        if "raw_bundle_path" in physical:
            artifacts.append((physical["raw_bundle_path"], physical["raw_bundle_bytes"], physical["raw_bundle_sha256"]))
        else:
            native_total = sum(item["bytes"] for item in physical["native_artifacts"])
            if native_total != physical["native_artifacts_bytes"]:
                raise ValueError(f"native artifact size arithmetic mismatch: {row['bundle_id']}")
            artifacts.extend((item["path"], item["bytes"], item["sha256"]) for item in physical["native_artifacts"])
        if "transfer_bundle_path" in physical:
            artifacts.append(
                (physical["transfer_bundle_path"], physical["transfer_bundle_bytes"], physical["transfer_bundle_sha256"])
            )
        artifacts.append((physical["whole_zstd_path"], physical["whole_zstd_bytes"], physical["whole_zstd_sha256"]))
        for path_text, expected_bytes, expected_sha256 in artifacts:
            relative = Path(path_text)
            if relative.is_absolute() or ".." in relative.parts:
                raise ValueError(f"unsafe physical artifact path: {relative}")
            candidate = output / relative
            if candidate.is_symlink():
                raise ValueError(f"physical artifact is a symlink: {relative}")
            resolved = candidate.resolve(strict=True)
            if not resolved.is_relative_to(resolved_output) or not resolved.is_file():
                raise ValueError(f"physical artifact escapes result directory: {relative}")
            if resolved.stat().st_size != expected_bytes:
                raise ValueError(f"physical artifact size mismatch: {relative}")
            if sha256_file(resolved) != expected_sha256:
                raise ValueError(f"physical artifact SHA-256 mismatch: {relative}")

        native = row["comparison_claims"]["native_practical"]
        if native["attempted_records"] != population["records"]:
            raise ValueError(f"native claim population mismatch: {row['bundle_id']}")
        if sum(native["primary_statuses"].values()) != native["attempted_records"]:
            raise ValueError(f"native primary-status arithmetic mismatch: {row['bundle_id']}")
        if native["primary_success_records"] != native["primary_statuses"].get("success", 0):
            raise ValueError(f"native primary-success mismatch: {row['bundle_id']}")
        if native["included"]:
            if native["primary_success_records"] + native["fallback_records"] != row["record_count"]:
                raise ValueError(f"native fallback arithmetic mismatch: {row['bundle_id']}")
            if (
                row["statuses"].get("success", 0) != native["primary_success_records"]
                or row["statuses"].get("fallback", 0) != native["fallback_records"]
            ):
                raise ValueError(f"bundle statuses differ from native claim: {row['bundle_id']}")
            if not native["population_transfer_complete"]:
                raise ValueError(f"included native claim is incomplete: {row['bundle_id']}")
        elif native["fallback_records"] != 0 or native["population_transfer_complete"]:
            raise ValueError(f"excluded native claim reports transfer coverage: {row['bundle_id']}")

        for semantic in row["comparison_claims"]["semantic_normalized"]:
            if semantic["attempted_records"] != population["records"]:
                raise ValueError(f"semantic attempted population mismatch: {row['bundle_id']}")
            if (
                semantic["population_ordered_names_sha256"] != population["ordered_names_sha256"]
                or semantic["population_ordered_names_and_content_sha256"]
                != population["ordered_names_and_content_sha256"]
            ):
                raise ValueError(f"semantic population hash mismatch: {row['bundle_id']}")
            complete = semantic["semantic_success_records"] == population["records"]
            if semantic["population_coverage_complete"] != complete:
                raise ValueError(f"semantic coverage arithmetic mismatch: {row['bundle_id']}")
            if semantic["rankable"] and (
                not complete
                or semantic["fidelity"] == "lossy_unbounded"
                or semantic["independent_validation"]["passed"] is not True
            ):
                raise ValueError(f"invalid rankable semantic claim: {row['bundle_id']}")


def validate_reference_provenance(reference_manifest: dict[str, Any], zbcif: Path) -> dict[str, str]:
    binaries = reference_manifest["binaries"]
    recorded_zbcif = binaries["zbcif"]
    if recorded_zbcif is None or recorded_zbcif["sha256"] != sha256_file(zbcif):
        raise ValueError("whole-batch zbcif differs from the record benchmark binary")
    support: dict[str, str] = {
        "benchmark_reference_collections.py": sha256_file(Path(__file__).resolve()),
        "benchmark_reference_collections.sh": sha256_file(REPOSITORY / "scripts/benchmark-reference-collections.sh"),
        "benchmark_reference_codecs.py": sha256_file(REFERENCE_SCRIPT),
        "bounded_subprocess.py": sha256_file(BOUNDED_SUBPROCESS),
        "compare_cif.py": sha256_file(COMPARE_CIF),
        "zaf_whole_batch_comparison_v1.schema.json": sha256_file(WHOLE_BATCH_SCHEMA),
    }
    for name, identity in reference_manifest.get("reproducibility_files", {}).items():
        path = Path(identity["path"])
        if not path.is_file() or path.is_symlink() or sha256_file(path) != identity["sha256"]:
            raise ValueError(f"record benchmark support-file provenance mismatch: {name}")
        support[f"record_benchmark/{name}"] = identity["sha256"]
    if reference_manifest.get("script_sha256") != support["benchmark_reference_codecs.py"]:
        raise ValueError("record benchmark script hash differs from the executed support file")
    for name, identity in binaries.items():
        if identity is None:
            continue
        path = Path(identity["path"])
        if not path.is_file() or path.is_symlink() or sha256_file(path) != identity["sha256"]:
            raise ValueError(f"record benchmark binary provenance mismatch: {name}")
    return support


def render_report(rows: list[dict[str, Any]], manifest: dict[str, Any]) -> str:
    combined = [row for row in rows if row["scope"] == "combined"]
    lines = [
        "# Whole-batch reference codec comparison",
        "",
        f"Population: {manifest['sample_size_per_corpus']} heterodimers + {manifest['sample_size_per_corpus']} homodimers; seed `{manifest['seed']:#x}`.",
        "",
        "| scope | records | ordered names SHA-256 | ordered names + source content SHA-256 |",
        "|---|---:|---|---|",
    ]
    for scope in ("heterodimer", "homodimer", "combined"):
        population = manifest["populations"][scope]
        lines.append(
            f"| {scope} | {population['records']} | `{population['ordered_names_sha256']}` | "
            f"`{population['ordered_names_and_content_sha256']}` |"
        )
    lines.extend([
        "",
        "## Reproducibility",
        "",
        f"- zstd: `{manifest['outer_compression']['version']}`; level 19; one worker.",
        f"- zbcif SHA-256: `{manifest['tools']['zbcif']['sha256']}`.",
        f"- reference codec versions: `{json.dumps(manifest['tools'].get('reference_versions', {}), sort_keys=True)}`.",
        "- canonical tar: POSIX USTAR; one batch index; bytewise member order; mode 0644; uid/gid/mtime zero.",
        "",
        "Headline sizes below are physical one-batch files, not sums of per-record packages.",
        "",
        "## Native/practical whole-batch transfer",
        "",
        "| representation | native semantic scope | success/fallback | record artifacts (B) | shared/index (B) | native/raw batch (B) | whole zstd-19 (B) | raw / outer access |",
        "|---|---|---:|---:|---:|---:|---:|---|",
    ])
    native_names = (
        "source_delivered",
        "source_plain_cif",
        "zaf_exact_minimal",
        "zafc_minimal_auto",
        "zafq_grid_0.02",
        "foldcomp_direct_batch",
        "foldcomp_native_database",
        "pic_native_batch",
        "pdc_native_practical_batch",
        "protestar_native_practical_batch",
    )
    for name in native_names:
        matches = [row for row in combined if row["representation"] == name]
        if not matches:
            continue
        row = matches[0]
        native = row["comparison_claims"]["native_practical"]
        lines.append(
            f"| {name} | {native['semantic_scope']} | {native['primary_success_records']}/{native['fallback_records']} | "
            f"{row['logical']['record_artifact_bytes']} | {row['logical']['shared_or_index_bytes']} | "
            f"{row['physical'].get('native_artifacts_bytes', row['physical'].get('raw_bundle_bytes'))} | "
            f"{row['physical']['whole_zstd_bytes']} | "
            f"{row['access']['raw_bundle_class']} / {row['access']['whole_zstd_class']} |"
        )
    lines.extend(
        [
            "",
            "### Per-corpus native/practical diagnostics",
            "",
            "| scope | representation | success/fallback | native/raw batch (B) | whole zstd-19 (B) |",
            "|---|---|---:|---:|---:|",
        ]
    )
    for scope in ("heterodimer", "homodimer"):
        scoped = [row for row in rows if row["scope"] == scope]
        for name in native_names:
            matches = [row for row in scoped if row["representation"] == name]
            if not matches:
                continue
            row = matches[0]
            native = row["comparison_claims"]["native_practical"]
            lines.append(
                f"| {scope} | {name} | {native['primary_success_records']}/{native['fallback_records']} | "
                f"{row['physical'].get('native_artifacts_bytes', row['physical'].get('raw_bundle_bytes'))} | "
                f"{row['physical']['whole_zstd_bytes']} |"
            )
    lines.extend(
        [
            "",
            "## Exact full-ModelCIF archive profile",
            "",
            "| representation | semantics | raw bundle (B) | whole transfer zstd-19 (B) | raw access |",
            "|---|---|---:|---:|---|",
        ]
    )
    for name in ("source_plain_cif", "zaf_archive", "zafc_archive_auto", "zafc_archive_none"):
        matches = [row for row in combined if row["representation"] == name]
        if not matches:
            continue
        row = matches[0]
        semantics = "ModelCIF semantic exact (atom_site numeric lexical normalization allowed)"
        access = row["access"]["raw_bundle_class"]
        lines.append(
            f"| {name} | {semantics} | {row['physical']['raw_bundle_bytes']} | {row['physical']['whole_zstd_bytes']} | {access} |"
        )
    lines.extend(
        [
            "",
            "## Ordered atom identity + Cartesian profile",
            "",
            "| representation | fidelity | success/N | whole batch (B) | RMSD (Å) | max atom error (Å) | rankable / reason |",
            "|---|---|---:|---:|---:|---:|---|",
        ]
    )
    semantic_names = (
        ("source_coordinate_profile", "exact", "source_cif_zst"),
        ("zaf_exact_minimal", "exact", "zaf_exact_minimal"),
        ("zafc_minimal_auto", "exact", "zaf_exact_minimal"),
        ("zafq_grid_0.02", "bounded_grid_0.02", "zafq_grid_0.02"),
        ("foldcomp_semantic_batch", "lossy_unbounded", "foldcomp_split_ab"),
        ("pic_semantic_batch", "lossy_unbounded", "pic_lossy"),
    )
    for name, fidelity, adapter in semantic_names:
        matches = [row for row in combined if row["representation"] == name]
        if not matches:
            continue
        row = matches[0]
        claim = next(
            value
            for value in row["comparison_claims"]["semantic_normalized"]
            if value["target_profile"] == "ordered_atom_identity_cartesian_v1"
        )
        distortion = claim.get("distortion", {})
        rank = "yes" if claim["rankable"] else f"**NOT RANKED**: {claim['non_rankable_reason']}"
        lines.append(
            f"| {name} | {fidelity} | {claim['semantic_success_records']}/{claim['attempted_records']} | "
            f"{row['physical']['whole_zstd_bytes']} | "
            f"{distortion.get('atom_weighted_rmsd_angstrom', '—')} | {distortion.get('max_distance_error_angstrom', '—')} | "
            f"{rank} |"
        )
    lines.extend(
        [
            "",
            "## Access trade-off",
            "",
            "| representation | raw access | sampled records | median extract (s) | p95 extract (s) | physical bytes read |",
            "|---|---|---:|---:|---:|---|",
        ]
    )
    for row in combined:
        access = row["access"]
        if "sample_records" not in access:
            continue
        lines.append(
            f"| {row['representation']} | {access['raw_bundle_class']} | {access['sample_records']} | "
            f"{access.get('raw_extract_seconds_median', '—')} | {access.get('raw_extract_seconds_p95', '—')} | "
            f"{access['bytes_read_measurement']} |"
        )
    lines.extend(
        [
            "",
            "- Canonical `tar.zst` rows require whole-stream materialization before ordinary random extraction.",
            "- Raw tar rows are scan-then-seek, not natively indexed collections.",
            "- Raw Foldcomp database and ZAFC rows are natively indexed.",
            "- Raw ZAFC rows use the footer/index and support direct per-record extraction.",
            "- Outer `.zafc.zst` is a transfer-only reference and loses direct random access until materialized.",
            "- Physical bytes read are explicitly unavailable where the codec/tool does not expose them; extracted payload bytes are not mislabeled as I/O.",
            "",
            "## Validation and fallback notes",
            "",
            f"- {len(rows)} bundle rows passed JSON Schema, fixed-population, arithmetic, reopened-inventory, and outer round-trip hash validation.",
            "- Foldcomp native databases passed full check, deterministic repeat, ordered A-then-B payload identity, adjacent-key association, and sampled key-based A/B decode validation.",
            "- ZAFC rows passed full verification and sampled exact-ID semantic extraction.",
            "- PDC and ProteStAr failures are visible as counted source fallbacks; fallback does not imply semantic codec success.",
            "- Archive exactness is semantic rather than byte identity; atom_site numeric lexical normalization is explicitly allowed.",
            "",
        ]
    )
    return "\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("homodimer_directory", type=Path)
    parser.add_argument("heterodimer_directory", type=Path)
    parser.add_argument("--zbcif", type=Path, required=True)
    parser.add_argument("--foldcomp", type=Path)
    parser.add_argument("--pdc", type=Path)
    parser.add_argument("--pdd", type=Path)
    parser.add_argument("--protestar", type=Path)
    parser.add_argument("--sample-size", type=int, default=100)
    parser.add_argument("--seed", type=lambda value: int(value, 0), default=DEFAULT_SEED)
    parser.add_argument("--output-directory", type=Path, required=True)
    parser.add_argument("--workspace-directory", type=Path, required=True)
    args = parser.parse_args()
    if args.sample_size <= 0:
        parser.error("--sample-size must be positive")
    output = args.output_directory.resolve()
    workspace = args.workspace_directory.resolve()
    if output == workspace or output in workspace.parents or workspace in output.parents:
        parser.error("--output-directory and --workspace-directory must be disjoint")
    for path in (output, workspace):
        if path.exists() and any(path.iterdir()):
            raise FileExistsError(f"refusing nonempty directory: {path}")
        path.mkdir(parents=True, exist_ok=True)
    zbcif = args.zbcif.resolve(strict=True)
    if not zbcif.is_file() or not os.access(zbcif, os.X_OK):
        parser.error("--zbcif must be executable")
    foldcomp = args.foldcomp.resolve(strict=True) if args.foldcomp is not None else None
    if foldcomp is not None and (not foldcomp.is_file() or not os.access(foldcomp, os.X_OK)):
        parser.error("--foldcomp must be executable")

    reference_results = output / "reference-records"
    artifacts = workspace / "artifacts"
    command = [
        "uv",
        "run",
        str(REFERENCE_SCRIPT),
        str(args.homodimer_directory),
        str(args.heterodimer_directory),
        "--zbcif",
        str(zbcif),
        "--sample-size",
        str(args.sample_size),
        "--seed",
        hex(args.seed),
        "--output-directory",
        str(reference_results),
        "--artifact-directory",
        str(artifacts),
    ]
    for flag, value in (("--foldcomp", args.foldcomp), ("--pdc", args.pdc), ("--pdd", args.pdd), ("--protestar", args.protestar)):
        if value is not None:
            command.extend((flag, str(value)))
    preparation_seconds, _, _ = run_checked(command, timeout_seconds=7200.0)
    records = load_records(reference_results / "records.jsonl")
    reference_summary = json.loads((reference_results / "summary.json").read_text())
    populations = dict(reference_summary["manifest"]["populations"])
    expected_sources = validate_source_population(records, populations, artifacts / "native/source_cif_zst")
    populations["combined"] = combined_population(records, expected_sources)

    derived = workspace / "derived"
    source_plain = derived / "source_plain_cif"
    coordinate_plain = derived / "source_coordinate_profile"
    fold_semantic = derived / "foldcomp_semantic_batch"
    archive_zaf = derived / "zaf_archive"
    transform_decompressed_tree(artifacts / "native/source_cif_zst", source_plain, output_suffix="")
    transform_decompressed_tree(artifacts / "semantic/source_cif_zst", coordinate_plain, output_suffix="")
    transform_foldcomp_semantic(artifacts / "semantic/foldcomp_split_ab", fold_semantic)
    archive_validation = generate_archive_zaf(zbcif, artifacts / "native/source_cif_zst", archive_zaf)

    all_record_keys = sorted(expected_sources)
    access_keys = random.Random(ACCESS_SEED).sample(all_record_keys, min(10, len(all_record_keys)))
    statuses = {
        "source": status_map(records, "source_cif_zst"),
        "zaf": status_map(records, "zaf_exact_minimal", use_source_fallback=True),
        "zafq": status_map(records, "zafq_grid_0.02", use_source_fallback=True),
        "foldcomp": status_map(records, "foldcomp_split_ab", use_source_fallback=True),
        "foldcomp_semantic": status_map(records, "foldcomp_split_ab", track="semantic"),
        "pic": status_map(records, "pic_lossy", use_source_fallback=True),
        "pic_semantic": status_map(records, "pic_lossy", track="semantic"),
        "pdc": status_map(records, "pdc_lossless", use_source_fallback=True),
        "protestar": status_map(records, "protestar_lossless", use_source_fallback=True),
    }
    bundle_specs = [
        ("source_delivered", artifacts / "native/source_cif_zst", statuses["source"], None, False),
        ("source_plain_cif", source_plain, statuses["source"], None, False),
        ("source_coordinate_profile", coordinate_plain, statuses["source"], None, False),
        ("zaf_exact_minimal", artifacts / "native/zaf_exact_minimal", statuses["zaf"], artifacts / "native/source_cif_zst", False),
        ("zafq_grid_0.02", artifacts / "native/zafq_grid_0.02", statuses["zafq"], artifacts / "native/source_cif_zst", False),
        ("foldcomp_direct_batch", artifacts / "native/foldcomp_split_ab", statuses["foldcomp"], artifacts / "native/source_cif_zst", True),
        ("foldcomp_semantic_batch", fold_semantic, statuses["foldcomp_semantic"], None, False),
        ("pic_native_batch", artifacts / "native/pic_lossy", statuses["pic"], artifacts / "native/source_cif_zst", False),
        ("pic_semantic_batch", artifacts / "semantic/pic_lossy", statuses["pic_semantic"], None, False),
        ("pdc_native_practical_batch", artifacts / "native/pdc_lossless", statuses["pdc"], artifacts / "native/source_cif_zst", False),
        ("protestar_native_practical_batch", artifacts / "native/protestar_lossless", statuses["protestar"], artifacts / "native/source_cif_zst", False),
        ("zaf_archive", archive_zaf, statuses["source"], None, False),
    ]
    rows: list[dict[str, Any]] = []
    bundles_root = output / "bundles"
    for scope in ("heterodimer", "homodimer", "combined"):
        for representation, root, status_values, fallback_root, exclude_association in bundle_specs:
            rows.append(
                deterministic_tar_bundle(
                    root,
                    bundles_root / scope / representation,
                    representation=representation,
                    scope=scope,
                    statuses=status_values,
                    expected_sources=expected_sources,
                    populations=populations,
                    fallback_root=fallback_root,
                    exclude_per_record_association=exclude_association,
                    access_keys=access_keys if scope == "combined" and representation in {
                        "source_plain_cif", "zaf_exact_minimal", "foldcomp_direct_batch", "pic_native_batch", "zaf_archive"
                    } else None,
                )
            )

    if foldcomp is not None:
        for scope in ("heterodimer", "homodimer", "combined"):
            rows.append(
                foldcomp_native_database(
                    foldcomp,
                    source_plain,
                    artifacts / "native/foldcomp_split_ab",
                    bundles_root / scope / "foldcomp_native_database",
                    workspace / "foldcomp-database-scratch" / scope,
                    scope=scope,
                    statuses=statuses["foldcomp"],
                    expected_sources=expected_sources,
                    populations=populations,
                    access_keys=access_keys if scope == "combined" else None,
                )
            )

    zafc_specs = (
        ("zafc_minimal_auto", artifacts / "native/zaf_exact_minimal", "auto"),
        ("zafc_archive_auto", archive_zaf, "auto"),
    )
    for scope in ("heterodimer", "homodimer", "combined"):
        for representation, root, templates in zafc_specs:
            rows.append(
                zafc_collection(
                    zbcif,
                    root,
                    bundles_root / scope / representation,
                    workspace / "zafc-scratch" / scope / representation,
                    representation=representation,
                    scope=scope,
                    templates=templates,
                    expected_sources=expected_sources,
                    populations=populations,
                    access_keys=access_keys if scope == "combined" else None,
                )
            )
    rows.append(
        zafc_collection(
            zbcif,
            archive_zaf,
            bundles_root / "combined/zafc_archive_none",
            workspace / "zafc-scratch/combined/zafc_archive_none",
            representation="zafc_archive_none",
            scope="combined",
            templates="none",
            expected_sources=expected_sources,
            populations=populations,
        )
    )
    attach_comparison_claims(rows, records, populations)
    validator = schema_validator()
    validate_rows(rows, populations, output, validator, foldcomp_database_expected=foldcomp is not None)

    rows_path = output / "bundles.jsonl"
    with rows_path.open("w") as stream:
        for row in rows:
            stream.write(json.dumps(row, sort_keys=True) + "\n")

    reference_manifest = reference_summary["manifest"]
    support_files = validate_reference_provenance(reference_manifest, zbcif)
    support_files["record_benchmark/manifest.json"] = sha256_file(reference_results / "manifest.json")
    zstd_path_text = shutil.which("zstd")
    if zstd_path_text is None:
        raise FileNotFoundError("zstd executable disappeared during benchmark")
    zstd_path = Path(zstd_path_text).resolve(strict=True)
    _, zstd_stdout, zstd_stderr = run_checked([str(zstd_path), "--version"])
    zstd_version = (zstd_stdout + zstd_stderr).decode(errors="strict").strip()
    python_path = Path(sys.executable).resolve(strict=True)

    manifest_for_report: dict[str, Any] = {
        "schema": SCHEMA,
        "created_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "seed": args.seed,
        "access_seed": ACCESS_SEED,
        "access_record_ids": [f"{corpus}/{name}" for corpus, name in access_keys],
        "access_sample": access_population(access_keys, expected_sources),
        "sample_size_per_corpus": args.sample_size,
        "populations": populations,
        "reference_manifest": reference_manifest,
        "preparation_seconds": preparation_seconds,
        "archive_validation": archive_validation,
        "comparison_contract": {
            "native_practical": "absolute native artifacts plus counted source fallback; no semantic equalization",
            "semantic_normalized": "verified common semantics; incomplete and lossy-unbounded rows are not ranked",
        },
        "canonical_tar": {
            "format": "POSIX USTAR",
            "order": "batch-index.json then bytewise archive-path sort",
            "regular_file_mode": "0644",
            "uid": 0,
            "gid": 0,
            "mtime": 0,
            "owner_names": "empty",
        },
        "outer_compression": {
            "executable": str(zstd_path),
            "executable_sha256": sha256_file(zstd_path),
            "version": zstd_version,
            "level": 19,
            "workers": 1,
        },
        "tools": {
            "python": {
                "executable": str(python_path),
                "executable_sha256": sha256_file(python_path),
                "version": sys.version,
            },
            "zbcif": {"path": str(zbcif), "sha256": sha256_file(zbcif)},
            "reference_binaries": reference_manifest["binaries"],
            "reference_versions": reference_manifest.get("versions", {}),
        },
        "support_files": support_files,
        "rows_file": "bundles.jsonl",
        "report_file": "report.md",
        "_records": records,
    }
    report_path = output / "report.md"
    report_path.write_text(render_report(rows, manifest_for_report))
    public_manifest = {key: value for key, value in manifest_for_report.items() if key != "_records"}
    public_manifest["rows_sha256"] = sha256_file(rows_path)
    public_manifest["report_sha256"] = sha256_file(report_path)
    summary = {"schema": SCHEMA, "manifest": public_manifest, "bundles": rows}
    validate_schema_document(validator, public_manifest, label="manifest")
    validate_schema_document(validator, summary, label="summary")
    write_json(output / "manifest.json", public_manifest)
    write_json(output / "summary.json", summary)


if __name__ == "__main__":
    main()
