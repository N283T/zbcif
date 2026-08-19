#!/usr/bin/env python3
"""Compare two text CIF files at block/category/column/value/mask level.

This intentionally has no third-party dependencies.  It is a validation parser,
not part of zbcif's implementation, so that the round-trip check does not reuse
the parser under test.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from dataclasses import dataclass, field
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Iterator


NUMBER = re.compile(r"^[+-]?(?:(?:\d+(?:\.\d*)?)|(?:\.\d+))(?:[Ee][+-]?\d+)?$")


class CifError(ValueError):
    pass


@dataclass(frozen=True)
class Token:
    text: str
    quoted: bool = False


@dataclass
class Category:
    name: str
    columns: dict[str, list[Token]] = field(default_factory=dict)


@dataclass
class Block:
    name: str
    categories: dict[str, Category] = field(default_factory=dict)


def tokens(text: str) -> Iterator[Token]:
    """Tokenize the CIF 1.x constructs used by PDBx/mmCIF files."""
    i, n = 0, len(text)
    line_start = True
    while i < n:
        while i < n:
            c = text[i]
            if c.isspace():
                line_start = c == "\n"
                i += 1
            elif c == "#":
                while i < n and text[i] != "\n":
                    i += 1
            else:
                break
        if i >= n:
            return

        if text[i] == ";" and line_start:
            i += 1
            if i < n and text[i] == "\r":
                i += 1
            if i < n and text[i] == "\n":
                i += 1
            start = i
            while i < n:
                if text[i] == ";" and (i == 0 or text[i - 1] == "\n"):
                    end = i
                    if end > start and text[end - 1] == "\n":
                        end -= 1
                    if end > start and text[end - 1] == "\r":
                        end -= 1
                    value = text[start:end]
                    i += 1
                    while i < n and text[i] != "\n":
                        i += 1
                    yield Token(value, True)
                    line_start = False
                    break
                i += 1
            else:
                raise CifError("unterminated semicolon-delimited value")
            continue

        if text[i] in "'\"":
            quote = text[i]
            i += 1
            start = i
            while i < n:
                if text[i] == quote and (i + 1 == n or text[i + 1].isspace()):
                    value = text[start:i]
                    i += 1
                    yield Token(value, True)
                    line_start = False
                    break
                i += 1
            else:
                raise CifError("unterminated quoted value")
            continue

        start = i
        while i < n and not text[i].isspace():
            i += 1
        yield Token(text[start:i], False)
        line_start = False


def is_control(token: Token) -> bool:
    if token.quoted:
        return False
    lower = token.text.lower()
    return (
        lower == "loop_"
        or lower == "stop_"
        or lower == "global_"
        or lower.startswith("data_")
        or lower.startswith("save_")
    )


def split_tag(tag: str) -> tuple[str, str]:
    if not tag.startswith("_") or "." not in tag:
        raise CifError(f"invalid tag: {tag!r}")
    category, column = tag[1:].split(".", 1)
    if not category or not column:
        raise CifError(f"invalid tag: {tag!r}")
    return category, column


def add_column(block: Block, category_name: str, column_name: str, values: list[Token]) -> None:
    category_key, column_key = category_name.lower(), column_name.lower()
    category = block.categories.setdefault(category_key, Category(category_name))
    if column_key in category.columns:
        raise CifError(f"duplicate column: _{category_name}.{column_name}")
    if category.columns and len(next(iter(category.columns.values()))) != len(values):
        raise CifError(f"inconsistent row count in category _{category_name}")
    category.columns[column_key] = values


def parse(path: Path) -> list[Block]:
    if path.suffix == ".zst":
        text = subprocess.run(
            ["zstd", "-q", "-d", "-c", path],
            check=True,
            stdout=subprocess.PIPE,
        ).stdout.decode("utf-8")
    else:
        text = path.read_text(encoding="utf-8")
    stream = list(tokens(text))
    blocks: list[Block] = []
    i = 0
    block: Block | None = None
    while i < len(stream):
        token = stream[i]
        lower = token.text.lower() if not token.quoted else ""
        if lower.startswith("data_"):
            block = Block(token.text[5:])
            blocks.append(block)
            i += 1
            continue
        if block is None:
            raise CifError(f"expected data block, found {token.text!r}")
        if lower == "loop_":
            i += 1
            tags: list[tuple[str, str]] = []
            while i < len(stream) and not stream[i].quoted and stream[i].text.startswith("_"):
                tags.append(split_tag(stream[i].text))
                i += 1
            if not tags:
                raise CifError("loop_ without tags")
            category_key = tags[0][0].lower()
            if any(category.lower() != category_key for category, _ in tags):
                raise CifError("mixed-category loops are outside the zbcif MVP")
            values: list[Token] = []
            while i < len(stream):
                value = stream[i]
                if is_control(value) or (not value.quoted and value.text.startswith("_")):
                    break
                values.append(value)
                i += 1
            if len(values) % len(tags):
                raise CifError("incomplete loop row")
            for column_index, (category, column) in enumerate(tags):
                add_column(block, category, column, values[column_index::len(tags)])
            if i < len(stream) and not stream[i].quoted and stream[i].text.lower() == "stop_":
                i += 1
            continue
        if not token.quoted and token.text.startswith("_"):
            category, column = split_tag(token.text)
            i += 1
            if i >= len(stream) or is_control(stream[i]):
                raise CifError(f"missing value for {token.text}")
            add_column(block, category, column, [stream[i]])
            i += 1
            continue
        if lower == "stop_":
            i += 1
            continue
        raise CifError(f"unexpected token: {token.text!r}")
    if not blocks:
        raise CifError("no data blocks")
    return blocks


def mask(token: Token) -> str:
    if not token.quoted and token.text == ".":
        return "not_applicable"
    if not token.quoted and token.text == "?":
        return "unknown"
    return "present"


def numerically_equal(left: str, right: str) -> bool:
    if not NUMBER.fullmatch(left) or not NUMBER.fullmatch(right):
        return False
    try:
        return Decimal(left) == Decimal(right)
    except InvalidOperation:
        return False


def compare(
    expected: list[Block],
    actual: list[Block],
    max_examples: int,
    numeric_lexical_categories: set[str] | None = None,
) -> dict[str, object]:
    errors: list[str] = []
    lexical_changes: list[str] = []
    counts = {"blocks": len(expected), "categories": 0, "columns": 0, "rows": 0, "values": 0, "masked": 0}

    def error(message: str) -> None:
        if len(errors) < max_examples:
            errors.append(message)

    if len(expected) != len(actual):
        error(f"block count: expected {len(expected)}, actual {len(actual)}")
    for block_index, (want_block, got_block) in enumerate(zip(expected, actual)):
        location = f"block[{block_index}]"
        if want_block.name.lower() != got_block.name.lower():
            error(f"{location} header: expected {want_block.name!r}, actual {got_block.name!r}")
        want_categories, got_categories = want_block.categories, got_block.categories
        if set(want_categories) != set(got_categories):
            error(f"{location} categories: missing={sorted(set(want_categories) - set(got_categories))}, extra={sorted(set(got_categories) - set(want_categories))}")
        for category_key in want_categories.keys() & got_categories.keys():
            want_category, got_category = want_categories[category_key], got_categories[category_key]
            counts["categories"] += 1
            if want_category.columns:
                counts["rows"] += len(next(iter(want_category.columns.values())))
            category_location = f"{location} _{want_category.name}"
            if set(want_category.columns) != set(got_category.columns):
                error(f"{category_location} columns: missing={sorted(set(want_category.columns) - set(got_category.columns))}, extra={sorted(set(got_category.columns) - set(want_category.columns))}")
            for column_key in want_category.columns.keys() & got_category.columns.keys():
                want_values, got_values = want_category.columns[column_key], got_category.columns[column_key]
                counts["columns"] += 1
                column_location = f"{category_location}.{column_key}"
                if len(want_values) != len(got_values):
                    error(f"{column_location} row count: expected {len(want_values)}, actual {len(got_values)}")
                for row, (want, got) in enumerate(zip(want_values, got_values)):
                    counts["values"] += 1
                    want_mask, got_mask = mask(want), mask(got)
                    if want_mask != "present":
                        counts["masked"] += 1
                    if want_mask != got_mask:
                        error(f"{column_location}[{row}] mask: expected {want_mask}, actual {got_mask}")
                    elif want_mask == "present" and want.text != got.text:
                        if numerically_equal(want.text, got.text):
                            if (
                                numeric_lexical_categories is not None
                                and category_key not in numeric_lexical_categories
                            ):
                                error(
                                    f"{column_location}[{row}] exact text: "
                                    f"expected {want.text!r}, actual {got.text!r}"
                                )
                            elif len(lexical_changes) < max_examples:
                                lexical_changes.append(f"{column_location}[{row}]: {want.text!r} -> {got.text!r}")
                        else:
                            error(f"{column_location}[{row}] value: expected {want.text!r}, actual {got.text!r}")

    return {
        "equivalent": not errors,
        "counts": counts,
        "mismatches": errors,
        "numeric_lexical_change_count_at_least": len(lexical_changes),
        "numeric_lexical_change_examples": lexical_changes,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("expected", type=Path)
    parser.add_argument("actual", type=Path)
    parser.add_argument("--label", default="comparison")
    parser.add_argument("--json", type=Path, help="also write the report as JSON")
    parser.add_argument("--max-examples", type=int, default=12)
    parser.add_argument(
        "--allow-numeric-lexical-in",
        action="append",
        default=None,
        metavar="CATEGORY",
        help="when supplied, numeric spelling changes are errors outside these categories",
    )
    args = parser.parse_args()
    try:
        allowed = (
            {name.lower().removeprefix("_") for name in args.allow_numeric_lexical_in}
            if args.allow_numeric_lexical_in is not None
            else None
        )
        report = compare(parse(args.expected), parse(args.actual), args.max_examples, allowed)
    except (OSError, UnicodeError, CifError) as exc:
        print(f"{args.label}: ERROR: {exc}", file=sys.stderr)
        return 2
    report = {"label": args.label, "expected": str(args.expected), "actual": str(args.actual), **report}
    if args.json:
        args.json.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    status = "PASS" if report["equivalent"] else "FAIL"
    counts = report["counts"]
    print(f"{args.label}: {status} ({counts['blocks']} blocks, {counts['categories']} categories, {counts['columns']} columns, {counts['rows']} category rows, {counts['values']} values, {counts['masked']} masked)")
    for message in report["mismatches"]:
        print(f"  mismatch: {message}")
    for message in report["numeric_lexical_change_examples"]:
        print(f"  numeric spelling only: {message}")
    return 0 if report["equivalent"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
