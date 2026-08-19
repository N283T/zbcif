# BinaryCIF prior-art notes

Checked on 2026-08-19 before starting `zbcif` implementation.

## Local official/reference repositories

### Mol* BinaryCIF

- Local path: `/Users/nagaet/ghq/github.com/molstar/BinaryCIF`
- Remote: `https://github.com/molstar/BinaryCIF`
- Checked commit: `ce75b24289746edc28dcef9a703afca2c7e74d81`
- Working tree was clean on `master`.

This repository is present locally. It is primarily the format/reference repository rather than the current TypeScript converter implementation. Relevant documents include:

- `principle.md`: BinaryCIF data model and principles
- `encoding.md`: MessagePack container and column encoding representation
- `benchmark.md`: historical size and processing comparisons

Its README points to Mol* and the standalone Mol* `ciftools` project for text CIF to BinaryCIF conversion. Neither `molstar/molstar` nor `molstar/ciftools` was found as a local checkout during this inspection.

### RCSB py-mmcif

- Local path: `/Users/nagaet/ghq/github.com/rcsb/py-mmcif`
- Remote: `https://github.com/rcsb/py-mmcif`
- Checked commit: `5e030c223d93e0311a9133672d1c35992b271281`
- Working tree was clean on `master`.

This is another locally available reference implementation named by the Mol* BinaryCIF repository.

## Existing BinaryCIF processing in `zsasa`

- Repository: `/Users/nagaet/ghq/github.com/N283T/zsasa`
- Checked commit: `d06392f747bf2aa6224c0752fbdebbe949ca3541`
- Main implementation: `src/bcif_parser.zig` (2,597 lines at the checked commit)
- Format detection: `src/format_detect.zig`

### What it already does

`zsasa` has a native Zig BinaryCIF reader used by its calculation and batch workflows. It includes:

- MessagePack parsing;
- BinaryCIF column decoding for `ByteArray`, `StringArray`, `IntegerPacking`, `RunLength`, `Delta`, `FixedPoint`, and `IntervalQuantization`;
- null-mask handling, including CIF `.` and `?` states internally;
- extraction of the `_atom_site` category into the `zsasa`-specific `AtomInput` representation;
- optional parsing of inline `_chem_comp_atom` and `_chem_comp_bond` data;
- model, chain, hydrogen, HETATM, and alternate-location filtering;
- full chain IDs beyond the fixed-width compatibility fields;
- `.bcif`, `.bcif.gz`, and `.bcif.zst` input, using mmap for uncompressed input by default;
- malformed-input, overflow, mask, encoding-chain, model, chain, and altloc tests.

### What should not be assumed

The current `zsasa` implementation is an analysis-oriented reader, not a general lossless CIF document library:

- its public result is `AtomInput`, not a schema-independent collection of data blocks, categories, columns, values, and masks;
- it intentionally selects and filters atom records for SASA calculation;
- non-coordinate categories are not generally retained, apart from the optional inline CCD categories;
- the MessagePack packing/building helpers near the end of the file create test fixtures and do not constitute a general BinaryCIF writer;
- there is no general mmCIF-to-BCIF or BCIF-to-mmCIF conversion CLI.

## Starting implication for `zbcif`

The `zsasa` reader is useful implementation experience and a potential source of carefully reviewed decoding logic, but `zbcif` should first define a schema-independent document model and explicit lossless-conversion requirements. Code should be moved or shared deliberately rather than copied and allowed to diverge silently.

Before using `zbcif` to convert the heterodimer collection for transfer, conversion should be validated against at least one independent implementation and checked for category/column counts, masks, representative values, coordinates, and round-trip behavior.
