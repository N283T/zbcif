# ZAF-Q Cartesian-grid initial measurements

## Dataset and validation

The initial rate-distortion run used deterministic `Random(0x5A46)` samples of
100 AF2 standard-AA homodimers from 91,635 available files and 100 NVIDIA
heterodimers from the extracted 1,000-file batch. The exact sample hashes are:

| Corpus | Names SHA-256 | Compressed-content SHA-256 |
| --- | --- | --- |
| homodimer | `ae7a9bf808943ee2be972235a7c58c64e26133550cd9cc224553ff1e0b9f65b5` | `ab12369e40bde98788b03f8935766b9dd3facc6bdf35b98eb90a93050bcb5cfb` |
| heterodimer | `7c58ebd6a3f0b77f05165f1dabd0e02a35e7a8a588a47dcd93859e3b40feb7d1` | `4c08f135ac2df8912e3746cd47fc125e6f92de57c77e031d0600886bed17c9ab` |

Every source was encoded as minimal exact ZAF and at Cartesian steps 0.01,
0.02, 0.05, and 0.1 angstrom. All 1,000 attempted records (200 sources times
five modes) succeeded. An independent Python mmCIF reader verified ordered
chain/entity/residue/component/atom identity, recomputed Decimal coordinate
errors, enforced the exact component and Euclidean theoretical bounds without
a tolerance, and measured 8 angstrom interface contacts. Exact ZAF was
coordinate-exact for all 200 records.

`zstd-19` below is the sum of independently compressed per-record files, not a
whole-collection stream. That keeps the result comparable with entry-level
random access.

## Homodimer results

| Step (A) | Native bytes | vs exact | zstd-19 bytes | vs exact | Atom RMSD (A) | Max axis (A) | Max atom (A) | Minimum contact Jaccard |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| exact | 2,564,732 | - | 2,365,188 | - | 0 | 0 | 0 | 1.000000 |
| 0.01 | 2,118,191 | -17.41% | 1,757,657 | -25.69% | 0.004977 | 0.005 | 0.008660 | 0.989796 |
| 0.02 | 1,859,437 | -27.50% | 1,542,720 | -34.77% | 0.010063 | 0.010 | 0.017321 | 0.975000 |
| 0.05 | 1,592,686 | -37.90% | 1,266,941 | -46.43% | 0.025109 | 0.025 | 0.043301 | 0.967742 |
| 0.1 | 1,540,775 | -39.92% | 1,150,524 | -51.36% | 0.050085 | 0.050 | 0.086603 | 0.954545 |

## Heterodimer results

| Step (A) | Native bytes | vs exact | zstd-19 bytes | vs exact | Atom RMSD (A) | Max axis (A) | Max atom (A) | Minimum contact Jaccard |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| exact | 796,526 | - | 750,977 | - | 0 | 0 | 0 | 1.000000 |
| 0.01 | 705,165 | -11.47% | 591,511 | -21.23% | 0.005051 | 0.005 | 0.008660 | 0.987179 |
| 0.02 | 590,828 | -25.82% | 519,485 | -30.83% | 0.010023 | 0.010 | 0.017321 | 0.982906 |
| 0.05 | 465,157 | -41.60% | 421,287 | -43.90% | 0.024999 | 0.025 | 0.043301 | 0.966667 |
| 0.1 | 442,877 | -44.40% | 365,546 | -51.32% | 0.049904 | 0.050 | 0.086603 | 0.666667 |

The max-atom values reach the mathematical `sqrt(3)*step/2` bound because at
least one atom in the aggregate lies on a tie in all three axes. This is
expected and independently validated.

## Interpretation

- Grid-index encoding is necessary: preserving source decimal places after
  rounding produced little or no size gain because the existing varint
  predictor still encoded multiples at the original scale. The final carrier
  stores the grid integer `q` and the outer decoder materializes `q*n`.
- 0.02 angstrom is the strongest early quality/size candidate: approximately
  26-28% native and 31-35% post-zstd reduction, about 0.01 angstrom atom RMSD,
  and minimum sampled contact Jaccard of 0.975 or better.
- 0.05 angstrom roughly reaches 38-42% native reduction with about 0.025
  angstrom RMSD. It remains a useful visualization/transfer option but has a
  visibly looser interface-contact floor.
- 0.1 angstrom exceeds 50% post-zstd reduction, but the minimum heterodimer
  contact Jaccard falls to 0.667 in this sample. It must not become an implicit
  default.

These are initial 100+100 measurements, not the final release comparison. The
full 1,000+1,000 run and executable Foldcomp/ProteStAr/PDC/PIC adapters remain
release gates. Current manifests record the four reference repository revisions
even when a compatible binary/semantic adapter is unavailable.
