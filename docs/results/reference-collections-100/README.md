# Whole-batch reference-codec 100 + 100 result

This directory preserves the machine-readable evidence for the whole-batch
comparison summarized in
[`../../reference-collection-comparison.md`](../../reference-collection-comparison.md).

- zbcif commit: `fce715d241d8dc0aed6deb2dff3798176c047d51`
- zbcif worktree at run time: clean
- deterministic seed: `0x5A46`
- population: 100 NVIDIA AF2 heterodimers + 100 NVIDIA AF2 homodimers
- PAE JSON: ignored
- construction: one deterministic USTAR + one single-thread zstd-19 stream,
  plus native ZAFC and Foldcomp database collections

These are physical 200-record batch sizes, not sums of independently
compressed records.

## Main combined result

| representation | retained information / error contract | native or raw batch | whole transfer zstd-19 |
|---|---|---:|---:|
| delivered `.cif.zst` files | full ModelCIF | 12,943,360 B | 12,638,449 B |
| decompressed CIF batch | full ModelCIF | 50,145,280 B | 8,650,958 B |
| exact archive ZAF tar | ModelCIF semantic exact | 16,803,840 B | **3,575,024 B** |
| exact archive ZAFC, templates auto | ModelCIF semantic exact, native indexed | **4,402,040 B** | 4,065,858 B |
| exact minimal ZAF tar | ordered identity + exact coordinates | 3,604,480 B | 3,101,706 B |
| exact minimal ZAFC | ordered identity + exact coordinates, native indexed | **3,392,039 B** | **3,086,515 B** |
| ZAF-Q 0.02 Å | bounded grid | 2,693,120 B | 2,068,725 B |
| Foldcomp native database | lossy native projection, native indexed | **1,238,927 B** | **1,097,261 B** |
| Foldcomp semantic bundle | ordered identity correction, unbounded lossy coordinates | 31,334,400 B | 1,692,179 B |
| PIC native bundle | lossy native output + all required sidecars | 41,799,680 B | 7,667,040 B |

Both practical size and information-normalized conclusions matter:

- Foldcomp's native database is the smallest operational batch, 8.68% of the
  delivered-source whole-transfer size, but its measured coordinate error is
  unbounded by the format (RMSD 0.2031 Å; maximum atom error 2.2208 Å here).
- In the exact ordered-identity/coordinate class, indexed minimal ZAFC is
  46.18% smaller than the exact coordinate-profile CIF batch and has zero
  coordinate error.
- ZAF-Q is another 32.98% smaller than exact minimal ZAFC, under its separate
  explicit 0.02 Å grid contract (RMSD 0.01005 Å; maximum atom error
  0.017321 Å).
- For full ModelCIF semantic retention, the smallest transfer is the archive
  ZAF tar.zst at 3,575,024 B. Raw archive ZAFC is larger at 4,402,040 B but
  provides native indexed access. Its 30 shared templates reduce the raw
  collection by 20.05% versus the no-template ZAFC.
- Whole-batch compression itself matters: decompressing the 200 delivered
  sources and compressing their common plain-CIF batch once produces
  8,650,958 B, 31.55% below the tar.zst of the already individually compressed
  delivered files.

PDC failed direct ModelCIF input for all 200 records and ProteStAr had no built
executable, so their native/practical rows contain an explicit 200-record
source fallback. Neither is treated as a successful codec result.

## Evidence files

- `manifest.json`: fixed population hashes, tools/binaries, revisions,
  canonical construction, and support-file hashes.
- `bundles.jsonl`: 46 schema-validated bundle rows covering heterodimer,
  homodimer, and combined scopes.
- `summary.json`: manifest plus all bundle rows.
- `report.md`: human rendering of the validated rows.
- `reference-records-*`: the underlying two-track per-record run. The 1,400
  raw records are stored as `reference-records.jsonl.zst`.
- `archive.json`: hashes and sizes of every committed evidence file.

The physical bundle files total about 683 MiB and are not committed. Their
relative paths, byte counts, SHA-256 values, construction timings, full
verification results, and outer round-trip checks remain in the machine rows.
