# ZAF-Q v1 bounded-coordinate format draft

Status: experimental alpha implementation and wire specification. Normative requirements use
the words **must**, **must not**, **should**, and **may**.

ZAF-Q is a lossy-coordinate sibling of the exact-coordinate
[`ZAF\x01`](zaf-format.md) format. It targets AlphaFold 2 models made only from
the 20 standard amino acids. ZAF-Q does not replace, extend in place, or change
the meaning of an existing `.zaf` byte. In particular:

- `.zaf` and magic `ZAF\x01` continue to mean exact scaled-integer
  coordinates;
- `.zafq` and magic `ZAQ\x01` mean explicitly bounded, quantized coordinates;
- an old ZAF decoder must reject `ZAQ\x01` as a different magic rather than
  interpreting quantized coordinates as exact ones;
- a ZAF-Q encoder must never write a `.zaf` file or `ZAF\x01` magic.

This separation is intentional. Coordinate fidelity and metadata retention are
independent policy axes, and neither a filename nor an `archive` metadata preset
may conceal coordinate loss.

## Scope and semantic contract

ZAF-Q v1 accepts only a single AF2 model satisfying the existing standard-AA
topology predicate and one of these compact shapes:

| Packed profile byte | Shape | Implicit mapping |
| ---: | --- | --- |
| `0x41` | monomer | `A -> entity 1` |
| `0x81` | homodimer | `A -> entity 1`, `B -> entity 1` |
| `0xc1` | heterodimer | `A/B -> entities 1/2` in either stored order |

The general `0x01` shape is not valid in ZAF-Q v1. A source whose identifiers,
entity mapping, atom ordering, shared homodimer sequence, or canonical topology
does not match a compact predicate must be rejected. An encoder must not rename
chains, renumber entities, fill missing atoms, discard ligands, or coerce a
source merely to make it fit.

Sequence, standard-AA topology, atom identity and order, chain/entity mapping,
residue-local pLDDT, and all metadata selected by the metadata policy retain the
same guarantees as ZAF. Only the three Cartesian coordinate columns are
quantized. Quantization is deterministic integer arithmetic; it is not a
torsion reconstruction, floating-point fit, or PIC-style spherical projection.

The v1 encoder supports only `cartesian_grid_v1`. Predictor transforms applied
after quantization are lossless with respect to the quantized grid integers.
They do not add another error source.

## Orthogonal policy axes

Every file reports both axes separately:

1. **coordinate fidelity**: `bounded` for every ZAF-Q v1 file;
2. **metadata policy**: `archive`, `arena`, `minimal`, or `custom`, with the
   existing ZAF omission-manifest meanings.

`archive` in a ZAF-Q file means that source metadata is retained according to
the archive metadata policy. It does **not** mean that the whole structure is
semantically lossless, because `_atom_site.Cartn_x/y/z` are reconstructed from
the quantized coordinate stream. Inspection must therefore report, at minimum:

```
format: ZAF-Q v1
overall_semantics: lossy
coordinate_fidelity: bounded
coordinate_codec: cartesian_grid_v1
metadata_policy: archive|arena|minimal|custom
```

The metadata omission manifest and coordinate loss manifest are distinct. The
loss manifest is mandatory core data and cannot be removed by any metadata
preset or `--drop` override.

## Implemented wire layout

The initial implementation uses a strict `ZAQ\x01` outer wrapper around a
ZAF-framed AF2 carrier. This reuses the existing sequence, topology, pLDDT,
metadata-policy, shape, predictor, checksum, and validation implementation
without changing any standalone exact ZAF byte or meaning.

The carrier is internal to ZAF-Q and must not be extracted or advertised as an
exact `.zaf`: its coordinate coefficients are the dimensionless grid indices
`q`, written at decimal scale `10^g` only to reuse the ZAF integer predictor.
After validating the outer manifest and carrier, the ZAF-Q decoder multiplies
every coefficient by `n`. The public model therefore contains the declared
quantized coordinates `q*n/10^g` and never exposes the internal indices.

All fixed-width integers are little-endian. `varuint` is canonical unsigned
LEB128. Checked arithmetic, UTF-8, resource limits, and nested ZAF validation
are mandatory.

| Field | Encoding | ZAF-Q v1 value |
| --- | --- | --- |
| magic/version | 4 bytes | `ZAQ\x01` |
| manifest schema | `u8` | `1` |
| coordinate codec | `u8` | `1`, `cartesian_grid_v1` |
| semantic loss flags | `u16` | exactly bit 0, coordinate loss |
| rounding mode | `u8` | `1`, nearest/ties away |
| grid numerator | `varuint` | positive canonical `n` |
| grid decimal places | `u8` | `g`, step=`n/10^g` angstrom |
| source decimal places | `u8` | exact source scale `p` |
| component count | `varuint` | exactly `3 * atom_count` |
| changed component count | `varuint` | nonzero and at most component count |
| changed atom count | `varuint` | nonzero and at most atom count |
| maximum axis error | `u128` | coefficient at source scale `10^p` |
| maximum atom distance squared | `u128` | coefficient at scale `10^(2p)` |
| sum of squared atom errors | `u128` | coefficient at scale `10^(2p)` |
| source coordinate digest | 32 bytes | SHA-256 definition below |
| inherited history count | `varuint` | must be zero in the initial alpha |
| carrier size | `varuint` | byte length of the embedded ZAF-framed core |
| carrier | bytes | compact AF2 ZAF carrier with grid indices |
| checksum | `u32` | CRC-32/ISO-HDLC over all preceding bytes |

The carrier preserves the selected ZAF metadata preset and compact shape.
Homodimer paired-rigid prediction is selected by the existing exact-byte
comparison, but its residual restores the grid indices exactly. Other shapes
use axis delta. Predictor choice adds no coordinate error.

## Mandatory loss manifest

The fields before the carrier are mandatory core data, not optional metadata.
A decoder rejects an unknown schema, flag or rounding identifier, a zero or
noncanonical grid, count contradictions, an error statistic beyond the grid's
theoretical bound, a malformed digest, nonzero history in this initial alpha,
or trailing bytes.

`grid numerator` and `grid decimal places` are canonical: while `g > 0`, `n`
must not be divisible by 10. The initial encoder accepts a positive plain
decimal no greater than 1 angstrom and requires `g <= p`. At least one source
coordinate component must actually change; otherwise encoding rejects instead
of falsely claiming irreversible loss.

The source digest identifies the exact coordinate input transformed by the
codec. It is SHA-256 over:

1. ASCII domain separator `ZAF-Q-source-coordinates-v1\0`;
2. `p` as one byte;
3. the derived atom count as little-endian `u64`;
4. every x, y, and z coefficient, in atom and axis order, scaled exactly to
   `10^p` and written as two's-complement little-endian `i64`.

The digest is provenance, not a recovery stream or authenticity proof. CRC-32
only detects accidental corruption. Loss-history chaining is reserved by the
count field but not yet implemented: an encoder rejects an input containing an
existing `_zaf_coordinate_loss` category and a decoder rejects a nonzero count.
This explicit refusal prevents silent history replacement while the chaining
wire is still under design.

## `cartesian_grid_v1`

Let an input coordinate be the exact decimal

```
x = c / 10^p
```

where `c` is its signed coefficient at the file-wide source scale. Let the
positive grid step be

```
s = n / 10^g angstrom.
```

The stored grid integer is

```
q = round_ties_away_from_zero(c * 10^g / (n * 10^p)).
```

The encoder must evaluate this expression with checked integer arithmetic. It
must not parse through `f32`/`f64`, call a floating-point rounding function, or
use platform-dependent contraction. An implementation may cancel common powers
of ten before multiplication, provided it produces the same mathematical `q`.
The initial Zig implementation should use checked `i128` intermediates, cap
decimal places and numerator accordingly, and reject a source rather than wrap,
saturate, or change its grid.

For a signed numerator `a` and positive denominator `b`, normative rounding is:

1. divide `abs(a)` into quotient `d` and remainder `r`;
2. increment `d` when `2*r >= b`;
3. restore the sign of `a`.

The reconstructed coordinate is the exact decimal `q*n/10^g`, reduced only for
canonical text formatting. The component error is at most `s/2`, inclusive at
a tie, and the Euclidean displacement of an atom is at most
`sqrt(3)*s/2`. The manifest's maximum observed component error is computed
without floating point at the common scale `L = max(p,g)`:

```
source       = c * 10^(L-p)
reconstructed = q * n * 10^(L-g)
error        = abs(source - reconstructed).
```

All products and differences are checked. The encoder records actual changed
counts and maximum component error. RMSD may be printed as a derived diagnostic,
but it is not a normative guarantee and must not be stored as the only error
measure.

The coordinate stream encodes the `q` values. Axis delta and paired rigid
prediction operate only on these integers and must consume the stream exactly.
Thus a decoder can reproduce every declared quantized coordinate without any
floating-point operation.

### Relationship to the `ZQG\x01` experiment stream

The low-level `zaf_q` coordinate experiment uses magic `ZQG\x01` and an
arbitrary positive reduced rational step. That stream exists for codec and
benchmark development only. It is not a standalone ZAF-Q file: it has no
sequence, pLDDT, metadata policy, mandatory loss history, or final ZAF-Q
manifest, and it must not use the `.zafq` extension.

The final `ZAQ\x01` wrapper admits only steps exactly expressible as a finite
decimal `n/10^g`, so reconstructed values can be written to mmCIF without an
approximation. A wrapper over a low-level rational step must reject a
denominator containing a prime factor other than 2 or 5, then convert the
reduced fraction exactly to the canonical decimal representation. It must not
round the requested grid to make it acceptable. `ZQG\x01` is free to remain an
internal API/benchmark artifact and is not part of the standalone compatibility
promise.

## Metadata and decoded mmCIF provenance

The existing ZAF metadata feature groups and omission bits apply unchanged.
Every decoded ZAF-Q mmCIF appends a protected `_zaf_coordinate_loss` category
containing the current schema, loss flags, codec, rounding, grid, source scale,
counts, exact integer error statistics, digest, and history count. This audit
category is emitted even when the carrier uses the `minimal` metadata preset.
It is outside that carrier's omission policy and cannot be disabled by a ZAF-Q
encode or decode option.

History chaining is deliberately fail-closed in this alpha. A ZAF-Q encoder
rejects an input already containing `_zaf_coordinate_loss`; it does not replace
or drop the prior record. A later schema may validate that category, move it
into core history, and append the new transformation.

An exact ZAF archive can retain the generated category as unknown archive
metadata. Exact ZAF encoding now rejects arena, minimal, or a custom policy
that would omit this category with `LossHistoryWouldBeDropped`. This changes no
exact ZAF wire byte; it closes only the provenance-dropping encode path.

Archive metadata otherwise preserves its selected category/column/value
semantics, while reconstructed `_atom_site.Cartn_x/y/z` values intentionally
change to the declared grid. Decimal spelling may normalize while the grid
value remains exact.

## Decoder and security requirements

A decoder must validate the CRC before trusting semantic fields and must apply
limits before allocation. In addition to ZAF checks, it rejects:

- general or unknown shape profiles;
- an unknown coordinate codec, loss flag, rounding mode, or manifest schema;
- an absent, empty, duplicated, contradictory, or trailing loss manifest;
- non-canonical grids and unsupported integer ranges;
- component/atom counts inconsistent with derived topology;
- observed error values above the mathematical grid bound;
- paired prediction on anything except a valid homodimer;
- nonzero inherited history until the history schema is implemented;
- coordinate varint overflow, count mismatch, or trailing coordinate data.

A decoder must not retry an exact ZAF grammar, another shape, grid, rounding
mode, or codec after malformed ZAF-Q data. Resource limits cover source scale,
grid scale, inherited-history bytes and records, metadata, residues, atoms,
coordinate bytes, and checked arithmetic work. Collection readers must expose
the fidelity and semantic-loss flags in their index rather than requiring full
coordinate decode to discover loss.

## Library API safety contract

Lossy behavior is visible in types and entry-point names. The implemented
surface is centered on:

```zig
pub const DecimalStep = struct {
    numerator: u64,
    decimal_places: u8,
    pub fn parse(text: []const u8) !DecimalStep;
};

pub const EncodeOptions = struct {
    step: DecimalStep,
    exact: zaf.EncodeOptions,
};

pub fn encodeBounded(allocator, document, options: EncodeOptions) ![]u8;
pub fn decode(allocator, input) !Model;
pub fn writeMmcif(allocator, model: Model) ![]u8;
```

There is no default step and no boolean `lossy` field. Existing `zaf.decode`
rejects `ZAQ\x01` by magic, so an exact-only caller cannot accidentally accept
a bounded file. A decoded ZAF-Q `Model` always contains the non-optional
`LossManifest`, and its public coordinates have already been materialized as
`q*n/10^g` rather than internal grid indices.

Code that writes mmCIF from a bounded model always emits the audit category.
Library callers cannot request its omission through metadata options.

## CLI safety contract

Existing exact commands retain their meaning. The implementation uses distinct
lossy commands and extensions:

```text
zbcif zaf-encode  --preset archive input.cif output.zaf

zbcif zafq-encode --preset archive \
  --coordinate-step 0.1 \
  --accept-coordinate-loss \
  input.cif output.zafq

zbcif zafq-decode input.zafq output.cif
zbcif zafq-inspect input.zafq
```

`zafq-encode` requires both an explicit positive decimal step and the literal
acknowledgement flag. It rejects exponential notation, a `.zaf` output suffix,
and a non-compact source. There is no implicit default step. Shape forcing may
be offered, but `general` is invalid for ZAF-Q v1.

The lossy-specific decode command is itself explicit opt-in to reading bounded
coordinates and always writes the audit category. `zafq-inspect` prints the
fidelity, theoretical and observed bounds, digest, shape, preset, and counts.
A future generic decode command must require `--allow-lossy`; machine-readable
inspection and caller-supplied maximum-error gates remain planned extensions.

Writes use the existing atomic-output discipline. Errors, interrupts, and
predicate failures must not leave a destination that looks complete.

## Codec registry and forward design

Coordinate codec IDs are permanent semantic identifiers, not implementation
preferences:

| ID | Name | Status |
| ---: | --- | --- |
| `1` | `cartesian_grid_v1` | required for ZAF-Q v1 |
| `2..255` | unassigned | reject in v1 |

A future image-centric, torsion, learned, or adaptive-grid codec receives a new
ID only after its reconstruction rule, error contract, determinism, resource
limits, and independent decoder tests are specified. It must not silently
change the meaning of ID `1`. PIC is prior art and a benchmark candidate, not
an alias for `cartesian_grid_v1`.

New optional diagnostic fields may use length-framed extensions in a later
minor schema. Unknown optional diagnostics can be skipped; unknown semantic
loss flags, codecs, rounding rules, critical fields, or bounds must be rejected.
V1 emits no extension bytes.

AF3, non-standard components, ligands, nucleic acids, missing canonical atoms,
multiple models, and noncanonical chain/entity grammars remain outside this
profile. Supporting them requires a new recipe/profile or major format with
explicit topology and exception sections. A future decoder must not reinterpret
an AF2 recipe using an AF3 component table, and a future encoder must not drop
unsupported components to reuse the AF2 profile. Full ModelCIF dictionaries
remain development references rather than runtime dependencies.

## Validation and release gate

Before implementation is released, tests and benchmarks must include:

1. integer rounding vectors for positive/negative values, exact ties, zero,
   decimal-scale cancellation, and every overflow boundary;
2. independent recomputation of every source-to-grid value and the theoretical
   bound for all coordinates;
3. monomer, homodimer, both heterodimer entity orders, all 20 residues, all
   metadata presets, and rejected general/non-standard/missing-atom inputs;
4. exact pLDDT, topology, atom identity/order and retained-metadata comparison;
5. malformed manifest, reserved flags, bad counts, bad digest framing, excessive
   history, predictor mismatch, CRC corruption and trailing-data tests;
6. exact-only API rejection and CLI acknowledgement/extension/atomic-write
   tests;
7. fail-closed rejection of existing/nonzero history and rejection of
   provenance-dropping exact arena/minimal conversions; history preservation
   becomes a separate gate when chaining is implemented;
8. an independent decoder that does not import the Zig implementation;
9. whole-file and coordinate-core size/time/error measurements against exact
   ZAF, exact ZAF plus zstd, grid steps such as 0.01/0.05/0.1 angstrom, PIC, and
   Foldcomp on representative AF2 monomer, homodimer and heterodimer corpora.

The release report must state grid, theoretical bound, observed error metrics,
predicate pass rate, failures, raw and post-compression bytes, and encode/decode
time. A smaller file without independently verified bounds and provenance is
not a passing result.
