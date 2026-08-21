#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy==2.5.2"]
# ///
"""Reproducible AF2 coordinate rate-distortion benchmark.

The benchmark intentionally parses source and decoded mmCIF independently of
the Zig library.  Reference-codec probes are recorded even when their adapter
is unavailable or cannot represent the multi-chain corpus.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import platform
import random
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from collections import Counter, defaultdict
from dataclasses import dataclass
from decimal import Decimal
from pathlib import Path
from typing import Any

import numpy as np
from bounded_subprocess import run_bounded


SCHEMA = "zaf-rate-distortion-v1"
DEFAULT_SEED = 0x5A46
MAX_SOURCE_BYTES = 1 << 29
DEFAULT_STEPS = ("0.01", "0.02", "0.05", "0.1")
INTERFACE_CUTOFF_ANGSTROM = 8.0


@dataclass
class AtomTable:
    keys: list[tuple[str, str, str, str, str]]
    chains: list[str]
    residues: list[tuple[str, str]]
    decimal_coordinates: list[tuple[Decimal, Decimal, Decimal]]
    coordinates: np.ndarray


def json_dump(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1 << 20):
            digest.update(chunk)
    return digest.hexdigest()


def sample_content_hashes(paths: list[Path]) -> tuple[dict[Path, str], str]:
    hashes = {path: sha256_file(path) for path in paths}
    digest = hashlib.sha256()
    for path in paths:
        digest.update(path.name.encode())
        digest.update(b"\0")
        digest.update(hashes[path].encode())
        digest.update(b"\0")
    return hashes, digest.hexdigest()


def read_source(path: Path) -> bytes:
    if path.suffix in {".zst", ".gz"}:
        command = ["zstd", "-q", "-d", "-c", str(path)] if path.suffix == ".zst" else ["gzip", "-d", "-c", str(path)]
        result = run_bounded(command, timeout_seconds=300.0, stdout_limit=MAX_SOURCE_BYTES + 1, stderr_limit=4096)
        if result.output_limit_exceeded or len(result.stdout) > MAX_SOURCE_BYTES:
            raise ValueError("source_decompressed_size_limit_exceeded")
        if result.timed_out:
            raise ValueError("source_decompression_timeout")
        if result.returncode != 0:
            raise ValueError("source_decompression_failed")
        return result.stdout
    with path.open("rb") as stream:
        value = stream.read(MAX_SOURCE_BYTES + 1)
    if len(value) > MAX_SOURCE_BYTES:
        raise ValueError("source_size_limit_exceeded")
    return value


def parse_atom_site(path: Path) -> AtomTable:
    lines = read_source(path).decode("utf-8").splitlines()
    headers: list[str] = []
    rows: list[list[str]] = []
    index = 0
    while index < len(lines):
        if lines[index].strip() != "loop_":
            index += 1
            continue
        index += 1
        candidate: list[str] = []
        while index < len(lines) and lines[index].lstrip().startswith("_"):
            candidate.append(lines[index].strip())
            index += 1
        if candidate and candidate[0].startswith("_atom_site."):
            headers = candidate
            while index < len(lines):
                line = lines[index].strip()
                if not line or line == "#" or line == "loop_" or line.startswith("_"):
                    break
                fields = shlex.split(line, posix=True)
                if len(fields) != len(headers):
                    raise ValueError("atom_site_row_not_single_line")
                rows.append(fields)
                index += 1
            break
    if not headers or not rows:
        raise ValueError("missing_atom_site")

    columns = {name.split(".", 1)[1]: i for i, name in enumerate(headers)}
    required = (
        "label_atom_id",
        "label_comp_id",
        "label_asym_id",
        "label_entity_id",
        "label_seq_id",
        "Cartn_x",
        "Cartn_y",
        "Cartn_z",
    )
    if any(name not in columns for name in required):
        raise ValueError("atom_site_schema")

    keys: list[tuple[str, str, str, str, str]] = []
    chains: list[str] = []
    residues: list[tuple[str, str]] = []
    decimal_coordinates: list[tuple[Decimal, Decimal, Decimal]] = []
    for row in rows:
        chain = row[columns["label_asym_id"]]
        seq = row[columns["label_seq_id"]]
        keys.append(
            (
                chain,
                row[columns["label_entity_id"]],
                seq,
                row[columns["label_comp_id"]],
                row[columns["label_atom_id"]],
            )
        )
        chains.append(chain)
        residues.append((chain, seq))
        decimal_coordinates.append(
            tuple(Decimal(row[columns[name]]) for name in ("Cartn_x", "Cartn_y", "Cartn_z"))
        )
    coordinates = np.asarray(decimal_coordinates, dtype=np.float64)
    return AtomTable(keys, chains, residues, decimal_coordinates, coordinates)


def interface_sets(table: AtomTable, cutoff: float) -> tuple[set[int], set[tuple[Any, ...]]]:
    """Return interface atoms and cross-chain residue contacts using a spatial grid."""
    cells: dict[tuple[int, int, int], list[int]] = defaultdict(list)
    cell_ids = np.floor(table.coordinates / cutoff).astype(np.int64)
    for atom, cell in enumerate(cell_ids):
        cells[tuple(int(x) for x in cell)].append(atom)

    cutoff2 = cutoff * cutoff
    interface_atoms: set[int] = set()
    contacts: set[tuple[Any, ...]] = set()
    for left, cell in enumerate(cell_ids):
        left_chain = table.chains[left]
        cx, cy, cz = (int(x) for x in cell)
        for dx in (-1, 0, 1):
            for dy in (-1, 0, 1):
                for dz in (-1, 0, 1):
                    for right in cells.get((cx + dx, cy + dy, cz + dz), ()):
                        if right <= left or table.chains[right] == left_chain:
                            continue
                        delta = table.coordinates[left] - table.coordinates[right]
                        if float(delta @ delta) > cutoff2:
                            continue
                        interface_atoms.update((left, right))
                        a, b = table.residues[left], table.residues[right]
                        contacts.add((a, b) if a < b else (b, a))
    return interface_atoms, contacts


def distortion(
    source: AtomTable,
    decoded: AtomTable,
    source_spatial: tuple[set[int], set[tuple[Any, ...]]] | None = None,
) -> dict[str, Any]:
    if source.keys != decoded.keys:
        raise ValueError("atom_identity_mismatch")
    delta = decoded.coordinates - source.coordinates
    distance2 = np.sum(delta * delta, axis=1)
    source_interface, source_contacts = source_spatial or interface_sets(
        source, INTERFACE_CUTOFF_ANGSTROM
    )
    _, decoded_contacts = interface_sets(decoded, INTERFACE_CUTOFF_ANGSTROM)
    intersection = len(source_contacts & decoded_contacts)
    union = len(source_contacts | decoded_contacts)
    interface_indices = np.fromiter(sorted(source_interface), dtype=np.int64)
    if len(interface_indices):
        interface_distance2 = distance2[interface_indices]
        interface_rmsd = math.sqrt(float(np.mean(interface_distance2)))
        interface_max = math.sqrt(float(np.max(interface_distance2)))
        interface_sum_sq = float(np.sum(interface_distance2))
    else:
        interface_rmsd = interface_max = None
        interface_sum_sq = 0.0
    exact = all(a == b for a, b in zip(source.decimal_coordinates, decoded.decimal_coordinates, strict=True))
    return {
        "atom_count": len(source.keys),
        "coordinate_exact": exact,
        "sum_squared_distance_angstrom2": float(np.sum(distance2)),
        "rmsd_angstrom": math.sqrt(float(np.mean(distance2))),
        "max_axis_error_angstrom": float(np.max(np.abs(delta))),
        "max_distance_error_angstrom": math.sqrt(float(np.max(distance2))),
        "interface": {
            "cutoff_angstrom": INTERFACE_CUTOFF_ANGSTROM,
            "source_interface_atom_count": len(source_interface),
            "sum_squared_distance_angstrom2": interface_sum_sq,
            "rmsd_angstrom": interface_rmsd,
            "max_distance_error_angstrom": interface_max,
            "source_residue_contacts": len(source_contacts),
            "decoded_residue_contacts": len(decoded_contacts),
            "preserved_residue_contacts": intersection,
            "contact_precision": intersection / len(decoded_contacts) if decoded_contacts else (1.0 if not source_contacts else 0.0),
            "contact_recall": intersection / len(source_contacts) if source_contacts else 1.0,
            "contact_jaccard": intersection / union if union else 1.0,
        },
    }


def exact_coordinate_error_bounds(source: AtomTable, decoded: AtomTable) -> tuple[Decimal, Decimal]:
    """Return exact maximum axis error and squared atom displacement.

    The Cartesian-grid acceptance gate must not depend on binary floating-point
    rounding.  Both tables retain the decimal tokens parsed from the independent
    source and decoded mmCIF documents, so compare those values directly.
    """
    max_axis = Decimal(0)
    max_distance_squared = Decimal(0)
    for source_xyz, decoded_xyz in zip(
        source.decimal_coordinates,
        decoded.decimal_coordinates,
        strict=True,
    ):
        differences = tuple(decoded_value - source_value for source_value, decoded_value in zip(source_xyz, decoded_xyz, strict=True))
        max_axis = max(max_axis, *(abs(value) for value in differences))
        max_distance_squared = max(
            max_distance_squared,
            sum((value * value for value in differences), start=Decimal(0)),
        )
    return max_axis, max_distance_squared


def sample_paths(directory: Path, count: int, seed: int) -> tuple[list[Path], int]:
    available = sorted(directory.glob("*.cif.zst"))
    if len(available) < count:
        raise ValueError(f"requested {count} files but only {len(available)} are available in {directory}")
    random.Random(seed).shuffle(available)
    return available[:count], len(available)


def command_version(command: str) -> str | None:
    path = shutil.which(command)
    if path is None:
        return None
    for option in ("--version", "-V"):
        result = subprocess.run([path, option], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if result.returncode == 0 and result.stdout.strip():
            return result.stdout.strip().splitlines()[0]
    return path


def git_revision(path: Path) -> str | None:
    if not (path / ".git").exists():
        return None
    result = subprocess.run(["git", "-C", str(path), "rev-parse", "HEAD"], text=True, stdout=subprocess.PIPE)
    return result.stdout.strip() if result.returncode == 0 else None


def git_dirty(path: Path) -> bool | None:
    if not (path / ".git").exists():
        return None
    result = subprocess.run(
        ["git", "-C", str(path), "status", "--porcelain"],
        text=True,
        stdout=subprocess.PIPE,
    )
    return bool(result.stdout) if result.returncode == 0 else None


def cpu_model() -> str | None:
    if platform.system() == "Darwin":
        result = subprocess.run(
            ["sysctl", "-n", "machdep.cpu.brand_string"],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        if result.returncode == 0 and result.stdout.strip():
            return result.stdout.strip()
    cpuinfo = Path("/proc/cpuinfo")
    if cpuinfo.exists():
        for line in cpuinfo.read_text(errors="replace").splitlines():
            if line.lower().startswith("model name"):
                return line.split(":", 1)[1].strip()
    return platform.processor() or None


def candidate_binary(environment: str, candidates: list[Path]) -> Path | None:
    if value := os.environ.get(environment):
        path = Path(value).expanduser().resolve()
        return path if path.is_file() and os.access(path, os.X_OK) else None
    for path in candidates:
        if path.is_file() and os.access(path, os.X_OK):
            return path.resolve()
    return None


def adapter_probes(zbcif: Path, ghq_root: Path) -> dict[str, Any]:
    help_result = subprocess.run([str(zbcif)], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    zaf_q_flag = "zafq-encode" in help_result.stdout
    repos = {
        "foldcomp": ghq_root / "github.com/steineggerlab/foldcomp",
        "protestar": ghq_root / "github.com/refresh-bio/protestar",
        "pdc": ghq_root / "github.com/kad-ecoli/pdc",
        "pic": ghq_root / "github.com/lukestaniscia/PIC",
    }
    binaries = {
        "foldcomp": candidate_binary("FOLDCOMP_BIN", [repos["foldcomp"] / "build/foldcomp", repos["foldcomp"] / "foldcomp"]),
        "protestar": candidate_binary("PROTESTAR_BIN", [repos["protestar"] / "bin/protestar"]),
        "pdc": candidate_binary("PDC_BIN", [repos["pdc"] / "pdc"]),
    }
    probes: dict[str, Any] = {
        "zaf_exact": {
            "state": "available",
            "binary": str(zbcif),
            "binary_sha256": sha256_file(zbcif),
            "execution_adapter": "implemented",
            "semantic_scope": "ZAF minimal; exact Cartesian coordinates",
        },
        "zaf_q": {
            "state": "available" if zaf_q_flag else "unsupported",
            "reason": None if zaf_q_flag else "zbcif CLI lacks the contracted zafq-encode command",
            "execution_adapter": "implemented_when_cli_is_available",
            "semantic_scope": "ZAF minimal; absolute Cartesian grid quantization",
        },
    }
    scopes = {
        "foldcomp": "lossy coordinates; upstream documents single-chain input",
        "protestar": "full/minimal PDB or mmCIF collection; lossless or bounded lossy",
        "pdc": "restricted AF-like coordinate/B-factor projection; no collection",
        "pic": "lossy coordinate representation; metadata semantics differ",
    }
    for name, repo in repos.items():
        binary = binaries.get(name)
        probes[name] = {
            "state": "available" if binary else ("source_only" if repo.exists() else "unavailable"),
            "reason": None if binary else "executable not found; set the documented environment override after building",
            "source": str(repo),
            "source_revision": git_revision(repo),
            "binary": str(binary) if binary else None,
            "execution_adapter": "contract_only",
            "semantic_scope": scopes[name],
        }
    return probes


def parse_time_metrics(path: Path, system: str) -> dict[str, Any]:
    text = path.read_text() if path.exists() else ""
    rss: int | None = None
    if system == "Darwin":
        for line in text.splitlines():
            if "maximum resident set size" in line:
                rss = int(line.split()[0])
                break
    else:
        for line in text.splitlines():
            if "Maximum resident set size" in line:
                rss = int(line.rsplit(":", 1)[1].strip()) * 1024
                break
    return {"max_rss_bytes": rss, "measurement_log": text.strip()}


def run_measured(command: list[str], log_prefix: Path, timeout_seconds: float = 300.0) -> dict[str, Any]:
    system = platform.system()
    time_binary = Path("/usr/bin/time")
    metrics_path = log_prefix.with_suffix(".time.txt")
    stderr_path = log_prefix.with_suffix(".stderr.txt")
    if time_binary.exists():
        if system == "Darwin":
            wrapped = [str(time_binary), "-l", "-o", str(metrics_path), *command]
        else:
            wrapped = [str(time_binary), "-v", "-o", str(metrics_path), *command]
    else:
        wrapped = command
    started = time.perf_counter()
    result = run_bounded(
        wrapped,
        timeout_seconds=timeout_seconds,
        stdout_limit=0,
        stderr_limit=1 << 20,
    )
    stderr = bytearray(result.stderr)
    if result.timed_out:
        stderr.extend(f"\ncommand timed out after {timeout_seconds} seconds\n".encode())
    if result.output_limit_exceeded:
        stderr.extend(b"\ncommand diagnostic output limit exceeded\n")
    stderr_path.write_bytes(stderr)
    exit_code = 124 if result.timed_out else result.returncode
    elapsed = time.perf_counter() - started
    measured = parse_time_metrics(metrics_path, system)
    measured.update(
        {
            "wall_seconds": elapsed,
            "exit_code": exit_code,
            "timed_out": result.timed_out,
            "output_limit_exceeded": result.output_limit_exceeded,
            "command": command,
            "stderr": stderr_path.read_text(errors="replace")[-4096:],
        }
    )
    return measured


def classify_encode_failure(stderr: str) -> str:
    """Only explicit input/profile predicate errors are ordinary rejections."""
    predicate_errors = (
        "IneligibleAf2Profile",
        "IneligibleZafQProfile",
        "MissingAtomSite",
        "InvalidResidue",
        "InvalidCoordinate",
        "UnsupportedCifToken",
        "UnsupportedZafQShape",
    )
    return "reject" if any(name in stderr for name in predicate_errors) else "failed"


def aggregate_records(records: list[dict[str, Any]]) -> list[dict[str, Any]]:
    groups: dict[tuple[str, str, str | None], list[dict[str, Any]]] = defaultdict(list)
    for record in records:
        groups[(record["adapter"], record["corpus"], record.get("coordinate_step_angstrom"))].append(record)
    output: list[dict[str, Any]] = []
    for (adapter, corpus, step), items in sorted(groups.items()):
        statuses = Counter(item["status"] for item in items)
        successes = [item for item in items if item["status"] == "success"]
        entry: dict[str, Any] = {
            "adapter": adapter,
            "corpus": corpus,
            "coordinate_step_angstrom": step,
            "records": len(items),
            "statuses": dict(statuses),
            "eligible": len(successes),
            "encoded_bytes": sum(item["sizes"]["encoded_bytes"] for item in successes),
            "outer_bytes": sum(item["sizes"]["outer_bytes"] for item in successes),
            "encode_wall_seconds": sum(item["timing"]["encode"]["wall_seconds"] for item in successes),
            "decode_wall_seconds": sum(item["timing"]["decode"]["wall_seconds"] for item in successes),
            "peak_rss_bytes": max(
                (
                    value
                    for item in successes
                    for value in (
                        item["timing"]["encode"]["max_rss_bytes"],
                        item["timing"]["decode"]["max_rss_bytes"],
                    )
                    if value is not None
                ),
                default=None,
            ),
        }
        if successes:
            atom_count = sum(item["distortion"]["atom_count"] for item in successes)
            sum_sq = sum(item["distortion"]["sum_squared_distance_angstrom2"] for item in successes)
            interface_atoms = sum(item["distortion"]["interface"]["source_interface_atom_count"] for item in successes)
            interface_sum_sq = sum(item["distortion"]["interface"]["sum_squared_distance_angstrom2"] for item in successes)
            source_contacts = sum(item["distortion"]["interface"]["source_residue_contacts"] for item in successes)
            decoded_contacts = sum(item["distortion"]["interface"]["decoded_residue_contacts"] for item in successes)
            preserved_contacts = sum(item["distortion"]["interface"]["preserved_residue_contacts"] for item in successes)
            contact_union = source_contacts + decoded_contacts - preserved_contacts
            contact_jaccards = sorted(item["distortion"]["interface"]["contact_jaccard"] for item in successes)

            def nearest_rank(fraction: float) -> float:
                return contact_jaccards[round((len(contact_jaccards) - 1) * fraction)]

            entry["distortion"] = {
                "coordinate_exact_records": sum(item["distortion"]["coordinate_exact"] for item in successes),
                "atom_weighted_rmsd_angstrom": math.sqrt(sum_sq / atom_count),
                "max_axis_error_angstrom": max(item["distortion"]["max_axis_error_angstrom"] for item in successes),
                "max_distance_error_angstrom": max(item["distortion"]["max_distance_error_angstrom"] for item in successes),
                "interface_atom_weighted_rmsd_angstrom": math.sqrt(interface_sum_sq / interface_atoms) if interface_atoms else None,
                "interface_max_distance_error_angstrom": (
                    max(
                        item["distortion"]["interface"]["max_distance_error_angstrom"] or 0.0
                        for item in successes
                    )
                    if interface_atoms
                    else None
                ),
                "minimum_contact_precision": min(item["distortion"]["interface"]["contact_precision"] for item in successes),
                "minimum_contact_recall": min(item["distortion"]["interface"]["contact_recall"] for item in successes),
                "minimum_contact_jaccard": min(item["distortion"]["interface"]["contact_jaccard"] for item in successes),
                "source_residue_contacts": source_contacts,
                "decoded_residue_contacts": decoded_contacts,
                "preserved_residue_contacts": preserved_contacts,
                "micro_contact_precision": preserved_contacts / decoded_contacts if decoded_contacts else (1.0 if not source_contacts else 0.0),
                "micro_contact_recall": preserved_contacts / source_contacts if source_contacts else 1.0,
                "micro_contact_jaccard": preserved_contacts / contact_union if contact_union else 1.0,
                "p01_contact_jaccard": nearest_rank(0.01),
                "p05_contact_jaccard": nearest_rank(0.05),
                "median_contact_jaccard": nearest_rank(0.5),
                "records_without_source_contacts": sum(
                    item["distortion"]["interface"]["source_residue_contacts"] == 0 for item in successes
                ),
            }
        output.append(entry)
    return output


def run_zaf_record(
    zbcif: Path,
    source_path: Path,
    source: AtomTable,
    corpus: str,
    adapter: str,
    step: str | None,
    workspace: Path,
    zstd_level: int,
    source_spatial: tuple[set[int], set[tuple[Any, ...]]],
    source_sha256: str,
) -> dict[str, Any]:
    stem = f"{corpus}-{source_path.name}-{adapter}-{step or 'exact'}"
    encoded = workspace / f"{stem}.{'zafq' if step is not None else 'zaf'}"
    decoded = workspace / f"{stem}.cif"
    outer = workspace / f"{encoded.name}.zst"
    if step is None:
        command = [str(zbcif), "zaf-encode", "--preset", "minimal", "--shape", "auto"]
        decode_command = [str(zbcif), "zaf-decode", str(encoded), str(decoded)]
    else:
        command = [
            str(zbcif),
            "zafq-encode",
            "--preset",
            "minimal",
            "--coordinate-step",
            step,
            "--accept-coordinate-loss",
        ]
        decode_command = [str(zbcif), "zafq-decode", str(encoded), str(decoded)]
    command.extend((str(source_path), str(encoded)))
    encode = run_measured(command, workspace / f"{stem}.encode")
    base = {
        "schema": SCHEMA,
        "adapter": adapter,
        "corpus": corpus,
        "coordinate_step_angstrom": step,
        "source_name": source_path.name,
        "source_sha256": source_sha256,
    }
    if encode["exit_code"] != 0:
        return {
            **base,
            "status": classify_encode_failure(encode["stderr"]),
            "reason": encode["stderr"],
            "timing": {"encode": encode},
        }
    if step is not None:
        inspect = run_bounded(
            [str(zbcif), "zafq-inspect", str(encoded)],
            timeout_seconds=60.0,
            stdout_limit=1 << 20,
            stderr_limit=1 << 20,
        )
        inspect_stdout = inspect.stdout.decode(errors="replace")
        inspect_stderr = inspect.stderr.decode(errors="replace")
        if inspect.timed_out or inspect.output_limit_exceeded or inspect.returncode != 0:
            return {
                **base,
                "status": "failed",
                "reason": f"zafq-inspect failed: {inspect_stderr[-4096:]}",
                "timing": {"encode": encode},
            }
        prefix = "coordinate_step_angstrom:"
        actual_step_text = next(
            (line.removeprefix(prefix).strip() for line in inspect_stdout.splitlines() if line.startswith(prefix)),
            None,
        )
        try:
            actual_step = Decimal(actual_step_text) if actual_step_text is not None else None
        except ArithmeticError:
            actual_step = None
        if actual_step is None or not actual_step.is_finite():
            return {
                **base,
                "status": "failed",
                "reason": "zafq-inspect did not report a finite coordinate_step_angstrom",
                "timing": {"encode": encode},
            }
        base["wire_coordinate_step_angstrom"] = actual_step_text
        if actual_step != Decimal(step):
            return {
                **base,
                "status": "failed",
                "reason": f"wire_coordinate_step_mismatch: requested={step} actual={actual_step_text}",
                "timing": {"encode": encode},
            }
    decode = run_measured(decode_command, workspace / f"{stem}.decode")
    if decode["exit_code"] != 0:
        return {**base, "status": "failed", "reason": decode["stderr"], "timing": {"encode": encode, "decode": decode}}
    outer_time = run_measured(
        ["zstd", "-q", f"-{zstd_level}", "-f", str(encoded), "-o", str(outer)],
        workspace / f"{stem}.outer",
    )
    if outer_time["exit_code"] != 0:
        return {**base, "status": "failed", "reason": outer_time["stderr"], "timing": {"encode": encode, "decode": decode, "outer": outer_time}}
    try:
        decoded_table = parse_atom_site(decoded)
        metrics = distortion(source, decoded_table, source_spatial)
    except ValueError as error:
        return {**base, "status": "failed", "reason": str(error), "timing": {"encode": encode, "decode": decode, "outer": outer_time}}
    if step is None and not metrics["coordinate_exact"]:
        return {**base, "status": "failed", "reason": "exact_adapter_changed_coordinates", "distortion": metrics, "timing": {"encode": encode, "decode": decode, "outer": outer_time}}
    if step is not None:
        bound = Decimal(step) / 2
        exact_max_axis, exact_max_distance_squared = exact_coordinate_error_bounds(source, decoded_table)
        exact_distance_squared_bound = Decimal(3) * bound * bound
        distance_bound = float(Decimal(step)) * math.sqrt(3.0) / 2.0
        metrics["contract_bounds"] = {
            "max_axis_error_angstrom": float(bound),
            "max_distance_error_angstrom": distance_bound,
            "exact_observed_max_axis_error_angstrom": str(exact_max_axis),
            "exact_observed_max_distance_squared_angstrom2": str(exact_max_distance_squared),
        }
        if exact_max_axis > bound:
            return {**base, "status": "failed", "reason": "Cartesian_step_bound_exceeded", "distortion": metrics, "timing": {"encode": encode, "decode": decode, "outer": outer_time}}
        if exact_max_distance_squared > exact_distance_squared_bound:
            return {**base, "status": "failed", "reason": "Cartesian_distance_bound_exceeded", "distortion": metrics, "timing": {"encode": encode, "decode": decode, "outer": outer_time}}
    return {
        **base,
        "status": "success",
        "sizes": {
            "encoded_bytes": encoded.stat().st_size,
            "outer_codec": f"zstd-{zstd_level}",
            "outer_bytes": outer.stat().st_size,
        },
        "timing": {"encode": encode, "decode": decode, "outer": outer_time},
        "distortion": metrics,
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("homodimer_directory", type=Path)
    parser.add_argument("heterodimer_directory", type=Path)
    parser.add_argument("--zbcif", type=Path, required=True)
    parser.add_argument("--output-directory", type=Path, default=Path("results/zaf-rate-distortion"))
    parser.add_argument("--sample-size", type=int, default=1000)
    parser.add_argument("--seed", type=lambda value: int(value, 0), default=DEFAULT_SEED)
    parser.add_argument("--steps", nargs="+", default=list(DEFAULT_STEPS))
    parser.add_argument("--zstd-level", type=int, default=19)
    parser.add_argument("--probe-only", action="store_true")
    parser.add_argument("--keep-workspace", action="store_true")
    arguments = parser.parse_args()
    if arguments.sample_size <= 0:
        parser.error("--sample-size must be positive")
    decimal_steps = [Decimal(step) for step in arguments.steps]
    if any(not step.is_finite() or step <= 0 for step in decimal_steps):
        parser.error("all --steps must be positive")
    steps = [format(step.normalize(), "f") for step in decimal_steps]
    zbcif = arguments.zbcif.resolve()
    if not zbcif.is_file():
        parser.error("--zbcif must name an existing binary")

    homodimers, homo_available = sample_paths(arguments.homodimer_directory, arguments.sample_size, arguments.seed)
    heterodimers, hetero_available = sample_paths(arguments.heterodimer_directory, arguments.sample_size, arguments.seed)
    try:
        ghq_root = Path(subprocess.run(["ghq", "root"], check=True, text=True, stdout=subprocess.PIPE).stdout.strip())
    except (FileNotFoundError, subprocess.CalledProcessError):
        ghq_root = Path.home() / "ghq"
    probes = adapter_probes(zbcif, ghq_root)
    homo_hashes, homo_content_digest = sample_content_hashes(homodimers)
    hetero_hashes, hetero_content_digest = sample_content_hashes(heterodimers)
    source_hashes = {**homo_hashes, **hetero_hashes}
    repository = Path(__file__).resolve().parent.parent
    manifest = {
        "schema": SCHEMA,
        "created_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "seed": arguments.seed,
        "sample_size_per_corpus": arguments.sample_size,
        "coordinate_steps_angstrom": steps,
        "interface_cutoff_angstrom": INTERFACE_CUTOFF_ANGSTROM,
        "outer_codec": f"zstd-{arguments.zstd_level}",
        "inputs": {
            "homodimer": {
                "directory": str(arguments.homodimer_directory.resolve()),
                "available": homo_available,
                "sample_names_sha256": hashlib.sha256(b"\0".join(path.name.encode() for path in homodimers)).hexdigest(),
                "sample_content_sha256": homo_content_digest,
            },
            "heterodimer": {
                "directory": str(arguments.heterodimer_directory.resolve()),
                "available": hetero_available,
                "sample_names_sha256": hashlib.sha256(b"\0".join(path.name.encode() for path in heterodimers)).hexdigest(),
                "sample_content_sha256": hetero_content_digest,
            },
        },
        "environment": {
            "platform": platform.platform(),
            "machine": platform.machine(),
            "cpu_model": cpu_model(),
            "python": platform.python_version(),
            "numpy": np.__version__,
            "cpu_count": os.cpu_count(),
            "uv": command_version("uv"),
            "zig": command_version("zig"),
            "zstd": command_version("zstd"),
            "zbcif_sha256": sha256_file(zbcif),
        },
        "benchmark_source": {
            "repository_revision": git_revision(repository),
            "repository_dirty": git_dirty(repository),
            "script_sha256": sha256_file(Path(__file__).resolve()),
        },
        "adapters": probes,
    }
    output_directory = arguments.output_directory.resolve()
    output_directory.mkdir(parents=True, exist_ok=True)
    json_dump(output_directory / "manifest.json", manifest)
    if arguments.probe_only:
        json_dump(output_directory / "summary.json", {"manifest": manifest, "aggregates": [], "records_file": "records.jsonl"})
        (output_directory / "records.jsonl").write_text("")
        return

    q_available = probes["zaf_q"]["state"] == "available"
    temporary = tempfile.TemporaryDirectory(prefix="zaf-rate-distortion-")
    workspace = Path(temporary.name)
    records: list[dict[str, Any]] = []
    paths = [("homodimer", path) for path in homodimers] + [("heterodimer", path) for path in heterodimers]
    for number, (corpus, source_path) in enumerate(paths, 1):
        try:
            source = parse_atom_site(source_path)
        except ValueError as error:
            for adapter, step in [("zaf_exact", None), *(("zaf_q", value) for value in steps)]:
                records.append(
                    {
                        "schema": SCHEMA,
                        "adapter": adapter,
                        "corpus": corpus,
                        "coordinate_step_angstrom": step,
                        "source_name": source_path.name,
                        "source_sha256": source_hashes[source_path],
                        "status": "reject",
                        "reason": str(error),
                    }
                )
            continue
        source_spatial = interface_sets(source, INTERFACE_CUTOFF_ANGSTROM)
        records.append(
            run_zaf_record(
                zbcif,
                source_path,
                source,
                corpus,
                "zaf_exact",
                None,
                workspace,
                arguments.zstd_level,
                source_spatial,
                source_hashes[source_path],
            )
        )
        for step in steps:
            if q_available:
                records.append(
                    run_zaf_record(
                        zbcif,
                        source_path,
                        source,
                        corpus,
                        "zaf_q",
                        step,
                        workspace,
                        arguments.zstd_level,
                        source_spatial,
                        source_hashes[source_path],
                    )
                )
            else:
                records.append(
                    {
                        "schema": SCHEMA,
                        "adapter": "zaf_q",
                        "corpus": corpus,
                        "coordinate_step_angstrom": step,
                        "source_name": source_path.name,
                        "source_sha256": source_hashes[source_path],
                        "status": "unsupported",
                        "reason": probes["zaf_q"]["reason"],
                    }
                )
        if number % 100 == 0:
            print(f"processed {number}/{len(paths)}", file=sys.stderr)

    with (output_directory / "records.jsonl").open("w") as stream:
        for record in records:
            stream.write(json.dumps(record, sort_keys=True) + "\n")
    summary = {"manifest": manifest, "aggregates": aggregate_records(records), "records_file": "records.jsonl"}
    json_dump(output_directory / "summary.json", summary)
    if arguments.keep_workspace:
        kept = output_directory / "workspace"
        if kept.exists():
            raise FileExistsError(f"refusing to replace existing workspace: {kept}")
        shutil.copytree(workspace, kept)
    temporary.cleanup()


if __name__ == "__main__":
    main()
