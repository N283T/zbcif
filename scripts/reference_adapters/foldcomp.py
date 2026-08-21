#!/usr/bin/env python3
"""Foldcomp v1.0.0 adapter for AF2 A/B dimers.

Foldcomp's native FCZ format is single-chain.  This adapter therefore writes
one strictly lossless-at-0.001-A PDB projection per input chain, compresses the
two files independently, and reports the *sum* of the two FCZ file sizes.  It
then decompresses both FCZ files and emits a minimal joined mmCIF in the exact
source atom order.  The rate-distortion driver can parse that mmCIF with its
normal independent parser and measure errors without giving Foldcomp credit
for an outer tar or charging it for one.

The module deliberately owns no benchmark aggregation policy.  Integration is
one call to ``run(binary, source_bytes, workspace, output_cif)``; its returned
dictionary contains native bytes, per-chain bytes, wall times, and success or
failure.  No shell is used and every adapter-created path is below a fresh,
exclusive workspace directory.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from bounded_subprocess import run_bounded


EXPECTED_VERSION = "1.0.0"
MAX_SOURCE_BYTES = 1 << 30
MAX_CORRECTION_BYTES = 1 << 28
MAX_DIAGNOSTIC_BYTES = 4096
STANDARD_AMINO_ACIDS = {
    "ALA", "ARG", "ASN", "ASP", "CYS", "GLN", "GLU", "GLY", "HIS", "ILE",
    "LEU", "LYS", "MET", "PHE", "PRO", "SER", "THR", "TRP", "TYR", "VAL",
}


class AdapterError(ValueError):
    """A safe, per-record Foldcomp rejection or execution failure."""


@dataclass(frozen=True)
class Atom:
    chain: str
    entity: str
    sequence: str
    residue: str
    name: str
    element: str
    x: Decimal
    y: Decimal
    z: Decimal
    occupancy: Decimal
    b_factor: Decimal

    @property
    def local_key(self) -> tuple[str, str, str]:
        return self.sequence, self.residue, self.name


@dataclass(frozen=True)
class DecodedChain:
    """Decoded coordinates plus the authoritative PDB atom record order."""

    keys: list[tuple[str, str, str]]
    coordinates_by_key: dict[tuple[str, str, str], tuple[Decimal, Decimal, Decimal]]


def _parse_atom_site(source: bytes) -> list[Atom]:
    try:
        lines = source.decode("utf-8").splitlines()
    except UnicodeDecodeError as error:
        raise AdapterError("source_not_utf8") from error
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
                    raise AdapterError("atom_site_row_not_single_line")
                rows.append(fields)
                index += 1
            break
    if not headers or not rows:
        raise AdapterError("missing_atom_site")
    columns = {name.split(".", 1)[1]: position for position, name in enumerate(headers)}
    required = (
        "group_PDB",
        "label_atom_id",
        "label_comp_id",
        "label_asym_id",
        "label_entity_id",
        "label_seq_id",
        "Cartn_x",
        "Cartn_y",
        "Cartn_z",
        "occupancy",
        "B_iso_or_equiv",
    )
    if any(name not in columns for name in required):
        raise AdapterError("atom_site_schema")

    atoms: list[Atom] = []
    seen: set[tuple[str, str, str, str]] = set()
    for row in rows:
        if row[columns["group_PDB"]] != "ATOM":
            raise AdapterError("non_standard_atom")
        chain = row[columns["label_asym_id"]]
        sequence = row[columns["label_seq_id"]]
        residue = row[columns["label_comp_id"]]
        name = row[columns["label_atom_id"]]
        if residue not in STANDARD_AMINO_ACIDS:
            raise AdapterError("non_standard_residue")
        key = chain, sequence, residue, name
        if key in seen:
            raise AdapterError("duplicate_atom_identity")
        seen.add(key)
        try:
            x, y, z = (Decimal(row[columns[field]]) for field in ("Cartn_x", "Cartn_y", "Cartn_z"))
            occupancy = Decimal(row[columns["occupancy"]])
            b_factor = Decimal(row[columns["B_iso_or_equiv"]])
        except InvalidOperation as error:
            raise AdapterError("invalid_numeric_atom_site") from error
        if not all(value.is_finite() for value in (x, y, z, occupancy, b_factor)):
            raise AdapterError("non_finite_atom_site")
        # The PDB interchange layer itself must add no error.  AF2 ModelCIF
        # coordinates are normally already on this 0.001-A decimal grid.
        if any(value != value.quantize(Decimal("0.001")) for value in (x, y, z)):
            raise AdapterError("source_not_exactly_representable_as_pdb_0.001")
        element = "".join(character for character in name if character.isalpha())[:1].upper()
        if not element:
            raise AdapterError("invalid_atom_name")
        atoms.append(
            Atom(
                chain,
                row[columns["label_entity_id"]],
                sequence,
                residue,
                name,
                element,
                x,
                y,
                z,
                occupancy,
                b_factor,
            )
        )
    # The benchmark's joined target is explicitly A followed by B.  Do not
    # merely check the set of chain IDs and then accidentally inherit an
    # interleaved or reversed source row order.
    chain_order = [atom.chain for atom in atoms]
    first_b = next((index for index, chain in enumerate(chain_order) if chain == "B"), None)
    if (
        first_b is None
        or first_b == 0
        or any(chain != "A" for chain in chain_order[:first_b])
        or any(chain != "B" for chain in chain_order[first_b:])
    ):
        raise AdapterError("source_atom_order_must_be_A_block_then_B_block")
    return atoms


def _pdb_atom_name(name: str, element: str) -> str:
    if not name or len(name) > 4 or any(not (c.isalnum() or c == "'") for c in name):
        raise AdapterError("atom_name_not_pdb_representable")
    return name.ljust(4) if name[0].isdigit() or len(element) == 2 else name.rjust(4)


def _pdb_decimal(value: Decimal, width: int, places: int, reason: str) -> str:
    text = f"{value:.{places}f}"
    if len(text) > width:
        raise AdapterError(reason)
    return text.rjust(width)


def _write_chain_pdb(path: Path, atoms: list[Atom], source_chain: str) -> None:
    # Foldcomp stores the input title (or, when absent, the complete input
    # path) inside FCZ.  A temporary path would make otherwise identical
    # semantic benchmark payloads and whole-batch sizes vary across runs.
    rows: list[str] = [f"TITLE     ZAF-FOLDCOMP-CHAIN-{source_chain}\n"]
    for serial, atom in enumerate((atom for atom in atoms if atom.chain == source_chain), 1):
        try:
            sequence = int(atom.sequence)
        except ValueError as error:
            raise AdapterError("sequence_id_not_pdb_representable") from error
        if not 1 <= serial <= 99_999 or not -999 <= sequence <= 9_999:
            raise AdapterError("pdb_serial_or_sequence_overflow")
        name = _pdb_atom_name(atom.name, atom.element)
        x = _pdb_decimal(atom.x, 8, 3, "coordinate_not_pdb_representable")
        y = _pdb_decimal(atom.y, 8, 3, "coordinate_not_pdb_representable")
        z = _pdb_decimal(atom.z, 8, 3, "coordinate_not_pdb_representable")
        occupancy = _pdb_decimal(atom.occupancy, 6, 2, "occupancy_not_pdb_representable")
        b_factor = _pdb_decimal(atom.b_factor, 6, 2, "b_factor_not_pdb_representable")
        rows.append(
            f"ATOM  {serial:5d} {name} {atom.residue:>3} A{sequence:4d}    "
            f"{x}{y}{z}{occupancy}{b_factor}          {atom.element:>2}\n"
        )
    if not rows:
        raise AdapterError("empty_chain")
    rows.append("TER\nEND\n")
    with path.open("x", encoding="ascii", newline="\n") as stream:
        stream.writelines(rows)


def _run(command: list[str], diagnostic: Path, timeout_seconds: float) -> dict[str, Any]:
    started = time.perf_counter()
    result = run_bounded(command, timeout_seconds=timeout_seconds, stdout_limit=0, stderr_limit=MAX_DIAGNOSTIC_BYTES + 1)
    elapsed = time.perf_counter() - started
    diagnostic.write_bytes(result.stderr[-MAX_DIAGNOSTIC_BYTES:])
    tail = result.stderr[-MAX_DIAGNOSTIC_BYTES:].decode(errors="replace")
    if result.timed_out:
        raise AdapterError("foldcomp_timeout")
    if result.output_limit_exceeded:
        raise AdapterError("foldcomp_diagnostic_limit_exceeded")
    if result.returncode != 0:
        raise AdapterError(f"foldcomp_exit_{result.returncode}: {tail}")
    return {"wall_seconds": elapsed, "exit_code": result.returncode, "stderr": tail}


def _read_decoded_pdb(path: Path) -> DecodedChain:
    decoded: dict[tuple[str, str, str], tuple[Decimal, Decimal, Decimal]] = {}
    keys: list[tuple[str, str, str]] = []
    for raw in path.read_text(encoding="ascii").splitlines():
        if raw[0:6].strip() not in {"ATOM", "HETATM"}:
            continue
        if len(raw) < 54:
            raise AdapterError("truncated_decoded_pdb_atom")
        key = raw[22:26].strip(), raw[17:20].strip(), raw[12:16].strip()
        if key in decoded:
            raise AdapterError("duplicate_decoded_atom_identity")
        try:
            coordinates = tuple(Decimal(raw[start:end].strip()) for start, end in ((30, 38), (38, 46), (46, 54)))
        except InvalidOperation as error:
            raise AdapterError("invalid_decoded_coordinate") from error
        if not all(value.is_finite() for value in coordinates):
            raise AdapterError("non_finite_decoded_coordinate")
        keys.append(key)
        decoded[key] = coordinates  # type: ignore[assignment]
    if not decoded:
        raise AdapterError("empty_decoded_pdb")
    return DecodedChain(keys, decoded)


def _cif_token(value: str) -> str:
    if value and all(character.isalnum() or character in "_+-.'" for character in value) and not value.startswith(("_", "#", ";")):
        return value
    raise AdapterError("atom_identity_not_safe_cif_token")


def _write_joined_cif(
    path: Path,
    atoms: list[Atom],
    decoded: dict[str, DecodedChain],
    *,
    allow_order_correction: bool = False,
) -> None:
    source_by_chain = {
        chain: [atom for atom in atoms if atom.chain == chain]
        for chain in ("A", "B")
    }
    for chain in ("A", "B"):
        expected_order = [atom.local_key for atom in source_by_chain[chain]]
        if set(decoded[chain].keys) != set(expected_order):
            raise AdapterError(f"decoded_atom_identity_mismatch_{chain}")
        if decoded[chain].keys != expected_order and not allow_order_correction:
            raise AdapterError(f"decoded_atom_order_mismatch_{chain}")
    headers = (
        "label_atom_id",
        "label_comp_id",
        "label_asym_id",
        "label_entity_id",
        "label_seq_id",
        "Cartn_x",
        "Cartn_y",
        "Cartn_z",
    )
    lines = ["data_foldcomp_joined\n#\nloop_\n"]
    lines.extend(f"_atom_site.{header}\n" for header in headers)
    for chain in ("A", "B"):
        for atom in source_by_chain[chain]:
            xyz = decoded[chain].coordinates_by_key[atom.local_key]
            values = (
                _cif_token(atom.name),
                _cif_token(atom.residue),
                chain,
                _cif_token(atom.entity),
                _cif_token(atom.sequence),
                *(format(value, "f") for value in xyz),
            )
            lines.append(" ".join(values) + "\n")
    lines.append("#\n")
    with path.open("x", encoding="ascii", newline="\n") as stream:
        stream.writelines(lines)


def probe_version(binary: Path, timeout_seconds: float = 10.0) -> str:
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise AdapterError("foldcomp_binary_not_executable")
    result = run_bounded([str(binary), "-v"], timeout_seconds=timeout_seconds, stdout_limit=4096, stderr_limit=4096)
    if result.timed_out:
        raise AdapterError("foldcomp_version_timeout")
    version_output = (result.stdout + result.stderr).decode(errors="replace")
    version = version_output.strip().splitlines()[0] if version_output.strip() else ""
    version_pattern = rf"(?<![0-9.]){re.escape(EXPECTED_VERSION)}(?![0-9.])"
    if result.returncode != 0 or re.search(version_pattern, version) is None:
        raise AdapterError(f"foldcomp_version_mismatch: {version or 'unknown'}")
    return version


def run(
    binary: Path,
    source_bytes: bytes,
    workspace: Path,
    output_cif: Path,
    *,
    timeout_seconds: float = 300.0,
    check_version: bool = True,
    allow_order_correction: bool = False,
) -> dict[str, Any]:
    """Run the two-native-FCZ adapter and return one benchmark record fragment."""
    if len(source_bytes) > MAX_SOURCE_BYTES:
        raise AdapterError("source_too_large")
    binary = binary.expanduser().resolve(strict=True)
    version = probe_version(binary) if check_version else None
    workspace.mkdir(parents=True, exist_ok=False)
    workspace = workspace.resolve(strict=True)
    if not output_cif.resolve().is_relative_to(workspace):
        raise AdapterError("output_must_be_inside_workspace")
    if output_cif.exists():
        raise AdapterError("output_exists")
    atoms = _parse_atom_site(source_bytes)
    chain_sizes: dict[str, int] = {}
    decoded_tables: dict[str, DecodedChain] = {}
    encode_seconds = 0.0
    decode_seconds = 0.0
    for chain in ("A", "B"):
        pdb = workspace / f"chain-{chain}.pdb"
        fcz = workspace / f"chain-{chain}.fcz"
        restored = workspace / f"chain-{chain}.decoded.pdb"
        _write_chain_pdb(pdb, atoms, chain)
        encoded = _run(
            [str(binary), "compress", str(pdb), str(fcz)],
            workspace / f"chain-{chain}.compress.stderr",
            timeout_seconds,
        )
        if not fcz.is_file() or fcz.is_symlink():
            raise AdapterError("foldcomp_did_not_create_regular_fcz")
        chain_sizes[chain] = fcz.stat().st_size
        decoded = _run(
            [str(binary), "decompress", str(fcz), str(restored)],
            workspace / f"chain-{chain}.decompress.stderr",
            timeout_seconds,
        )
        if not restored.is_file() or restored.is_symlink():
            raise AdapterError("foldcomp_did_not_create_regular_pdb")
        decoded_tables[chain] = _read_decoded_pdb(restored)
        encode_seconds += encoded["wall_seconds"]
        decode_seconds += decoded["wall_seconds"]
    order_corrected = any(
        decoded_tables[chain].keys != [atom.local_key for atom in atoms if atom.chain == chain]
        for chain in ("A", "B")
    )
    _write_joined_cif(output_cif, atoms, decoded_tables, allow_order_correction=allow_order_correction)
    return {
        "status": "success",
        "adapter": "foldcomp_v1_0_0_split_ab",
        "version": version,
        "native_encoded_bytes": sum(chain_sizes.values()),
        "chain_fcz_bytes": chain_sizes,
        "decoded_cif": str(output_cif),
        "atom_count": len(atoms),
        "atom_order_corrected": order_corrected,
        "timing": {
            "encode": {"wall_seconds": encode_seconds},
            "decode": {"wall_seconds": decode_seconds},
        },
    }


def decode_counted_profile(
    binary: Path,
    payload_directory: Path,
    correction_zstd: Path,
    workspace: Path,
    output_cif: Path,
    *,
    timeout_seconds: float = 300.0,
) -> dict[str, Any]:
    """Decode only the two FCZ members plus the counted order correction."""
    binary = binary.expanduser().resolve(strict=True)
    probe_version(binary)
    workspace.mkdir(parents=True, exist_ok=False)
    correction_result = run_bounded(
        ["zstd", "-q", "-d", "-c", str(correction_zstd)],
        timeout_seconds=timeout_seconds,
        stdout_limit=MAX_CORRECTION_BYTES + 1,
        stderr_limit=4096,
    )
    encoded = correction_result.stdout
    if correction_result.output_limit_exceeded or len(encoded) > MAX_CORRECTION_BYTES:
        raise AdapterError("order_correction_too_large")
    if correction_result.timed_out:
        raise AdapterError("order_correction_zstd_timeout")
    if correction_result.returncode != 0:
        raise AdapterError("order_correction_zstd_decode_failed")
    try:
        correction = json.loads(encoded)
        members = correction["members"]
        ordered = correction["ordered_atom_keys"]
    except (json.JSONDecodeError, KeyError, TypeError) as error:
        raise AdapterError("invalid_order_correction") from error
    if correction.get("schema") != "zaf-foldcomp-association-v1" or not isinstance(members, list) or not isinstance(ordered, list):
        raise AdapterError("invalid_order_correction_schema")
    member_by_chain: dict[str, Path] = {}
    for item in members:
        if not isinstance(item, dict) or item.get("chain") not in {"A", "B"} or not isinstance(item.get("file"), str):
            raise AdapterError("invalid_order_correction_member")
        chain = item["chain"]
        candidate = payload_directory / item["file"]
        if candidate.parent.resolve() != payload_directory.resolve() or candidate.suffix != ".fcz" or chain in member_by_chain:
            raise AdapterError("unsafe_order_correction_member")
        member_by_chain[chain] = candidate
    if set(member_by_chain) != {"A", "B"}:
        raise AdapterError("missing_order_correction_member")
    decoded: dict[str, DecodedChain] = {}
    for chain in ("A", "B"):
        restored = workspace / f"chain-{chain}.pdb"
        _run([str(binary), "decompress", str(member_by_chain[chain]), str(restored)], workspace / f"chain-{chain}.stderr", timeout_seconds)
        decoded[chain] = _read_decoded_pdb(restored)

    ordered_keys: list[tuple[str, str, str, str]] = []
    for item in ordered:
        if not isinstance(item, dict) or set(item) != {"chain", "seq", "comp", "atom"}:
            raise AdapterError("invalid_order_correction_key")
        values = tuple(item[name] for name in ("chain", "seq", "comp", "atom"))
        if not all(isinstance(value, str) for value in values) or values[0] not in {"A", "B"}:
            raise AdapterError("invalid_order_correction_key")
        ordered_keys.append(values)  # type: ignore[arg-type]
    if len(set(ordered_keys)) != len(ordered_keys):
        raise AdapterError("duplicate_order_correction_key")
    for chain in ("A", "B"):
        expected = {(seq, comp, atom) for key_chain, seq, comp, atom in ordered_keys if key_chain == chain}
        if expected != set(decoded[chain].keys):
            raise AdapterError(f"order_correction_identity_mismatch_{chain}")

    headers = ("label_atom_id", "label_comp_id", "label_asym_id", "label_entity_id", "label_seq_id", "Cartn_x", "Cartn_y", "Cartn_z")
    lines = ["data_foldcomp_counted_profile\n#\nloop_\n"]
    lines.extend(f"_atom_site.{header}\n" for header in headers)
    for chain, sequence, residue, atom_name in ordered_keys:
        xyz = decoded[chain].coordinates_by_key[(sequence, residue, atom_name)]
        values = (atom_name, residue, chain, chain, sequence, *(format(value, "f") for value in xyz))
        lines.append(" ".join(_cif_token(value) for value in values) + "\n")
    lines.append("#\n")
    with output_cif.open("x", encoding="ascii", newline="\n") as stream:
        stream.writelines(lines)
    return {"status": "success", "atom_count": len(ordered_keys), "decoded_cif": str(output_cif)}


def _read_source(path: Path) -> bytes:
    if path.suffix == ".gz":
        import gzip

        with gzip.open(path, "rb") as stream:
            value = stream.read(MAX_SOURCE_BYTES + 1)
    elif path.suffix == ".zst":
        result = run_bounded(
            ["zstd", "-q", "-d", "-c", str(path)],
            timeout_seconds=300.0,
            stdout_limit=MAX_SOURCE_BYTES + 1,
            stderr_limit=4096,
        )
        value = result.stdout
        if result.output_limit_exceeded or len(value) > MAX_SOURCE_BYTES:
            raise AdapterError("source_too_large")
        if result.timed_out:
            raise AdapterError("zstd_decode_timeout")
        if result.returncode != 0:
            raise AdapterError("zstd_decode_failed")
    else:
        with path.open("rb") as stream:
            value = stream.read(MAX_SOURCE_BYTES + 1)
    if len(value) > MAX_SOURCE_BYTES:
        raise AdapterError("source_too_large")
    return value


def _self_test() -> None:
    source = b"""data_test
#
loop_
_atom_site.group_PDB
_atom_site.label_atom_id
_atom_site.label_comp_id
_atom_site.label_asym_id
_atom_site.label_entity_id
_atom_site.label_seq_id
_atom_site.Cartn_x
_atom_site.Cartn_y
_atom_site.Cartn_z
_atom_site.occupancy
_atom_site.B_iso_or_equiv
ATOM N ALA A 1 1 1.000 2.000 3.000 1.00 90.00
ATOM CA ALA A 1 1 1.500 2.500 3.500 1.00 90.00
ATOM N GLY B 2 1 -1.000 -2.000 -3.000 1.00 80.00
ATOM CA GLY B 2 1 -1.500 -2.500 -3.500 1.00 80.00
#
"""
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        fake = root / "foldcomp"
        fake.write_text(
            "#!/usr/bin/env python3\n"
            "import pathlib, shutil, sys\n"
            "if sys.argv[1] == '-v': print('foldcomp version 1.0.0'); raise SystemExit\n"
            "shutil.copyfile(sys.argv[2], sys.argv[3])\n"
        )
        fake.chmod(0o755)
        output = root / "work" / "joined.cif"
        result = run(fake, source, root / "work", output)
        assert result["status"] == "success"
        assert result["atom_count"] == 4
        assert result["native_encoded_bytes"] > 0
        joined = output.read_text()
        assert "N ALA A 1 1 1.000 2.000 3.000\n" in joined
        assert "N GLY B 2 1 -1.000 -2.000 -3.000\n" in joined

        atoms = _parse_atom_site(source)
        decoded_a = _read_decoded_pdb(root / "work" / "chain-A.decoded.pdb")
        decoded_b = _read_decoded_pdb(root / "work" / "chain-B.decoded.pdb")
        reversed_a = DecodedChain(list(reversed(decoded_a.keys)), decoded_a.coordinates_by_key)
        try:
            _write_joined_cif(
                root / "work" / "bad-order.cif",
                atoms,
                {"A": reversed_a, "B": decoded_b},
            )
        except AdapterError as error:
            assert str(error) == "decoded_atom_order_mismatch_A"
        else:
            raise AssertionError("reordered decoded PDB atoms were accepted")

        interleaved = source.replace(
            b"ATOM CA ALA A 1 1 1.500 2.500 3.500 1.00 90.00\n"
            b"ATOM N GLY B 2 1 -1.000 -2.000 -3.000 1.00 80.00\n",
            b"ATOM N GLY B 2 1 -1.000 -2.000 -3.000 1.00 80.00\n"
            b"ATOM CA ALA A 1 1 1.500 2.500 3.500 1.00 90.00\n",
        )
        try:
            _parse_atom_site(interleaved)
        except AdapterError as error:
            assert str(error) == "source_atom_order_must_be_A_block_then_B_block"
        else:
            raise AssertionError("interleaved source chain blocks were accepted")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--source", type=Path)
    parser.add_argument("--workspace", type=Path)
    parser.add_argument("--output-cif", type=Path)
    parser.add_argument("--timeout", type=float, default=300.0)
    args = parser.parse_args()
    if args.self_test:
        _self_test()
        print("foldcomp adapter self-test: OK")
        return 0
    if None in (args.binary, args.source, args.workspace, args.output_cif):
        parser.error("--binary, --source, --workspace, and --output-cif are required")
    try:
        result = run(
            args.binary,
            _read_source(args.source),
            args.workspace,
            args.output_cif,
            timeout_seconds=args.timeout,
        )
    except (AdapterError, OSError) as error:
        result = {"status": "failed", "adapter": "foldcomp_v1_0_0_split_ab", "reason": str(error)}
    print(json.dumps(result, sort_keys=True))
    return 0 if result["status"] == "success" else 1


if __name__ == "__main__":
    raise SystemExit(main())
