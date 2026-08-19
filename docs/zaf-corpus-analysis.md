# ZAF v1 corpus analysis

This is the first read-only eligibility and coordinate-predictor measurement for
the draft AF2 profile.  Generated PAE JSON and PDB copies are intentionally
excluded.

## Inputs

- NVIDIA heterodimer batch `shard_0_batch_0.tar`: 1,000 `model_v1.cif.zst`
  files extracted under the ignored `data/` workspace directory.  The archive
  also contains 1,000 PDB and 1,000 predicted-aligned-error JSON files; neither
  was extracted for this work.
- NVIDIA human homodimers: a deterministic sample of 1,000 from 91,637 local
  `model_v1.cif.zst` files, shuffled with Python `random.Random(0x5A46)`.
- Held-out heterodimer
  `AF-0000000211619209-model_v1.cif` (384 residues, 3,104 atoms).

The heterodimer batch contains 31,542,846 bytes of input zstd data and
114,278,159 bytes after decompression.  All 1,000 files have the same ordered
CIF tag signature (SHA-256
`49c151e84ac646895bb06e0710bf296255d031b80e21cd16a8fc9b87eaacd544`):
34 categories and 191 columns.

## Predicate result

| Corpus | Files | Eligible | Rejected | Coordinate scale |
| --- | ---: | ---: | ---: | --- |
| heterodimer batch 0 | 1,000 | 1,000 | 0 | 1000 in every file |
| deterministic homodimer sample | 1,000 | 1,000 | 0 | 1000 in every file |
| held-out heterodimer | 1 | 1 | 0 | 1000 |

The heterodimer batch totals 159,356 residues and 1,259,178 atoms; individual
files span 68--185 residues and 538--1,551 atoms.  The homodimer sample totals
683,984 residues and 5,367,182 atoms; individual files span 62--2,548 residues
and 478--19,796 atoms.

No sampled file required a missing-atom exception.  This supports making
complete AlphaFold heavy-atom topology a strict v1 predicate while retaining a
future profile-version path for explicit exceptions.

## Exact integer predictor measurement

Coordinates were parsed directly from decimal text at a per-file scale of 1000,
then ZigZag/unsigned-LEB128 packed.  These byte totals are pre-container and
exclude sequence, confidence, metadata, and stream headers.

| Corpus | Raw integers | Axis delta | Axis second-order delta | Residue-reset axis delta |
| --- | ---: | ---: | ---: | ---: |
| heterodimer batch 0 | 9,551,327 | 7,447,893 (77.98%) | 7,497,929 (78.50%) | 7,698,912 (80.61%) |
| homodimer sample | 43,515,806 | 31,688,919 (72.82%) | 31,909,800 (73.33%) | 33,156,399 (76.19%) |

Simple axis delta wins both independent samples.  Second-order prediction and
residue resets are not justified as v1 defaults by these results.

On the held-out 3,104-atom heterodimer, actual streams and zstd 1.5.7 level 19
gave:

| Artifact | Raw bytes | zstd-19 bytes |
| --- | ---: | ---: |
| raw scaled-coordinate varints | 24,142 | 21,738 |
| axis-delta varints | 18,345 | 17,143 |
| axis second-order varints | 18,452 | 18,004 |
| full current zbcif BinaryCIF | 85,947 | 29,666 |
| source mmCIF | 264,340 | 55,451 |

The coordinate stream is decoded in Zig unit tests and also checked by a
separate Python/`Decimal` reference decoder against every input coordinate.
The results are a predictor benchmark, not yet a `.zaf` wire-format size: a
standalone ZAF file must also store sequence, chain boundaries, confidence,
requested metadata, a manifest, and framing.

## Consequences for the next implementation

- Retain an adaptive power-of-ten scale in the format, even though all 2,001
  measured NVIDIA models use 0.001 Angstrom resolution.  This preserves exact
  coordinates for valid AF2 CIF inputs that use a different decimal precision.
- Use strict complete-topology eligibility for v1.
- Start the codec with axis delta plus ZigZag varints and keep predictor IDs
  versioned so a later corpus-proven predictor can be added.
- Continue treating dataset-shared metadata templates as a collection-layer
  optimization, not a requirement for decoding standalone `.zaf` files.

## Experimental minimal codec result

The self-contained minimal codec was subsequently run over all 1,000 files in
heterodimer batch 0. Every file encoded, decoded, passed the Zig profile
analyzer again, and passed the separate Python semantic verifier for atom
identity, exact `Decimal` coordinates, sequence/entity mapping, and local
pLDDT.

| Batch-0 representation | Total bytes | Relative to zstd source |
| --- | ---: | ---: |
| source CIF zstd files | 31,542,846 | 100.00% |
| current zbcif BinaryCIF | 65,958,512 | 209.11% |
| current zbcif BinaryCIF + zstd-19 | 17,017,574 | 53.95% |
| ZAF minimal | 7,983,064 | 25.31% |
| ZAF minimal + zstd-19 | 7,529,827 | 23.87% |

ZAF minimal plus zstd-19 is 44.25% of the corresponding full BinaryCIF plus
zstd-19 size. Most ZAF bytes are already packed coordinate residuals, so outer
zstd reduces the raw ZAF batch by only 5.67%.

For the held-out 3,104-atom heterodimer, the complete self-contained minimal
file is 19,556 bytes raw and 18,313 bytes with zstd-19, versus 85,947 and 29,666
bytes for full BinaryCIF respectively. The largest structure in the sampled
homodimer set (2,548 residues, 19,796 atoms) also passed independent exact
round-trip verification; its source CIF zstd is 390,285 bytes and raw minimal
ZAF is 124,475 bytes.

These comparisons are intentionally labeled `minimal`: the size reduction
includes explicitly manifested metadata omission and must not be presented as
an archive-semantic comparison.

## Metadata presets (alpha.2)

The standalone `arena` and `archive` projections were subsequently implemented
and independently checked over the same 1,000-file heterodimer batch. Every
file encoded and decoded; minimal and arena outputs passed the independent core
verifier, while archive outputs passed the independent all-category/all-column
semantic comparator. The archive comparison covers category/column names and
order, row order and multiplicity, values, and `.`/`?` masks. Numerically equal
lexical spelling is allowed to change only in the recipe-generated
`_atom_site`; retained metadata text is exact. The strict comparator mode that
turns a numeric-looking metadata spelling change into a failure passed all
1,000 files.

| Batch-0 representation | Raw bytes | zstd-19 bytes | Relative to full BCIF + zstd |
| --- | ---: | ---: | ---: |
| ZAF minimal | 7,983,064 | 7,529,827 | 44.25% |
| ZAF arena | 40,233,335 | 12,114,227 | 71.19% |
| ZAF archive | 70,004,352 | 16,295,398 | 95.76% |
| current zbcif BinaryCIF | 65,958,512 | 17,017,574 | 100.00% |

Thus archive preserves retained metadata text exactly and remains 4.24% smaller
than the current general BinaryCIF after identical per-file zstd-19
compression. Its raw representation is 6.13% larger because all retained
metadata uses string dictionaries rather than schema-free numeric inference.
Arena retains identifiers, cross-references, and confidence and is 28.81%
smaller than full BinaryCIF + zstd. These are standalone-file results; they do
not use dataset-shared templates.

On the held-out 3,104-atom heterodimer, minimal/arena/archive are respectively
19,556/57,831/88,427 bytes raw and 18,313/25,010/29,043 bytes with zstd-19.
Archive again passes the independent 34-category, 191-column, 71,702-value
semantic comparison. It is 2.10% smaller than full BinaryCIF after zstd-19
(29,043 versus 29,666 bytes), while its raw all-string metadata makes it larger
(88,427 versus 85,947 bytes).

The hardened predicate was rerun on the deterministic 1,000-file homodimer
sample after adding bidirectional sequence/chain completeness checks. All 1,000
remain eligible. Minimal encode/decode was also independently verified across
that sample, including row multiplicity and explicit chain/entity mappings.

## Shared-template opportunity

Read-only metadata measurement over 1,000 heterodimers and 1,000 homodimers
found that standalone arena metadata costs approximately 1.41--1.44 KB/model
when the corresponding source CIF text is compressed independently. Optional
archive metadata costs approximately 4.90--5.25 KB/model by the same upper-bound
measurement.

Thirteen categories, including audit, citation, chemical-component,
ModelCIF model-list, QA-definition, and software-parameter tables, are
semantically shared across essentially all measured files. They total about
6.8 MB of raw CIF text per 1,000 models but compress to about 4 KB when
concatenated corpus-wide. Homodimers contain at least two software/protocol
families (998 ColabFold-like and two OpenFold-like in the sample), so a future
collection must use explicit template IDs plus inline exceptions rather than a
single hard-coded NVIDIA template. Four homodimers omit secondary-structure
categories entirely; absence is a valid optional state.

These results justify a future collection layer, but standalone ZAF correctness
does not depend on shared templates.
