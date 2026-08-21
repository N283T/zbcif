# Reference-codec comparison contract

ZAF development uses two complementary comparisons. Neither replaces the
other, and results from the two tracks are never merged into one score.

This document defines independently accessible per-record measurements. The
separate [whole-batch contract](reference-collection-comparison.md) measures a
fixed population as one transfer and includes native ZAFC/Foldcomp collections;
it must not be approximated by adding per-record compressed sizes.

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
winner claim. Paired byte/error observations may describe a rate-distortion
trade-off, but must not declare a size-only winner or saving percentage without
a common error budget. Track A and Track B rows are never combined into one
leaderboard or chart.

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

## Measured 100 + 100 result

The final full harness run used commit `20e2c2c27539f6d0c021a6e76cd2385e003f6404`
with a clean zbcif worktree, 100 homodimers and 100 heterodimers. Its
[manifest, summary, report, and compressed record stream](results/reference-codecs-100/README.md)
are preserved in the repository, including external-repository dirty flags and
all codec binary and benchmark/support script hashes. The archive metadata also
records zstd, uv, Python, NumPy, jsonschema, and Pillow versions. All 200 records
completed for source, exact ZAF, ZAF-Q, Foldcomp, and PIC. PDC direct ModelCIF
failed for all 200 records and therefore used the source fallback in Track A;
its projected decode never preserved the complete ordered dimer. ProteStAr was
unsupported because no successfully built executable was available.

Population hashes:

| corpus | ordered names SHA-256 | ordered names + content SHA-256 |
| --- | --- | --- |
| heterodimer | `a99ee93131197680964f55b0e39f0fc76c7125179e881536d62bb79f71bb9728` | `4c08f135ac2df8912e3746cd47fc125e6f92de57c77e031d0600886bed17c9ab` |
| homodimer | `3979135c7d58f57bb1c49e279c59614bce2812b226d9d2256e50610a8b695c32` | `ab12369e40bde98788b03f8935766b9dd3facc6bdf35b98eb90a93050bcb5cfb` |

### Track A: practical absolute bytes

These totals answer the operational transfer-size question without claiming
equal retained information. `outer/fallback` is the sum of per-record zstd-19
native packages, or the delivered `.cif.zst` for failed/unsupported records.

| adapter | hetero success | hetero raw artifacts | hetero outer/fallback | homo success | homo raw artifacts | homo outer/fallback |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| source `.cif.zst` | 100/100 | 3,151,678 | 3,151,678 | 100/100 | 9,547,933 | 9,547,933 |
| exact minimal ZAF | 100/100 | 796,526 | 750,977 | 100/100 | 2,564,732 | 2,365,188 |
| ZAF-Q 0.02 Å | 100/100 | 590,828 | 519,485 | 100/100 | 1,859,437 | 1,542,720 |
| Foldcomp direct A/B + association | 100/100 | **301,377** | **298,944** | 100/100 | **954,348** | **881,357** |
| PIC all required artifacts | 100/100 | 9,723,550 | 2,550,422 | 100/100 | 31,400,709 | 6,652,309 |
| PDC direct + fallback | 0/100 | 3,151,678 | 3,151,678 | 0/100 | 9,547,933 | 9,547,933 |
| ProteStAr + fallback | 0/100 | 3,151,678 | 3,151,678 | 0/100 | 9,547,933 | 9,547,933 |

Thus Foldcomp is the smallest native practical transfer in this run—about
9.5%/9.2% of delivered hetero/homodimer bytes after per-record outer
compression—but that number accompanies substantial coordinate loss. Exact
ZAF is about 23.8%/24.8% of delivered bytes after outer compression while
preserving coordinates exactly. Both statements matter; neither substitutes
for the other.

### Track B: common ordered identity + Cartesian profile

Exact and bounded-grid rows have complete fixed-population contracts. The two
unbounded lossy codecs are shown as rate-distortion points and are not ranked.

| adapter / fidelity | hetero success | hetero bytes | hetero RMSD / max atom error Å | homo success | homo bytes | homo RMSD / max atom error Å | rankable |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| source coordinate CIF / exact | 100/100 | 1,388,768 | 0 / 0 | 100/100 | 4,756,961 | 0 / 0 | yes |
| minimal ZAF / exact | 100/100 | **796,526** | 0 / 0 | 100/100 | **2,564,732** | 0 / 0 | yes |
| ZAF-Q / bounded 0.02 Å grid | 100/100 | 590,828 | 0.0100 / 0.0173 | 100/100 | 1,859,437 | 0.0101 / 0.0173 | yes, within its separate bounded class |
| Foldcomp projection + counted correction / unbounded | 100/100 | 573,571 | 0.1580 / 1.1952 | 100/100 | 1,545,126 | 0.2139 / 2.2208 | **no** |
| PIC all required artifacts / unbounded | 100/100 | 9,723,550 | 0.0354 / 0.1377 | 100/100 | 31,400,709 | 0.0415 / 0.2192 | **no** |

Within the exact class, minimal ZAF is 42.65% smaller than the zstd-19
coordinate-profile CIF for heterodimers and 46.08% smaller for homodimers.
Foldcomp uses far fewer bytes than PIC in the unbounded class, while PIC has
substantially lower measured coordinate error; without a shared error budget,
declaring either the fair winner would hide that trade-off.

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
