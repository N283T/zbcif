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


def rows(category, names: tuple[str, ...]) -> list[tuple[str, ...]]:
    columns = [values(category, name) for name in names]
    row_counts = {len(column) for column in category.columns.values()}
    if len(row_counts) != 1:
        raise ValueError(f"_{category.name}: non-rectangular category")
    return list(zip(*columns, strict=True))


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

    def sequence_rows(blocks, path: Path):
        sequence = category(blocks, path, "entity_poly_seq")
        return sorted(
            (entity, int(number), component)
            for entity, number, component in rows(
                sequence, ("entity_id", "num", "mon_id")
            )
        )

    if sequence_rows(source_blocks, args.source) != sequence_rows(decoded_blocks, args.decoded):
        raise ValueError("entity_poly_seq rows or multiplicity differ")

    def chain_rows(blocks, path: Path):
        chains = category(blocks, path, "struct_asym")
        return sorted(rows(chains, ("id", "entity_id")))

    if chain_rows(source_blocks, args.source) != chain_rows(decoded_blocks, args.decoded):
        raise ValueError("struct_asym chain/entity rows or multiplicity differ")

    def confidence_rows(blocks, path: Path):
        metric = category(blocks, path, "ma_qa_metric")
        local_ids = [
            metric_id
            for metric_id, name, mode in rows(metric, ("id", "name", "mode"))
            if name == "pLDDT" and mode == "local"
        ]
        if len(local_ids) != 1:
            raise ValueError(f"{path}: expected exactly one local pLDDT definition")
        confidence = category(blocks, path, "ma_qa_metric_local")
        return sorted(
            (chain, int(seq), component, Decimal(value))
            for chain, seq, component, metric_id, value in rows(
                confidence,
                (
                    "label_asym_id",
                    "label_seq_id",
                    "label_comp_id",
                    "metric_id",
                    "metric_value",
                ),
            )
            if metric_id == local_ids[0]
        )

    if confidence_rows(source_blocks, args.source) != confidence_rows(decoded_blocks, args.decoded):
        raise ValueError("local pLDDT rows or multiplicity differ")
    print(
        f"verified minimal semantics: {len(values(source_atom, 'id'))} atoms, "
        f"exact decimal coordinates and local pLDDT"
    )


if __name__ == "__main__":
    main()
