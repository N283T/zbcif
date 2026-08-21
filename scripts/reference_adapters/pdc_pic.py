#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["numpy==2.3.2", "pillow==11.3.0"]
# ///
"""Practical reference-codec adapters for PDC, PIC, and ProteStAr.

The adapter never calls a native payload a complete ModelCIF transfer unless
that codec mode claims full CIF semantics.  Failed/rejected records fall back
to a standardized zstd-19 copy of the source, so eligibility failures cannot
artificially disappear from transfer-size totals.
"""

from __future__ import annotations

import argparse
import collections
import hashlib
import json
import math
import os
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from dataclasses import dataclass
from decimal import Decimal
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from bounded_subprocess import run_bounded


SCHEMA = "zaf-reference-adapter-v1"
MAX_SOURCE_BYTES = 1 << 29


@dataclass
class AtomTable:
    keys: list[tuple[str, str, str, str, str]]
    coordinates: list[tuple[Decimal, Decimal, Decimal]]


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1 << 20):
            digest.update(chunk)
    return digest.hexdigest()


def git_revision(path: Path) -> str | None:
    result = subprocess.run(
        ["git", "-C", str(path), "rev-parse", "HEAD"],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    return result.stdout.strip() if result.returncode == 0 else None


def executable(path: Path | None) -> Path | None:
    if path is None:
        return None
    resolved = path.expanduser().resolve()
    return resolved if resolved.is_file() and os.access(resolved, os.X_OK) else None


def run(
    command: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    timeout_seconds: float = 300.0,
) -> dict[str, Any]:
    started = time.perf_counter()
    try:
        result = run_bounded(
            command,
            cwd=cwd,
            env=env,
            timeout_seconds=timeout_seconds,
            stdout_limit=1 << 20,
            stderr_limit=1 << 20,
        )
    except OSError as error:
        return {
            "command": command,
            "exit_code": None,
            "wall_seconds": time.perf_counter() - started,
            "stdout": "",
            "stderr": str(error),
        }
    return {
        "command": command,
        "exit_code": None if result.timed_out else result.returncode,
        "wall_seconds": time.perf_counter() - started,
        "stdout": result.stdout[-4096:].decode(errors="replace"),
        "stderr": (
            ("native command output limit exceeded\n" if result.output_limit_exceeded else "")
            + ("native command timed out\n" if result.timed_out else "")
            + result.stderr[-4096:].decode(errors="replace")
        ).strip(),
    }


def read_cif(path: Path) -> str:
    if path.suffix in {".zst", ".gz"}:
        command = ["zstd", "-q", "-d", "-c", str(path)] if path.suffix == ".zst" else ["gzip", "-d", "-c", str(path)]
        result = run_bounded(command, timeout_seconds=300.0, stdout_limit=MAX_SOURCE_BYTES + 1, stderr_limit=4096)
        if result.output_limit_exceeded or len(result.stdout) > MAX_SOURCE_BYTES:
            raise ValueError("source_decompressed_size_limit_exceeded")
        if result.timed_out:
            raise ValueError("source_decompression_timeout")
        if result.returncode != 0:
            raise ValueError("source_decompression_failed")
        value = result.stdout
    else:
        with path.open("rb") as stream:
            value = stream.read(MAX_SOURCE_BYTES + 1)
        if len(value) > MAX_SOURCE_BYTES:
            raise ValueError("source_size_limit_exceeded")
    return value.decode("utf-8")


def parse_atom_site(path: Path) -> AtomTable:
    lines = read_cif(path).splitlines()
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
    if not rows or any(name not in columns for name in required):
        raise ValueError("missing_or_unsupported_atom_site")
    keys = []
    coordinates = []
    for row in rows:
        keys.append(
            tuple(
                row[columns[name]]
                for name in (
                    "label_asym_id",
                    "label_entity_id",
                    "label_seq_id",
                    "label_comp_id",
                    "label_atom_id",
                )
            )
        )
        coordinates.append(tuple(Decimal(row[columns[name]]) for name in ("Cartn_x", "Cartn_y", "Cartn_z")))
    return AtomTable(keys, coordinates)


def atom_site_only_cif(source_cif: Path, output: Path) -> None:
    """Write a native-CIF coordinate projection without ModelCIF metadata loops."""
    lines = source_cif.read_text().splitlines()
    index = 0
    projected: list[str] = ["data_pdc_atom_site_projection", "#"]
    while index < len(lines):
        if lines[index].strip() != "loop_":
            index += 1
            continue
        loop_start = index
        index += 1
        headers: list[str] = []
        while index < len(lines) and lines[index].lstrip().startswith("_"):
            headers.append(lines[index])
            index += 1
        if not headers or not headers[0].strip().startswith("_atom_site."):
            continue
        projected.append(lines[loop_start])
        projected.extend(headers)
        while index < len(lines):
            line = lines[index]
            stripped = line.strip()
            if not stripped or stripped == "#" or stripped == "loop_" or stripped.startswith("_"):
                break
            projected.append(line)
            index += 1
        projected.append("#")
        output.write_text("\n".join(projected) + "\n")
        return
    raise ValueError("missing_atom_site_projection")


def coordinate_metrics(source: AtomTable, decoded: AtomTable) -> dict[str, Any]:
    source_counts = collections.Counter(source.keys)
    decoded_counts = collections.Counter(decoded.keys)
    source_structure_keys = [(key[0], key[2], key[3], key[4]) for key in source.keys]
    decoded_structure_keys = [(key[0], key[2], key[3], key[4]) for key in decoded.keys]
    source_structure_counts = collections.Counter(source_structure_keys)
    decoded_structure_counts = collections.Counter(decoded_structure_keys)
    ordered_equal = source.keys == decoded.keys
    multiset_equal = source_counts == decoded_counts
    structure_multiset_equal = source_structure_counts == decoded_structure_counts
    ordered_structure_equal = source_structure_keys == decoded_structure_keys
    result: dict[str, Any] = {
        "source_atom_count": len(source.keys),
        "decoded_atom_count": len(decoded.keys),
        "ordered_identity_equal": ordered_equal,
        "identity_multiset_equal": multiset_equal,
        "structure_identity_multiset_equal": structure_multiset_equal,
        "ordered_structure_identity_equal": ordered_structure_equal,
    }
    if not structure_multiset_equal or any(count != 1 for count in source_structure_counts.values()):
        return result
    decoded_by_key = dict(zip(decoded_structure_keys, decoded.coordinates, strict=True))
    sum_squared = Decimal(0)
    max_axis = Decimal(0)
    max_distance_squared = Decimal(0)
    exact = True
    for key, source_xyz in zip(source_structure_keys, source.coordinates, strict=True):
        decoded_xyz = decoded_by_key[key]
        differences = tuple(decoded_value - source_value for source_value, decoded_value in zip(source_xyz, decoded_xyz, strict=True))
        exact = exact and all(value == 0 for value in differences)
        distance_squared = sum((value * value for value in differences), start=Decimal(0))
        sum_squared += distance_squared
        max_axis = max(max_axis, *(abs(value) for value in differences))
        max_distance_squared = max(max_distance_squared, distance_squared)
    result.update(
        {
            "coordinate_exact": exact,
            "sum_squared_distance_angstrom2": float(sum_squared),
            "rmsd_angstrom": math.sqrt(float(sum_squared / len(source.keys))),
            "max_axis_error_angstrom": float(max_axis),
            "max_distance_error_angstrom": math.sqrt(float(max_distance_squared)),
        }
    )
    return result


def deterministic_tar(paths: list[Path], output: Path) -> None:
    with tarfile.open(output, "w", format=tarfile.USTAR_FORMAT) as archive:
        for path in sorted(paths, key=lambda item: item.name):
            info = archive.gettarinfo(str(path), arcname=path.name)
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mtime = 0
            with path.open("rb") as stream:
                archive.addfile(info, stream)


def zstd19_size(path: Path, output: Path) -> int:
    subprocess.run(["zstd", "-q", "-19", "-f", str(path), "-o", str(output)], check=True, timeout=300.0)
    return output.stat().st_size


def payload_sizes(paths: list[Path], workspace: Path) -> dict[str, Any]:
    if len(paths) == 1:
        packaged = paths[0]
        packaging = "single_file"
    else:
        packaged = workspace / "native-payload.tar"
        deterministic_tar(paths, packaged)
        packaging = "deterministic_ustar"
    outer_path = workspace / "native-payload.zst"
    result = {
        "files": [
            {"name": path.name, "bytes": path.stat().st_size, "sha256": sha256_file(path)}
            for path in sorted(paths, key=lambda item: item.name)
        ],
        "total_bytes": sum(path.stat().st_size for path in paths),
        "packaging": packaging,
        "outer_zstd19_bytes": zstd19_size(packaged, outer_path),
    }
    if len(paths) > 1:
        result["packaged_bytes"] = packaged.stat().st_size
    return result


def classify_process(execution: dict[str, Any], artifacts_exist: bool) -> tuple[str, str | None]:
    code = execution["exit_code"]
    diagnostic = f"{execution['stdout']}\n{execution['stderr']}"
    if code is None:
        return "unsupported", diagnostic.strip()
    if code < 0 or code >= 128:
        return "failed", f"native_crash(exit={code}): {diagnostic.strip()}"
    if code != 0:
        predicate_words = ("unsupported", "cannot be parsed", "missing atom", "invalid input")
        state = "reject" if any(word in diagnostic.lower() for word in predicate_words) else "failed"
        return state, diagnostic.strip()
    if not artifacts_exist:
        return "failed", "native command returned zero without the required payload"
    return "success", None


def probe(arguments: argparse.Namespace) -> dict[str, Any]:
    return {
        "schema": SCHEMA,
        "pdc": {
            "source": str(arguments.pdc_repo),
            "source_revision": git_revision(arguments.pdc_repo),
            "encoder": str(executable(arguments.pdc_encoder)) if executable(arguments.pdc_encoder) else None,
            "decoder": str(executable(arguments.pdc_decoder)) if executable(arguments.pdc_decoder) else None,
        },
        "pic": {
            "source": str(arguments.pic_repo),
            "source_revision": git_revision(arguments.pic_repo),
            "driver": str(arguments.pic_repo / "PIC.py") if (arguments.pic_repo / "PIC.py").is_file() else None,
            "python": sys.version,
        },
        "protestar": {
            "source": str(arguments.protestar_repo),
            "source_revision": git_revision(arguments.protestar_repo),
            "binary": str(executable(arguments.protestar_binary)) if executable(arguments.protestar_binary) else None,
        },
    }


def run_pdc(arguments: argparse.Namespace, source_cif: Path, workspace: Path) -> tuple[dict[str, Any], Path | None, list[Path]]:
    encoder = executable(arguments.pdc_encoder)
    decoder = executable(arguments.pdc_decoder)
    if encoder is None or decoder is None:
        return ({"status": "unsupported", "reason": "PDC encoder/decoder not executable"}, None, [])
    mode = "0" if arguments.mode == "lossless" else "2"
    direct_payload = workspace / "direct.pdc.gz"
    direct_encode = run([str(encoder), str(source_cif), str(direct_payload), f"-l={mode}"])
    direct_status, direct_reason = classify_process(direct_encode, direct_payload.is_file())
    result: dict[str, Any] = {
        "pdc_direct": {"status": direct_status, "reason": direct_reason, "encode": direct_encode},
        "input_projection": "none",
    }
    if direct_status == "success":
        payload = direct_payload
        encode = direct_encode
        status, reason = direct_status, direct_reason
    else:
        projection = workspace / "atom-site-projection.cif"
        atom_site_only_cif(source_cif, projection)
        payload = workspace / "atom-site-projection.pdc.gz"
        encode = run([str(encoder), str(projection), str(payload), f"-l={mode}"])
        status, reason = classify_process(encode, payload.is_file())
        result["pdc_atom_site_projection"] = {"status": status, "reason": reason, "encode": encode}
        result["input_projection"] = "atom_site_only_cif"
    result.update(status=status, reason=reason, encode=encode, native_emission_status=status, native_emission_reason=reason)
    if status != "success":
        return result, None, []
    decoded = workspace / "pdc-decoded.cif"
    decode = run([str(decoder), str(payload), str(decoded), "-f=2"])
    decode_status, decode_reason = classify_process(decode, decoded.is_file())
    result["decode"] = decode
    if decode_status != "success":
        result.update(status="failed", reason=f"decode: {decode_reason}")
        return result, None, [payload]
    return result, decoded, [payload]


def run_pic(arguments: argparse.Namespace, source_cif: Path, workspace: Path) -> tuple[dict[str, Any], Path | None, list[Path]]:
    driver = arguments.pic_repo / "PIC.py"
    if not driver.is_file():
        return ({"status": "unsupported", "reason": "PIC.py not found"}, None, [])
    environment = dict(os.environ)
    environment["PYTHONPATH"] = str(arguments.pic_repo) + os.pathsep + environment.get("PYTHONPATH", "")
    encode = run([sys.executable, str(driver), "-k", str(source_cif)], cwd=arguments.pic_repo, env=environment)
    meta_candidates = sorted(source_cif.parent.glob(source_cif.stem + "*_meta.txt"))
    base = str(meta_candidates[0])[: -len("_meta.txt")] if len(meta_candidates) == 1 else str(source_cif.with_suffix(""))
    base_path = Path(base)
    payloads = [
        Path(base + "_meta.txt"),
        Path(base + "_parameters.bin"),
        *sorted(base_path.parent.glob(base_path.name + "_img_*.png")),
    ]
    payloads = [path for path in payloads if path.is_file() and not path.name.endswith("_forViewing.png")]
    have_required = any(path.name.endswith("_meta.txt") for path in payloads) and any(path.name.endswith("_parameters.bin") for path in payloads) and any("_img_" in path.name for path in payloads)
    status, reason = classify_process(encode, have_required)
    result: dict[str, Any] = {
        "status": status,
        "reason": reason,
        "encode": encode,
        "native_emission_status": status,
        "native_emission_reason": reason,
    }
    if status != "success":
        return result, None, payloads
    decode = run([sys.executable, str(driver), "-dk", base], cwd=arguments.pic_repo, env=environment)
    decoded = Path(base + "_decompressed.cif")
    decode_status, decode_reason = classify_process(decode, decoded.is_file())
    result["decode"] = decode
    if decode_status != "success":
        result.update(status="failed", reason=f"decode: {decode_reason}")
        return result, None, payloads
    return result, decoded, payloads


def run_protestar(arguments: argparse.Namespace, source_cif: Path, workspace: Path) -> tuple[dict[str, Any], Path | None, list[Path]]:
    binary = executable(arguments.protestar_binary)
    if binary is None:
        return ({"status": "unsupported", "reason": "ProteStAr binary not executable"}, None, [])
    payload = workspace / "payload.psa"
    command = [str(binary), "add", "--type", "cif", "--infile", str(source_cif), "--out", str(payload), "--threads", "1"]
    if arguments.mode == "minimal":
        command.append("--minimal")
    elif arguments.mode == "lossy":
        command.extend(("--minimal", "--lossy", "--max-error-bb", str(arguments.max_error_milliangstrom), "--max-error-sc", str(arguments.max_error_milliangstrom)))
    encode = run(command)
    status, reason = classify_process(encode, payload.is_file())
    result: dict[str, Any] = {
        "status": status,
        "reason": reason,
        "encode": encode,
        "native_emission_status": status,
        "native_emission_reason": reason,
    }
    if status != "success":
        return result, None, []
    decoded_directory = workspace / "protestar-decoded"
    decoded_directory.mkdir()
    decode = run([str(binary), "get", "--in", str(payload), "--outdir", str(decoded_directory), "--type", "cif", "--all", "--threads", "1"])
    candidates = sorted(decoded_directory.rglob("*.cif"))
    decode_status, decode_reason = classify_process(decode, len(candidates) == 1)
    result["decode"] = decode
    if decode_status != "success":
        result.update(status="failed", reason=f"decode: {decode_reason or 'expected exactly one CIF'}")
        return result, None, [payload]
    return result, candidates[0], [payload]


def execute(arguments: argparse.Namespace) -> dict[str, Any]:
    source = arguments.input.resolve()
    output_root = arguments.workdir.resolve()
    output_root.mkdir(parents=True, exist_ok=True)
    workspace = Path(tempfile.mkdtemp(prefix=f"{arguments.adapter}-", dir=output_root))
    source_text = read_cif(source)
    source_cif = workspace / "input.cif"
    source_cif.write_text(source_text)
    source_table = parse_atom_site(source_cif)
    standardized_source = workspace / "source.cif.zst"
    source_zstd19_bytes = zstd19_size(source_cif, standardized_source)

    if arguments.adapter == "pdc" and arguments.mode == "minimal":
        native, decoded, payloads = ({"status": "unsupported", "reason": "PDC minimal projection is not contracted"}, None, [])
        semantic_scope = "coordinate_and_bfactor_projection"
        modelcif_complete = False
    elif arguments.adapter == "pdc":
        native, decoded, payloads = run_pdc(arguments, source_cif, workspace)
        semantic_scope = "coordinate_and_bfactor_projection"
        modelcif_complete = False
    elif arguments.adapter == "pic" and arguments.mode != "lossy":
        native, decoded, payloads = ({"status": "unsupported", "reason": "PIC is inherently lossy; invoke --mode lossy"}, None, [])
        semantic_scope = "lossy_coordinate_projection_with_text_metadata_sidecars"
        modelcif_complete = False
    elif arguments.adapter == "pic":
        native, decoded, payloads = run_pic(arguments, source_cif, workspace)
        semantic_scope = "lossy_coordinate_projection_with_text_metadata_sidecars"
        modelcif_complete = False
    else:
        native, decoded, payloads = run_protestar(arguments, source_cif, workspace)
        semantic_scope = "full_cif" if arguments.mode == "lossless" else "minimal_or_lossy_cif"
        modelcif_complete = arguments.mode == "lossless"

    result: dict[str, Any] = {
        "schema": SCHEMA,
        "adapter": arguments.adapter,
        "mode": arguments.mode,
        "source": str(source),
        "source_sha256": sha256_file(source),
        "source_as_delivered_bytes": source.stat().st_size,
        "source_zstd19_bytes": source_zstd19_bytes,
        "workspace": str(workspace),
        "semantic_scope": semantic_scope,
        "modelcif_complete": modelcif_complete,
        **native,
    }
    if payloads:
        result["payload"] = payload_sizes(payloads, workspace)
    if native["status"] == "success" and decoded is not None:
        try:
            metrics = coordinate_metrics(source_table, parse_atom_site(decoded))
            result["decoded"] = str(decoded)
            result["coordinate_metrics"] = metrics
            identity_ok = metrics["identity_multiset_equal"] if modelcif_complete else metrics["structure_identity_multiset_equal"]
            if not identity_ok:
                result.update(status="failed", reason="decoded_atom_identity_mismatch")
        except (ArithmeticError, UnicodeError, ValueError) as error:
            result.update(status="failed", reason=f"decoded_atom_site_error: {error}")

    success = result["status"] == "success"
    result["native_or_fallback_transfer_zstd19_bytes"] = (
        result["payload"]["outer_zstd19_bytes"] if success else source_zstd19_bytes
    )
    result["full_modelcif_transfer_zstd19_bytes"] = (
        result["payload"]["outer_zstd19_bytes"] if success and modelcif_complete else source_zstd19_bytes
    )
    result["used_source_fallback"] = not success
    return result


def default_ghq_root() -> Path:
    result = subprocess.run(["ghq", "root"], text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return Path(result.stdout.strip()) if result.returncode == 0 else Path.home() / "ghq"


def main() -> None:
    ghq = default_ghq_root()
    parser = argparse.ArgumentParser()
    parser.add_argument("--pdc-repo", type=Path, default=ghq / "github.com/kad-ecoli/pdc")
    parser.add_argument("--pic-repo", type=Path, default=ghq / "github.com/lukestaniscia/PIC")
    parser.add_argument("--protestar-repo", type=Path, default=ghq / "github.com/refresh-bio/protestar")
    parser.add_argument("--pdc-encoder", type=Path, default=Path(os.environ.get("PDC_BIN", ghq / "github.com/kad-ecoli/pdc/pdc")))
    parser.add_argument("--pdc-decoder", type=Path, default=Path(os.environ.get("PDD_BIN", ghq / "github.com/kad-ecoli/pdc/pdd")))
    parser.add_argument("--protestar-binary", type=Path, default=Path(os.environ.get("PROTESTAR_BIN", ghq / "github.com/refresh-bio/protestar/bin/protestar")))
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("probe")
    run_parser = subparsers.add_parser("run")
    run_parser.add_argument("--adapter", choices=("pdc", "pic", "protestar"), required=True)
    run_parser.add_argument("--mode", choices=("lossless", "minimal", "lossy"), default="lossless")
    run_parser.add_argument("--max-error-milliangstrom", type=int, default=100)
    run_parser.add_argument("--workdir", type=Path, required=True)
    run_parser.add_argument("input", type=Path)
    arguments = parser.parse_args()
    output = probe(arguments) if arguments.command == "probe" else execute(arguments)
    print(json.dumps(output, sort_keys=True))


if __name__ == "__main__":
    main()
