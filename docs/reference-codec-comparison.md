# Reference-codec comparison contract

ZAF development uses two complementary comparisons. Neither replaces the
other, and results from the two tracks are never merged into one score.

The tracks also have independent status. A successful native encode belongs to
Track A even when the decoded result cannot satisfy Track B's semantic target.
Conversely, projection or correction work done only for Track B must not replace
or reduce the direct native artifact bytes in Track A. Semantic validation must
never turn an emitted native payload into an unreported fallback.

## Track A: native and practical absolute size

**NATIVE/PRACTICAL -- ABSOLUTE TRANSFER BYTES; NO SEMANTIC EQUALIZATION**

This is the operational question: what files does the tool actually emit, and
how many bytes must be transferred? A codec is not charged for metadata it does
not retain, but the missing information is stated in the same row.

For every record the benchmark reports:

- primary native payload bytes;
- every required sidecar, association map, index, dictionary, or template;
- the name, role, byte count, and SHA-256 of every required artifact;
- raw artifact sum;
- deterministic per-record package bytes when multiple artifacts are required;
- zstd-19 size of each complete record package;
- primary success, rejection, unsupported, and failure counts.

Foldcomp's direct CIF behavior is measured here: the A and B FCZ payloads are
summed and a small association JSON is included. PIC includes every PNG,
`_meta.txt`, and `_parameters.bin` file. A native crash or unsupported input
uses the original `.cif.zst` byte-for-byte as a practical population fallback.
Both the successful-primary bytes and fallback-inclusive population total are
shown, so low eligibility cannot make a tool look artificially small.

The fallback makes population transfer complete; it does **not** claim that a
lossy or metadata-dropping native payload became ModelCIF-semantic-lossless.
The current aggregate sums independently packaged record sizes to preserve
record-level access. It does not label that sum as a whole-corpus tar size;
collection-native and whole-bundle results will be separate columns.

The file inventory is normative. Runtime validation checks that its count and
role-partitioned byte sums equal `artifact_count`, `primary_payload_bytes`,
`required_sidecar_bytes`, and `artifact_bytes`. It also checks the corresponding
fallback and aggregate sums. JSON Schema validates types and required fields;
cross-field arithmetic invariants are deliberately checked by the benchmark
script because JSON Schema cannot express them reliably.

## Track B: semantic-normalized comparison

**SEMANTIC-NORMALIZED -- VERIFIED COMMON SEMANTICS**

The first implemented target is
`ordered_atom_identity_cartesian_v1`. An independent decoder must reconstruct
the complete ordered `(chain, residue, component, atom)` identity and every
Cartesian coordinate needed for error measurement. Exact, bounded-grid, and
unbounded-lossy outputs remain separate fidelity classes.

`semantic_normalized.status = success` has a strict meaning. The record must
include one fidelity class, native and correction byte counts, their normalized
total, a name/role/size/SHA-256 inventory of every counted semantic artifact,
distortion measurements, and an independent-validation result. That
validation must establish all of the following:

- ordered atom identity is equal, rather than merely set- or multiset-equal;
- coordinates were decoded from the artifacts whose bytes were counted;
- those counted artifacts are self-contained for this semantic target and do
  not consult the original source as an uncounted reconstruction side channel.

`normalized_total_bytes` is the sum of native component and correction bytes.
The benchmark script enforces that arithmetic invariant at runtime. A missing
identity/order correction is a failure or `not_comparable`, never a zero-byte
correction.

The table reports:

- normalized success / attempted records;
- native codec bytes and explicit correction/association bytes separately;
- atom-weighted RMSD;
- maximum component and atom displacement;
- exact-coordinate record count.

For Foldcomp this track uses an exact 0.001-angstrom PDB interchange projection
per chain. When Foldcomp changes native PDB atom order, a zstd-19-compressed
ordered-key correction is included in Track B and used for A/B reassembly; the
source file is never an uncounted side channel. The native direct-CIF bytes
remain in Track A; projected bytes remain visible in Track B. The source
baseline is likewise an independently parsed, zstd-19 coordinate-profile CIF,
not the full metadata-bearing delivered file used by Track A. PDC's direct
ModelCIF crash and loss of the second chain after an
atom-site-only projection are failures, not silent exclusions.

This coordinate profile is intentionally narrower than AF2 core or full
ModelCIF archive semantics. Future normalized profiles will add exact sequence,
entity mapping, pLDDT, and metadata requirements; correction-sidecar bytes must
then be displayed rather than hidden in a footnote.

### Eligibility, populations, and ranking

Every semantic aggregate names exactly one fidelity class. Exact,
bounded-grid, exact-coordinate projection, and unbounded-lossy observations are
not pooled. Each aggregate also carries the ordered population name hash and
ordered name-plus-content hash from the manifest.

An aggregate is eligible for size ranking only when semantic success covers its complete fixed
population **and** its fidelity class has a common explicit error contract. At runtime this requires `normalized_success_records ==
attempted_records`, matching population hashes, one fidelity class, and all
record-level sum invariants. Otherwise `rankable` is false and a
`non_rankable_reason` is mandatory. Partial-success totals remain useful for
diagnosis but are never sorted, assigned a compression ratio, or described as
smaller than a complete result. `lossy_unbounded` rows are always non-rankable:
they are displayed as rate-distortion points until a shared RMSD/maximum-error
budget is imposed. A future common-eligible-intersection table must
publish a new intersection count and hashes and must not be presented as the
fixed-population result.

## Human-readable report contract

Each completed run writes `report.md` in addition to `manifest.json`,
`records.jsonl`, and `summary.json`. The report is a rendering of the
machine-readable records, not an independently maintained result.

The first table has the literal heading:

**NATIVE/PRACTICAL -- ABSOLUTE TRANSFER BYTES; NO SEMANTIC EQUALIZATION**

It shows adapter, native semantic scope, attempted records, all primary status
counts, primary successes, fallbacks, population coverage, successful native
payload and sidecar bytes, fallback bytes, raw artifact total, per-record
package total, and per-record zstd-19 total. It ranks only fallback-inclusive,
complete-population totals. Successful-primary bytes are never labelled as the
population total, and incomplete results are marked `INCOMPLETE` rather than
given a rank or saving percentage.

Track B uses one table per target profile and fidelity class under the literal
heading:

**SEMANTIC-NORMALIZED -- VERIFIED COMMON SEMANTICS**

Every table caption shows the population count and both population hashes. Rows
show normalized success over attempted records, native component bytes,
correction bytes, normalized total bytes, atom-weighted RMSD, maximum component
error, maximum atom displacement, and exact-coordinate record count. Non-rankable
rows remain visible with their reason but have no rank, ratio, or relative-size
claim. Track A and Track B rows are never combined into one leaderboard or
chart.

## Reproducible command

```sh
FOLDCOMP_BIN=/path/to/foldcomp \
PDC_BIN=/path/to/pdc \
PDD_BIN=/path/to/pdd \
SAMPLE_SIZE=100 \
scripts/benchmark-reference-codecs.sh \
  "$HOME/pdb/afdb/nvda/homodimers/9606_HUMAN/structure" \
  data/heterodimer/shard_0_batch_0/cif \
  results/reference-codecs
```

Outputs are `manifest.json`, `records.jsonl`, `summary.json`, and `report.md`.
The sample is deterministic under seed `0x5A46`; ordered sample name and content
hashes are recorded in the manifest. PAE JSON files are never enumerated.

## Current adapter boundary

| Adapter | Dimer behavior |
| --- | --- |
| Foldcomp 1.0.0 | Native multichain input becomes separate chain FCZ files; adapter measures direct bytes and verifies explicit A/B reassembly |
| PDC | Direct NVIDIA ModelCIF crashes; atom-site-only projection loses chain B and therefore fails identity validation |
| PIC | Operates on the full coordinate point set and retains non-coordinate text in required sidecars; coordinate output is lossy |
| ProteStAr | Intended to retain a multichain CIF in a PSA collection, but the pinned source currently does not build on this Apple-Clang environment |

The absolute-size table still shows unsupported/failing codecs through their
fallback-inclusive totals. The semantic table shows why those totals are or are
not comparable for a stated scientific use.
