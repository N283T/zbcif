# Whole-batch reference-codec comparison contract

This contract complements, and does not replace,
[`reference-codec-comparison.md`](reference-codec-comparison.md). The record
benchmark answers what one independently accessible record costs. The
whole-batch benchmark answers what one fixed population costs when common
metadata, indexes, container framing, and outer compression are paid once.
Adding independently compressed record sizes is not a whole-batch result.

The machine-readable contract is
[`zaf-whole-batch-comparison-v1.schema.json`](zaf-whole-batch-comparison-v1.schema.json).
JSON Schema checks shape and required fields. The benchmark must additionally
enforce the arithmetic, inventory, population, and ranking invariants below at
runtime.

## Fixed populations and namespaces

A run has `heterodimer`, `homodimer`, and `combined` scopes. Every scope records
an ordered record count, an ordered-name SHA-256, and an ordered
name-plus-source-content SHA-256. Combined names are namespaced as
`<corpus>/<source_name>` before sorting and hashing; a same-named homo and
heterodimer must never collapse into one record or one access sample.

All representations in a scope use that exact population. A primary codec that
rejects, crashes, or is unsupported must use a byte-complete source fallback
for that record in the native/practical track. Mixed-success adapters construct
a hybrid batch from successful primary artifacts and fallback source artifacts
record by record. They must not replace successful primary records with source
files, nor report only an eligible subset.

PAE JSON and other files outside the selected CIF population are not inputs.
If a delivered source is `.cif.zst`, its compressed bytes are the
`source_delivered` baseline; the decompressed CIF collection is a separate
`source_plain_cif` baseline.

## Canonical transfer constructions

### Canonical tar bundle

Standalone artifacts are placed in one deterministic POSIX USTAR archive and
then compressed as one zstd stream. The normative recipe is:

- one `batch-index.json` followed by record artifacts;
- bytewise-sorted archive paths under
  `records/<corpus>/<record-id>/...`;
- regular-file mode `0644`, `uid = gid = 0`, empty owner/group names, and
  `mtime = 0`;
- USTAR only, with no host-dependent PAX headers;
- zstd level 19, one worker, with the detected executable and complete version
  string recorded in the manifest.

The index maps every namespaced record to all required artifacts with role,
size, and SHA-256. It replaces only data it actually contains. For example,
Foldcomp's per-record chain association can be moved into the batch index, but
both FCZ payloads and their A/B association remain counted. PIC counts all PNG,
metadata, and parameter artifacts. A semantic correction sidecar is counted in
the semantic bundle even if a native codec does not need it.

Track tables show all three distinct quantities:

1. logical record-artifact bytes and shared/index bytes (diagnostic);
2. physical raw USTAR bytes, including headers and padding;
3. physical whole-batch `.tar.zst` transfer bytes.

Only physical files are ranking denominators. Logical partitions never get
added to physical bytes a second time.

### ZAFC

ZAFC is measured as its native raw indexed file. Templates, footer index,
checksums, and framing are already inside that physical byte count and are paid
once. A separate `.zafc.zst` is a whole-stream transfer reference; it is not
described as random-access until it has been materialized back to the verified
raw ZAFC.

ZAFC inputs are existing standalone ZAF records from the same population.
Extraction is validated by exact record-ID lookup and semantic decode. Extracted
standalone bytes need not be byte-identical to the original ZAF when the
collection format permits a semantically equivalent re-encoding; byte identity
may be reported only as an additional observation.

### Foldcomp native database

Foldcomp's direct native collection is the four-file database set (`DB`,
`DB.dbtype`, `DB.index`, and `DB.lookup`), not a sum of independently packaged
records. Its raw headline is the sum of those four files and its access class
applies to that indexed set. The common whole-transfer figure first places the
four files in canonical USTAR and then applies the same one-thread zstd-19
recipe. The transfer tar is recorded separately and is not mislabeled as the
raw native database.

The database must contain exactly two entries per dimer, each lookup ID must
occur exactly twice, every indexed payload slice must hash to one of the two
counted direct A/B FCZ payloads for that record, and `foldcomp check` must pass
over the full database before the row is emitted.

### Source and fallback bundles

Delivered compressed sources, plain CIF sources, and source fallbacks are all
packaged with the same canonical tar recipe. A fallback row records the primary
status distribution, primary successes, fallback count, and complete final
population count. Calling an all-source fallback by the failed codec's name
does not imply any native payload was emitted.

## Two independent comparison tracks

One physical bundle may have claims in both tracks, but the claims remain
independent in `comparison_claims`.

### Track A: native and practical absolute transfer

**NATIVE/PRACTICAL WHOLE-BATCH -- ABSOLUTE TRANSFER BYTES; NO SEMANTIC EQUALIZATION**

Track A counts the files an adapter naturally needs for complete transfer. It
does not project every codec to equal semantics. Each row therefore states its
native semantic scope next to its size. Required sidecars, batch association,
shared dictionaries/templates, container index, and record fallbacks are never
omitted. `population_transfer_complete` is true only when every fixed-population
record has either a usable primary representation or a counted source fallback.

Track A may rank complete-population whole-transfer bytes within one scope.
Such a rank is an operational size result, not a fidelity claim.

### Track B: semantic-normalized whole batch

**SEMANTIC-NORMALIZED WHOLE-BATCH -- VERIFIED COMMON SEMANTICS**

Track B currently has two target profiles:

- `modelcif_archive_semantic_v1`: all ModelCIF document semantics retained by
  the archive preset. Numeric lexical normalization explicitly allowed by the
  independent comparator is semantic equality, not byte equality.
- `ordered_atom_identity_cartesian_v1`: complete ordered atom identity plus
  Cartesian coordinates, as defined by the record comparison contract.

Every semantic claim carries its target profile, one fidelity class, complete
population hashes, success count, distortion (when applicable), and independent
validation result. Bytes are the physical whole-batch file containing every
payload and correction needed for that target. The original source cannot be an
uncounted reconstruction side channel.

A row is rankable only when:

- semantic success equals the fixed scope's record count;
- both population hashes equal the manifest population;
- package inventory and semantic validation pass;
- all rows compared use the same target profile and fidelity/error contract;
- `population_coverage_complete` is true; and
- the fidelity is not `lossy_unbounded`.

Exact and bounded-grid classes are separate. Unbounded-lossy Foldcomp and PIC
rows remain visible as paired rate-distortion observations, but receive no
rank, compression ratio, saving percentage, or size-only winner claim. A source
fallback makes Track A complete; it does not automatically satisfy Track B.

For the coordinate profile, semantic Foldcomp staging may decompress its
counted association/correction before the common whole-batch zstd pass. This
avoids giving a nested-compression accident the status of a codec advantage;
the logical correction bytes and this construction must remain explicit.

## Access trade-off

Size and access are separate axes. Each raw and outer form declares one access
class:

- `native_indexed`: direct record lookup from an internal index (raw ZAFC);
- `scan_then_seek`: archive headers must be scanned before seeking to an entry
  (raw canonical tar without an external offset index);
- `outer_stream_materialization_required`: the entire outer zstd stream must be
  materialized before the raw container's access behavior is available.

A deterministic, namespaced access sample is recorded by count, seed, ordered
name hash, and names-plus-content hash. Median and p95 wall time are descriptive,
not cross-machine rankings. If the implementation can instrument physical
bytes read, it reports median/p95 bytes read, requested payload bytes, and access
amplification. Otherwise it records `bytes_read_measurement = unavailable` and
a reason; extracted payload bytes must never be mislabeled as bytes read.

Outer `.tar.zst` and `.zafc.zst` files are both decompressed, hashed against the
raw container, and timed. Merely running `zstd -t` is insufficient for the
round-trip and materialization claim.

## Runtime invariants

Before writing a successful report, the benchmark validates at least:

1. every JSON object against the schema;
2. unique bundle IDs and the expected representation/scope matrix;
3. scope record counts and population hashes, including a namespaced combined
   population;
4. primary-status sum equals attempted records, and primary success plus
   fallback equals the complete final population;
5. every physical output path is relative to the result directory, exists, and
   matches its recorded byte count and SHA-256;
6. reopening every USTAR yields canonical headers/order, exactly one batch
   index, exactly the indexed files, and matching artifact sizes and hashes;
7. raw-container SHA-256 after outer decompression equals the recorded raw
   SHA-256 for both tar and ZAFC;
8. ZAFC full verification and record count, plus exact-ID extraction and
   semantic validation for every access sample;
9. semantic success, profile, fidelity, distortion, and population hashes agree
   with the independently validated record results;
10. a rankable semantic claim satisfies all coverage and fidelity rules above;
11. all logical byte partitions and status counts satisfy their arithmetic
    sums; and
12. `report.md` is rendered from the validated machine objects, not from a
    second hard-coded result table.

JSON Schema cannot express most cross-object arithmetic, file-system inventory,
or hash invariants. They are mandatory script checks, not optional prose.

## Human-readable report

`report.md` contains, in order:

1. the three population counts and hashes, detected tool versions, and exact
   canonicalization/outer-compression recipe;
2. one Track A table per scope with semantic scope, attempted/status/fallback
   counts, logical payload/index bytes, raw physical bytes, whole-zstd transfer
   bytes, and raw/outer access classes;
3. one Track B table per target profile and fidelity class with semantic
   success/attempted, population coverage, physical whole-batch bytes,
   distortion, rankability, and a mandatory non-rankable reason;
4. an access table separating raw tar, raw ZAFC, `.tar.zst`, and `.zafc.zst`,
   including measured or explicitly unavailable bytes-read amplification; and
5. validation/fallback notes.

The archive table says `ModelCIF semantic exact (numeric lexical normalization
allowed)` rather than `byte exact`. A raw tar size is labelled `raw bundle`, not
`indexed bytes`. The report shows delivered and plain-CIF source baselines
separately and never combines Track A and Track B into one leaderboard.

## Outputs

A completed run writes:

- `manifest.json`: command, populations, environment/tool provenance,
  canonical recipes, access sample, and output file names/hashes;
- `bundles.jsonl`: one validated bundle row per representation and scope;
- `summary.json`: the manifest and bundle rows;
- `report.md`: the deterministic human rendering; and
- the physical bundles under `bundles/`.

The manifest records the SHA-256 of the collection benchmark, record benchmark,
`bounded_subprocess.py`, `compare_cif.py`, zbcif binary, all external codec
binaries, Python executable/version, and zstd executable/version. Absolute
temporary workspace paths are not part of the portable result contract.

## Measured 100 + 100 result

The final run used clean commit `6e75007431024efc09da9a45f019a07341b8040a`,
100 NVIDIA AF2 heterodimers, and 100 NVIDIA AF2 homodimers. All 200 records
completed for exact ZAF/ZAFC, ZAF-Q, Foldcomp, and PIC. PDC failed direct
ModelCIF input and ProteStAr had no executable, so both practical rows used the
explicit source fallback for all 200 records. The complete
[manifest, validated rows, report, and underlying record evidence](results/reference-collections-100/README.md)
are preserved in the repository.

Combined physical whole-transfer sizes:

| representation | information/error contract | whole batch zstd-19 |
|---|---|---:|
| delivered `.cif.zst` batch | full ModelCIF | 12,638,449 B |
| plain CIF batch | full ModelCIF | 8,650,958 B |
| archive ZAF tar | ModelCIF semantic exact | **3,575,024 B** |
| archive ZAFC auto | ModelCIF semantic exact; raw file is indexed | 4,065,858 B |
| exact minimal ZAF tar | ordered identity + exact coordinates | 3,101,706 B |
| exact minimal ZAFC | ordered identity + exact coordinates; raw file is indexed | **3,086,515 B** |
| ZAF-Q 0.02 Å | separately bounded grid | 2,068,725 B |
| Foldcomp native database | native indexed, unbounded lossy | **1,097,261 B** |
| Foldcomp semantic bundle | counted order correction, unbounded lossy | 1,678,556 B |
| PIC native bundle | all required artifacts, unbounded lossy | 7,667,040 B |

The operational and semantic conclusions are intentionally both retained.
Foldcomp's native database is the smallest absolute batch at 8.68% of the
delivered-source transfer, but its combined measured RMSD is 0.2031 Å and its
maximum atom error is 2.2208 Å. In the exact coordinate class, minimal ZAFC is
46.18% smaller than the exact coordinate-profile CIF batch with zero coordinate
error. ZAF-Q is 32.98% smaller again under its separate 0.02 Å bounded-grid
contract. For full ModelCIF semantic retention, archive ZAF tar.zst is the
smallest transfer, while raw archive ZAFC trades a larger 4,402,040-byte file
for native indexed access.
