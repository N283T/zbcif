# Reference codec comparison

## NATIVE/PRACTICAL -- ABSOLUTE TRANSFER BYTES; NO SEMANTIC EQUALIZATION

No semantic equalization is applied. Failed native conversions use the source-as-delivered fallback in practical totals.

| adapter | scope | corpus | N | statuses | success | fallback | coverage | payload (B) | sidecars (B) | fallback as-delivered (B) | practical artifacts (B) | record packages (B) | practical transfer: native package zstd-19 / fallback as-delivered (B) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| foldcomp_split_ab | single-chain FCZ coordinate/sequence projection; A/B association sidecar | heterodimer | 100 | `{"success": 100}` | 100 | 0 | complete | 282877 | 18500 | 0 | 301377 | 1024000 | 298944 |
| foldcomp_split_ab | single-chain FCZ coordinate/sequence projection; A/B association sidecar | homodimer | 100 | `{"success": 100}` | 100 | 0 | complete | 935848 | 18500 | 0 | 954348 | 1669120 | 881357 |
| pdc_lossless | coordinate/B-factor projection; direct and projected paths tested; failures retained | heterodimer | 100 | `{"failed": 100}` | 0 | 100 | complete | 0 | 0 | 3151678 | 3151678 | 3151678 | 3151678 |
| pdc_lossless | coordinate/B-factor projection; direct and projected paths tested; failures retained | homodimer | 100 | `{"failed": 100}` | 0 | 100 | complete | 0 | 0 | 9547933 | 9547933 | 9547933 | 9547933 |
| pic_lossy | PIC coordinate images plus required text/parameter sidecars | heterodimer | 100 | `{"success": 100}` | 100 | 0 | complete | 887146 | 8836404 | 0 | 9723550 | 10526720 | 2550422 |
| pic_lossy | PIC coordinate images plus required text/parameter sidecars | homodimer | 100 | `{"success": 100}` | 100 | 0 | complete | 2507533 | 28893176 | 0 | 31400709 | 32235520 | 6652309 |
| protestar_lossless | full CIF candidate when an executable is available | heterodimer | 100 | `{"unsupported": 100}` | 0 | 100 | complete | 0 | 0 | 3151678 | 3151678 | 3151678 | 3151678 |
| protestar_lossless | full CIF candidate when an executable is available | homodimer | 100 | `{"unsupported": 100}` | 0 | 100 | complete | 0 | 0 | 9547933 | 9547933 | 9547933 | 9547933 |
| source_cif_zst | full_source_modelcif | heterodimer | 100 | `{"success": 100}` | 100 | 0 | complete | 3151678 | 0 | 0 | 3151678 | 3151678 | 3151678 |
| source_cif_zst | full_source_modelcif | homodimer | 100 | `{"success": 100}` | 100 | 0 | complete | 9547933 | 0 | 0 | 9547933 | 9547933 | 9547933 |
| zaf_exact_minimal | af2_core_exact; explicit minimal metadata omissions | heterodimer | 100 | `{"success": 100}` | 100 | 0 | complete | 796526 | 0 | 0 | 796526 | 796526 | 750977 |
| zaf_exact_minimal | af2_core_exact; explicit minimal metadata omissions | homodimer | 100 | `{"success": 100}` | 100 | 0 | complete | 2564732 | 0 | 0 | 2564732 | 2564732 | 2365188 |
| zafq_grid_0.02 | af2_core; bounded Cartesian grid; explicit minimal metadata omissions | heterodimer | 100 | `{"success": 100}` | 100 | 0 | complete | 590828 | 0 | 0 | 590828 | 590828 | 519485 |
| zafq_grid_0.02 | af2_core; bounded Cartesian grid; explicit minimal metadata omissions | homodimer | 100 | `{"success": 100}` | 100 | 0 | complete | 1859437 | 0 | 0 | 1859437 | 1859437 | 1542720 |

## SEMANTIC-NORMALIZED -- VERIFIED COMMON SEMANTICS

### heterodimer — `bounded_grid_0.02`

Target profile: `ordered_atom_identity_cartesian_v1`.

Population: N=100; names `a99ee93131197680964f55b0e39f0fc76c7125179e881536d62bb79f71bb9728`; names+content `4c08f135ac2df8912e3746cd47fc125e6f92de57c77e031d0600886bed17c9ab`.

Only complete fixed-population rows are rankable; fidelity classes are never mixed.

| adapter | counted semantic representation | success/N | rankable | reason | native (B) | correction (B) | total (B) | exact records | atom-weighted RMSD (Å) | max axis (Å) | max distance (Å) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|
| zafq_grid_0.02 | native minimal ZAF-Q on a 0.02 Å grid | 100/100 | yes | — | 590828 | 0 | 590828 | 0 | 0.010022702190245673 | 0.010000000000019327 | 0.0173205080756916 |

### heterodimer — `exact`

Target profile: `ordered_atom_identity_cartesian_v1`.

Population: N=100; names `a99ee93131197680964f55b0e39f0fc76c7125179e881536d62bb79f71bb9728`; names+content `4c08f135ac2df8912e3746cd47fc125e6f92de57c77e031d0600886bed17c9ab`.

Only complete fixed-population rows are rankable; fidelity classes are never mixed.

| adapter | counted semantic representation | success/N | rankable | reason | native (B) | correction (B) | total (B) | exact records | atom-weighted RMSD (Å) | max axis (Å) | max distance (Å) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|
| protestar_lossless | native ProteStAr full-CIF collection payload | 0/100 | **NOT RANKED** | semantic normalization did not succeed for the complete fixed population | 0 | 0 | 0 | — | — | — | — |
| source_cif_zst | zstd-19 ordered-atom coordinate-profile CIF projection | 100/100 | yes | — | 1388768 | 0 | 1388768 | 100 | 0.0 | 0.0 | 0.0 |
| zaf_exact_minimal | native minimal ZAF | 100/100 | yes | — | 796526 | 0 | 796526 | 100 | 0.0 | 0.0 | 0.0 |

### heterodimer — `exact_coordinate_projection`

Target profile: `ordered_atom_identity_cartesian_v1`.

Population: N=100; names `a99ee93131197680964f55b0e39f0fc76c7125179e881536d62bb79f71bb9728`; names+content `4c08f135ac2df8912e3746cd47fc125e6f92de57c77e031d0600886bed17c9ab`.

Only complete fixed-population rows are rankable; fidelity classes are never mixed.

| adapter | counted semantic representation | success/N | rankable | reason | native (B) | correction (B) | total (B) | exact records | atom-weighted RMSD (Å) | max axis (Å) | max distance (Å) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|
| pdc_lossless | PDC direct CIF or explicitly reported atom_site projection | 0/100 | **NOT RANKED** | semantic normalization did not succeed for the complete fixed population | 0 | 0 | 0 | — | — | — | — |

### heterodimer — `lossy_unbounded`

Target profile: `ordered_atom_identity_cartesian_v1`.

Population: N=100; names `a99ee93131197680964f55b0e39f0fc76c7125179e881536d62bb79f71bb9728`; names+content `4c08f135ac2df8912e3746cd47fc125e6f92de57c77e031d0600886bed17c9ab`.

Only complete fixed-population rows are rankable; fidelity classes are never mixed.

| adapter | counted semantic representation | success/N | rankable | reason | native (B) | correction (B) | total (B) | exact records | atom-weighted RMSD (Å) | max axis (Å) | max distance (Å) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|
| foldcomp_split_ab | two projected single-chain FCZ files + counted zstd order correction | 100/100 | **NOT RANKED** | unbounded lossy results are rate-distortion points without a common error budget | 283077 | 261094 | 544171 | 0 | 0.15797100546873638 | 1.107 | 1.1952062583504155 |
| pic_lossy | PIC images + all decoder-required native sidecars | 100/100 | **NOT RANKED** | unbounded lossy results are rate-distortion points without a common error budget | 9723550 | 0 | 9723550 | 0 | 0.03543458998780692 | 0.115 | 0.13771710133458373 |

### homodimer — `bounded_grid_0.02`

Target profile: `ordered_atom_identity_cartesian_v1`.

Population: N=100; names `3979135c7d58f57bb1c49e279c59614bce2812b226d9d2256e50610a8b695c32`; names+content `ab12369e40bde98788b03f8935766b9dd3facc6bdf35b98eb90a93050bcb5cfb`.

Only complete fixed-population rows are rankable; fidelity classes are never mixed.

| adapter | counted semantic representation | success/N | rankable | reason | native (B) | correction (B) | total (B) | exact records | atom-weighted RMSD (Å) | max axis (Å) | max distance (Å) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|
| zafq_grid_0.02 | native minimal ZAF-Q on a 0.02 Å grid | 100/100 | yes | — | 1859437 | 0 | 1859437 | 0 | 0.010063142363271866 | 0.010000000000005116 | 0.017320508075694813 |

### homodimer — `exact`

Target profile: `ordered_atom_identity_cartesian_v1`.

Population: N=100; names `3979135c7d58f57bb1c49e279c59614bce2812b226d9d2256e50610a8b695c32`; names+content `ab12369e40bde98788b03f8935766b9dd3facc6bdf35b98eb90a93050bcb5cfb`.

Only complete fixed-population rows are rankable; fidelity classes are never mixed.

| adapter | counted semantic representation | success/N | rankable | reason | native (B) | correction (B) | total (B) | exact records | atom-weighted RMSD (Å) | max axis (Å) | max distance (Å) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|
| protestar_lossless | native ProteStAr full-CIF collection payload | 0/100 | **NOT RANKED** | semantic normalization did not succeed for the complete fixed population | 0 | 0 | 0 | — | — | — | — |
| source_cif_zst | zstd-19 ordered-atom coordinate-profile CIF projection | 100/100 | yes | — | 4756961 | 0 | 4756961 | 100 | 0.0 | 0.0 | 0.0 |
| zaf_exact_minimal | native minimal ZAF | 100/100 | yes | — | 2564732 | 0 | 2564732 | 100 | 0.0 | 0.0 | 0.0 |

### homodimer — `exact_coordinate_projection`

Target profile: `ordered_atom_identity_cartesian_v1`.

Population: N=100; names `3979135c7d58f57bb1c49e279c59614bce2812b226d9d2256e50610a8b695c32`; names+content `ab12369e40bde98788b03f8935766b9dd3facc6bdf35b98eb90a93050bcb5cfb`.

Only complete fixed-population rows are rankable; fidelity classes are never mixed.

| adapter | counted semantic representation | success/N | rankable | reason | native (B) | correction (B) | total (B) | exact records | atom-weighted RMSD (Å) | max axis (Å) | max distance (Å) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|
| pdc_lossless | PDC direct CIF or explicitly reported atom_site projection | 0/100 | **NOT RANKED** | semantic normalization did not succeed for the complete fixed population | 0 | 0 | 0 | — | — | — | — |

### homodimer — `lossy_unbounded`

Target profile: `ordered_atom_identity_cartesian_v1`.

Population: N=100; names `3979135c7d58f57bb1c49e279c59614bce2812b226d9d2256e50610a8b695c32`; names+content `ab12369e40bde98788b03f8935766b9dd3facc6bdf35b98eb90a93050bcb5cfb`.

Only complete fixed-population rows are rankable; fidelity classes are never mixed.

| adapter | counted semantic representation | success/N | rankable | reason | native (B) | correction (B) | total (B) | exact records | atom-weighted RMSD (Å) | max axis (Å) | max distance (Å) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|
| foldcomp_split_ab | two projected single-chain FCZ files + counted zstd order correction | 100/100 | **NOT RANKED** | unbounded lossy results are rate-distortion points without a common error budget | 936048 | 580078 | 1516126 | 0 | 0.21386973129085354 | 1.633 | 2.220805934790341 |
| pic_lossy | PIC images + all decoder-required native sidecars | 100/100 | **NOT RANKED** | unbounded lossy results are rate-distortion points without a common error budget | 31400709 | 0 | 31400709 | 0 | 0.04154622770329204 | 0.166 | 0.21918941580286216 |
