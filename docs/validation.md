# Validation log

The initial writer was checked on 2026-08-19 against an implementation outside
this repository.

## Checks performed

- `zig build test` passes parser, malformed-loop, mask, and BinaryCIF container
  unit tests.
- `test-data/minimal.cif` converts successfully and its BinaryCIF output is read
  by the existing native Zig reader in `zsasa` 0.9.1. The reader recovered two
  atoms and completed a SASA calculation.
- RCSB `py-mmcif` fixtures `1bna.cif`, `1kip.cif`, and `1ffk.cif` were parsed and
  converted successfully.
- The converted `1bna.bcif` was independently read by `zsasa`; it recovered 566
  atoms across four chains and completed a SASA calculation.

The independent comparison harness additionally uses Mol* to decode both
reference and zbcif output, then compares block/category/column structure,
values, and masks with a standalone Python parser that does not reuse zbcif.
Unicode string offsets and legacy python-ihm BinaryCIF files are covered too.

## Reference size and semantic comparison

String columns use `StringArray`; integer and plain fixed-point decimal columns
use adaptive `Delta`, `RunLength`, and `IntegerPacking` chains.

The following byte counts compare identical RCSB `py-mmcif` fixtures. Reference
files were generated with the official Mol* `cif2bcif` CLI from the `molstar`
5.11.0 npm package. `.gz` measurements use deterministic gzip level 9.

| Fixture | mmCIF | Mol* BCIF | zbcif BCIF | mmCIF.gz | Mol* BCIF.gz | zbcif BCIF.gz |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1bna | 91,289 | 153,201 | 151,930 | 22,922 | 15,759 | 16,053 |
| 1ffk | 8,942,891 | 1,138,004 | 1,130,256 | 1,836,206 | 567,688 | 566,882 |

For the small `1bna` document, both BinaryCIF writers are larger than the text
input before gzip because container and per-column metadata dominate. On the
large `1ffk` document, zbcif is within about 1% of Mol* for both raw and gzipped
output. The reproducible harness also checked all 2,138,111 values and 562,357
masks in that fixture after independent Mol* decoding.

Mol* 5.11.0 successfully decoded both zbcif outputs back to text CIF. For
`1ffk`, the harness compared all 66 categories, 596 columns, 2,138,111 values,
and 562,357 masks successfully. Numeric spelling differences such as `1.250`
versus `1.25` are reported separately after exact decimal comparison.

The native reader also accepts RCSB `1bna.bcif.gz`, PDB-Dev BCIF, and legacy
python-ihm files that encode MessagePack schema strings as binary values and
mislabel the format version with the python-ihm package version.

Run `scripts/compare-reference.sh INPUT.cif` to repeat the size and semantic
round-trip checks with the pinned Mol* version.

## ZAF alpha validation

The AF2-specific format is checked independently from its Zig parser:

- `scripts/verify-zaf-minimal.py` compares atom identity, exact `Decimal`
  coordinates, sequence rows and multiplicity, chain/entity mappings, and the
  validated local pLDDT rows;
- `scripts/compare_cif.py` compares archive output at block, category, column,
  row, value, and mask level while reporting only numerically equivalent lexical
  changes separately; its strict archive mode permits those changes only in
  recipe-generated `_atom_site` values;
- all three presets encoded and decoded all 1,000 heterodimers from NVIDIA
  shard 0 batch 0; core verification passed for minimal/arena and full semantic
  comparison passed for archive;
- the hardened eligibility predicate and minimal independent round trip passed
  a deterministic 1,000-file sample from 91,635 human homodimers.
- the compact-shape and actual predictor wire verifier independently decoded
  all coordinates for 1,000 homodimers and 1,000 heterodimers, checked both
  observed heterodimer entity orders, and matched the source decimal scale;
  paired rigid was selected for 968 homodimers and axis delta for 32.

Malformed-input tests cover CRC corruption, alpha.1 manifest compatibility,
overlong integer encodings, coordinate overflow boundaries, inconsistent shared
entity sequences, incomplete sequence/chain mappings, extra or reordered
`_atom_site` columns, duplicate confidence rows, and malformed in-memory
documents. See [`zaf-corpus-analysis.md`](zaf-corpus-analysis.md) for measured
sizes and corpus details.

CLI compressed input and decompressed output are each capped at 1 GiB by
default, and the compression helpers expose explicit limited variants. Tests
verify that gzip and zstd expansion beyond a caller-provided limit fails before
the output is appended beyond that limit.
