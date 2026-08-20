# ZAF-Q Cartesian-grid validation

## Dataset and validation

The full rate-distortion run used deterministic `Random(0x5A46)` samples of
1,000 AF2 standard-AA homodimers from 91,635 available files and all 1,000
NVIDIA heterodimers in the extracted batch. The exact sample hashes are:

| Corpus | Names SHA-256 | Compressed-content SHA-256 |
| --- | --- | --- |
| homodimer | `444f77e62ba3afb78c98663df7a86e8d473780d89bec611a66481bc9e5e3fd01` | `b38f6b1abc1e06775dca3bb6388047fef50697aa8d3ae371efef543b8a793079` |
| heterodimer | `002bc3f11c921bcd058559d8630c1ec7b0a71bd6fc928c8abe2500b11c2902f2` | `940c5ced9262ab321dc4a8c31829f746bdc5f3aaae3438b37574494d9922bc6d` |

Every source was encoded as minimal exact ZAF and at Cartesian steps 0.01,
0.02, 0.05, and 0.1 angstrom. All 10,000 attempted records (2,000 sources times
five modes) succeeded. An independent Python mmCIF reader verified ordered
chain/entity/residue/component/atom identity, recomputed Decimal coordinate
errors, enforced the exact component and Euclidean theoretical bounds without
a tolerance, and measured 8 angstrom interface contacts. Exact ZAF was
coordinate-exact for all 2,000 records. The run used clean repository revision
`0443b50f7f3886ef6856cb33ba7c9a549a173492`; its script SHA-256 was
`bc4dff541a7b9fe706e6ec29400ec3b190556b76e8bae43760b3834f6261e0ed`.

`zstd-19` below is the sum of independently compressed per-record files, not a
whole-collection stream. That keeps the result comparable with entry-level
random access.

## Homodimer results

| Step (A) | Native bytes | vs exact | zstd-19 bytes | vs exact | Atom RMSD (A) | Max atom (A) | Micro contact Jaccard | 1st-percentile Jaccard |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| exact | 29,961,609 | - | 27,530,966 | - | 0 | 0 | 1.000000 | 1.000000 |
| 0.01 | 24,877,782 | -16.97% | 20,505,844 | -25.52% | 0.004975 | 0.008660 | 0.998856 | 0.990741 |
| 0.02 | 21,828,331 | -27.15% | 18,003,397 | -34.61% | 0.010068 | 0.017321 | 0.997635 | 0.987755 |
| 0.05 | 18,639,539 | -37.79% | 14,771,994 | -46.34% | 0.025106 | 0.043301 | 0.994326 | 0.976048 |
| 0.1 | 18,025,020 | -39.84% | 13,398,068 | -51.33% | 0.050131 | 0.086603 | 0.988612 | 0.963855 |

## Heterodimer results

| Step (A) | Native bytes | vs exact | zstd-19 bytes | vs exact | Atom RMSD (A) | Max atom (A) | Micro contact Jaccard | 1st-percentile Jaccard |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| exact | 7,975,064 | - | 7,522,758 | - | 0 | 0 | 1.000000 | 1.000000 |
| 0.01 | 7,061,773 | -11.45% | 5,922,922 | -21.27% | 0.005052 | 0.008660 | 0.998726 | 0.984615 |
| 0.02 | 5,919,792 | -25.77% | 5,203,599 | -30.83% | 0.010023 | 0.017321 | 0.997872 | 0.981595 |
| 0.05 | 4,660,685 | -41.56% | 4,221,598 | -43.88% | 0.025010 | 0.043301 | 0.993968 | 0.963636 |
| 0.1 | 4,432,426 | -44.42% | 3,661,895 | -51.32% | 0.049994 | 0.086603 | 0.988546 | 0.944444 |

The max-atom values reach the mathematical `sqrt(3)*step/2` bound because at
least one atom in the aggregate lies on a tie in all three axes. This is
expected and independently validated.

The tables use micro-aggregated contact Jaccard and a per-record 1st percentile
rather than only the absolute minimum. Of the heterodimers, 154 have no source
contacts at the 8 angstrom cutoff; five homodimers likewise have none. A tiny
nonempty contact set can give a minimum of zero when one cutoff-boundary pair
changes, while at step 0.02 the corpus-wide micro Jaccard is still 0.997872 for
heterodimers and 0.997635 for homodimers.

## Interpretation

- Grid-index encoding is necessary: preserving source decimal places after
  rounding produced little or no size gain because the existing varint
  predictor still encoded multiples at the original scale. The final carrier
  stores the grid integer `q` and the outer decoder materializes `q*n`.
- 0.02 angstrom is the strongest early quality/size candidate: approximately
  26-27% native and 31-35% post-zstd reduction, about 0.01 angstrom atom RMSD,
  micro contact Jaccard above 0.9976, and 1st-percentile per-record Jaccard above
  0.9815.
- 0.05 angstrom roughly reaches 38-42% native reduction with about 0.025
  angstrom RMSD. It remains a useful visualization/transfer option but has a
  visibly looser interface-contact floor.
- 0.1 angstrom exceeds 50% post-zstd reduction, but its 1st-percentile contact
  Jaccard falls to 0.944 for heterodimers and 0.964 for homodimers. It must not
  become an implicit default.

This completes the ZAF/ZAF-Q 1,000+1,000 Cartesian-grid validation. Executable
Foldcomp/ProteStAr/PDC/PIC adapters remain a separate cross-format comparison
gate. Current manifests record the four reference repository revisions even
when a compatible binary or semantically fair adapter is unavailable.
