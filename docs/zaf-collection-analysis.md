# ZAF collection metadata analysis

Status: implemented alpha container plus held-out design benchmark. The proxy
measurements below motivated the codec; the final section records the real
1,000-record `.zafc` result. The runnable collection benchmark is
[`scripts/benchmark-zaf-collection.sh`](../scripts/benchmark-zaf-collection.sh).

## Goal

A ZAF collection should remove metadata repeated across large AF2 datasets
without weakening standalone `.zaf` semantics or introducing silent loss.  The
three candidate mechanisms measured here are:

1. deduplicate an entire metadata record;
2. refer to exact whole-category templates and inline all other categories;
3. compress independently accessible records with a trained zstd dictionary.

The first collection implementation should remain decodable without a complete
ModelCIF dictionary.  Templates are collection-local data, not hard-coded
claims about every AlphaFold dataset.

## Corpus and method

The input is the same read-only corpus used by the ZAF profile work:

- 1,000 NVIDIA heterodimer ModelCIF files from `shard_0_batch_0`;
- a deterministic 1,000-file sample of the local NVIDIA human homodimer corpus.

PAE JSON and PDB copies were excluded.  Each corpus was divided by a stable
hash into 800 training records and 200 held-out records.  The proxy payload is
the archive-optional metadata: identifiers, cross-references, global confidence,
provenance, citations, software/protocol, and secondary-structure categories.
The reconstructable structural recipe and residue-local pLDDT were excluded.

Category equality was deliberately strict.  Its fingerprint contains the
category name, ordered column names, row order, and every parsed value and
mask.  Thus CIF quote style does not create a distinct semantic value, while
`1.0` and `1.00` remain distinct in this experiment and `.` never equals `?`.
An implementation must compare the complete semantic payload after a hash hit;
the fingerprint alone is not proof of equality.

All zstd results use zstd 1.5.7 level 19.  A dictionary is counted once in the
reported held-out total.  Template-reference overhead is conservatively counted
as two bytes per file in the low-cardinality experiment.

## Held-out result

| Method | Heterodimer, 200 | Homodimer, 200 | Combined, 400 | Reduction from baseline |
| --- | ---: | ---: | ---: | ---: |
| Independent metadata zstd-19 | 979,716 B | 1,055,303 B | 2,035,019 B | baseline |
| Whole-record semantic dedupe | 979,716 B | 1,055,303 B | 2,035,019 B | 0% |
| Whole-category templates | 284,155 B | 361,717 B | 622,948 B | 69.4% |
| Combined 16 KiB zstd dictionary | — | — | 375,198 B | 81.6% |
| Combined 32 KiB zstd dictionary | — | — | **352,675 B** | **82.7%** |
| Combined 64 KiB zstd dictionary | — | — | 368,592 B | 81.9% |

Every training metadata record was unique and no held-out whole record matched,
so record-level deduplication provided no benefit.  Category templates matched
every held-out occurrence of each category selected for templating.  The
combined category result consists of 618,309 bytes of independently compressed
inline residuals, a 3,839-byte compressed template table, and 800 bytes of
conservative reference overhead.

The 32 KiB dictionary result consists of 319,907 payload bytes plus the 32,768
byte dictionary.  Its held-out payload averaged 799.8 bytes per model, compared
with 1,545.8 bytes for the category-template residual.  The dictionary becomes
smaller than templates at roughly 39 records under this mixture.  Approximate
totals from the held-out averages are:

| Models | Category templates | 32 KiB dictionary |
| ---: | ---: | ---: |
| 10 | 19.3 KB | 40.8 KB |
| 100 | 158.6 KB | 112.7 KB |
| 1,000 | 1.55 MB | 0.83 MB |

These extrapolations cover archive-optional metadata only, not coordinates,
sequence, local confidence, the collection index, or framing.

## Template candidates and variants

The following categories were semantically constant across the measured
heterodimer batch and were also stable in the dominant homodimer generation:

- `_audit_author`, `_audit_conform`, and `_pdbx_data_usage`;
- `_citation`;
- `_ma_data` and `_ma_model_list`;
- `_ma_qa_metric` definitions;
- `_ma_software_group` and `_ma_software_parameter`;
- `_pdbx_audit_revision_details` and
  `_pdbx_audit_revision_history`.

`_citation_author`, `_software`, and `_ma_protocol_step` each need two semantic
variants in a combined collection.  All 1,000 heterodimers used the
OpenFold-TRT/cuEq variant.  Of the sampled homodimers, 998 used the ColabFold
variant and two used the OpenFold variant.  This is evidence for template IDs,
not for embedding one NVIDIA-specific constant in the runtime profile.

`_struct_conf_type` had three forms and its category, together with
`_struct_conf`, was absent in four of 1,000 sampled homodimers.  Category
presence must therefore be explicit; selecting a template must never invent an
absent category.  Dynamic global metric values, entries, accessions, entity
descriptions, sequence cross-references, and secondary-structure rows remain
inline or use a future structured encoding.

Promoting every training value seen twice was worse than selecting only
low-cardinality templates: it created 96 templates but produced 637,624 bytes
on the combined held-out set rather than 622,948 bytes.  Almost all additional
templates missed the held-out records.  Promotion must use a net-benefit rule,
not merely an occurrence threshold.

## Recommended v1 collection algorithm

Use a two-pass, collection-local whole-category template table:

1. Compute an exact semantic fingerprint for every retained category.
2. Count variants and measure their serialized sizes.
3. Promote only low-cardinality variants whose expected inline bytes exceed
   the template payload plus all references by a useful margin.
4. Emit an explicit category-presence map followed by either a template
   reference or an inline category payload.
5. Preserve category and column order, row order, all values, and all masks.
6. On an unknown or unprofitable variant, always take the inline path.
7. Verify template indices, payload bounds, checksums, and full semantic
   equality during `verify --full`.

This is the shortest dependency-free implementation with a measured large
gain.  Raw combined templates occupy only about 14.5 KB in this experiment;
compressing that table reduced it to 3.8 KB, but table compression is not a
prerequisite for the first implementation.

A trained zstd dictionary wins for large collections because it also removes
repeated tag names and repeated fragments inside otherwise dynamic categories.
It should remain a later optimization gate: Zig 0.17.1's
`std.compress.zstd.Decompress.Options` exposes checksum and window settings but
no dictionary input, so dictionary records currently imply a libzstd dependency
or additional decoder work.

Preset consequences are:

- `archive`: gains the most because repeated citations, audit records, and
  software/protocol metadata must be retained;
- `arena`: template metric definitions, then store the 33 global metric values
  and model-specific identifiers/cross-references inline or structurally;
- `minimal`: has no optional metadata that justifies collection templates.

## Implemented collection result

The release candidate was then run on all 1,000 heterodimers as standalone
archive ZAF inputs:

| Metric | Result |
| --- | ---: |
| Standalone archive ZAF total | 70,004,352 B |
| `.zafc` with templates and entry-local gzip | **11,893,946 B** |
| `.zafc` with entry-local gzip, templates disabled | 17,425,417 B |
| Shared templates | 47 |
| Template references | 19,049 |
| Inline categories | 13,951 |
| Pack time, ReleaseSafe | 12.41 s |
| Full semantic verification | 6.83 s |
| Byte-identical extracted standalone files | 1,000 / 1,000 |

The native collection is 83.0% smaller than the raw standalone archive set and
27.0% smaller than the previously measured 16,295,398-byte sum of individually
zstd-19-compressed archive files. Entry-local gzip keeps records independently
extractable. Exact shared templates reduce the otherwise identical no-template
container by 31.7%. A whole-collection zstd-19 reference was 10,961,538 bytes, but is
not a supported storage mode because it removes indexed access.

The deterministic 1,000-file homodimer sample was also encoded as archive ZAF
and packed without changing the sample:

| Metric | Result |
| --- | ---: |
| Standalone archive ZAF total | 105,983,114 B |
| Standalone archive, independently zstd-19 compressed | 41,523,480 B |
| `.zafc` with templates and entry-local gzip | **40,505,761 B** |
| `.zafc` with entry-local gzip, templates disabled | 46,550,780 B |
| Shared templates | 28 |
| Template references | 19,004 |
| Inline categories | 13,986 |
| Pack time, ReleaseSafe | 37 s |
| Full semantic verification | 23 s |
| Byte-identical extracted standalone files | 1,000 / 1,000 |

The homodimer collection is 61.8% smaller than raw archive ZAF, 13.0% smaller
than the no-template collection, and 2.5% smaller
than the sum of independently zstd-19-compressed members while retaining
indexed extraction. The gain is lower than for this heterodimer batch because
the larger, model-specific coordinate core dominates and because the sample
contains both ColabFold-like and OpenFold-like metadata families.

The compact homodimer core and adaptive exact rigid predictor introduced in
`0.3.0-alpha.2` were then rerun on that identical 1,000-file sample. Metadata
template selection was unchanged (28 templates, 19,004 references, 13,986
inline categories), isolating the dimer-aware core effect:

| Metric | General core | Compact/adaptive core | Change |
| --- | ---: | ---: | ---: |
| Standalone archive ZAF total | 105,983,114 B | 102,203,936 B | **3.57% smaller** |
| Standalone archive, per-file zstd-19 | 41,523,480 B | 38,583,177 B | **7.08% smaller** |
| `.zafc` with templates | 40,505,761 B | 36,726,528 B | **9.33% smaller** |

Full collection verification passed all 1,000 records, and extracting every
record reproduced its compact standalone archive byte-for-byte (1,000/1,000).
The collection remains randomly accessible; no outer collection compression
was used for the reported native size.

## Reproducing the collection benchmark

After `zaf-collect` exists, run:

```sh
scripts/benchmark-zaf-collection.sh results/archive-zaf-1000
```

The script assumes this experimental CLI contract:

```text
zbcif zaf-collect pack OUT.zafc INPUT.zaf...
zbcif zaf-collect list COLLECTION.zafc
zbcif zaf-collect extract COLLECTION.zafc MEMBER OUT.zaf
zbcif zaf-collect verify --full COLLECTION.zafc
```

It records:

- the count and summed bytes of the standalone archive ZAF inputs;
- raw collection bytes and an external zstd-19 reference;
- collection-reported template count, reference count, and inline-category
  count when those counters are available from `list`;
- the full verifier result;
- a seeded random extract set and byte-for-byte comparison with the original
  standalone archive ZAF files.

The benchmark is accepted only when all 1,000 archive files pack, `verify
--full` succeeds, every sampled extraction is byte-identical, and the result
clearly separates collection-native bytes from the external zstd reference.
