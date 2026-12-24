# zbcif

[![DOI](https://zenodo.org/badge/DOI/10.5281/zenodo.25596540.svg)](https://doi.org/10.5281/zenodo.25596540)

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
- transparent `.zst` input (including the NVIDIA AF2 corpus layout);
- inspection and bidirectional mmCIF/BinaryCIF conversion commands;
- AF2 standard-AA ZAF archive/arena/minimal profiles with compact
  monomer/homodimer/heterodimer chain grammars, adaptive exact homodimer rigid
  residual prediction, exact scaled-integer coordinates, and explicit omission
  manifests;
- explicitly lossy AF2 `ZAF-Q`/`.zafq` Cartesian-grid codec with an integer-only
  error bound, mandatory loss manifest, source-coordinate digest, and separate
  encode/decode/inspect commands; existing `.zaf` remains exact;
- deterministic `.zafc` collections with exact shared metadata templates,
  entry-local compression, indexed file-backed extraction, and full validation.

The writer is schema-free and preserves exact integer/fixed-point values while
using strings for values that cannot be classified safely. Reference comparison
against Mol* is available in `scripts/compare-reference.sh`.

Requires Zig 0.17.1 or newer.

```sh
zig build test
zig build run -- inspect input.cif
zig build run -- convert input.cif output.bcif
zig build run -- convert input.cif.gz output.bcif.gz
zig build run -- convert input.bcif.gz output.cif.gz
scripts/compare-reference.sh test-data/minimal.cif
scripts/convert-tree.sh --jobs 8 input-directory output-directory
zig build run -- zaf-analyze model.cif.zst
scripts/benchmark-zaf-coordinates.sh model.cif.zst
zig build run -- zaf-encode --preset archive model.cif.zst model.archive.zaf
zig build run -- zaf-encode --preset arena model.cif.zst model.arena.zaf
zig build run -- zaf-encode --preset minimal model.cif.zst model.zaf
zig build run -- zaf-encode --preset minimal --shape general model.cif.zst legacy-layout.zaf
zig build run -- zaf-encode --preset arena --keep secondary-structure model.cif.zst model.custom.zaf
zig build run -- zaf-inspect model.zaf
zig build run -- zaf-decode model.zaf model.minimal.cif
zig build run -- zafq-encode --preset minimal --coordinate-step 0.05 --accept-coordinate-loss model.cif.zst model.zafq
zig build run -- zafq-inspect model.zafq
zig build run -- zafq-decode model.zafq model.quantized.cif
scripts/benchmark-zaf-codec.sh model.cif.zst
zig build run -- zaf-collect pack batch.zafc models/*.archive.zaf
zig build run -- zaf-collect list --long batch.zafc
zig build run -- zaf-collect extract batch.zafc AF-example-model_v1 extracted.zaf
zig build run -- zaf-collect verify --full batch.zafc
scripts/benchmark-zaf-collection.sh archive-zaf-directory
scripts/archive-zafc-tree.py --jobs 12 --shard-jobs 4 --shard-size 1000 input-directory transfer-directory
scripts/verify-zafc-transfer.py --jobs 8 transfer-directory
scripts/archive-zaf-tree.py --jobs 12 --zstd-level 19 input-directory structures-archive-zaf-zstd
scripts/archive-zaf-tree.py --jobs 12 --verify-only input-directory structures-archive-zaf-zstd
scripts/benchmark-zaf-dimer-predictors.sh homodimer-directory heterodimer-directory
scripts/benchmark-zaf-rate-distortion.sh homodimer-directory heterodimer-directory
scripts/benchmark-reference-collections.sh homodimer-directory heterodimer-directory output-directory workspace-directory
```

See [`docs/design.md`](docs/design.md) for the initial losslessness and layering
decisions and [`CHANGELOG.md`](CHANGELOG.md) for release notes.

The experimental, non-BCIF AlphaFold 2 profile is documented in
[`docs/zaf-v1.md`](docs/zaf-v1.md).  Its current corpus evidence and exact
integer predictor measurements are in
[`docs/zaf-corpus-analysis.md`](docs/zaf-corpus-analysis.md).  This is a design
and validation phase; `.zaf` is an alpha format without a stable compatibility
promise.
The implemented experimental standalone layout and omission manifest are
described in [`docs/zaf-format.md`](docs/zaf-format.md). Encoding always
requires an explicit `archive`, `arena`, or `minimal` preset; feature-group
overrides use `--keep` and `--drop`, and the resulting file is marked `custom`
when it differs from its base preset. Compact chain-shape selection is automatic;
`--shape general` retains the explicit legacy core grammar, while a forced
`monomer`, `homodimer`, or `heterodimer` shape rejects a predicate mismatch.

The bounded-coordinate sibling format is specified in
[`docs/zafq-format.md`](docs/zafq-format.md). Its independent whole-file,
coordinate-error, interface, timing, and reference-tool benchmark contract is
documented in
[`docs/zaf-rate-distortion-benchmark.md`](docs/zaf-rate-distortion-benchmark.md).
The independently verified 1,000-homodimer plus 1,000-heterodimer results are
reported in [`docs/zafq-analysis.md`](docs/zafq-analysis.md). Native/practical
absolute bytes and semantic-normalized comparisons with Foldcomp, PDC, PIC,
and ProteStAr are deliberately reported as two complementary tracks in
[`docs/reference-codec-comparison.md`](docs/reference-codec-comparison.md).
Its deterministic 100+100 run reports both the much smaller but lossy
Foldcomp practical payloads and the zero-error exact ZAF comparison, rather
than collapsing unlike fidelity/metadata contracts into one leaderboard.
The complementary [whole-batch comparison](docs/reference-collection-comparison.md)
packages the same fixed 100+100 population once, measures native ZAFC and
Foldcomp database collections, and reports absolute transfer size together
with the same information/error distinctions.
Lossy encoding has no default step and requires the literal
`--accept-coordinate-loss`; `.zaf` and the exact ZAF API are unchanged.
The multi-codec product direction, reference implementations, candidate codec
registry, and later AF3/general-topology boundary are summarized in
[`docs/codec-roadmap.md`](docs/codec-roadmap.md).

The experimental collection container, including exact shared
metadata-category templates and inline exceptions, is specified in
[`docs/zaf-collection.md`](docs/zaf-collection.md). Its commands are grouped
under `zbcif zaf-collect`; measured template and compression evidence is in
[`docs/zaf-collection-analysis.md`](docs/zaf-collection-analysis.md).

For large archive-semantic transfers, the batch pipeline encodes one bounded
shard at a time directly from `.cif.zst` inputs to `.zafc`. It does not create
hundreds of thousands of standalone intermediate `.zaf` files. Completed
shards have a SHA-256 receipt and have passed persisted `verify --full`; reruns
skip only matching committed shards. See
[`docs/archive-transfer.md`](docs/archive-transfer.md).
