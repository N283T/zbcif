# Experimental ZAF v1 format

This document describes the byte layout implemented in the `0.2.0-alpha`
series. It is experimental and is not yet a stable compatibility promise.
Alpha.2 decoders retain compatibility with alpha.1 `minimal` files.

This document specifies exact-coordinate `.zaf` only. The proposed bounded,
explicitly lossy sibling is specified separately as
[`ZAF-Q`](zafq-format.md); it does not change any `ZAF\x01` byte or guarantee.

All multibyte fixed-width integers are little-endian. `varuint` is canonical
unsigned LEB128; decoders reject overlong encodings. Text is UTF-8 prefixed by
a `varuint` byte length. Array and section sizes are checked before access.

## Common file layout

| Field | Encoding | Current value |
| --- | --- | --- |
| magic/version | 4 bytes | `ZAF\x01` |
| profile/shape | `u8` | packed recipe and chain-shape byte below |
| wire preset | `u8` | archive `0`, arena `1`, minimal `2`, custom `3` |
| coordinate predictor | `u8` | `1` = axis delta, `2` = paired fixed-point rigid residual delta |
| coordinate decimal places | `u8` | file-adaptive |
| pLDDT decimal places | `u8` | file-adaptive |
| omission manifest | `u16` | feature bits below |
| data-block name | length + UTF-8 | source block name |
| chain body | conditional | selected by the profile/shape byte |
| coordinate stream length | `varuint` | bytes |
| coordinate stream | bytes | canonical ZigZag/LEB128 residuals |
| preset metadata | conditional | absent only for `minimal` |
| checksum | `u32` | CRC-32/ISO-HDLC over every preceding byte |

## Profile and compact chain shapes

The profile byte packs a two-bit chain shape in bits 7--6 and a six-bit recipe
ID in bits 5--0:

```
  7 6 5             0
 +---+---------------+
 | S |   recipe ID   |
 +---+---------------+
```

Recipe ID `1` is the AF2 standard-amino-acid recipe. Other recipe IDs are
reserved and must be rejected. The defined complete profile bytes are:

| Byte | Shape | Chain/body grammar after the data-block name |
| ---: | --- | --- |
| `0x01` | general | `chain_count`, then that many explicit chain records |
| `0x41` | monomer | `N`, `sequence[N]`, `pLDDT_A[N]` |
| `0x81` | homodimer | `N`, `sequence[N]`, `pLDDT_A[N]`, `pLDDT_B[N]` |
| `0xc1` | heterodimer | `entity_order`, `NA`, `sequence_A[NA]`, `pLDDT_A[NA]`, `NB`, `sequence_B[NB]`, `pLDDT_B[NB]` |

Lengths are canonical `varuint`s, each sequence item is one built-in residue
code byte, and each pLDDT item is one non-negative scaled `varuint`. The general
shape's explicit chain record is `chain_id`, `entity_id`, residue count,
sequence, then pLDDT values. Consequently `0x01` retains the exact alpha.1 and
alpha.2 core grammar.

For a heterodimer, `entity_order` is one byte: `0` means `A -> 1, B -> 2`
and `1` means `A -> 2, B -> 1`. Other values are invalid. This byte is needed
because the NVIDIA corpus uses both entity orderings; the encoder never
renumbers them merely to make the compact grammar fit.

Compact shapes use the following implicit identities and ordering:

| Shape | Chains | Entity mapping |
| --- | --- | --- |
| monomer | `A` | `A -> 1` |
| homodimer | `A`, `B` | `A -> 1`, `B -> 1` |
| heterodimer | `A`, `B` | either `A -> 1, B -> 2` or `A -> 2, B -> 1` |

The homodimer stores its shared sequence and topology once, but always stores a
separate pLDDT vector for each chain. Compact encoding therefore never assumes
that confidence values are equal between homomer copies. Atom count, names,
elements, component identity, and ordering are derived from each sequence and
the built-in AlphaFold heavy-atom topology. No ModelCIF dictionary is embedded
or required at runtime.

An encoder may select a compact shape only after the ordinary AF2
standard-amino-acid predicate succeeds and the source chain order, IDs, entity
IDs, sequence mapping, and atom rows exactly match the corresponding implicit
grammar. A homodimer additionally requires both chains to reference the same
entity and therefore the same sequence. A heterodimer requires one of the two
explicit mappings above; merely having two different sequences is not enough.
If the ordinary profile is eligible but a compact predicate fails, automatic
selection writes the general `0x01` shape. It must not rename chains, renumber
entities, deduplicate unequal confidence, or silently discard exceptions to
make a source fit. Failures of the ordinary predicate, including missing atoms,
non-standard residues, or contradictory shared-entity sequences, remain hard
errors rather than general-shape fallbacks.

New decoders accept all four bytes and reconstruct the same logical core.
Older decoders continue to read `0x01` files and reject compact bytes as
unsupported profiles; there is no ambiguous reinterpretation. Encoders that
offer a forced-general mode use `0x01` for interoperability with those alpha
decoders.

Predictor `1` stores coordinates as interleaved x/y/z scaled integers. The
first value of each axis is stored directly; following values store
`current - previous`.

Predictor `2` is valid only for a compact homodimer, whose two chains have the
same derived atom topology and atom count `N`. Its coordinate payload is:

1. nine signed little-endian `i16` rotation coefficients in row-major order,
   each representing `coefficient / 1000` and restricted to `[-1000,1000]`;
2. three canonical signed ZigZag/LEB128 integer translations;
3. for each corresponding atom index `i`, interleaved:
   - three ordinary axis-delta values for `A[i]`;
   - three delta-coded exact prediction-error values for `B[i]`.

The integer decoder computes each predicted component using an `i128` dot
product, division by 1000 rounded to nearest with halves away from zero, then
adds the translation and the cumulatively decoded exact error. Therefore the
stored transform never replaces a coordinate: it only predicts it, and the
residual restores the original scaled integer exactly. The encoder compares
the complete predictor-2 payload with predictor 1 and selects predictor 2 only
when it is strictly smaller. A tie selects predictor 1.

The encoder fit is specified for reproducible output: centroids and the A-to-B
cross-covariance are accumulated in atom order as IEEE-754 `f64`; Horn's 4x4
quaternion matrix is diagonalized by 64 cyclic Jacobi sweeps in pair order
`01,02,03,12,13,23`; the largest eigenvalue uses the lowest-index tie; the
quaternion sign is made positive at its first nonzero component; rotation
entries are rounded to 1/1000 with halves away from zero. Translation is the
rounded component-wise mean after applying the quantized rotation. A failed or
overflowing fit falls back to predictor 1.

All arithmetic in the decoder is checked and decoding must consume the section
exactly. Both predictors are lossless integer predictors, not coordinate
quantization.

CRC-32 detects accidental corruption only. It is not an authenticity or
security mechanism.

## Presets and omission manifest

The manifest describes the effective output policy, even when the input has no
values in a group.

| Bit | Omitted feature |
| ---: | --- |
| 0 | optional identifier metadata |
| 1 | cross-references |
| 2 | optional confidence metadata (global and non-core local metrics) |
| 3 | provenance/audit data |
| 4 | citations |
| 5 | software and protocol data |
| 6 | secondary-structure annotations |
| 7 | unknown or unclassified metadata |
| 8 | auxiliary structural metadata beyond the mandatory core projection |

Sequence, chain/entity mapping, exact decimal coordinates, and one residue-local
pLDDT metric are mandatory core data and cannot be dropped.
The `_zaf_coordinate_loss` category emitted by a decoded ZAF-Q file is also
guarded against silent loss: exact ZAF encoding permits it when the effective
policy retains unknown metadata (normally `archive`) and otherwise returns
`LossHistoryWouldBeDropped`. This provenance guard changes no ZAF wire field.

| Preset | Manifest | Meaning |
| --- | ---: | --- |
| `archive` | `0x0000` | retain all source metadata semantically |
| `arena` | `0x00f8` | keep identifiers, cross-references, and confidence |
| `minimal` | `0x01ff` | core data only |
| `custom` | varies | result of explicit `--keep`/`--drop` overrides |

Alpha.1 minimal files used `0x007f`, before bits 7 and 8 existed. The alpha.2
decoder accepts that wire value but normalizes its effective policy to
`0x01ff`; clear legacy bits never imply that unknown or auxiliary metadata was
retained. An encoder selects wire preset `custom` whenever effective omissions
differ from the named base preset. The custom payload records the base preset
as one `u8`, so an archive file with an override is never mislabeled archive.

## Metadata section

`archive`, `arena`, and `custom` append the following after coordinates:

1. custom base-preset `u8`, only when wire preset is `custom`;
2. atom-site insertion index as `varuint`;
3. metadata byte length as `varuint`;
4. a BinaryCIF 0.3.0 metadata document of that length.

The metadata document has the same block name and contains retained source
categories in source order, but never `_atom_site`. On decode, `_atom_site` is
reconstructed from core data and inserted at the recorded position. If
confidence metadata was omitted, canonical local-pLDDT categories are also
generated. If identifier or auxiliary structural metadata is dropped by an
override, canonical `_entry`, `_entity`, `_entity_poly`, `_struct_asym`, and
`_entity_poly_seq` core projections are generated as needed. The embedded
BinaryCIF is an implementation codec, not an assertion
that a `.zaf` file is a standard BinaryCIF file.

Archive stores retained metadata as all-string BinaryCIF columns, preserving
block/category/column names and order, row order, exact present-value text, and
distinct `.`/`?` masks. CIF whitespace and quoting are not preserved. The
recipe-generated `_atom_site` may normalize a numerically equivalent decimal
spelling (`1.0` versus `1.000`), while preserving its exact decimal value.

## Decoder checks

The decoder rejects unsupported header values, manifest/preset contradictions,
bad checksum, invalid UTF-8, non-canonical or overflowing varints, truncated or
trailing data, invalid residue/confidence values, duplicate chain IDs,
conflicting shared-entity sequences, coordinate overflow/count mismatch, and
malformed or contradictory metadata documents. The current implementation also
caps a standalone file at 4,096 chains, 1,000,000 residues, and 20,000,000 atoms
before large model allocations. Embedded metadata decoding additionally bounds
MessagePack nesting/container items, schema dimensions, total values, encoding
depth, and transform source sizes before allocating their declared outputs.

For compact shapes, declared residue counts are checked against the standalone
resource limits before allocating sequence or confidence arrays. Atom counts
are derived with checked addition from the selected topology (twice for a
homodimer), and coordinate consumption must match that derived count exactly.
Decoders reject invalid residue codes, confidence-length mismatches, arithmetic
overflow, and any trailing shape-body data. They do not retry another shape
grammar after a malformed compact body.
