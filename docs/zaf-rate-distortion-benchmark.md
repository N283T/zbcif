# ZAF rate-distortion benchmark contract

## Scope

This harness compares exact ZAF with Cartesian-grid ZAF-Q on the same
deterministic sample of 1,000 AF2 homodimers and 1,000 AF2 heterodimers.  The
contracted ZAF-Q coordinate steps are 0.01, 0.02, 0.05, and 0.1 Angstrom.  It
also records whether Foldcomp, ProteStAr, PDC, and PIC source trees and binaries
are available.  Reference codecs are not silently substituted when their input
predicate or retained semantics differ from ZAF.

The initial implementation deliberately waits for the ZAF-Q CLI before running
the heavy corpus benchmark.  The contracted command is:

```text
zbcif zafq-encode --preset minimal --coordinate-step STEP \
  --accept-coordinate-loss input.cif.zst output.zafq
zbcif zafq-decode output.zafq decoded.cif
```

`STEP` means rounding each Cartesian component to the nearest point on an
absolute grid measured in Angstrom.  Therefore `max_axis_error <= STEP/2` is a
hard decoder gate, as is `max_distance_error <= sqrt(3)*STEP/2`.  Ties and
negative values must have a normative rule in the wire specification.  ZAF
exact remains required to reproduce every source decimal coordinate
numerically.

The hard gates compare the independently parsed source and decoded decimal
tokens directly: every axis difference is at most `STEP/2`, and every squared
atom displacement is at most `3*(STEP/2)^2`.  Binary floating point is used
only for reported diagnostic metrics.  The harness also requires the step
reported by `zafq-inspect` to equal the requested step before decoding.

## Reproduction

No global package installation is used.  Zig comes from the configured project
environment and the Python runner declares its pinned NumPy dependency as a
PEP 723 `uv` script.

Probe the environment with a one-file sample before ZAF-Q exists:

```sh
zig build -Doptimize=ReleaseFast
uv run scripts/benchmark-zaf-rate-distortion.py \
  /path/to/homodimer/structure \
  data/heterodimer/shard_0_batch_0/cif \
  --zbcif zig-out/bin/zbcif --sample-size 1 --probe-only
```

Run the final benchmark after the CLI contract is implemented:

```sh
scripts/benchmark-zaf-rate-distortion.sh \
  /path/to/homodimer/structure \
  data/heterodimer/shard_0_batch_0/cif
```

The default ignored output directory is `results/zaf-rate-distortion/`.

## Machine-readable output

The schema identifier is `zaf-rate-distortion-v1`.
The formal JSON Schema is
[`zaf-rate-distortion-v1.schema.json`](zaf-rate-distortion-v1.schema.json).

- `manifest.json` records the seed, corpus paths and availability, ordered
  sample-name and sample-content hashes, coordinate steps, interface cutoff,
  OS/CPU/runtime tool versions, ZAF binary hash, and reference repository
  revisions.  The content digest hashes each ordered `name`, NUL byte, lowercase
  compressed-file SHA-256, and NUL byte.
- `records.jsonl` contains one source/adapter/step observation.  Its mandatory
  state is one of `success`, `unsupported`, `reject`, or `failed`.
- `summary.json` embeds the manifest and aggregates records by corpus, adapter,
  and coordinate step.

Every attempted record includes the SHA-256 of the compressed source file.
Successful records additionally contain:

- encoded bytes and standardized external zstd-19 bytes;
- encode, decode, and outer-compression wall time, exit status, command, and
  peak RSS where `/usr/bin/time` exposes it;
- atom count, exact-coordinate flag, RMSD, maximum component error, and maximum
  Euclidean atom displacement;
- 8 Angstrom source-interface atom RMSD and maximum displacement;
- cross-chain residue-contact counts, precision, recall, and Jaccard score.

RMSD is `sqrt(sum(||decoded-source||^2) / atom_count)`.  Interface atoms are
defined from the **source** as atoms within 8 Angstrom of an atom in another
chain.  A residue contact exists when any cross-chain atom pair is within that
same cutoff.  This prevents the evaluated reconstruction from redefining which
atoms count as its own interface.

The independent mmCIF reader matches ordered `(label_asym_id,
label_entity_id,label_seq_id,label_comp_id,label_atom_id)` identities before
calculating distortion.  A changed atom set is a failure, not a smaller lossy
file.

## Adapter and eligibility policy

| Adapter | Intended comparison | Current execution policy |
| --- | --- | --- |
| `zaf_exact` | minimal ZAF, exact coordinates | implemented |
| `zaf_q` | same core semantics, Cartesian steps | runs only when the CLI advertises `zafq-encode` |
| Foldcomp | lossy coordinate reference | probe recorded; upstream single-chain predicate makes the dimer corpus unsupported without an explicit projection |
| ProteStAr | full/minimal collection reference | probe recorded; adapter must separately select full or minimal semantics |
| PDC | AF-like coordinates/B-factor projection | probe recorded; not called ModelCIF-lossless and known rejects/crashes must be counted |
| PIC | lossy coordinate reference | probe recorded; metadata sidecar semantics and Python-extension compatibility must be explicit |

Reference binaries can be supplied with `FOLDCOMP_BIN`, `PROTESTAR_BIN`, and
`PDC_BIN`; otherwise the harness checks conventional paths below `ghq root`.
Merely finding source is reported as `source_only`, never as a successful tool
adapter.  PIC is also recorded from its source revision because its compiled
extension is Python-version-specific.

`unsupported` means that the adapter or its semantic projection is not
implemented for the requested input.  `reject` means the adapter was invoked
but the input failed a documented predicate.  A crash, malformed output,
identity mismatch, decoder failure, or error-bound violation is `failed`.
Eligibility is `success / attempted`; none of these states may be removed from
the denominator.

Interface-contact reporting includes both the worst per-record value and
micro-aggregated precision, recall, and Jaccard over all residue-contact pairs.
The minimum alone is deliberately not used to choose a step: a model with one
or two source contacts can fall to zero after changing a single cutoff-boundary
pair even while the corpus-wide contact set is almost unchanged.  The summary
also records the 1st, 5th, and 50th percentiles and the number of structures
with no source interface contacts.

## Fair reporting

1. Use the identical ordered source sample and publish its hashes.
2. Compare ZAF archive semantics only with ProteStAr full lossless semantics.
   Compare ZAF minimal separately with explicitly projected competitors.  PDC
   is not semantically lossless for a ModelCIF document.
3. Report native encoded bytes and the same external zstd-19 result separately.
   Whole-collection outer compression is excluded from random-access claims.
4. Report one-thread and equal-thread throughput separately, including parse,
   encode/decode, subprocess gzip, and I/O time.
5. Keep exact and lossy results in separate tables.  Lossy size without RMSD,
   maximum errors, interface metrics, and eligibility is not a valid result.
6. Run an independent semantic decoder.  Tool-reported RMSD alone is not an
   acceptance check.

The four reference repositories used by the probe are:

- `github.com/steineggerlab/foldcomp`
- `github.com/refresh-bio/protestar`
- `github.com/kad-ecoli/pdc`
- `github.com/lukestaniscia/PIC`

## Local reference-build status

The pinned source trees were inspected without modifying them:

| Project | Revision | Local build/result |
| --- | --- | --- |
| Foldcomp | `fde8aacce305` (`v1.0.0`) | CMake/Ninja build succeeded on Apple Silicon using Nix-provided OpenMP; an NVIDIA heterodimer was split into separate `A` and `B` FCZ files, so a fair dimer adapter must reassemble and validate both chains explicitly |
| ProteStAr | `6e5a50e73189` | Apple Clang reached an upstream `matrix.h` member-name compile error; it remains source-only rather than silently disappearing from the denominator |
| PDC | `c49393d8b9b9` | Apple Clang build and bundled monomer round trip succeeded; the real NVIDIA heterodimer input aborted, so the corpus result must be reported as a failure/rejection rather than a size result |
| PIC | `fbfc6ffd62ea` | extensions built in an isolated `uv` Python 3.12 environment and a smoke round trip confirmed coordinate loss; its image/sidecar semantics still require a dedicated projection adapter |

These build outcomes are environment evidence, not comparable benchmark rows.
Only an adapter that independently verifies the resulting atom identities,
chain placement, and declared semantic projection can promote a reference tool
from `contract_only` to an executed result.
