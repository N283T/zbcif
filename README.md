# zbcif

Zig implementation of BinaryCIF I/O for ZBioKit (early development).

The intended scope is a standalone CLI and reusable Zig library for reading,
writing, inspecting, validating, and converting mmCIF/BinaryCIF data.

Initial motivation is to convert a large AFDB/NVIDIA heterodimer structure collection to BinaryCIF before transferring it and then use the same files in the ZBioKit Arena demonstration.

See [`docs/prior-art.md`](docs/prior-art.md) for locally available BinaryCIF references and the existing `zsasa` reader.

## Current capabilities

- owned, schema-independent CIF document model;
- mmCIF parsing for data blocks, scalar items, loops, missing values, quoted
  values, comments, and multiline text;
- BinaryCIF 0.3.0 writing with `StringArray`, integer, exact fixed-point decimal,
  adaptive `Delta`/`RunLength`/`IntegerPacking`, and mask encodings;
- schema-independent BinaryCIF reading for all standard BinaryCIF 0.3
  encodings;
- semantic mmCIF writing with safe quoting and multiline handling;
- transparent `.gz` input and output;
- inspection and bidirectional mmCIF/BinaryCIF conversion commands.

The writer is schema-free and preserves exact integer/fixed-point values while
using strings for values that cannot be classified safely. Reference comparison
against Mol* is available in `scripts/compare-reference.sh`.

Requires Zig 0.16.0 or newer.

```sh
zig build test
zig build run -- inspect input.cif
zig build run -- convert input.cif output.bcif
zig build run -- convert input.cif.gz output.bcif.gz
zig build run -- convert input.bcif.gz output.cif.gz
scripts/compare-reference.sh test-data/minimal.cif
scripts/convert-tree.sh --jobs 8 input-directory output-directory
```

See [`docs/design.md`](docs/design.md) for the initial losslessness and layering
decisions and [`CHANGELOG.md`](CHANGELOG.md) for release notes.
