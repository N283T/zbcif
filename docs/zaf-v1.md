# ZAF v1 design draft

Status: experimental implementation. This document records profile decisions;
the current minimal byte layout is in [`zaf-format.md`](zaf-format.md). It is
not yet a stable wire-format specification.

## Purpose and scope

ZAF is a lossless, profile-driven representation of AlphaFold 2 structure
models.  It is deliberately not a BinaryCIF extension.  Version 1 accepts one
AF2/AF-Multimer model made only from the 20 standard amino acids, with no
ligands, non-standard components, alternate locations, insertion codes, or
hydrogens.

"Lossless coordinates" means that each input `_atom_site.Cartn_{x,y,z}` value
has exactly the same decimal numeric value after decoding.  ZAF must not use
coordinate quantization, torsion reconstruction, floating-point prediction, or
any other operation that can change a coordinate.  CIF whitespace, quoting,
and redundant trailing zeroes are outside this guarantee.

## v1 eligibility predicate

A v1 input must have:

- exactly one data block and one model (`pdbx_PDB_model_num = 1`);
- only `ATOM` rows for the 20 standard amino acids;
- complete heavy-atom topology in the AlphaFold atom order built into the
  profile;
- sequence/component, chain/entity, atom name/element, and author/label
  mappings that agree with the reconstructable values;
- exactly the 20 profile `_atom_site` columns in canonical order, so archive
  reconstruction cannot change a source column schema;
- sequential atom IDs, no alternate locations or insertion codes, occupancy
  1, and no formal charges;
- finite plain-decimal coordinates that can be represented as signed 64-bit
  scaled integers.
- residue-constant `_atom_site.B_iso_or_equiv` in the range 0--100 and an exact
  numeric match to the ModelCIF local pLDDT rows.

Version 1 intentionally rejects missing standard-AA atoms rather than silently
inventing them or introducing an exception stream.  Evidence from the input
corpora can justify adding an explicit exception bitmap in a later compatible
profile version.

## Coordinate representation

The file records a power-of-ten scale selected per file from the greatest
number of fractional digits present in any coordinate.  Each coordinate is
converted by decimal parsing directly to a signed scaled integer; binary
floating point is never involved.  For example, at scale 1000, `-1.2` becomes
`-1200` and `-1.200` also becomes `-1200`.

Predictors operate only on these integers. The general, monomer, and
heterodimer paths use axis-wise delta. Eligible homodimers additionally try a
fixed-point rigid transform of chain A followed by exact chain-B residual
deltas, selecting it only when its complete payload is smaller. The rigid
decoder uses only checked integer operations; its exact residual restores every
scaled integer. Bit packing and an outer compressor may reduce bytes but may
not alter values. See [`zaf-dimer-predictor-analysis.md`](zaf-dimer-predictor-analysis.md)
for the independent 1,000+1,000-file measurement and verifier.

## Reconstructed and retained data

The small built-in AF2 profile contains only:

- the 20 amino-acid one-letter/three-letter mapping and heavy-atom topology;
- atom-name to element rules;
- deterministic recipes for atom IDs, label/auth duplicates, entity/chain
  mappings, occupancy, model number, and residue-broadcast pLDDT;
- a profile and wire-format version.

The ModelCIF dictionary is a development-time validation reference and is not a
runtime dependency or embedded payload.

Metadata that is not derivable is governed by feature groups.  The provisional
presets are:

- `archive`: retain every non-reconstructable CIF value, giving semantic CIF
  round-trip losslessness (category/column names, row order, retained metadata
  text, and `.` versus `?`; not source whitespace/quoting or the equivalent
  decimal spelling of recipe-generated `_atom_site` values);
- `arena`: retain identifiers, sequences/chains, local and global confidence,
  and cross-references; drop provenance prose, citations, software, protocol,
  and secondary-structure annotations only when recorded in the manifest;
- `minimal`: retain sequence, chain boundaries, exact coordinates, and local
  confidence only.

`--keep` and `--drop` overrides name feature groups, not raw implementation
fields. Every file carries the effective omission policy. Unknown categories
are preserved opaquely by archive, and are dropped by arena/minimal only under
the explicit `unknown-metadata` manifest bit. Unknown `_atom_site` columns are
rejected because that category is always reconstructed rather than stored.

The 34-category NVIDIA profile currently maps as follows.  A category can have
a reconstructable structural projection plus retained optional fields; for
example, `_entity` IDs are reconstructed while its descriptions belong to
`identifiers`.

| Feature group | NVIDIA categories | `archive` | `arena` | `minimal` |
| --- | --- | --- | --- | --- |
| structural recipe | `_chem_comp`, `_struct_asym`, `_atom_type`, `_entity_poly_seq`, `_atom_site`, `_pdbx_poly_seq_scheme` | keep source + exact recipe | keep source + exact recipe | core recipe; auxiliary metadata explicitly dropped |
| identifiers | `_entry`, `_entity`, `_entity_poly`, `_ma_data`, `_ma_model_list` | keep | keep | drop optional fields |
| cross references | `_struct_ref`, `_struct_ref_seq`, `_database_2`, `_ma_target_ref_db_details`, `_ma_target_entity`, `_ma_target_entity_instance` | keep | keep | drop |
| confidence | `_ma_qa_metric`, `_ma_qa_metric_global`, `_ma_qa_metric_local` | keep | keep | local pLDDT only |
| provenance | `_audit_conform`, `_pdbx_data_usage`, `_pdbx_database_status`, `_pdbx_audit_revision_history`, `_pdbx_audit_revision_details`, `_audit_author` | keep | drop | drop |
| citations | `_citation`, `_citation_author` | keep | drop | drop |
| software/protocol | `_software`, `_ma_software_group`, `_ma_software_parameter`, `_ma_protocol_step` | keep | drop | drop |
| secondary structure | `_struct_conf_type`, `_struct_conf` | keep | drop | drop |

This table is exhaustive for the measured corpus signature.  Categories outside
it are unknown input, not an implied drop.  Before encoder work, the mapping is
implemented as a versioned table and tested for exhaustive classification.

The alpha.2 standalone implementation uses conservative category-level
projection. A retained category is stored in full, including unrecognized
columns; a dropped category is covered by its feature bit. This can retain more
than a future tag-level codec, but cannot silently discard individual fields.
`_ma_qa_metric` and `_ma_qa_metric_local` are retained together when optional
confidence is kept. When it is dropped, exactly one validated local pLDDT is
regenerated as core data.
Identifier and auxiliary-structure overrides likewise regenerate the mandatory
entity declarations, sequences, and chain mapping; only non-core fields remain
omitted. The corresponding CLI feature names are `identifiers`,
`cross-references`, `optional-confidence`, `provenance`, `citations`,
`software-protocol`, `secondary-structure`, `unknown-metadata`, and
`structural-metadata`. The earlier `global-confidence` spelling remains an
accepted alpha alias, but bit 2 covers all optional confidence, including
non-core local metrics.

## Containers

The implementation provides self-contained `.zaf` files with magic `ZAF\x01`,
exact coordinate and pLDDT streams, an explicit omission manifest, optional
embedded metadata, and a CRC-32 checksum. Dataset-level shared templates and
indexes are a separate future collection container and are never required to
decode a standalone file.

## Development gates

1. Run the read-only predicate analyzer over independent heterodimer and
   homodimer corpora and publish rejection reasons.
2. Benchmark coordinate candidates against current BinaryCIF integer Delta and
   outer zstd using identical inputs.
3. Add encode/decode and exact integer/semantic round-trip tests before treating
   the draft layout as a wire specification.
4. Validate a held-out corpus independently; do not use successful decoding by
   the encoder itself as the only oracle.
