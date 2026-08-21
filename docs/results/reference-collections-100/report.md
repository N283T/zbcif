# Whole-batch reference codec comparison

Population: 100 heterodimers + 100 homodimers; seed `0x5a46`.

| scope | records | ordered names SHA-256 | ordered names + source content SHA-256 |
|---|---:|---|---|
| heterodimer | 100 | `a99ee93131197680964f55b0e39f0fc76c7125179e881536d62bb79f71bb9728` | `4c08f135ac2df8912e3746cd47fc125e6f92de57c77e031d0600886bed17c9ab` |
| homodimer | 100 | `3979135c7d58f57bb1c49e279c59614bce2812b226d9d2256e50610a8b695c32` | `ab12369e40bde98788b03f8935766b9dd3facc6bdf35b98eb90a93050bcb5cfb` |
| combined | 200 | `0d96820dbe8c2ce54de0beb63907871322eb4bca2628cad352ccf26ac3227312` | `72d6ab734cbe4adcc964d32d963faa61e182807123cbf26369efb105d007b1d5` |

## Reproducibility

- zstd: `*** Zstandard CLI (64-bit) v1.5.7, by Yann Collet ***`; level 19; one worker.
- zbcif SHA-256: `f0ba0c2e5027cbb335a574282c7e7e6b0bf4b87995aab3f945859458d6e37336`.
- reference codec versions: `{"foldcomp": "foldcomp 1.0.0"}`.
- canonical tar: POSIX USTAR; one batch index; bytewise member order; mode 0644; uid/gid/mtime zero.

Headline sizes below are physical one-batch files, not sums of per-record packages.

## Native/practical whole-batch transfer

| representation | native semantic scope | success/fallback | record artifacts (B) | shared/index (B) | native/raw batch (B) | whole zstd-19 (B) | raw / outer access |
|---|---|---:|---:|---:|---:|---:|---|
| source_delivered | full_source_modelcif | 200/0 | 12699611 | 81049 | 12943360 | 12638449 | scan_then_seek / outer_stream_materialization_required |
| source_plain_cif | full_source_modelcif | 200/0 | 49908365 | 80396 | 50145280 | 8650958 | scan_then_seek / outer_stream_materialization_required |
| zaf_exact_minimal | af2_core_exact; explicit minimal metadata omissions | 200/0 | 3361258 | 87088 | 3604480 | 3101706 | scan_then_seek / outer_stream_materialization_required |
| zafc_minimal_auto | af2_core_exact; explicit minimal metadata omissions | 200/0 | 0 | 0 | 3392039 | 3086515 | native_indexed / outer_stream_materialization_required |
| zafq_grid_0.02 | af2_core; bounded Cartesian grid; explicit minimal metadata omissions | 200/0 | 2450265 | 86266 | 2693120 | 2068725 | scan_then_seek / outer_stream_materialization_required |
| foldcomp_direct_batch | single-chain FCZ coordinate/sequence projection; A/B association sidecar | 200/0 | 1218725 | 120402 | 1658880 | 1122622 | scan_then_seek / outer_stream_materialization_required |
| foldcomp_native_database | two ordered single-chain FCZ entries per AF2 dimer; A/B association is encoded by adjacent database keys and duplicate lookup ID, with no per-record sidecar | 200/0 | 1218725 | 20202 | 1238927 | 1097261 | native_indexed / outer_stream_materialization_required |
| pic_native_batch | PIC coordinate images plus required text/parameter sidecars | 200/0 | 41124259 | 154640 | 41799680 | 7667040 | scan_then_seek / outer_stream_materialization_required |
| pdc_native_practical_batch | coordinate/B-factor projection; direct and projected paths tested; failures retained | 0/200 | 12699611 | 81259 | 12943360 | 12638026 | scan_then_seek / outer_stream_materialization_required |
| protestar_native_practical_batch | full CIF candidate when an executable is available | 0/200 | 12699611 | 81265 | 12943360 | 12638032 | scan_then_seek / outer_stream_materialization_required |

### Per-corpus native/practical diagnostics

| scope | representation | success/fallback | native/raw batch (B) | whole zstd-19 (B) |
|---|---|---:|---:|---:|
| heterodimer | source_delivered | 100/0 | 3276800 | 3119967 |
| heterodimer | source_plain_cif | 100/0 | 11540480 | 1940610 |
| heterodimer | zaf_exact_minimal | 100/0 | 921600 | 748222 |
| heterodimer | zafc_minimal_auto | 100/0 | 811958 | 739733 |
| heterodimer | zafq_grid_0.02 | 100/0 | 716800 | 517030 |
| heterodimer | foldcomp_direct_batch | 100/0 | 512000 | 272317 |
| heterodimer | foldcomp_native_database | 100/0 | 292752 | 257726 |
| heterodimer | pic_native_batch | 100/0 | 10065920 | 1798271 |
| heterodimer | pdc_native_practical_batch | 0/100 | 3276800 | 3120060 |
| heterodimer | protestar_native_practical_batch | 0/100 | 3276800 | 3120057 |
| homodimer | source_delivered | 100/0 | 9666560 | 9519261 |
| homodimer | source_plain_cif | 100/0 | 38615040 | 6712833 |
| homodimer | zaf_exact_minimal | 100/0 | 2693120 | 2353893 |
| homodimer | zafc_minimal_auto | 100/0 | 2580213 | 2348537 |
| homodimer | zafq_grid_0.02 | 100/0 | 1986560 | 1554342 |
| homodimer | foldcomp_direct_batch | 100/0 | 1157120 | 852372 |
| homodimer | foldcomp_native_database | 100/0 | 945814 | 838413 |
| homodimer | pic_native_batch | 100/0 | 31744000 | 5850593 |
| homodimer | pdc_native_practical_batch | 0/100 | 9666560 | 9519306 |
| homodimer | protestar_native_practical_batch | 0/100 | 9666560 | 9519308 |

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
| foldcomp_semantic_batch | lossy_unbounded | 200/200 | 1678556 | 0.20314144918794166 | 2.220805934790341 | **NOT RANKED**: unbounded lossy fidelity is not size-ranked |
| pic_semantic_batch | lossy_unbounded | 200/200 | 7668075 | 0.04030910680598946 | 0.21918941580286216 | **NOT RANKED**: unbounded lossy fidelity is not size-ranked |

## Access trade-off

| representation | raw access | sampled records | median extract (s) | p95 extract (s) | physical bytes read |
|---|---|---:|---:|---:|---|
| source_plain_cif | scan_then_seek | 10 | 0.0019768544589169323 | 0.0026850830181501806 | unavailable |
| zaf_exact_minimal | scan_then_seek | 10 | 0.0018234369927085936 | 0.002037332975305617 | unavailable |
| foldcomp_direct_batch | scan_then_seek | 10 | 0.0033704584930092096 | 0.003693833015859127 | unavailable |
| pic_native_batch | scan_then_seek | 10 | 0.004984646016964689 | 0.005472999997437 | unavailable |
| zaf_archive | scan_then_seek | 10 | 0.0018729789881035686 | 0.0022653330233879387 | unavailable |
| foldcomp_native_database | native_indexed | 10 | 0.010648354480508715 | 0.015454958018381149 | unavailable |
| zafc_minimal_auto | native_indexed | 10 | 0.005074520537164062 | 0.006004333030432463 | unavailable |
| zafc_archive_auto | native_indexed | 10 | 0.013384707999648526 | 0.042247458011843264 | unavailable |

- Canonical `tar.zst` rows require whole-stream materialization before ordinary random extraction.
- Raw tar rows are scan-then-seek, not natively indexed collections.
- Raw Foldcomp database and ZAFC rows are natively indexed.
- Raw ZAFC rows use the footer/index and support direct per-record extraction.
- Outer `.zafc.zst` is a transfer-only reference and loses direct random access until materialized.
- Physical bytes read are explicitly unavailable where the codec/tool does not expose them; extracted payload bytes are not mislabeled as I/O.

## Validation and fallback notes

- 46 bundle rows passed JSON Schema, fixed-population, arithmetic, reopened-inventory, and outer round-trip hash validation.
- Foldcomp native databases passed full check, deterministic repeat, ordered A-then-B payload identity, adjacent-key association, and sampled key-based A/B decode validation.
- ZAFC rows passed full verification and sampled exact-ID semantic extraction.
- PDC and ProteStAr failures are visible as counted source fallbacks; fallback does not imply semantic codec success.
- Archive exactness is semantic rather than byte identity; atom_site numeric lexical normalization is explicitly allowed.
