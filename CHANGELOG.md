# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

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
