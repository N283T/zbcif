# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- Require Zig 0.17.1; the build script, CRC-32 and enum reflection calls were
  ported to the 0.17 standard library with byte-identical BCIF, CIF, ZAF,
  ZAFQ and ZAFC outputs.

### Added

- One-input-to-one-output archive ZAF tree encoder with standalone `.zaf.zst`
  outputs, resumable validation, atomic no-clobber publication, explicit
  overcommit-capable file workers, and exact-tree verification.
- Resumable direct `.cif.zst` to archive-ZAFC transfer pipeline with
  in-process file-level parallelism, bounded deterministic shards, persisted
  full verification, concurrent shard transactions, SHA-256 receipts, and
  concurrent destination-side verification.
- Two-track Foldcomp/PDC/PIC/ProteStAr comparison harness: native/practical
  absolute transfer bytes are reported without semantic equalization, while a
  separate independently decoded table compares common atom identity and
  coordinate semantics.
- Native dimer adapters that count Foldcomp A/B payloads and association data,
  all PIC sidecars, source fallback for failures, and explicit PDC direct-input
  crash/second-chain loss instead of excluding unsupported records.
- Reproducible whole-batch comparison with deterministic canonical tar/zstd,
  native ZAFC and Foldcomp database collections, fixed-population hashes,
  hybrid per-record fallbacks, semantic fidelity claims, indexed-access
  measurements, schema validation, and reopened inventory/hash checks.

### Performance

- On the same deterministic 100 + 100 population packaged as one batch,
  Foldcomp's native indexed database was the smallest absolute transfer at
  1,097,261 bytes but remained unbounded-lossy. Exact minimal ZAFC used
  3,086,515 bytes (46.18% below coordinate-profile CIF), while full-ModelCIF
  semantic archive ZAF used 3,575,024 bytes. Raw archive ZAFC used 4,402,040
  bytes and traded the extra size for native indexed access.
- On deterministic 100-homodimer and 100-heterodimer samples, Foldcomp was the
  smallest practical transfer at 9.2%/9.5% of delivered source bytes but had
  atom-weighted RMSD 0.214/0.158 Å. Exact minimal ZAF used 24.8%/23.8% after
  outer compression with zero coordinate error. In the exact semantic profile,
  ZAF was 46.08%/42.65% smaller than coordinate-profile CIF. PIC had lower
  lossy RMSD than Foldcomp but much larger required artifacts; unbounded lossy
  rows are reported as non-ranked rate-distortion points.

## [0.4.0-alpha.1] - 2026-08-21

### Added

- Experimental bounded-coordinate sibling format `ZAF-Q` (`ZAQ\x01`,
  `.zafq`) for AF2 standard-AA compact monomers, homodimers, and heterodimers.
  Cartesian components are rounded with checked integer arithmetic to an
  explicit decimal grid; the existing ZAF shape, predictor, pLDDT, and metadata
  policy machinery then encodes the grid indices without further error.
- Mandatory coordinate-loss manifest with the exact grid and rounding rule,
  source scale and SHA-256 coordinate digest, changed component/atom counts,
  exact integer error statistics, theoretical-bound validation, CRC, and a
  decoded `_zaf_coordinate_loss` audit category.
- Explicit `zafq-encode`, `zafq-decode`, and `zafq-inspect` commands. Encoding
  requires both a coordinate step and `--accept-coordinate-loss`; exact `.zaf`
  commands and wire bytes are unchanged.
- Reproducible rate-distortion harness covering exact and quantized size,
  zstd-19 size, time/RSS, independent atom identity and coordinate comparison,
  RMSD, maximum errors, interface displacement, and contact preservation.
- Micro-aggregated and percentile interface-contact metrics that distinguish a
  pathological one-contact minimum from corpus-wide preservation.

### Security

- ZAF-Q rejects general/noncompact profiles, noncanonical grids and varints,
  unknown loss semantics, contradictory counts, bound violations, malformed
  embedded cores, existing unchainable loss history, and trailing/corrupt data.

### Performance

- On independently verified deterministic samples of 1,000 homodimers and
  1,000 heterodimers, a 0.02-angstrom step reduced native minimal files by
  27.15% and 25.77%, and per-record zstd-19 bytes by 34.61% and 30.83%,
  respectively. All 10,000 exact/bounded records passed identity and exact
  Decimal error-bound checks.
  Atom RMSD was about 0.01 angstrom and every component/atom stayed within the
  exact 0.01/0.017321-angstrom theoretical bounds.
- A 0.05-angstrom step reduced native bytes by 37.79%/41.56% and zstd-19 bytes
  by 46.34%/43.88% for homo/heterodimers at about 0.025-angstrom atom RMSD.

## [0.3.0-alpha.2] - 2026-08-20

### Added

- Compact AF2 monomer, homodimer, and heterodimer core grammars that make
  canonical `A`/`B` chain identities implicit, preserve either observed
  heterodimer entity ordering, and store a homodimer sequence/topology once.
- Adaptive homodimer paired rigid predictor using a deterministic fixed-point
  transform plus exact integer residual deltas. The decoder is integer-only;
  coordinates remain exact scaled integers with no RMSD error or quantization.
- `--shape auto|general|monomer|homodimer|heterodimer`, shape/predictor inspect
  output, independent actual-wire corpus verification, and compact-profile
  archive/collection/adversarial tests.

### Compatibility

- New decoders retain the complete alpha.1/alpha.2 general-profile decode path.
  `--shape general` emits that explicit core grammar. Older decoders reject the
  new compact profile bytes or predictor ID cleanly rather than misdecoding.

### Performance

- On 1,000 NVIDIA homodimers, complete minimal ZAF size fell from 33,812,099
  to 29,961,609 bytes (11.39%); per-file zstd-19 size fell from 30,614,440 to
  27,525,896 bytes (10.09%). All 1,000 actual wire streams decoded to exact
  source coordinates; rigid was selected for 968 files and axis delta for 32.
- On 1,000 NVIDIA heterodimers, the compact A/B grammar saved exactly 8,000
  bytes while independently preserving all coordinates and both observed
  entity-number orderings.
- Repacking the identical 1,000-homodimer archive sample reduced the native
  random-access collection from 40,505,761 to 36,726,528 bytes (9.33%); full
  verification and 1,000/1,000 byte-identical extracts passed.

## [0.3.0-alpha.1] - 2026-08-20

### Added

- Experimental `.zafc` collection container with deterministic record order,
  footer index, independently checksummed frames, exact whole-category shared
  metadata templates, and inline fallback for every unshared variant.
- File-backed positional reader that opens from the footer/index and extracts
  only the requested record and referenced templates.
- `zaf-collect pack`, `list`, `extract`, `unpack`, and `verify` commands,
  including full semantic reconstruction validation and atomic outputs.
- Allocation-free standalone ZAF core scanning and validated reconstruction APIs
  so collection extraction reuses the same profile, manifest, resource-limit,
  and metadata/core consistency checks as standalone files.

### Changed

- Entry-local inline metadata is independently gzip-compressed when beneficial,
  retaining per-record extraction while avoiding whole-collection compression.
- Collection template discovery is deterministic and memory-bounded; unknown,
  rare, absent, and future category variants remain exact inline data.

### Performance

- On 1,000 NVIDIA heterodimers, 70,004,352 bytes of archive ZAF files pack into
  an 11,893,946-byte collection with 47 shared templates. All 1,000 extracted
  standalone files are byte-identical to their inputs.

## [0.2.0-alpha.2] - 2026-08-19

### Added

- Self-contained ZAF `archive` and `arena` presets plus explicit feature-group
  `--keep`/`--drop` overrides and a `custom` wire preset.
- Length-framed semantic metadata payloads, unknown-metadata omission policy,
  all-string exact metadata retention, archive-level independent CIF
  comparison, and all-preset corpus benchmarks.
- Strict sequence/chain completeness, document-shape, identifier, extra
  atom-site column, local-confidence multiplicity, UTF-8, and canonical-varint
  validation, plus explicit input/decompression and chain/residue/atom
  allocation limits and bounded MessagePack/BinaryCIF metadata transforms.

### Changed

- Minimal omission manifests now include unknown and auxiliary structural
  metadata explicitly. Alpha.1 minimal files remain decodable and their legacy
  manifest is normalized to the effective minimal policy.
- CLI output writes use temporary files, sync, and atomic rename so failures do
  not leave a plausible partial artifact.
- Independent minimal verification now checks row multiplicity and explicit
  chain/entity mappings instead of collapsing rows into dictionaries.

## [0.2.0-alpha.1] - 2026-08-19

### Added

- Experimental AF2-only ZAF v1 eligibility analysis, built-in standard
  amino-acid topology, metadata feature classification, and exact
  scaled-integer coordinate predictor benchmark streams.
- Transparent zstd input plus independent predictor verification and corpus
  benchmark documentation. No stable `.zaf` wire format is released yet.
- Experimental self-contained ZAF v1 `minimal` encoder, decoder, inspector,
  omission manifest, CRC validation, and independently verified mmCIF
  reconstruction. Lossy encoding requires explicit `--preset minimal`.

## [0.1.0] - 2026-08-19

### Added

- Schema-independent, owned CIF document model for reusable Zig applications.
- mmCIF reader with data blocks, scalar items, loops, comments, quoted and
  multiline values, and distinct `.` and `?` masks.
- BinaryCIF 0.3 reader supporting ByteArray, StringArray, FixedPoint,
  IntervalQuantization, Delta, RunLength, and IntegerPacking encodings.
- BinaryCIF writer with adaptive integer, fixed-point, delta, run-length,
  integer-packing, StringArray, and mask encoding selection.
- Semantic mmCIF writer with safe quoting and multiline output.
- Transparent gzip input and output.
- CLI commands for inspection and bidirectional mmCIF/BinaryCIF conversion.
- Recursive parallel batch conversion with atomic output, skip/force behavior,
  and failure aggregation.
- Reproducible Mol* reference comparison and semantic round-trip validation.
- Unicode StringArray offset interoperability and compatibility with legacy
  python-ihm BinaryCIF files using MessagePack binary schema strings.

### Performance

- On the 8.5 MiB `1ffk.cif` validation fixture, zbcif produces a 1,130,256-byte
  BinaryCIF file versus 1,138,004 bytes from Mol* 5.11.0. Deterministic gzip-9
  output is 566,882 bytes versus 567,688 bytes from Mol*.

### Known limitations

- Conversion currently holds a complete document in memory. The `1ffk`
  fixture peaks at approximately 283 MiB; streaming is a future optimization.
- CIF save frames and global blocks are rejected explicitly.
