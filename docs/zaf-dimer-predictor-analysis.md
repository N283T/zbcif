# Lossless homodimer coordinate predictors

Status: implemented codec plus an independent corpus benchmark. The exploratory
NumPy stream below was used to choose the fixed-point scale and residual model;
the same script also invokes the implemented Zig codec and independently decodes
its actual wire stream when passed `--zbcif` (the wrapper does this by default).

## Purpose

AF2 homodimers have identical chain sequences and canonical atom topology, so
the second chain can be predicted from the first without storing a second set
of absolute coordinates.  Prediction must remain strictly lossless: the input
decimal coordinates are scaled directly to integers, the decoder performs only
specified integer operations, and an exact residual restores every coordinate.

The reproducible benchmark is:

```sh
scripts/benchmark-zaf-dimer-predictors.sh \
  /path/to/homodimer/structure \
  data/heterodimer/shard_0_batch_0/cif
```

The wrapper runs
[`benchmark-zaf-dimer-predictors.py`](../scripts/benchmark-zaf-dimer-predictors.py)
with `uv`, a pinned NumPy dependency, deterministic sample seed `0x5A46`, and
an independent varint decoder.  PAE JSON and PDB files are ignored because only
`*.cif.zst` inputs are selected.  Its default aggregate output is the ignored
runtime artifact `results/zaf-dimer-predictors/aggregate.json`; it contains no
per-model coordinates or paths, only counts, byte totals, sample-name hashes,
and tool versions.

## Corpus and eligibility

The measured inputs were:

- 1,000 files selected from 91,635 local NVIDIA human homodimer CIF files;
- all 1,000 CIF files in NVIDIA heterodimer `shard_0_batch_0` as a negative
  control.

| Corpus | Files | Scale 1000 | Axis exact verification | Rigid eligible | Rigid exact verification |
| --- | ---: | ---: | ---: | ---: | ---: |
| homodimer sample | 1,000 | 1,000 | 1,000 | 1,000 | 1,000 |
| heterodimer control | 1,000 | 1,000 | 1,000 | 0 | not applicable |

The homodimer sample contains 684,184 residues and 5,369,010 atoms.  Every file
has exactly two chains with identical ordered `(label_seq_id, label_comp_id,
label_atom_id)` tuples and equal atom counts.  There were no missing-topology,
overflow, decimal-scale, or reconstruction exceptions.

Every heterodimer was ineligible because its two chain atom counts differ.  The
ordinary axis-delta stream still decoded every heterodimer coordinate exactly.
This supports a strict predicate and mandatory fallback rather than guessing
chain correspondence.

All 1,000 heterodimers nevertheless use exactly two ordered chains `A,B`, so
the compact heterodimer chain grammar applies to all of them. Entity numbering
is not fixed: 494 files map `A -> 1, B -> 2`, while 506 map
`A -> 2, B -> 1`. The wire therefore stores one validated `entity_order` byte
instead of renumbering source entities.

## Predictor definitions

All byte counts below are canonical ZigZag unsigned-LEB128 coordinate streams
before ZAF container framing.  Existing axis delta stores the first value of
each axis directly and then `current - previous` across the full atom stream.

The dimer candidates store chain A with ordinary axis delta and represent chain
B as follows:

- **B-A**: exact component-wise `B[i] - A[i]` residuals;
- **integer translation**: store the component-wise integer median `t` and
  exact residual `B[i] - A[i] - t`;
- **fixed rigid**: fit a proper Kabsch rotation at encode time, store the nine
  signed integers `Q = round(R * S)`, and choose the component-wise integer
  median translation after applying `Q`;
- **residual delta**: delta-code the exact B residual along atom order instead
  of storing each residual directly.

For fixed rigid scale `S`, the decoder is defined by:

```text
predicted[i] = round_half_away_from_zero((Q * A[i]) / S) + t
B[i]         = predicted[i] + cumulative_residual_delta[i]
```

The measured header includes one fixed-point-scale byte followed by nine `Q`
and three `t` signed varints.  Kabsch and floating point are only an encoder
search procedure.  The stored `Q`, `t`, and residual stream are sufficient for
an entirely integer decoder, and the exact residual makes reconstruction
independent of fit quality.  Integer dot-product overflow is checked before a
rigid stream is accepted.

## Raw byte result

| Predictor | Total bytes | Bytes/model | Change versus axis delta |
| --- | ---: | ---: | ---: |
| axis delta | 31,700,370 | 31,700.4 | baseline |
| chain-reset axis delta | 31,700,186 | 31,700.2 | 0.0006% smaller |
| B-A | 38,028,405 | 38,028.4 | 19.96% larger |
| integer translation | 37,361,998 | 37,362.0 | 17.86% larger |
| translation residual delta | 31,848,738 | 31,848.7 | 0.47% larger |
| fixed rigid S=1000, raw residual | 31,467,224 | 31,467.2 | 0.74% smaller |
| **fixed rigid S=1000, residual delta** | **28,206,586** | **28,206.6** | **11.02% smaller** |
| fixed rigid S=10000, residual delta | 28,208,992 | 28,209.0 | 11.01% smaller |
| fixed rigid S=100000, residual delta | 28,214,968 | 28,215.0 | 10.99% smaller |
| fixed rigid S=1000000, residual delta | 28,216,108 | 28,216.1 | 10.99% smaller |

Rigid S=1000 residual delta beats axis delta in 968 files and loses in 32.  Its
per-file median improvement is 13.41%; the 10th and 90th percentiles are 1.15%
and 23.05%.  The worst observed regression is 0.85%, and the best improvement
is 24.29%.

A per-file selector choosing only axis delta or rigid-S=1000 residual delta
uses 28,202,684 bytes, or 28,202.7 bytes/model: **11.03% below axis delta**.
Testing every measured candidate improves this by only 1.7 bytes/model, so more
predictor IDs are not justified for v1.

Compressing each complete stream independently with the same external zstd
1.5.7 level-19 CLI used by the other project benchmarks gives:

| Predictor | zstd-19 total | Bytes/model | Change |
| --- | ---: | ---: | ---: |
| axis delta | 29,003,729 | 29,003.7 | baseline |
| rigid S=1000 residual delta | 25,648,076 | 25,648.1 | **11.57% smaller** |

Thus the gain survives outer compression. These exploratory values cover only
coordinate streams; the next section measures the complete implemented ZAF.

## Implemented codec result

The same 1,000+1,000 run then encoded actual `minimal` ZAF files twice: once
with `--shape general` (legacy explicit chains and axis delta), and once with
the default `--shape auto`. The benchmark independently parsed the resulting
ZAF core, decoded predictor 1 or 2 without importing the Zig library, and
compared every scaled coordinate with the source CIF.

| Corpus / artifact | General bytes | Auto bytes | Change | Exact |
| --- | ---: | ---: | ---: | ---: |
| homodimer coordinate sections | 31,700,370 | 28,202,809 | **11.03% smaller** | 1,000/1,000 |
| homodimer complete minimal ZAF | 33,812,099 | 29,961,609 | **11.39% smaller** | 1,000/1,000 |
| homodimer complete ZAF, per-file zstd-19 | 30,614,440 | 27,525,896 | **10.09% smaller** | 1,000/1,000 |
| heterodimer complete minimal ZAF | 7,983,064 | 7,975,064 | 8,000 bytes smaller | 1,000/1,000 |

Adaptive selection chose paired rigid for 968 homodimers and axis delta for the
32 files where the complete rigid payload was not smaller. The 125-byte total
difference between the exploratory best coordinate result and the implemented
wire result comes from normative encoder and header differences (including the
Horn/Jacobi fit, fixed-width matrix, and mean translation); it does not affect
reconstruction. Heterodimers retain axis
delta and save exactly eight bytes/model by making `A,B` implicit while keeping
the one-byte entity-order flag.

## Exact verification

The benchmark does not infer losslessness from byte size.  For each homodimer
it:

1. parses coordinate decimal text without binary floating-point conversion;
2. builds the actual signed-varint axis and rigid streams;
3. decodes canonical varints with a separate decoder;
4. reconstructs A by integer cumulative sums;
5. reconstructs B using stored integer `Q`, `t`, and cumulative exact residuals;
6. compares all decoded scaled integers with both input chains.

All 1,000 axis streams and all 1,000 rigid streams passed.  The same independent
axis encode/decode check passed all 1,000 heterodimer controls.

## Implemented library and CLI contract

Wire predictor `2` (`paired_rigid_delta`) implements these requirements:

- exactly two chains;
- identical ordered standard-AA atom identity and equal atom count;
- stored fixed-point rotation scale 1000;
- fixed-width signed `i16 Q[9]`, signed-varint `t[3]`, axis-delta chain A, and
  delta-coded exact B residuals, interleaved one A/B atom pair at a time;
- checked i64 multiply/add and deterministic signed rounding;
- exact stream consumption with canonical varints;
- fallback to existing `axis_delta` whenever the predicate fails or the rigid
  result is not smaller.

The encoder automatically compares the complete rigid payload with axis delta,
uses rigid only when it is strictly smaller, and records the selected predictor
in the header. Heterodimers and monomers always use axis delta. `zaf-inspect`
reports both the compact chain shape and selected predictor. The benchmark gate
is:

```text
zbcif zaf-analyze model.cif.zst
zbcif zaf-encode --preset minimal --shape auto model.cif.zst model.zaf
zbcif zaf-inspect model.zaf
```

The exact Horn/Jacobi fit, quantization, mean-translation rule, integer decoder,
and overflow behavior are normative in [`zaf-format.md`](zaf-format.md).
