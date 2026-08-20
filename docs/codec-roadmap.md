# AF structure codec family roadmap

## Product direction

The project is a toolbox of explicitly selected structure codecs, not one
compression algorithm whose fidelity changes behind a flag. Users choose a
coordinate codec and metadata policy for their workload. Exact ZAF remains a
first-class format and is not deprecated by quantized codecs.

The current product and library name remains `zbcif` during the experimental
phase. `zafcomp` is the preferred future umbrella name because the specialized
formats are not standard CIF/BinaryCIF encodings; `zcifcomp` remains a possible
CLI alias but could imply general CIF compatibility.

## Orthogonal choices

| Axis | Current choices | Contract |
| --- | --- | --- |
| coordinate codec | ZAF exact, ZAF-Q Cartesian grid | Exact or explicit bounded loss |
| metadata policy | archive, arena, minimal, custom | Independent omission manifest |
| structure recipe | AF2 standard-AA compact mono/dimer | Predicate failure, never coercion |
| container | standalone, exact `.zafc` collection | Entry-level validation/random access |

A UI must display both coordinate fidelity and metadata policy. In particular,
`metadata=archive` plus `coordinates=bounded` is overall lossy and must never be
labelled simply “archive lossless”.

## Current codec registry

- **ZAF exact (`.zaf`)**: exact decimal scaled integers, axis or exact
  homodimer paired-rigid residual, full existing compatibility path.
- **ZAF-Q Cartesian grid (`.zafq`)**: integer-only nearest/ties-away rounding to
  an explicit decimal step, then lossless prediction of grid indices. The loss
  manifest supplies a mathematical per-axis and per-atom displacement bound.
- **ZQG experiment stream**: coordinate-only arbitrary-rational grid used by
  library tests and predictor benchmarks. It is not a standalone structure
  format.

## Evaluation pipeline before another codec ID

Every candidate must use the same deterministic AF2 homodimer and heterodimer
samples and report eligibility, retained semantics, native and outer-compressed
size, encode/decode throughput, RSS, all-atom RMSD, maximum axis and atom error,
interface RMSD, and contact preservation. Exact and lossy results belong in
separate tables.

Reference implementations are benchmark dependencies, not runtime dependencies:

- Foldcomp: torsion/geometry quantization and checkpoint ideas;
- ProteStAr: local-geometry prediction, exact residuals, bounded coordinate mode;
- PDC: residue-aware exact deltas and torsion quantization;
- PIC: independent spherical/image-centric lossy baseline.

GPL code is not copied into the implementation. Predictor ideas are specified
and independently implemented with deterministic integer reconstruction.

## Next codec candidates

1. **Exact residue-aware delta**: reset the predictor to residue C before the
   next N, benchmarked against axis and paired-rigid streams.
2. **Exact local-geometry predictor**: small integer predictor families plus
   exact residuals; no trained floating decoder in the correctness path.
3. **Bounded local/adaptive grid**: separate backbone, side-chain, and interface
   error contracts only if a simple global bound remains independently
   verifiable.
4. **Torsion codec**: a new lossy codec ID only after its reconstruction,
   checkpoints, side-chain treatment, dimer-relative pose, maximum-error policy,
   and rate-distortion advantage are demonstrated.

## Scope expansion

The active recipe remains AF2, one model, the 20 standard amino acids, monomer
or canonical dimer. AF3, ligands, nucleic acids, non-standard components,
missing atoms, arbitrary multichain topology, and multiple models require new
versioned recipe/component/exception sections. A future encoder must reject
unsupported content rather than silently reduce it to the AF2 recipe.

The architecture should eventually support clean all-atom AF3 multimers, then a
general topology-carrying format. No full ModelCIF dictionary becomes a runtime
dependency; dictionaries remain development and validation references.
