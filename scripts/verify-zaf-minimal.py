#!/usr/bin/env python3
"""Independent semantic verification for a decoded ZAF minimal CIF."""

from __future__ import annotations

import argparse
import subprocess
import tempfile
from decimal import Decimal
from pathlib import Path

from compare_cif import parse


def load(path: Path):
    if path.suffix != ".zst":
        return parse(path)
    text = subprocess.run(
        ["zstd", "-q", "-d", "-c", path], check=True, stdout=subprocess.PIPE
    ).stdout
    with tempfile.NamedTemporaryFile(suffix=".cif") as temporary:
        temporary.write(text)
        temporary.flush()
        return parse(Path(temporary.name))


def category(blocks, path: Path, name: str):
    if len(blocks) != 1:
        raise ValueError(f"{path}: expected one data block")
    return blocks[0].categories[name]


def values(category, name: str) -> list[str]:
    return [token.text for token in category.columns[name]]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("source", type=Path)
    parser.add_argument("decoded", type=Path)
    args = parser.parse_args()

    source_blocks = load(args.source)
    decoded_blocks = load(args.decoded)
    source_atom = category(source_blocks, args.source, "atom_site")
    decoded_atom = category(decoded_blocks, args.decoded, "atom_site")
    exact_columns = (
        "group_pdb",
        "id",
        "type_symbol",
        "label_atom_id",
        "label_alt_id",
        "label_comp_id",
        "label_asym_id",
        "label_entity_id",
        "label_seq_id",
        "pdbx_pdb_ins_code",
        "pdbx_formal_charge",
        "auth_seq_id",
        "auth_asym_id",
        "pdbx_pdb_model_num",
        "auth_comp_id",
    )
    decimal_columns = ("cartn_x", "cartn_y", "cartn_z", "occupancy", "b_iso_or_equiv")
    for name in exact_columns:
        if values(source_atom, name) != values(decoded_atom, name):
            raise ValueError(f"atom_site.{name} differs")
    for name in decimal_columns:
        source_values = [Decimal(value) for value in values(source_atom, name)]
        decoded_values = [Decimal(value) for value in values(decoded_atom, name)]
        if source_values != decoded_values:
            for row, (want, got) in enumerate(zip(source_values, decoded_values)):
                if want != got:
                    raise ValueError(f"atom_site.{name}[{row}]: {want} != {got}")
            raise ValueError(f"atom_site.{name} count differs")

    def sequence_map(blocks, path: Path):
        sequence = category(blocks, path, "entity_poly_seq")
        return {
            (entity, int(number)): component
            for entity, number, component in zip(
                values(sequence, "entity_id"),
                values(sequence, "num"),
                values(sequence, "mon_id"),
            )
        }

    if sequence_map(source_blocks, args.source) != sequence_map(decoded_blocks, args.decoded):
        raise ValueError("entity_poly_seq mapping differs")

    def confidence_map(blocks, path: Path):
        confidence = category(blocks, path, "ma_qa_metric_local")
        return {
            (chain, int(seq)): (component, Decimal(value))
            for chain, seq, component, value in zip(
                values(confidence, "label_asym_id"),
                values(confidence, "label_seq_id"),
                values(confidence, "label_comp_id"),
                values(confidence, "metric_value"),
            )
        }

    if confidence_map(source_blocks, args.source) != confidence_map(decoded_blocks, args.decoded):
        raise ValueError("local pLDDT mapping differs")
    print(
        f"verified minimal semantics: {len(values(source_atom, 'id'))} atoms, "
        f"exact decimal coordinates and local pLDDT"
    )


if __name__ == "__main__":
    main()
