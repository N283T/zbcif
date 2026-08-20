#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy==2.5.2"]
# ///
"""Read-only AF2 dimer coordinate-predictor benchmark and exact verifier.

The implementation intentionally does not import zbcif. It parses the generated
NVIDIA atom_site loops independently and verifies the experimental integer
streams with an independent varint decoder.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import random
import subprocess
import sys
import tempfile
import time
from collections import Counter
from pathlib import Path

import numpy as np

PREDICTORS = (
    "axis_delta",
    "chain_reset",
    "b_minus_a",
    "translation",
    "translation_delta",
    "rigid_1e3",
    "rigid_1e4",
    "rigid_1e5",
    "rigid_1e6",
    "rigid_delta_1e3",
    "rigid_delta_1e4",
    "rigid_delta_1e5",
    "rigid_delta_1e6",
)
RIGID_SCALES = (1_000, 10_000, 100_000, 1_000_000)


def signed_varint_size(values: np.ndarray) -> int:
    values = np.asarray(values, dtype=np.int64).reshape(-1)
    encoded = np.where(values >= 0, values * 2, (-values - 1) * 2 + 1).astype(
        np.uint64
    )
    sizes = np.ones(encoded.shape, dtype=np.uint8)
    for shift in range(7, 64, 7):
        sizes += encoded >= np.uint64(1 << shift)
    return int(sizes.sum(dtype=np.uint64))


def append_signed_varints(output: bytearray, arrays: tuple[np.ndarray, ...]) -> None:
    for array in arrays:
        for item in np.asarray(array, dtype=np.int64).reshape(-1):
            value = int(item)
            encoded = value * 2 if value >= 0 else -(value + 1) * 2 + 1
            while encoded >= 128:
                output.append((encoded & 0x7F) | 0x80)
                encoded >>= 7
            output.append(encoded)


def read_signed_varint(data: bytes | bytearray, offset: int) -> tuple[int, int]:
    encoded = 0
    shift = 0
    count = 0
    while True:
        if offset >= len(data):
            raise ValueError("truncated_varint")
        current = data[offset]
        offset += 1
        count += 1
        if shift == 63 and current > 1:
            raise ValueError("varint_overflow")
        encoded |= (current & 0x7F) << shift
        if current & 0x80 == 0:
            if count > 1 and current == 0:
                raise ValueError("noncanonical_varint")
            break
        if shift >= 63:
            raise ValueError("varint_overflow")
        shift += 7
    value = encoded >> 1 if encoded & 1 == 0 else -(encoded >> 1) - 1
    return value, offset


def decode_signed_array(
    data: bytes | bytearray, offset: int, count: int
) -> tuple[np.ndarray, int]:
    result = np.empty(count, dtype=np.int64)
    for index in range(count):
        result[index], offset = read_signed_varint(data, offset)
    return result, offset


def axis_deltas(coordinates: np.ndarray) -> np.ndarray:
    result = coordinates.copy()
    result[1:] = coordinates[1:] - coordinates[:-1]
    return result


def undo_axis_deltas(residuals: np.ndarray) -> np.ndarray:
    return np.cumsum(residuals, axis=0, dtype=np.int64)


def decimal_parts(text: str) -> tuple[int, int]:
    negative = text.startswith("-")
    unsigned = text[1:] if negative else text
    whole, dot, fraction = unsigned.partition(".")
    if not whole or not whole.isdigit() or (dot and (not fraction or not fraction.isdigit())):
        raise ValueError("coordinate_decimal")
    coefficient = int(whole + fraction)
    return (-coefficient if negative else coefficient), len(fraction)


def scale_decimal(text: str, places: int) -> int:
    coefficient, source_places = decimal_parts(text)
    if source_places > places:
        raise ValueError("coordinate_scale")
    return coefficient * 10 ** (places - source_places)


def load_atom_site(
    path: Path,
) -> tuple[list[tuple[str, str, np.ndarray, list[tuple[str, str, str]]]], int]:
    source = subprocess.run(
        ["zstd", "-q", "-d", "-c", path], check=True, stdout=subprocess.PIPE
    ).stdout
    start = source.find(b"\nloop_\n_atom_site.")
    if start < 0:
        raise ValueError("missing_atom_site")
    start += 1
    end = source.find(b"\nloop_\n_", start + 1)
    chunk = source[start : end if end >= 0 else len(source)]
    lines = chunk.decode("ascii").splitlines()
    headers: list[str] = []
    line_index = 1
    while line_index < len(lines) and lines[line_index].startswith("_"):
        headers.append(lines[line_index])
        line_index += 1
    columns = {header.split(".", 1)[1]: index for index, header in enumerate(headers)}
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

    parsed_rows: list[tuple[list[str], tuple[str, str, str]]] = []
    places = 0
    for line in lines[line_index:]:
        if not line:
            continue
        fields = line.split()
        if len(fields) != len(headers):
            raise ValueError("atom_site_row")
        coordinate_text = [fields[columns[name]] for name in ("Cartn_x", "Cartn_y", "Cartn_z")]
        for value in coordinate_text:
            places = max(places, decimal_parts(value)[1])
        identity = (
            fields[columns["label_seq_id"]],
            fields[columns["label_comp_id"]],
            fields[columns["label_atom_id"]],
        )
        parsed_rows.append((fields, identity))
    if places > 18:
        raise ValueError("coordinate_scale")

    chains: list[tuple[str, str, np.ndarray, list[tuple[str, str, str]]]] = []
    current: str | None = None
    current_entity: str | None = None
    coordinates: list[tuple[int, int, int]] = []
    identities: list[tuple[str, str, str]] = []
    for fields, identity in parsed_rows:
        chain = fields[columns["label_asym_id"]]
        entity = fields[columns["label_entity_id"]]
        if chain != current:
            if current is not None:
                chains.append(
                    (current, current_entity or "", np.asarray(coordinates, dtype=np.int64), identities)
                )
            current, current_entity, coordinates, identities = chain, entity, [], []
        elif entity != current_entity:
            raise ValueError("chain_entity_mismatch")
        coordinates.append(
            tuple(scale_decimal(fields[columns[name]], places) for name in ("Cartn_x", "Cartn_y", "Cartn_z"))
        )
        identities.append(identity)
    if current is not None:
        chains.append(
            (current, current_entity or "", np.asarray(coordinates, dtype=np.int64), identities)
        )
    return chains, places


def round_div(values: np.ndarray, scale: int) -> np.ndarray:
    positive = values >= 0
    result = np.empty_like(values, dtype=np.int64)
    result[positive] = (values[positive] + scale // 2) // scale
    result[~positive] = -((-values[~positive] + scale // 2) // scale)
    return result


def rigid_predictor(
    chain_a: np.ndarray, chain_b: np.ndarray, scale: int
) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    a_float = chain_a.astype(np.float64)
    b_float = chain_b.astype(np.float64)
    covariance = (a_float - a_float.mean(axis=0)).T @ (b_float - b_float.mean(axis=0))
    left, _, right_t = np.linalg.svd(covariance)
    rotation = right_t.T @ left.T
    if np.linalg.det(rotation) < 0:
        right_t[-1, :] *= -1
        rotation = right_t.T @ left.T
    quantized = np.rint(rotation * scale).astype(np.int64)
    product_bound = (
        int(np.max(np.abs(chain_a))) * int(np.max(np.abs(quantized))) * 3
    )
    if product_bound > np.iinfo(np.int64).max:
        raise ValueError("rigid_i64_overflow")
    rotated = round_div(chain_a @ quantized.T, scale)
    difference = chain_b - rotated
    translation = np.empty(3, dtype=np.int64)
    for axis in range(3):
        translation[axis] = np.partition(difference[:, axis], len(difference) // 2)[
            len(difference) // 2
        ]
    residual = chain_b - (rotated + translation)
    if not np.array_equal(
        round_div(chain_a @ quantized.T, scale) + translation + residual, chain_b
    ):
        raise AssertionError("rigid_not_exact")
    return quantized, translation, residual


def encode_axis(coordinates: np.ndarray) -> bytearray:
    output = bytearray()
    append_signed_varints(output, (axis_deltas(coordinates),))
    return output


def decode_axis(data: bytes | bytearray, atom_count: int) -> np.ndarray:
    flat, offset = decode_signed_array(data, 0, atom_count * 3)
    if offset != len(data):
        raise ValueError("trailing_axis_stream")
    return undo_axis_deltas(flat.reshape(atom_count, 3))


def encode_rigid_delta(
    chain_a: np.ndarray, quantized: np.ndarray, translation: np.ndarray, residual: np.ndarray
) -> bytearray:
    output = bytearray([3])  # fixed-point rotation decimal places; scale=1000
    append_signed_varints(
        output, (quantized, translation, axis_deltas(chain_a), axis_deltas(residual))
    )
    return output


def decode_rigid_delta(data: bytes | bytearray, atom_count: int) -> tuple[np.ndarray, np.ndarray]:
    if not data or data[0] != 3:
        raise ValueError("rigid_scale")
    offset = 1
    q, offset = decode_signed_array(data, offset, 9)
    translation, offset = decode_signed_array(data, offset, 3)
    a_delta, offset = decode_signed_array(data, offset, atom_count * 3)
    residual_delta, offset = decode_signed_array(data, offset, atom_count * 3)
    if offset != len(data):
        raise ValueError("trailing_rigid_stream")
    chain_a = undo_axis_deltas(a_delta.reshape(atom_count, 3))
    residual = undo_axis_deltas(residual_delta.reshape(atom_count, 3))
    chain_b = round_div(chain_a @ q.reshape(3, 3).T, 1000) + translation + residual
    return chain_a, chain_b


def zstd_size(data: bytes | bytearray, level: int) -> int:
    return len(
        subprocess.run(
            ["zstd", "-q", f"-{level}", "-c"],
            input=data,
            check=True,
            stdout=subprocess.PIPE,
        ).stdout
    )


def read_varuint(data: bytes, offset: int) -> tuple[int, int]:
    value = 0
    shift = 0
    count = 0
    while True:
        if offset >= len(data):
            raise ValueError("truncated_varuint")
        current = data[offset]
        offset += 1
        count += 1
        value |= (current & 0x7F) << shift
        if current & 0x80 == 0:
            if count > 1 and current == 0:
                raise ValueError("noncanonical_varuint")
            return value, offset
        shift += 7
        if shift >= 64:
            raise ValueError("varuint_overflow")


def skip_string(data: bytes, offset: int) -> int:
    length, offset = read_varuint(data, offset)
    end = offset + length
    if end > len(data):
        raise ValueError("truncated_string")
    return end


def zaf_coordinate_section(data: bytes) -> tuple[int, int, int | None, int, bytes]:
    if data[:4] != b"ZAF\x01" or len(data) < 16:
        raise ValueError("zaf_header")
    shape = data[4] >> 6
    if data[4] & 0x3F != 1:
        raise ValueError("zaf_profile")
    predictor = data[6]
    coordinate_places = data[7]
    entity_order = None
    offset = skip_string(data, 11)

    def skip_chain(position: int) -> int:
        count, position = read_varuint(data, position)
        position += count
        if position > len(data):
            raise ValueError("zaf_sequence")
        for _ in range(count):
            _, position = read_varuint(data, position)
        return position

    if shape == 0:
        chain_count, offset = read_varuint(data, offset)
        for _ in range(chain_count):
            offset = skip_string(data, offset)
            offset = skip_string(data, offset)
            offset = skip_chain(offset)
    elif shape == 1:
        offset = skip_chain(offset)
    elif shape == 2:
        count, after_count = read_varuint(data, offset)
        offset = after_count + count
        if offset > len(data):
            raise ValueError("zaf_sequence")
        for _ in range(count * 2):
            _, offset = read_varuint(data, offset)
    elif shape == 3:
        if offset >= len(data) or data[offset] > 1:
            raise ValueError("zaf_entity_order")
        entity_order = data[offset]
        offset += 1
        offset = skip_chain(offset)
        offset = skip_chain(offset)
    length, offset = read_varuint(data, offset)
    end = offset + length
    if end > len(data) - 4:
        raise ValueError("zaf_coordinates")
    return shape, predictor, entity_order, coordinate_places, data[offset:end]


def decode_wire_rigid(data: bytes, atom_count: int) -> tuple[np.ndarray, np.ndarray]:
    if len(data) < 18:
        raise ValueError("rigid_header")
    q = np.frombuffer(data[:18], dtype="<i2").astype(np.int64).reshape(3, 3)
    if np.any(np.abs(q) > 1000):
        raise ValueError("rigid_rotation_range")
    offset = 18
    translation = np.empty(3, dtype=np.int64)
    for axis in range(3):
        translation[axis], offset = read_signed_varint(data, offset)
    chain_a = np.empty((atom_count, 3), dtype=np.int64)
    chain_b = np.empty((atom_count, 3), dtype=np.int64)
    previous_a = np.zeros(3, dtype=np.int64)
    error = np.zeros(3, dtype=np.int64)
    for atom in range(atom_count):
        for axis in range(3):
            residual, offset = read_signed_varint(data, offset)
            chain_a[atom, axis] = residual if atom == 0 else previous_a[axis] + residual
        products = chain_a[atom].astype(object) @ q.T.astype(object)
        predicted = np.asarray(
            [(v + 500) // 1000 if v >= 0 else -((-v + 500) // 1000) for v in products],
            dtype=np.int64,
        ) + translation
        for axis in range(3):
            residual, offset = read_signed_varint(data, offset)
            error[axis] = residual if atom == 0 else error[axis] + residual
        chain_b[atom] = predicted + error
        previous_a = chain_a[atom]
    if offset != len(data):
        raise ValueError("rigid_trailing")
    return chain_a, chain_b


def encode_zaf(binary: Path, source: Path, output: Path, shape: str) -> bytes:
    subprocess.run(
        [
            str(binary),
            "zaf-encode",
            "--preset",
            "minimal",
            "--shape",
            shape,
            str(source),
            str(output),
        ],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    data = output.read_bytes()
    output.unlink()
    return data


def sample_paths(directory: Path, count: int, seed: int) -> list[Path]:
    paths = sorted(directory.glob("*.cif.zst"))
    random.Random(seed).shuffle(paths)
    if len(paths) < count:
        raise ValueError(f"{directory}: requested {count}, found {len(paths)} CIF files")
    return paths[:count]


def benchmark(
    homo_paths: list[Path],
    hetero_paths: list[Path],
    seed: int,
    zstd_level: int | None,
    zbcif: Path | None,
) -> dict:
    totals = Counter({name: 0 for name in PREDICTORS})
    per_file: dict[str, list[int]] = {name: [] for name in PREDICTORS}
    rejected: Counter[str] = Counter()
    scale_counts: Counter[int] = Counter()
    atoms_total = residues_total = exact_axis = exact_rigid = 0
    zstd_totals = Counter()
    codec_totals = Counter()
    codec_workspace = tempfile.TemporaryDirectory() if zbcif is not None else None
    codec_directory = Path(codec_workspace.name) if codec_workspace is not None else None
    started = time.monotonic()

    for number, path in enumerate(homo_paths, 1):
        try:
            chains, places = load_atom_site(path)
            scale_counts[10**places] += 1
            if len(chains) != 2:
                raise ValueError("not_two_chains")
            chain_id_a, entity_a, chain_a, identity_a = chains[0]
            chain_id_b, entity_b, chain_b, identity_b = chains[1]
            if (chain_id_a, chain_id_b, entity_a, entity_b) != ("A", "B", "1", "1"):
                raise ValueError("homodimer_chain_mapping")
            if not len(chain_a):
                raise ValueError("empty")
            if len(chain_a) != len(chain_b):
                raise ValueError("atom_count_mismatch")
            if identity_a != identity_b:
                raise ValueError("atom_identity_mismatch")

            atoms_total += len(chain_a) + len(chain_b)
            residues_total += int(identity_a[-1][0]) * 2
            a_size = signed_varint_size(axis_deltas(chain_a))
            all_coordinates = np.concatenate((chain_a, chain_b), axis=0)
            sizes = {
                "axis_delta": signed_varint_size(axis_deltas(all_coordinates)),
                "chain_reset": a_size + signed_varint_size(axis_deltas(chain_b)),
            }
            difference = chain_b - chain_a
            sizes["b_minus_a"] = a_size + signed_varint_size(difference)
            translation = np.empty(3, dtype=np.int64)
            for axis in range(3):
                translation[axis] = np.partition(difference[:, axis], len(difference) // 2)[
                    len(difference) // 2
                ]
            translation_residual = difference - translation
            if not np.array_equal(chain_a + translation + translation_residual, chain_b):
                raise AssertionError("translation_not_exact")
            header = signed_varint_size(translation)
            sizes["translation"] = a_size + header + signed_varint_size(translation_residual)
            sizes["translation_delta"] = (
                a_size + header + signed_varint_size(axis_deltas(translation_residual))
            )

            rigid_1000 = None
            for rigid_scale in RIGID_SCALES:
                q, rigid_translation, residual = rigid_predictor(
                    chain_a, chain_b, rigid_scale
                )
                if rigid_scale == 1000:
                    rigid_1000 = (q.copy(), rigid_translation.copy(), residual.copy())
                suffix = f"1e{len(str(rigid_scale)) - 1}"
                rigid_header = 1 + signed_varint_size(q) + signed_varint_size(
                    rigid_translation
                )
                sizes[f"rigid_{suffix}"] = (
                    a_size + rigid_header + signed_varint_size(residual)
                )
                sizes[f"rigid_delta_{suffix}"] = (
                    a_size + rigid_header + signed_varint_size(axis_deltas(residual))
                )
            if set(sizes) != set(PREDICTORS):
                raise AssertionError("predictor_set")

            axis_bytes = encode_axis(all_coordinates)
            if not np.array_equal(decode_axis(axis_bytes, len(all_coordinates)), all_coordinates):
                raise AssertionError("axis_decode_mismatch")
            exact_axis += 1
            q, rigid_translation, residual = rigid_1000
            rigid_bytes = encode_rigid_delta(chain_a, q, rigid_translation, residual)
            decoded_a, decoded_b = decode_rigid_delta(rigid_bytes, len(chain_a))
            if not np.array_equal(decoded_a, chain_a) or not np.array_equal(
                decoded_b, chain_b
            ):
                raise AssertionError("rigid_decode_mismatch")
            exact_rigid += 1
            if len(axis_bytes) != sizes["axis_delta"] or len(rigid_bytes) != sizes[
                "rigid_delta_1e3"
            ]:
                raise AssertionError("encoded_size_mismatch")
            if zstd_level is not None:
                zstd_totals["axis_delta"] += zstd_size(axis_bytes, zstd_level)
                zstd_totals["rigid_delta_1e3"] += zstd_size(rigid_bytes, zstd_level)

            if zbcif is not None and codec_directory is not None:
                auto = encode_zaf(zbcif, path, codec_directory / "auto.zaf", "auto")
                general = encode_zaf(zbcif, path, codec_directory / "general.zaf", "general")
                general_shape, general_predictor, _, general_places, general_coordinates = zaf_coordinate_section(general)
                if general_shape != 0 or general_predictor != 1 or general_coordinates != axis_bytes:
                    raise AssertionError("general_codec_mismatch")
                auto_shape, auto_predictor, _, auto_places, auto_coordinates = zaf_coordinate_section(auto)
                if general_places != places or auto_places != places:
                    raise AssertionError("coordinate_scale_mismatch")
                if auto_shape != 2 or auto_predictor not in (1, 2):
                    raise AssertionError("homodimer_codec_header")
                if auto_predictor == 1:
                    decoded = decode_axis(auto_coordinates, len(all_coordinates))
                    decoded_a, decoded_b = decoded[: len(chain_a)], decoded[len(chain_a) :]
                    codec_totals["axis_files"] += 1
                else:
                    decoded_a, decoded_b = decode_wire_rigid(auto_coordinates, len(chain_a))
                    codec_totals["rigid_files"] += 1
                if not np.array_equal(decoded_a, chain_a) or not np.array_equal(decoded_b, chain_b):
                    raise AssertionError("implemented_codec_mismatch")
                codec_totals["homodimer_exact"] += 1
                codec_totals["homodimer_auto_bytes"] += len(auto)
                codec_totals["homodimer_general_bytes"] += len(general)
                codec_totals["homodimer_auto_coordinate_bytes"] += len(auto_coordinates)
                codec_totals["homodimer_general_coordinate_bytes"] += len(general_coordinates)
                if zstd_level is not None:
                    codec_totals["homodimer_auto_zstd_bytes"] += zstd_size(auto, zstd_level)
                    codec_totals["homodimer_general_zstd_bytes"] += zstd_size(general, zstd_level)

            for name, size in sizes.items():
                totals[name] += size
                per_file[name].append(size)
        except (ValueError, AssertionError) as error:
            rejected[str(error)] += 1
        if number % 100 == 0:
            print(
                f"homodimer {number}/{len(homo_paths)} elapsed={time.monotonic() - started:.1f}s",
                file=sys.stderr,
            )

    hetero_reasons: Counter[str] = Counter()
    hetero_axis_exact = 0
    hetero_rigid_eligible = 0
    hetero_scale_counts: Counter[int] = Counter()
    for number, path in enumerate(hetero_paths, 1):
        try:
            chains, places = load_atom_site(path)
            hetero_scale_counts[10**places] += 1
            coordinates = np.concatenate([chain[2] for chain in chains], axis=0)
            encoded = encode_axis(coordinates)
            if not np.array_equal(decode_axis(encoded, len(coordinates)), coordinates):
                raise AssertionError("axis_decode_mismatch")
            hetero_axis_exact += 1
            if zbcif is not None and codec_directory is not None:
                auto = encode_zaf(zbcif, path, codec_directory / "auto.zaf", "auto")
                general = encode_zaf(zbcif, path, codec_directory / "general.zaf", "general")
                auto_shape, auto_predictor, entity_order, auto_places, auto_coordinates = zaf_coordinate_section(auto)
                general_shape, general_predictor, _, general_places, general_coordinates = zaf_coordinate_section(general)
                if general_places != places or auto_places != places:
                    raise AssertionError("coordinate_scale_mismatch")
                expected_order = 1 if chains[0][1] == "2" else 0
                if auto_shape != 3 or auto_predictor != 1 or auto_coordinates != encoded:
                    raise AssertionError("heterodimer_codec_mismatch")
                if [chain[0] for chain in chains] != ["A", "B"] or entity_order != expected_order:
                    raise AssertionError("heterodimer_entity_order_mismatch")
                codec_totals[f"heterodimer_entity_order_{entity_order}"] += 1
                if general_shape != 0 or general_predictor != 1 or general_coordinates != encoded:
                    raise AssertionError("heterodimer_general_mismatch")
                codec_totals["heterodimer_exact"] += 1
                codec_totals["heterodimer_auto_bytes"] += len(auto)
                codec_totals["heterodimer_general_bytes"] += len(general)
            if len(chains) != 2:
                hetero_reasons["not_two_chains"] += 1
            elif len(chains[0][2]) != len(chains[1][2]):
                hetero_reasons["atom_count_mismatch"] += 1
            elif chains[0][3] != chains[1][3]:
                hetero_reasons["atom_identity_mismatch"] += 1
            else:
                hetero_rigid_eligible += 1
        except (ValueError, AssertionError) as error:
            hetero_reasons[str(error)] += 1
        if number % 100 == 0:
            print(
                f"heterodimer {number}/{len(hetero_paths)} elapsed={time.monotonic() - started:.1f}s",
                file=sys.stderr,
            )

    eligible = len(homo_paths) - sum(rejected.values())
    if eligible != len(homo_paths) or exact_axis != len(homo_paths) or exact_rigid != len(homo_paths):
        raise RuntimeError(f"homodimer verification failed: {dict(rejected)}")
    if hetero_axis_exact != len(hetero_paths):
        raise RuntimeError(f"heterodimer verification failed: {dict(hetero_reasons)}")
    if zbcif is not None and (
        codec_totals["homodimer_exact"] != len(homo_paths)
        or codec_totals["heterodimer_exact"] != len(hetero_paths)
    ):
        raise RuntimeError(f"implemented codec verification failed: {dict(codec_totals)}")
    baseline = totals["axis_delta"]
    predictor_results = {}
    for name in PREDICTORS:
        values = per_file[name]
        predictor_results[name] = {
            "bytes": totals[name],
            "bytes_per_model": totals[name] / eligible,
            "improvement_percent": 100 * (baseline - totals[name]) / baseline,
            "files_better_than_axis": sum(
                value < axis for value, axis in zip(values, per_file["axis_delta"], strict=True)
            ),
            "files_equal_axis": sum(
                value == axis for value, axis in zip(values, per_file["axis_delta"], strict=True)
            ),
            "files_worse_than_axis": sum(
                value > axis for value, axis in zip(values, per_file["axis_delta"], strict=True)
            ),
        }
        if name == "rigid_delta_1e3":
            improvements = [
                100 * (axis - value) / axis
                for value, axis in zip(values, per_file["axis_delta"], strict=True)
            ]
            predictor_results[name]["improvement_percent_quantiles"] = {
                str(q): float(np.percentile(improvements, q))
                for q in (0, 10, 25, 50, 75, 90, 100)
            }

    axis_or_rigid = [
        min(axis, rigid)
        for axis, rigid in zip(
            per_file["axis_delta"], per_file["rigid_delta_1e3"], strict=True
        )
    ]
    result = {
        "schema": "zaf-dimer-predictor-benchmark-v1",
        "sample_seed": seed,
        "homodimer": {
            "files": len(homo_paths),
            "eligible": eligible,
            "rejected": dict(rejected),
            "atoms": atoms_total,
            "residues": residues_total,
            "coordinate_scales": {str(k): v for k, v in sorted(scale_counts.items())},
            "axis_exact_verified": exact_axis,
            "rigid_exact_verified": exact_rigid,
        },
        "heterodimer_control": {
            "files": len(hetero_paths),
            "axis_exact_verified": hetero_axis_exact,
            "rigid_eligible": hetero_rigid_eligible,
            "rigid_ineligible_reasons": dict(hetero_reasons),
            "coordinate_scales": {
                str(k): v for k, v in sorted(hetero_scale_counts.items())
            },
        },
        "predictors": predictor_results,
        "axis_or_rigid_delta_1e3": {
            "bytes": sum(axis_or_rigid),
            "bytes_per_model": sum(axis_or_rigid) / eligible,
            "improvement_percent": 100 * (baseline - sum(axis_or_rigid)) / baseline,
            "axis_files": sum(
                axis <= rigid
                for axis, rigid in zip(
                    per_file["axis_delta"], per_file["rigid_delta_1e3"], strict=True
                )
            ),
            "rigid_files": sum(
                rigid < axis
                for axis, rigid in zip(
                    per_file["axis_delta"], per_file["rigid_delta_1e3"], strict=True
                )
            ),
        },
    }
    if zstd_level is not None:
        result["zstd_per_file"] = {
            "level": zstd_level,
            "axis_delta_bytes": zstd_totals["axis_delta"],
            "rigid_delta_1e3_bytes": zstd_totals["rigid_delta_1e3"],
            "improvement_percent": 100
            * (zstd_totals["axis_delta"] - zstd_totals["rigid_delta_1e3"])
            / zstd_totals["axis_delta"],
        }
    if zbcif is not None:
        result["implemented_codec"] = dict(codec_totals)
        result["implemented_codec"]["homodimer_improvement_percent"] = 100 * (
            codec_totals["homodimer_general_bytes"] - codec_totals["homodimer_auto_bytes"]
        ) / codec_totals["homodimer_general_bytes"]
        if zstd_level is not None:
            result["implemented_codec"]["homodimer_zstd_improvement_percent"] = 100 * (
                codec_totals["homodimer_general_zstd_bytes"]
                - codec_totals["homodimer_auto_zstd_bytes"]
            ) / codec_totals["homodimer_general_zstd_bytes"]
        codec_workspace.cleanup()
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("homodimer_directory", type=Path)
    parser.add_argument("heterodimer_directory", type=Path)
    parser.add_argument("--sample-size", type=int, default=1000)
    parser.add_argument("--seed", type=lambda value: int(value, 0), default=0x5A46)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--zstd-level", type=int, default=19)
    parser.add_argument("--skip-zstd", action="store_true")
    parser.add_argument("--zbcif", type=Path)
    arguments = parser.parse_args()
    if arguments.sample_size <= 0:
        parser.error("--sample-size must be positive")
    homo_paths = sample_paths(
        arguments.homodimer_directory, arguments.sample_size, arguments.seed
    )
    hetero_paths = sample_paths(
        arguments.heterodimer_directory, arguments.sample_size, arguments.seed
    )
    result = benchmark(
        homo_paths,
        hetero_paths,
        arguments.seed,
        None if arguments.skip_zstd else arguments.zstd_level,
        arguments.zbcif.resolve() if arguments.zbcif else None,
    )
    result["inputs"] = {
        "homodimer_available": len(list(arguments.homodimer_directory.glob("*.cif.zst"))),
        "heterodimer_available": len(list(arguments.heterodimer_directory.glob("*.cif.zst"))),
        "homodimer_sample_names_sha256": hashlib.sha256(
            b"\0".join(path.name.encode() for path in homo_paths)
        ).hexdigest(),
        "heterodimer_sample_names_sha256": hashlib.sha256(
            b"\0".join(path.name.encode() for path in hetero_paths)
        ).hexdigest(),
    }
    result["tool_versions"] = {
        "numpy": np.__version__,
        "python": sys.version.split()[0],
        "zstd": None
        if arguments.skip_zstd
        else subprocess.run(
            ["zstd", "--version"], check=True, text=True, stdout=subprocess.PIPE
        ).stdout.strip(),
        "zbcif_sha256": None
        if arguments.zbcif is None
        else hashlib.sha256(arguments.zbcif.read_bytes()).hexdigest(),
    }
    encoded = json.dumps(result, indent=2, sort_keys=True) + "\n"
    if arguments.output:
        arguments.output.parent.mkdir(parents=True, exist_ok=True)
        arguments.output.write_text(encoded)
    print(encoded, end="")


if __name__ == "__main__":
    main()
