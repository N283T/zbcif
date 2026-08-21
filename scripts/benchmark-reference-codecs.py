#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy==2.5.2", "jsonschema==4.25.1"]
# ///
"""Two-track AF2 dimer benchmark for native and semantic comparisons.

Track A reports the artifacts a tool actually emits, without pretending that
all formats retain the same information.  It also reports a practical complete
population transfer where a failed primary conversion falls back to the input
``.cif.zst`` byte-for-byte.

Track B compares independently decoded ordered atom identities and Cartesian
coordinates.  Exact and lossy fidelity classes remain separate; metadata
scope is displayed rather than silently normalized away.
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import jsonschema
import math
import os
import random
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

from bounded_subprocess import run_bounded


SCHEMA = "zaf-reference-comparison-v2"
DEFAULT_SEED = 0x5A46


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot import {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


REPOSITORY = Path(__file__).resolve().parent.parent
RATE = load_module("zaf_rate_distortion_v1", REPOSITORY / "scripts/benchmark-zaf-rate-distortion.py")
FOLDCOMP = load_module("zaf_foldcomp_adapter", REPOSITORY / "scripts/reference_adapters/foldcomp.py")
PDC_PIC_SCRIPT = REPOSITORY / "scripts/reference_adapters/pdc_pic.py"


ADAPTER_SCOPE = {
    "source_cif_zst": "full_source_modelcif",
    "zaf_exact_minimal": "af2_core_exact; explicit minimal metadata omissions",
    "zafq_grid_0.02": "af2_core; bounded Cartesian grid; explicit minimal metadata omissions",
    "foldcomp_split_ab": "single-chain FCZ coordinate/sequence projection; A/B association sidecar",
    "pdc_lossless": "coordinate/B-factor projection; direct and projected paths tested; failures retained",
    "pic_lossy": "PIC coordinate images plus required text/parameter sidecars",
    "protestar_lossless": "full CIF candidate when an executable is available",
}

SEMANTIC_REPRESENTATION = {
    "source_cif_zst": "zstd-19 ordered-atom coordinate-profile CIF projection",
    "zaf_exact_minimal": "native minimal ZAF",
    "zafq_grid_0.02": "native minimal ZAF-Q on a 0.02 Å grid",
    "foldcomp_split_ab": "two projected single-chain FCZ files + counted zstd order correction",
    "pdc_lossless": "PDC direct CIF or explicitly reported atom_site projection",
    "pic_lossy": "PIC images + all decoder-required native sidecars",
    "protestar_lossless": "native ProteStAr full-CIF collection payload",
}

EXPECTED_FIDELITY = {
    "source_cif_zst": "exact",
    "zaf_exact_minimal": "exact",
    "zafq_grid_0.02": "bounded_grid_0.02",
    "foldcomp_split_ab": "lossy_unbounded",
    "pdc_lossless": "exact_coordinate_projection",
    "pic_lossy": "lossy_unbounded",
    "protestar_lossless": "exact",
}


def json_dump(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def artifact_file(path: Path, role: str, *, name: str | None = None) -> dict[str, Any]:
    return {
        "name": name or path.name,
        "role": role,
        "bytes": path.stat().st_size,
        "sha256": RATE.sha256_file(path),
    }


def preserve_artifacts(
    artifact_root: Path | None,
    track: str,
    adapter: str,
    corpus: str,
    source: Path,
    paths: list[Path],
) -> None:
    if artifact_root is None:
        return
    destination = artifact_root / track / adapter / corpus / source.name
    destination.mkdir(parents=True, exist_ok=False)
    seen: set[str] = set()
    for path in paths:
        if not path.is_file() or path.is_symlink():
            raise ValueError(f"staged artifact is not a regular file: {path}")
        if path.name in seen:
            raise ValueError(f"duplicate staged artifact basename: {path.name}")
        seen.add(path.name)
        copied = destination / path.name
        shutil.copyfile(path, copied)
        if copied.stat().st_size != path.stat().st_size or RATE.sha256_file(copied) != RATE.sha256_file(path):
            raise ValueError(f"staged artifact copy mismatch: {path}")


def external_payload_paths(raw: dict[str, Any], payload: dict[str, Any], workspace: Path) -> list[Path]:
    raw_workspace_value = raw.get("workspace")
    if not isinstance(raw_workspace_value, str):
        raise ValueError("external adapter workspace is missing")
    raw_workspace = Path(raw_workspace_value).resolve(strict=True)
    workspace_root = workspace.resolve(strict=True)
    if not raw_workspace.is_relative_to(workspace_root):
        raise ValueError("external adapter workspace escaped the requested root")
    paths: list[Path] = []
    for item in payload["files"]:
        name = item["name"]
        if Path(name).name != name:
            raise ValueError("external adapter artifact name is not a basename")
        path = raw_workspace / name
        if not path.is_file() or path.is_symlink():
            raise ValueError(f"external adapter artifact is not a regular file: {name}")
        if path.stat().st_size != item["bytes"] or RATE.sha256_file(path) != item["sha256"]:
            raise ValueError(f"external adapter artifact inventory mismatch: {name}")
        paths.append(path)
    return paths


def association_bytes(value: dict[str, Any]) -> bytes:
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def deterministic_tar(paths: list[Path], association: dict[str, Any] | None, output: Path) -> int:
    encoded_association = None if association is None else association_bytes(association)
    with tarfile.open(output, "w", format=tarfile.USTAR_FORMAT) as archive:
        for path in sorted(paths, key=lambda item: item.name):
            info = archive.gettarinfo(str(path), arcname=path.name)
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mtime = 0
            with path.open("rb") as stream:
                archive.addfile(info, stream)
        if encoded_association is not None:
            info = tarfile.TarInfo("association.json")
            info.size = len(encoded_association)
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mtime = 0
            import io

            archive.addfile(info, io.BytesIO(encoded_association))
    return len(encoded_association or b"")


def zstd19_size(path: Path, output: Path) -> int:
    subprocess.run(["zstd", "-q", "-19", "-f", str(path), "-o", str(output)], check=True, timeout=300.0)
    return output.stat().st_size


def base_record(adapter: str, corpus: str, source: Path) -> dict[str, Any]:
    return {
        "schema": SCHEMA,
        "adapter": adapter,
        "corpus": corpus,
        "source_name": source.name,
        "source_sha256": RATE.sha256_file(source),
        "source_as_delivered_bytes": source.stat().st_size,
        "semantic_scope": ADAPTER_SCOPE[adapter],
    }


def structure_coordinate_distortion(source: Any, decoded: Any) -> dict[str, Any]:
    source_keys = [(key[0], key[2], key[3], key[4]) for key in source.keys]
    decoded_keys = [(key[0], key[2], key[3], key[4]) for key in decoded.keys]
    if source_keys != decoded_keys:
        raise ValueError("ordered structure atom identity mismatch")
    sum_squared = 0.0
    max_axis = 0.0
    max_distance_squared = 0.0
    exact = True
    for source_xyz, decoded_xyz in zip(source.decimal_coordinates, decoded.decimal_coordinates, strict=True):
        differences = tuple(float(right - left) for left, right in zip(source_xyz, decoded_xyz, strict=True))
        exact = exact and all(value == 0.0 for value in differences)
        distance_squared = sum(value * value for value in differences)
        sum_squared += distance_squared
        max_axis = max(max_axis, *(abs(value) for value in differences))
        max_distance_squared = max(max_distance_squared, distance_squared)
    return {
        "atom_count": len(source_keys),
        "coordinate_exact": exact,
        "sum_squared_distance_angstrom2": sum_squared,
        "rmsd_angstrom": math.sqrt(sum_squared / len(source_keys)),
        "max_axis_error_angstrom": max_axis,
        "max_distance_error_angstrom": math.sqrt(max_distance_squared),
        "ordered_structure_identity_equal": True,
    }


def independent_validation(decoder: str) -> dict[str, Any]:
    return {
        "decoder": decoder,
        "ordered_identity_equal": True,
        "coordinates_decoded_from_counted_artifacts": True,
        "counted_artifacts_self_contained": True,
    }


def finalize_record(record: dict[str, Any]) -> dict[str, Any]:
    success = record["primary_status"] == "success"
    delivered = record["source_as_delivered_bytes"]
    native = record.get("native_artifacts")
    record["native_practical"] = {
        "fallback_used": not success,
        "population_transfer_artifact_bytes": native["artifact_bytes"] if success else delivered,
        "population_transfer_package_bytes": native["package_bytes"] if success else delivered,
        "population_transfer_outer_bytes": native["outer_bytes"] if success else delivered,
        "fallback_bytes": 0 if success else delivered,
        "population_coverage_complete": True,
    }
    semantic = record.get("semantic_normalized")
    if semantic is None:
        record["semantic_normalized"] = {
            "target_profile": "ordered_atom_identity_cartesian_v1",
            "semantic_representation": SEMANTIC_REPRESENTATION[record["adapter"]],
            "status": "not_comparable",
        }
    return record


def zaf_record(
    zbcif: Path,
    source: Path,
    source_table: Any,
    source_spatial: Any,
    corpus: str,
    workspace: Path,
    artifact_root: Path | None,
    *,
    quantized: bool,
) -> dict[str, Any]:
    adapter = "zafq_grid_0.02" if quantized else "zaf_exact_minimal"
    raw = RATE.run_zaf_record(
        zbcif,
        source,
        source_table,
        corpus,
        "zaf_q" if quantized else "zaf_exact",
        "0.02" if quantized else None,
        workspace,
        19,
        source_spatial,
        RATE.sha256_file(source),
    )
    record = base_record(adapter, corpus, source)
    record["primary_status"] = raw["status"]
    if raw["status"] != "success":
        record["reason"] = raw.get("reason", "unknown failure")
        return finalize_record(record)
    stem = f"{corpus}-{source.name}-{'zaf_q' if quantized else 'zaf_exact'}-{'0.02' if quantized else 'exact'}"
    encoded = workspace / f"{stem}.{'zafq' if quantized else 'zaf'}"
    record["native_artifacts"] = {
        "primary_payload_bytes": raw["sizes"]["encoded_bytes"],
        "required_sidecar_bytes": 0,
        "artifact_bytes": raw["sizes"]["encoded_bytes"],
        "package_bytes": raw["sizes"]["encoded_bytes"],
        "outer_bytes": raw["sizes"]["outer_bytes"],
        "artifact_count": 1,
        "package": "single_file",
        "files": [artifact_file(encoded, "primary_payload")],
    }
    record["timing"] = raw["timing"]
    record["semantic_normalized"] = {
        "target_profile": "ordered_atom_identity_cartesian_v1",
        "status": "success",
        "fidelity": "bounded_grid_0.02" if quantized else "exact",
        "native_component_bytes": raw["sizes"]["encoded_bytes"],
        "correction_bytes": 0,
        "normalized_total_bytes": raw["sizes"]["encoded_bytes"],
        "distortion": raw["distortion"],
        "independent_validation": independent_validation("zbcif zafq-decode" if quantized else "zbcif zaf-decode"),
        "counted_artifacts": [artifact_file(encoded, "native_component")],
    }
    preserve_artifacts(artifact_root, "native", adapter, corpus, source, [encoded])
    preserve_artifacts(artifact_root, "semantic", adapter, corpus, source, [encoded])
    return finalize_record(record)


def foldcomp_record(binary: Path | None, source: Path, source_table: Any, source_spatial: Any, corpus: str, workspace: Path, artifact_root: Path | None) -> dict[str, Any]:
    del source_spatial  # The normalized profile deliberately excludes entity/contact metadata.
    adapter = "foldcomp_split_ab"
    record = base_record(adapter, corpus, source)
    if binary is None:
        record.update(primary_status="unsupported", reason="Foldcomp executable not supplied")
        return finalize_record(record)
    source_bytes = RATE.read_source(source)
    member = workspace / f"foldcomp-{corpus}-{source.name}"
    member.mkdir(parents=True, exist_ok=False)

    # Track A: direct upstream CIF operation and the artifacts it actually emits.
    try:
        version = FOLDCOMP.probe_version(binary)
        native_input = member / "native-input.cif"
        native_input.write_bytes(source_bytes)
        native_prefix = member / "native-output.fcz"
        started = time.perf_counter()
        native_execution = run_bounded(
            [str(binary), "compress", str(native_input), str(native_prefix)],
            timeout_seconds=300.0,
            stdout_limit=0,
            stderr_limit=1 << 20,
        )
        diagnostic = native_execution.stderr[-2048:].decode(errors="replace")
        native_seconds = time.perf_counter() - started
        direct_fczs = sorted(member.glob("native-output*.fcz"))
        if native_execution.timed_out or native_execution.output_limit_exceeded or native_execution.returncode != 0 or len(direct_fczs) != 2:
            raise FOLDCOMP.AdapterError(
                f"direct Foldcomp CIF conversion failed: exit={native_execution.returncode}, files={len(direct_fczs)}, {diagnostic}"
            )
        direct_fczs = map_direct_foldcomp_members(binary, direct_fczs, source_table, member)
        association = {
            "schema": "zaf-foldcomp-association-v1",
            "source": source.name,
            "members": [{"chain": chain, "file": path.name} for chain, path in zip(("A", "B"), direct_fczs, strict=True)],
        }
        association_path = member / "association.json"
        association_path.write_bytes(association_bytes(association))
        package = member / "foldcomp-record.tar"
        sidecar_size = deterministic_tar(direct_fczs, association, package)
        outer = member / "foldcomp-record.tar.zst"
        direct_size = sum(path.stat().st_size for path in direct_fczs)
        record.update(
            primary_status="success",
            native_artifacts={
                "primary_payload_bytes": direct_size,
                "required_sidecar_bytes": sidecar_size,
                "artifact_bytes": direct_size + sidecar_size,
                "package_bytes": package.stat().st_size,
                "outer_bytes": zstd19_size(package, outer),
                "artifact_count": 3,
                "package": "deterministic_ustar",
                "files": [
                    *(artifact_file(path, "primary_payload") for path in direct_fczs),
                    artifact_file(association_path, "required_sidecar"),
                ],
            },
            timing={"native_encode": {"wall_seconds": native_seconds}},
            adapter_details={
                "native_input": "source_cif_direct",
                "semantic_input": "exact_0.001A_single_chain_PDB_projection",
                "native_direct_fcz_bytes": direct_size,
                "foldcomp_version": version,
            },
        )
        preserve_artifacts(artifact_root, "native", adapter, corpus, source, [*direct_fczs, association_path])
    except (FOLDCOMP.AdapterError, OSError, ValueError, subprocess.SubprocessError) as error:
        record.update(primary_status="failed", reason=str(error))

    # Track B remains independent. Failure here must not erase Track A success.
    try:
        normalized_member = member / "normalized"
        output = normalized_member / "joined.cif"
        result = FOLDCOMP.run(binary, source_bytes, normalized_member, output, allow_order_correction=True)
        normalized_fczs = sorted(normalized_member.glob("chain-*.fcz"))
        if len(normalized_fczs) != 2:
            raise FOLDCOMP.AdapterError(f"expected two normalized FCZ members, got {len(normalized_fczs)}")
        normalized_association = {
            "schema": "zaf-foldcomp-association-v1",
            "source": source.name,
            "members": [{"chain": chain, "file": path.name} for chain, path in zip(("A", "B"), normalized_fczs, strict=True)],
            "ordered_atom_keys": [
                {"chain": key[0], "seq": key[2], "comp": key[3], "atom": key[4]}
                for key in source_table.keys
            ],
        }
        correction_path = normalized_member / "semantic-association.json"
        correction_path.write_bytes(association_bytes(normalized_association))
        compressed_correction = normalized_member / "semantic-association.json.zst"
        correction_size = zstd19_size(correction_path, compressed_correction)
        counted_directory = member / "counted-semantic-artifacts"
        counted_directory.mkdir()
        counted_fczs: list[Path] = []
        for path in normalized_fczs:
            copied = counted_directory / path.name
            shutil.copyfile(path, copied)
            counted_fczs.append(copied)
        counted_correction = counted_directory / compressed_correction.name
        shutil.copyfile(compressed_correction, counted_correction)
        independent_workspace = member / "independent-semantic-decode"
        independent_output = independent_workspace / "decoded.cif"
        FOLDCOMP.decode_counted_profile(
            binary,
            counted_directory,
            counted_correction,
            independent_workspace,
            independent_output,
        )
        metrics = structure_coordinate_distortion(source_table, RATE.parse_atom_site(independent_output))
        record["semantic_normalized"] = {
            "target_profile": "ordered_atom_identity_cartesian_v1",
            "semantic_representation": SEMANTIC_REPRESENTATION[adapter],
            "status": "success",
            "fidelity": EXPECTED_FIDELITY[adapter],
            "native_component_bytes": result["native_encoded_bytes"],
            "correction_bytes": correction_size,
            "normalized_total_bytes": result["native_encoded_bytes"] + correction_size,
            "distortion": metrics,
            "independent_validation": independent_validation("foldcomp decompress + counted order-correction join"),
            "counted_artifacts": [
                *(artifact_file(path, "native_component") for path in counted_fczs),
                artifact_file(counted_correction, "semantic_correction"),
            ],
        }
        record.setdefault("timing", {})["normalized_adapter"] = result["timing"]
        record.setdefault("adapter_details", {})["semantic_projection_fcz_bytes"] = result["native_encoded_bytes"]
        record["adapter_details"]["semantic_order_correction_counted"] = result["atom_order_corrected"]
        record["adapter_details"]["semantic_correction"] = {
            "codec": "zstd-19",
            "bytes": correction_size,
            "sha256": RATE.sha256_file(compressed_correction),
        }
        preserve_artifacts(artifact_root, "semantic", adapter, corpus, source, [*counted_fczs, counted_correction])
    except (FOLDCOMP.AdapterError, OSError, ValueError, subprocess.SubprocessError) as error:
        record["semantic_normalized"] = {
            "target_profile": "ordered_atom_identity_cartesian_v1",
            "status": "failed",
            "reason": str(error),
        }
    return finalize_record(record)


def external_adapter_record(
    adapter: str,
    mode: str,
    source: Path,
    corpus: str,
    workspace: Path,
    artifact_root: Path | None,
    *,
    pdc: Path | None,
    pdd: Path | None,
    protestar: Path | None,
) -> dict[str, Any]:
    command = ["uv", "run", str(PDC_PIC_SCRIPT)]
    if pdc is not None:
        command.extend(("--pdc-encoder", str(pdc)))
    if pdd is not None:
        command.extend(("--pdc-decoder", str(pdd)))
    if protestar is not None:
        command.extend(("--protestar-binary", str(protestar)))
    command.extend(("run", "--adapter", adapter, "--mode", mode, "--workdir", str(workspace), str(source)))
    started = time.perf_counter()
    try:
        execution = run_bounded(
            command,
            timeout_seconds=600.0,
            stdout_limit=16 * 1024 * 1024 + 1,
            stderr_limit=1 << 20,
        )
    except OSError:
        record = base_record({"pdc": "pdc_lossless", "pic": "pic_lossy", "protestar": "protestar_lossless"}[adapter], corpus, source)
        record.update(primary_status="failed", reason="reference adapter process could not start")
        return finalize_record(record)
    elapsed = time.perf_counter() - started
    stdout_bytes = execution.stdout
    stderr_tail = execution.stderr[-2048:].decode(errors="replace")
    adapter_name = {"pdc": "pdc_lossless", "pic": "pic_lossy", "protestar": "protestar_lossless"}[adapter]
    record = base_record(adapter_name, corpus, source)
    if execution.timed_out:
        record.update(primary_status="failed", reason="reference adapter timed out")
        return finalize_record(record)
    if execution.output_limit_exceeded:
        record.update(primary_status="failed", reason="reference adapter output limit exceeded")
        return finalize_record(record)
    if execution.returncode != 0:
        record.update(primary_status="failed", reason=f"adapter process exit={execution.returncode}: {stderr_tail}")
        return finalize_record(record)
    if len(stdout_bytes) > 16 * 1024 * 1024:
        record.update(primary_status="failed", reason="adapter JSON exceeded 16 MiB limit")
        return finalize_record(record)
    try:
        raw = json.loads(stdout_bytes)
        if not isinstance(raw, dict) or raw.get("schema") != "zaf-reference-adapter-v1":
            raise ValueError("unexpected adapter schema")
        if raw.get("adapter") != adapter or raw.get("mode") != mode:
            raise ValueError("adapter or mode response mismatch")
        if raw.get("status") not in {"success", "unsupported", "reject", "failed"}:
            raise ValueError("invalid adapter status")
        if "payload" in raw:
            payload = raw["payload"]
            if not isinstance(payload.get("files"), list) or not all(
                isinstance(item, dict)
                and isinstance(item.get("name"), str)
                and isinstance(item.get("bytes"), int)
                and isinstance(item.get("sha256"), str)
                for item in payload["files"]
            ):
                raise ValueError("invalid payload inventory")
    except (json.JSONDecodeError, ValueError, TypeError, KeyError) as error:
        record.update(primary_status="failed", reason=f"adapter JSON failure ({error}): {stderr_tail}")
        return finalize_record(record)

    # Track A follows the direct native invocation, never a projected PDC retry.
    if adapter == "pdc":
        direct = raw.get("pdc_direct", {})
        if raw.get("input_projection") == "none":
            primary_status = raw.get("native_emission_status", raw["status"])
            primary_reason = raw.get("native_emission_reason")
            primary_payload = raw.get("payload")
        else:
            primary_status = direct.get("status", "failed")
            primary_reason = direct.get("reason", "PDC direct ModelCIF operation failed")
            primary_payload = None
    else:
        primary_status = raw.get("native_emission_status", raw["status"])
        primary_reason = raw.get("native_emission_reason")
        primary_payload = raw.get("payload") if primary_status == "success" else None
    record["primary_status"] = primary_status
    record["reason"] = primary_reason
    record["adapter_details"] = {
        key: raw[key]
        for key in ("input_projection", "pdc_direct", "pdc_atom_site_projection")
        if key in raw
    }
    if adapter == "pdc" and raw.get("input_projection") != "none" and "payload" in raw:
        record["adapter_details"]["projected_native_artifacts"] = raw["payload"]
    if primary_status == "success" and primary_payload is not None:
        payload = primary_payload
        package_bytes = payload.get("packaged_bytes", payload["total_bytes"])
        if adapter == "pic":
            primary_bytes = sum(item["bytes"] for item in payload["files"] if "_img_" in item["name"])
            sidecar_bytes = payload["total_bytes"] - primary_bytes
        else:
            primary_bytes = payload["total_bytes"]
            sidecar_bytes = 0
        record["native_artifacts"] = {
            "primary_payload_bytes": primary_bytes,
            "required_sidecar_bytes": sidecar_bytes,
            "artifact_bytes": payload["total_bytes"],
            "package_bytes": package_bytes,
            "outer_bytes": payload["outer_zstd19_bytes"],
            "artifact_count": len(payload["files"]),
            "package": payload["packaging"],
            "files": [
                {
                    **item,
                    "role": "primary_payload" if (adapter != "pic" or "_img_" in item["name"]) else "required_sidecar",
                }
                for item in payload["files"]
            ],
        }
        preserve_artifacts(
            artifact_root,
            "native",
            adapter_name,
            corpus,
            source,
            external_payload_paths(raw, payload, workspace),
        )

    # Track B may use PDC's explicitly labelled atom_site projection, but it
    # must independently preserve the ordered structure keys.
    metrics = raw.get("coordinate_metrics")
    identity = bool(metrics and metrics.get("ordered_structure_identity_equal"))
    semantic_status = "success" if raw.get("status") == "success" and identity else "failed"
    if semantic_status == "success":
        payload = raw["payload"]
        fidelity = EXPECTED_FIDELITY[adapter_name]
        fidelity_ok = True
        if fidelity in {"exact", "exact_coordinate_projection"}:
            fidelity_ok = bool(metrics.get("coordinate_exact"))
        if not fidelity_ok:
            semantic_status = "failed"
    if semantic_status == "success":
        record["semantic_normalized"] = {
            "target_profile": "ordered_atom_identity_cartesian_v1",
            "status": "success",
            "fidelity": EXPECTED_FIDELITY[adapter_name],
            "native_component_bytes": payload["total_bytes"],
            "correction_bytes": 0,
            "normalized_total_bytes": payload["total_bytes"],
            "distortion": metrics,
            "independent_validation": independent_validation({"pdc_lossless": "pdd", "pic_lossy": "PIC.py -dk", "protestar_lossless": "protestar get"}[adapter_name]),
            "counted_artifacts": [
                {
                    **item,
                    "role": "native_component",
                }
                for item in payload["files"]
            ],
        }
        preserve_artifacts(
            artifact_root,
            "semantic",
            adapter_name,
            corpus,
            source,
            external_payload_paths(raw, payload, workspace),
        )
    else:
        record["semantic_normalized"] = {
            "target_profile": "ordered_atom_identity_cartesian_v1",
            "status": "failed" if raw.get("status") != "unsupported" else "not_comparable",
            "reason": raw.get("reason") or "ordered decoded structure identity or fidelity mismatch",
        }
    record["timing"] = {"adapter_wall_seconds": elapsed, "execution_exit_code": execution.returncode}
    return finalize_record(record)


def write_coordinate_profile(source_table: Any, output: Path) -> None:
    lines = [
        "data_ordered_atom_identity_cartesian_v1",
        "#",
        "loop_",
        "_atom_site.label_asym_id",
        "_atom_site.label_entity_id",
        "_atom_site.label_seq_id",
        "_atom_site.label_comp_id",
        "_atom_site.label_atom_id",
        "_atom_site.Cartn_x",
        "_atom_site.Cartn_y",
        "_atom_site.Cartn_z",
    ]
    for key, xyz in zip(source_table.keys, source_table.decimal_coordinates, strict=True):
        values = (key[0], key[1], key[2], key[3], key[4], *(format(value, "f") for value in xyz))
        if any(not value or any(character.isspace() for character in value) for value in values):
            raise ValueError("coordinate profile contains an unsafe token")
        lines.append(" ".join(values))
    lines.append("#")
    output.write_text("\n".join(lines) + "\n")


def source_record(source: Path, corpus: str, source_table: Any, workspace: Path, artifact_root: Path | None) -> dict[str, Any]:
    record = base_record("source_cif_zst", corpus, source)
    size = source.stat().st_size
    profile = workspace / f"{corpus}-{source.name}.ordered-atom-coordinate.cif"
    write_coordinate_profile(source_table, profile)
    profile_zstd = profile.with_suffix(profile.suffix + ".zst")
    profile_size = zstd19_size(profile, profile_zstd)
    profile_metrics = structure_coordinate_distortion(source_table, RATE.parse_atom_site(profile_zstd))
    preserve_artifacts(artifact_root, "native", "source_cif_zst", corpus, source, [source])
    preserve_artifacts(artifact_root, "semantic", "source_cif_zst", corpus, source, [profile_zstd])
    record.update(
        primary_status="success",
        native_artifacts={
            "primary_payload_bytes": size,
            "required_sidecar_bytes": 0,
            "artifact_bytes": size,
            "package_bytes": size,
            "outer_bytes": size,
            "artifact_count": 1,
            "package": "single_file_as_delivered",
            "files": [artifact_file(source, "primary_payload")],
        },
        semantic_normalized={
            "target_profile": "ordered_atom_identity_cartesian_v1",
            "status": "success",
            "fidelity": "exact",
            "native_component_bytes": profile_size,
            "correction_bytes": 0,
            "normalized_total_bytes": profile_size,
            "distortion": profile_metrics,
            "independent_validation": independent_validation("zstd + coordinate-profile CIF parser"),
            "counted_artifacts": [artifact_file(profile_zstd, "native_component")],
        },
    )
    return finalize_record(record)


def aggregate(records: list[dict[str, Any]], populations: dict[str, dict[str, Any]]) -> dict[str, Any]:
    native: list[dict[str, Any]] = []
    semantic: list[dict[str, Any]] = []
    groups: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
    for record in records:
        groups[(record["adapter"], record["corpus"])].append(record)
    for (adapter, corpus), items in sorted(groups.items()):
        statuses = Counter(item["primary_status"] for item in items)
        successes = [item for item in items if item["primary_status"] == "success"]
        native.append(
            {
                "adapter": adapter,
                "corpus": corpus,
                "semantic_scope": ADAPTER_SCOPE[adapter],
                "attempted_records": len(items),
                "primary_statuses": dict(statuses),
                "primary_success_records": len(successes),
                "fallback_records": len(items) - len(successes),
                "population_coverage_complete": all(item["native_practical"]["population_coverage_complete"] for item in items),
                "successful_primary_payload_bytes": sum(item["native_artifacts"]["primary_payload_bytes"] for item in successes),
                "successful_required_sidecar_bytes": sum(item["native_artifacts"]["required_sidecar_bytes"] for item in successes),
                "practical_population_artifact_bytes": sum(item["native_practical"]["population_transfer_artifact_bytes"] for item in items),
                "practical_population_record_package_bytes": sum(item["native_practical"]["population_transfer_package_bytes"] for item in items),
                "practical_population_record_outer_bytes": sum(item["native_practical"]["population_transfer_outer_bytes"] for item in items),
                "fallback_bytes": sum(item["native_practical"]["fallback_bytes"] for item in items),
            }
        )
        expected_fidelity = EXPECTED_FIDELITY[adapter]
        comparable = [
            item
            for item in items
            if item["semantic_normalized"]["status"] == "success"
            and item["semantic_normalized"].get("fidelity") == expected_fidelity
        ]
        distortions = [item["semantic_normalized"].get("distortion") for item in comparable]
        distortions = [value for value in distortions if value is not None]
        population_complete = len(comparable) == len(items)
        rankable = population_complete and expected_fidelity != "lossy_unbounded"
        population = populations[corpus]
        entry: dict[str, Any] = {
            "adapter": adapter,
            "corpus": corpus,
            "target_profile": "ordered_atom_identity_cartesian_v1",
            "semantic_representation": SEMANTIC_REPRESENTATION[adapter],
            "attempted_records": len(items),
            "normalized_success_records": len(comparable),
            "fidelity": expected_fidelity,
            "population_ordered_names_sha256": population["ordered_names_sha256"],
            "population_ordered_names_and_content_sha256": population["ordered_names_and_content_sha256"],
            "population_coverage_complete": population_complete,
            "rankable": rankable,
            "native_component_bytes": sum(item["semantic_normalized"].get("native_component_bytes", 0) for item in comparable),
            "correction_bytes": sum(item["semantic_normalized"].get("correction_bytes", 0) for item in comparable),
            "normalized_total_bytes": sum(item["semantic_normalized"].get("normalized_total_bytes", 0) for item in comparable),
        }
        if not population_complete:
            entry["non_rankable_reason"] = "semantic normalization did not succeed for the complete fixed population"
        elif expected_fidelity == "lossy_unbounded":
            entry["non_rankable_reason"] = "unbounded lossy results are rate-distortion points without a common error budget"
        if distortions:
            atom_count = sum(value["atom_count"] if "atom_count" in value else value["source_atom_count"] for value in distortions)
            sum_sq = sum(value["sum_squared_distance_angstrom2"] for value in distortions)
            entry["distortion"] = {
                "coordinate_exact_records": sum(bool(value.get("coordinate_exact")) for value in distortions),
                "atom_weighted_rmsd_angstrom": math.sqrt(sum_sq / atom_count),
                "max_axis_error_angstrom": max(value["max_axis_error_angstrom"] for value in distortions),
                "max_distance_error_angstrom": max(value["max_distance_error_angstrom"] for value in distortions),
            }
        semantic.append(entry)
    return {"native_practical_aggregates": native, "semantic_normalized_aggregates": semantic}


def validate_records(records: list[dict[str, Any]]) -> None:
    for record in records:
        native = record.get("native_artifacts")
        if record["primary_status"] == "success" and native is None:
            raise ValueError(f"{record['adapter']} {record['source_name']}: successful Track A lacks native artifacts")
        if native is not None:
            files = native["files"]
            if native["artifact_count"] != len(files):
                raise ValueError(f"{record['adapter']} {record['source_name']}: artifact count mismatch")
            primary = sum(item["bytes"] for item in files if item["role"] == "primary_payload")
            sidecars = sum(item["bytes"] for item in files if item["role"] != "primary_payload")
            if primary != native["primary_payload_bytes"] or sidecars != native["required_sidecar_bytes"]:
                raise ValueError(f"{record['adapter']} {record['source_name']}: artifact role byte mismatch")
            if primary + sidecars != native["artifact_bytes"]:
                raise ValueError(f"{record['adapter']} {record['source_name']}: artifact byte sum mismatch")
        semantic = record["semantic_normalized"]
        if semantic["status"] == "success":
            if semantic["native_component_bytes"] + semantic["correction_bytes"] != semantic["normalized_total_bytes"]:
                raise ValueError(f"{record['adapter']} {record['source_name']}: semantic byte sum mismatch")
            counted = semantic["counted_artifacts"]
            if sum(item["bytes"] for item in counted) != semantic["normalized_total_bytes"]:
                raise ValueError(f"{record['adapter']} {record['source_name']}: counted semantic artifact sum mismatch")
            native_counted = sum(item["bytes"] for item in counted if item["role"] == "native_component")
            correction_counted = sum(item["bytes"] for item in counted if item["role"] == "semantic_correction")
            if native_counted != semantic["native_component_bytes"] or correction_counted != semantic["correction_bytes"]:
                raise ValueError(f"{record['adapter']} {record['source_name']}: semantic artifact role byte mismatch")
            validation = semantic["independent_validation"]
            if not all(
                validation.get(field) is True
                for field in ("ordered_identity_equal", "coordinates_decoded_from_counted_artifacts", "counted_artifacts_self_contained")
            ):
                raise ValueError(f"{record['adapter']} {record['source_name']}: independent semantic validation incomplete")
        practical = record["native_practical"]
        if practical["fallback_used"] != (record["primary_status"] != "success"):
            raise ValueError(f"{record['adapter']} {record['source_name']}: fallback status mismatch")
        expected_artifact = native["artifact_bytes"] if native is not None and record["primary_status"] == "success" else record["source_as_delivered_bytes"]
        expected_package = native["package_bytes"] if native is not None and record["primary_status"] == "success" else record["source_as_delivered_bytes"]
        expected_outer = native["outer_bytes"] if native is not None and record["primary_status"] == "success" else record["source_as_delivered_bytes"]
        expected_fallback = 0 if record["primary_status"] == "success" else record["source_as_delivered_bytes"]
        if (
            practical["population_transfer_artifact_bytes"] != expected_artifact
            or practical["population_transfer_package_bytes"] != expected_package
            or practical["population_transfer_outer_bytes"] != expected_outer
            or practical["fallback_bytes"] != expected_fallback
        ):
            raise ValueError(f"{record['adapter']} {record['source_name']}: practical transfer byte mismatch")


def validate_summary(records: list[dict[str, Any]], summary: dict[str, Any], populations: dict[str, dict[str, Any]]) -> None:
    native_entries = {(item["adapter"], item["corpus"]): item for item in summary["native_practical_aggregates"]}
    semantic_entries = {(item["adapter"], item["corpus"]): item for item in summary["semantic_normalized_aggregates"]}
    groups: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
    for record in records:
        groups[(record["adapter"], record["corpus"])].append(record)
    for key, items in groups.items():
        native = native_entries[key]
        statuses = Counter(item["primary_status"] for item in items)
        successes = [item for item in items if item["primary_status"] == "success"]
        if native["attempted_records"] != len(items) or native["primary_statuses"] != dict(statuses) or native["primary_success_records"] != len(successes):
            raise ValueError(f"{key}: native aggregate status mismatch")
        if native["fallback_records"] != len(items) - len(successes):
            raise ValueError(f"{key}: native aggregate fallback mismatch")
        if native["successful_primary_payload_bytes"] != sum(item["native_artifacts"]["primary_payload_bytes"] for item in successes):
            raise ValueError(f"{key}: native aggregate primary payload mismatch")
        if native["successful_required_sidecar_bytes"] != sum(item["native_artifacts"]["required_sidecar_bytes"] for item in successes):
            raise ValueError(f"{key}: native aggregate sidecar mismatch")
        for field, record_field in (
            ("practical_population_artifact_bytes", "population_transfer_artifact_bytes"),
            ("practical_population_record_package_bytes", "population_transfer_package_bytes"),
            ("practical_population_record_outer_bytes", "population_transfer_outer_bytes"),
            ("fallback_bytes", "fallback_bytes"),
        ):
            if native[field] != sum(item["native_practical"][record_field] for item in items):
                raise ValueError(f"{key}: native aggregate byte mismatch for {field}")
        semantic = semantic_entries[key]
        comparable = [item for item in items if item["semantic_normalized"]["status"] == "success"]
        complete = len(comparable) == len(items)
        if semantic["attempted_records"] != len(items) or semantic["normalized_success_records"] != len(comparable) or semantic["population_coverage_complete"] != complete:
            raise ValueError(f"{key}: semantic aggregate coverage mismatch")
        for field in ("native_component_bytes", "correction_bytes", "normalized_total_bytes"):
            if semantic[field] != sum(item["semantic_normalized"][field] for item in comparable):
                raise ValueError(f"{key}: semantic aggregate byte mismatch for {field}")
        distortions = [item["semantic_normalized"]["distortion"] for item in comparable]
        if distortions:
            atom_count = sum(value.get("atom_count", value.get("source_atom_count")) for value in distortions)
            sum_squared = sum(value["sum_squared_distance_angstrom2"] for value in distortions)
            expected_distortion = {
                "coordinate_exact_records": sum(bool(value["coordinate_exact"]) for value in distortions),
                "atom_weighted_rmsd_angstrom": math.sqrt(sum_squared / atom_count),
                "max_axis_error_angstrom": max(value["max_axis_error_angstrom"] for value in distortions),
                "max_distance_error_angstrom": max(value["max_distance_error_angstrom"] for value in distortions),
            }
            if semantic.get("distortion") != expected_distortion:
                raise ValueError(f"{key}: semantic aggregate distortion mismatch")
        if semantic["rankable"] and (not complete or semantic["fidelity"] == "lossy_unbounded"):
            raise ValueError(f"{key}: invalid semantic rankability")
        population = populations[key[1]]
        if (
            semantic["population_ordered_names_sha256"] != population["ordered_names_sha256"]
            or semantic["population_ordered_names_and_content_sha256"] != population["ordered_names_and_content_sha256"]
        ):
            raise ValueError(f"{key}: population hash mismatch")


def render_report(summary: dict[str, Any]) -> str:
    lines = [
        "# Reference codec comparison",
        "",
        "## NATIVE/PRACTICAL -- ABSOLUTE TRANSFER BYTES; NO SEMANTIC EQUALIZATION",
        "",
        "No semantic equalization is applied. Failed native conversions use the source-as-delivered fallback in practical totals.",
        "",
        "| adapter | scope | corpus | N | statuses | success | fallback | coverage | payload (B) | sidecars (B) | fallback as-delivered (B) | practical artifacts (B) | record packages (B) | practical transfer: native package zstd-19 / fallback as-delivered (B) |",
        "|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for item in summary["native_practical_aggregates"]:
        lines.append(
            f"| {item['adapter']} | {item['semantic_scope']} | {item['corpus']} | {item['attempted_records']} | "
            f"`{json.dumps(item['primary_statuses'], sort_keys=True)}` | {item['primary_success_records']} | "
            f"{item['fallback_records']} | {'complete' if item['population_coverage_complete'] else '**INCOMPLETE**'} | "
            f"{item['successful_primary_payload_bytes']} | {item['successful_required_sidecar_bytes']} | {item['fallback_bytes']} | "
            f"{item['practical_population_artifact_bytes']} | {item['practical_population_record_package_bytes']} | "
            f"{item['practical_population_record_outer_bytes']} |"
        )
    lines.extend(["", "## SEMANTIC-NORMALIZED -- VERIFIED COMMON SEMANTICS", ""])
    groups: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
    for item in summary["semantic_normalized_aggregates"]:
        groups[(item["corpus"], item["fidelity"])].append(item)
    for (corpus, fidelity), items in sorted(groups.items()):
        lines.extend(
            [
                f"### {corpus} — `{fidelity}`",
                "",
                "Target profile: `ordered_atom_identity_cartesian_v1`.",
                "",
                f"Population: N={items[0]['attempted_records']}; names `{items[0]['population_ordered_names_sha256']}`; names+content `{items[0]['population_ordered_names_and_content_sha256']}`.",
                "",
                "Only complete fixed-population rows are rankable; fidelity classes are never mixed.",
                "",
                "| adapter | counted semantic representation | success/N | rankable | reason | native (B) | correction (B) | total (B) | exact records | atom-weighted RMSD (Å) | max axis (Å) | max distance (Å) |",
                "|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|",
            ]
        )
        for item in sorted(items, key=lambda value: value["adapter"]):
            distortion = item.get("distortion", {})
            rank = "yes" if item["rankable"] else "**NOT RANKED**"
            reason = "—" if item["rankable"] else item["non_rankable_reason"]
            lines.append(
                f"| {item['adapter']} | {item['semantic_representation']} | {item['normalized_success_records']}/{item['attempted_records']} | {rank} | {reason} | "
                f"{item['native_component_bytes']} | {item['correction_bytes']} | {item['normalized_total_bytes']} | "
                f"{distortion.get('coordinate_exact_records', '—')} | {distortion.get('atom_weighted_rmsd_angstrom', '—')} | {distortion.get('max_axis_error_angstrom', '—')} | "
                f"{distortion.get('max_distance_error_angstrom', '—')} |"
            )
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def sample(directory: Path, count: int, seed: int) -> list[Path]:
    values = sorted(directory.glob("*.cif.zst"))
    if len(values) < count:
        raise ValueError(f"{directory} has {len(values)} CIF files, requested {count}")
    random.Random(seed).shuffle(values)
    return values[:count]


def population_hashes(paths: list[Path]) -> dict[str, Any]:
    names = hashlib.sha256()
    contents = hashlib.sha256()
    for path in paths:
        digest = RATE.sha256_file(path)
        names.update(path.name.encode())
        names.update(b"\0")
        contents.update(path.name.encode())
        contents.update(b"\0")
        contents.update(digest.encode())
        contents.update(b"\0")
    return {
        "records": len(paths),
        "ordered_names_sha256": names.hexdigest(),
        "ordered_names_and_content_sha256": contents.hexdigest(),
        "as_delivered_bytes": sum(path.stat().st_size for path in paths),
    }


def optional_executable(value: Path | None) -> Path | None:
    if value is None:
        return None
    resolved = value.expanduser().resolve()
    return resolved if resolved.is_file() and os.access(resolved, os.X_OK) else None


def executable_identity(path: Path | None) -> dict[str, Any] | None:
    if path is None:
        return None
    return {"path": str(path), "sha256": RATE.sha256_file(path)}


def git_identity(path: Path) -> dict[str, Any]:
    return {"path": str(path), "revision": RATE.git_revision(path), "dirty": RATE.git_dirty(path) if path.exists() else None}


def foldcomp_version(binary: Path | None) -> str | None:
    if binary is None:
        return None
    try:
        return FOLDCOMP.probe_version(binary)
    except (FOLDCOMP.AdapterError, OSError, subprocess.SubprocessError):
        return None


def map_direct_foldcomp_members(binary: Path, paths: list[Path], source_table: Any, workspace: Path) -> list[Path]:
    if len(paths) != 2:
        raise FOLDCOMP.AdapterError(f"expected two direct Foldcomp members, got {len(paths)}")
    expected: dict[str, dict[tuple[str, str, str], tuple[Any, Any, Any]]] = {"A": {}, "B": {}}
    for key, xyz in zip(source_table.keys, source_table.decimal_coordinates, strict=True):
        expected[key[0]][(key[2], key[3], key[4])] = xyz
    decoded = []
    for index, path in enumerate(paths):
        restored = workspace / f"direct-member-{index}.pdb"
        diagnostic = workspace / f"direct-member-{index}.stderr"
        FOLDCOMP._run([str(binary), "decompress", str(path), str(restored)], diagnostic, 300.0)
        decoded.append(FOLDCOMP._read_decoded_pdb(restored))

    def score(table: Any, chain: str) -> float | None:
        if set(table.keys) != set(expected[chain]):
            return None
        return sum(
            sum(float(right - left) ** 2 for left, right in zip(expected[chain][key], table.coordinates_by_key[key], strict=True))
            for key in table.keys
        )

    candidates: list[tuple[float, list[Path]]] = []
    for first, second in (("A", "B"), ("B", "A")):
        first_score = score(decoded[0], first)
        second_score = score(decoded[1], second)
        if first_score is not None and second_score is not None:
            by_chain = {first: paths[0], second: paths[1]}
            candidates.append((first_score + second_score, [by_chain["A"], by_chain["B"]]))
    if not candidates:
        raise FOLDCOMP.AdapterError("direct Foldcomp member identities do not map to source A/B")
    candidates.sort(key=lambda item: item[0])
    if len(candidates) > 1 and abs(candidates[0][0] - candidates[1][0]) <= 1e-12:
        raise FOLDCOMP.AdapterError("direct Foldcomp A/B association is ambiguous")
    return candidates[0][1]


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
    parser.add_argument("--output-directory", type=Path, default=Path("results/reference-codecs"))
    parser.add_argument("--artifact-directory", type=Path)
    args = parser.parse_args()
    if args.sample_size <= 0:
        parser.error("--sample-size must be positive")
    zbcif = optional_executable(args.zbcif)
    if zbcif is None:
        parser.error("--zbcif must be executable")
    binaries = {
        "foldcomp": optional_executable(args.foldcomp),
        "pdc": optional_executable(args.pdc),
        "pdd": optional_executable(args.pdd),
        "protestar": optional_executable(args.protestar),
    }
    homodimers = sample(args.homodimer_directory, args.sample_size, args.seed)
    heterodimers = sample(args.heterodimer_directory, args.sample_size, args.seed)
    paths = [
        *(('homodimer', path) for path in homodimers),
        *(('heterodimer', path) for path in heterodimers),
    ]
    output = args.output_directory.resolve()
    if output.exists() and any(output.iterdir()):
        raise FileExistsError(f"refusing nonempty output directory: {output}")
    output.mkdir(parents=True, exist_ok=True)
    artifact_root = args.artifact_directory.resolve() if args.artifact_directory is not None else None
    if artifact_root is not None:
        if artifact_root.exists() and any(artifact_root.iterdir()):
            raise FileExistsError(f"refusing nonempty artifact directory: {artifact_root}")
        artifact_root.mkdir(parents=True, exist_ok=True)
    records: list[dict[str, Any]] = []
    with tempfile.TemporaryDirectory(prefix="zaf-reference-comparison-") as temporary:
        workspace = Path(temporary)
        for number, (corpus, source) in enumerate(paths, 1):
            source_table = RATE.parse_atom_site(source)
            source_spatial = RATE.interface_sets(source_table, RATE.INTERFACE_CUTOFF_ANGSTROM)
            records.append(source_record(source, corpus, source_table, workspace, artifact_root))
            records.append(zaf_record(zbcif, source, source_table, source_spatial, corpus, workspace, artifact_root, quantized=False))
            records.append(zaf_record(zbcif, source, source_table, source_spatial, corpus, workspace, artifact_root, quantized=True))
            records.append(foldcomp_record(binaries["foldcomp"], source, source_table, source_spatial, corpus, workspace, artifact_root))
            records.append(external_adapter_record("pdc", "lossless", source, corpus, workspace / "external", artifact_root, pdc=binaries["pdc"], pdd=binaries["pdd"], protestar=binaries["protestar"]))
            records.append(external_adapter_record("pic", "lossy", source, corpus, workspace / "external", artifact_root, pdc=binaries["pdc"], pdd=binaries["pdd"], protestar=binaries["protestar"]))
            records.append(external_adapter_record("protestar", "lossless", source, corpus, workspace / "external", artifact_root, pdc=binaries["pdc"], pdd=binaries["pdd"], protestar=binaries["protestar"]))
            if number % 10 == 0:
                print(f"processed {number}/{len(paths)}", file=sys.stderr)
    validate_records(records)
    populations = {
        "homodimer": population_hashes(homodimers),
        "heterodimer": population_hashes(heterodimers),
    }
    ghq = Path.home() / "ghq" / "github.com"
    script_paths = {
        "benchmark": Path(__file__).resolve(),
        "rate_distortion_support": (REPOSITORY / "scripts/benchmark-zaf-rate-distortion.py").resolve(),
        "bounded_subprocess_support": (REPOSITORY / "scripts/bounded_subprocess.py").resolve(),
        "foldcomp_adapter": (REPOSITORY / "scripts/reference_adapters/foldcomp.py").resolve(),
        "external_adapter": PDC_PIC_SCRIPT.resolve(),
        "schema": (REPOSITORY / "docs/zaf-reference-comparison-v2.schema.json").resolve(),
    }
    manifest = {
        "schema": SCHEMA,
        "created_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "seed": args.seed,
        "sample_size_per_corpus": args.sample_size,
        "comparison_contract": {
            "native_practical": "absolute native artifacts plus source-as-delivered fallback; no semantic equalization",
            "semantic_normalized": "independently decoded ordered atom identity and Cartesian coordinates; fidelity classes separate",
        },
        "binaries": {
            "zbcif": executable_identity(zbcif),
            **{name: executable_identity(path) for name, path in binaries.items()},
        },
        "codec_sources": {
            "foldcomp": git_identity(ghq / "steineggerlab/foldcomp"),
            "pdc": git_identity(ghq / "kad-ecoli/pdc"),
            "pic": git_identity(ghq / "lukestaniscia/PIC"),
            "protestar": git_identity(ghq / "refresh-bio/protestar"),
        },
        "versions": {"foldcomp": foldcomp_version(binaries["foldcomp"])},
        "populations": populations,
        "source_revision": RATE.git_revision(REPOSITORY),
        "source_dirty": RATE.git_dirty(REPOSITORY),
        "script_sha256": RATE.sha256_file(Path(__file__).resolve()),
        "reproducibility_files": {
            name: {"path": str(path), "sha256": RATE.sha256_file(path)} for name, path in script_paths.items()
        },
        "records_file": "records.jsonl",
        "report_file": "report.md",
    }
    summary = {"schema": SCHEMA, "manifest": manifest, **aggregate(records, populations)}
    validate_summary(records, summary, populations)
    schema = json.loads(script_paths["schema"].read_text())
    jsonschema.Draft202012Validator.check_schema(schema)
    validator = jsonschema.Draft202012Validator(schema)
    for position, value in enumerate([*records, manifest, summary]):
        errors = sorted(validator.iter_errors(value), key=lambda error: list(error.absolute_path))
        if errors:
            raise ValueError(f"JSON Schema validation failed at document {position}: {errors[0].message}")
    with (output / "records.jsonl").open("w") as stream:
        for record in records:
            stream.write(json.dumps(record, sort_keys=True) + "\n")
    json_dump(output / "manifest.json", manifest)
    json_dump(output / "summary.json", summary)
    (output / "report.md").write_text(render_report(summary))


if __name__ == "__main__":
    main()
