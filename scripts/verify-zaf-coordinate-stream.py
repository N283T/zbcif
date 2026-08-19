#!/usr/bin/env python3
"""Independently verify an experimental ZAF coordinate predictor stream."""

from __future__ import annotations

import argparse
import subprocess
import tempfile
from decimal import Decimal
from pathlib import Path

from compare_cif import parse


def read_varints(data: bytes):
    offset = 0
    while offset < len(data):
        encoded = 0
        shift = 0
        while True:
            if offset >= len(data):
                raise ValueError("truncated varint")
            byte = data[offset]
            offset += 1
            encoded |= (byte & 0x7F) << shift
            if not byte & 0x80:
                break
            shift += 7
            if shift > 63:
                raise ValueError("oversized varint")
        yield -(encoded // 2) - 1 if encoded & 1 else encoded // 2


def load_cif(path: Path):
    if path.suffix != ".zst":
        return parse(path)
    text = subprocess.run(
        ["zstd", "-q", "-d", "-c", path], check=True, stdout=subprocess.PIPE
    ).stdout
    with tempfile.NamedTemporaryFile(suffix=".cif") as temporary:
        temporary.write(text)
        temporary.flush()
        return parse(Path(temporary.name))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("predictor", choices=("raw", "axis_delta", "axis_delta2"))
    parser.add_argument("cif", type=Path)
    parser.add_argument("stream", type=Path)
    args = parser.parse_args()

    blocks = load_cif(args.cif)
    if len(blocks) != 1:
        raise ValueError("expected one data block")
    atom_site = blocks[0].categories["atom_site"]
    columns = [atom_site.columns[name] for name in ("cartn_x", "cartn_y", "cartn_z")]
    decimal_values = [[Decimal(token.text) for token in column] for column in columns]
    places = max(max(0, -value.as_tuple().exponent) for column in decimal_values for value in column)
    scale = 10**places
    expected = [
        [int(decimal_values[axis][row] * scale) for axis in range(3)]
        for row in range(len(columns[0]))
    ]

    residuals = iter(read_varints(args.stream.read_bytes()))
    previous = [0, 0, 0]
    previous_delta = [0, 0, 0]
    actual: list[list[int]] = []
    for row in range(len(expected)):
        coordinate = []
        for axis in range(3):
            residual = next(residuals)
            if row == 0 or args.predictor == "raw":
                value = residual
            elif args.predictor == "axis_delta":
                value = previous[axis] + residual
                previous_delta[axis] = residual
            else:
                delta = previous_delta[axis] + residual
                previous_delta[axis] = delta
                value = previous[axis] + delta
            coordinate.append(value)
            previous[axis] = value
        actual.append(coordinate)
    try:
        extra = next(residuals)
    except StopIteration:
        extra = None
    if extra is not None:
        raise ValueError("trailing coordinate values")
    if actual != expected:
        for row, (want, got) in enumerate(zip(expected, actual)):
            if want != got:
                raise ValueError(f"coordinate mismatch at atom {row}: {want} != {got}")
        raise ValueError("coordinate count mismatch")
    print(f"verified {len(actual)} atoms at scale {scale}: {args.predictor}")


if __name__ == "__main__":
    main()
