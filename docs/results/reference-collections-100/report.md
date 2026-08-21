# Whole-batch reference codec comparison

Population: 100 heterodimers + 100 homodimers; seed `0x5a46`.

| scope | records | ordered names SHA-256 | ordered names + source content SHA-256 |
|---|---:|---|---|
| heterodimer | 100 | `a99ee93131197680964f55b0e39f0fc76c7125179e881536d62bb79f71bb9728` | `4c08f135ac2df8912e3746cd47fc125e6f92de57c77e031d0600886bed17c9ab` |
| homodimer | 100 | `3979135c7d58f57bb1c49e279c59614bce2812b226d9d2256e50610a8b695c32` | `ab12369e40bde98788b03f8935766b9dd3facc6bdf35b98eb90a93050bcb5cfb` |
| combined | 200 | `0d96820dbe8c2ce54de0beb63907871322eb4bca2628cad352ccf26ac3227312` | `72d6ab734cbe4adcc964d32d963faa61e182807123cbf26369efb105d007b1d5` |

Headline sizes below are physical one-batch files, not sums of per-record packages.

## Native/practical whole-batch transfer

| representation | success/fallback | record artifacts (B) | shared/index (B) | native/raw batch (B) | whole zstd-19 (B) | raw / outer access |
|---|---:|---:|---:|---:|---:|---|
| source_delivered | 200/0 | 12699611 | 81049 | 12943360 | 12638449 | scan_then_seek / outer_stream_materialization_required |
| source_plain_cif | 200/0 | 49908365 | 80396 | 50145280 | 8650958 | scan_then_seek / outer_stream_materialization_required |
| zaf_exact_minimal | 200/0 | 3361258 | 87088 | 3604480 | 3101706 | scan_then_seek / outer_stream_materialization_required |
| zafc_minimal_auto | 200/0 | 0 | 0 | 3392039 | 3086515 | native_indexed / outer_stream_materialization_required |
| zafq_grid_0.02 | 200/0 | 2450265 | 86266 | 2693120 | 2068725 | scan_then_seek / outer_stream_materialization_required |
| foldcomp_direct_batch | 200/0 | 1218725 | 120402 | 1658880 | 1122622 | scan_then_seek / outer_stream_materialization_required |
| foldcomp_native_database | 200/0 | 1218725 | 20202 | 1238927 | 1097261 | native_indexed / outer_stream_materialization_required |
| pic_native_batch | 200/0 | 41124259 | 154640 | 41799680 | 7667040 | scan_then_seek / outer_stream_materialization_required |
| pdc_native_practical_batch | 0/200 | 12699611 | 81259 | 12943360 | 12638026 | scan_then_seek / outer_stream_materialization_required |
| protestar_native_practical_batch | 0/200 | 12699611 | 81265 | 12943360 | 12638032 | scan_then_seek / outer_stream_materialization_required |

## Exact full-ModelCIF archive profile

| representation | semantics | raw bundle (B) | whole transfer zstd-19 (B) | raw access |
|---|---|---:|---:|---|
| source_plain_cif | ModelCIF semantic exact (atom_site numeric lexical normalization allowed) | 50145280 | 8650958 | scan_then_seek |
| zaf_archive | ModelCIF semantic exact (atom_site numeric lexical normalization allowed) | 16803840 | 3575024 | scan_then_seek |
| zafc_archive_auto | ModelCIF semantic exact (atom_site numeric lexical normalization allowed) | 4402040 | 4065858 | native_indexed |
| zafc_archive_none | ModelCIF semantic exact (atom_site numeric lexical normalization allowed) | 5505925 | 5113130 | native_indexed |

## Ordered atom identity + Cartesian profile

| representation | fidelity | success/N | whole batch (B) | RMSD (Å) | max atom error (Å) | rankable / reason |
|---|---|---:|---:|---:|---:|---|
| source_coordinate_profile | exact | 200/200 | 5734720 | 0.0 | 0.0 | yes |
| zaf_exact_minimal | exact | 200/200 | 3101706 | 0.0 | 0.0 | yes |
| zafc_minimal_auto | exact | 200/200 | 3086515 | 0.0 | 0.0 | yes |
| zafq_grid_0.02 | bounded_grid_0.02 | 200/200 | 2068725 | 0.0100544518371903 | 0.017320508075694813 | yes |
| foldcomp_semantic_batch | lossy_unbounded | 200/200 | 1692179 | 0.20314144918794166 | 2.220805934790341 | **NOT RANKED**: unbounded lossy fidelity is not size-ranked |
| pic_semantic_batch | lossy_unbounded | 200/200 | 7668075 | 0.04030910680598946 | 0.21918941580286216 | **NOT RANKED**: unbounded lossy fidelity is not size-ranked |

## Access trade-off

| representation | raw access | sampled records | median extract (s) | p95 extract (s) | physical bytes read |
|---|---|---:|---:|---:|---|
| source_plain_cif | scan_then_seek | 10 | 0.0017469165031798184 | 0.0020600000279955566 | unavailable |
| zaf_exact_minimal | scan_then_seek | 10 | 0.0017116459785029292 | 0.001964750001206994 | unavailable |
| foldcomp_direct_batch | scan_then_seek | 10 | 0.003170520474668592 | 0.0033510420471429825 | unavailable |
| pic_native_batch | scan_then_seek | 10 | 0.004771562962559983 | 0.0052900000009685755 | unavailable |
| zaf_archive | scan_then_seek | 10 | 0.0016969380085356534 | 0.0019475000444799662 | unavailable |
| foldcomp_native_database | native_indexed | 10 | 0.00929010400432162 | 0.013336832984350622 | unavailable |
| zafc_minimal_auto | native_indexed | 10 | 0.013006104476517066 | 0.022648999991361052 | unavailable |
| zafc_archive_auto | native_indexed | 10 | 0.07981922899489291 | 0.34382870799163356 | unavailable |

- Canonical `tar.zst` rows require whole-stream materialization before ordinary random extraction.
- Raw tar rows are scan-then-seek, not natively indexed collections.
- Raw Foldcomp database and ZAFC rows are natively indexed.
- Raw ZAFC rows use the footer/index and support direct per-record extraction.
- Outer `.zafc.zst` is a transfer-only reference and loses direct random access until materialized.
- Physical bytes read are explicitly unavailable where the codec/tool does not expose them; extracted payload bytes are not mislabeled as I/O.
