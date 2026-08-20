# ZAF collection v1 design

Status: implementation specification for an experimental alpha container. The
standalone ZAF v1 format remains specified separately in
[`zaf-format.md`](zaf-format.md).

## Purpose and guarantees

A ZAF collection (`.zafc`) stores many standalone `.zaf` files as independently
addressable logical records. It removes exact, repeated metadata categories by
storing them once as shared templates. It is not a replacement for the
standalone format: extracting any record produces a normal self-contained
`.zaf` that requires no collection or dataset dictionary to decode.

Collection packing must not make a new keep/drop decision. For every record it
preserves:

- the standalone profile, wire preset, custom base preset, and effective
  omission manifest;
- chain, sequence, local-pLDDT, and exact scaled-integer coordinate data;
- metadata category and column order, row order and multiplicity, present-value
  text, and distinct `.`/`?` masks already retained by the standalone record.

Templates are collection-local data selected from those records. They are not
built into the AF2 runtime profile and do not introduce a ModelCIF dictionary
dependency.

The extracted file is semantically equivalent to the input standalone file,
but need not be byte-identical. The collection copies the standalone core bytes
through the coordinate stream, while metadata BinaryCIF framing and the final
standalone CRC may be regenerated. Shared categories are exact whole-category
matches. V1 does not use column, row, or value patches; a non-matching category
is stored whole as an inline exception.

Like standalone ZAF, CRCs detect accidental corruption and are not an
authenticity mechanism.

## Encoding conventions

Fixed-width integers are little-endian. `varuint` and strings use the canonical
unsigned-LEB128 and length-prefixed UTF-8 encodings defined by standalone ZAF.
All sizes and offsets use checked arithmetic.

### Prologue

The v1 prologue is exactly 24 bytes:

| Offset | Field | Encoding | Value |
| ---: | --- | --- | --- |
| 0 | magic | 8 bytes | `ZAF-COL\0` |
| 8 | container major | `u16` | `1` |
| 10 | container minor | `u16` | `0` |
| 12 | flags | `u32` | `0` |
| 16 | header size | `u32` | `24` |
| 20 | header CRC | `u32` | CRC-32/ISO-HDLC over bytes 0--19 |

The prologue is followed by template frames, record frames, one index frame,
and a fixed footer. Writers emit templates and records in their canonical order
and never backpatch the prologue.

### Frame

Every frame consists of a 32-byte header, the stored payload, and a four-byte
payload CRC:

| Offset | Field | Encoding | V1 value |
| ---: | --- | --- | --- |
| 0 | frame type | `u8` | template `1`, record `2`, index `3` |
| 1 | codec | `u8` | raw `0` |
| 2 | flags | `u16` | `0` |
| 4 | header size | `u32` | `32` |
| 8 | stored payload size | `u64` | bytes on disk |
| 16 | logical payload size | `u64` | equal to stored size for raw |
| 24 | reserved | `u32` | `0` |
| 28 | header CRC | `u32` | CRC-32 over bytes 0--27 |

The payload CRC immediately after the payload is CRC-32/ISO-HDLC over the
stored payload. A frame's indexed size includes header, payload, and payload
CRC. V1 readers reject nonzero flags, a nonzero codec, a header size other than
32, or unequal stored and logical sizes.

### Footer

The index frame ends immediately before the 48-byte footer:

| Offset | Field | Encoding | Value |
| ---: | --- | --- | --- |
| 0 | magic | 8 bytes | `ZAF-END\0` |
| 8 | container major | `u16` | `1` |
| 10 | container minor | `u16` | `0` |
| 12 | flags | `u32` | `0` |
| 16 | exact file size | `u64` | includes footer |
| 24 | index frame offset | `u64` | absolute |
| 32 | index frame size | `u64` | header through payload CRC |
| 40 | index payload CRC | `u32` | must match the frame CRC |
| 44 | footer CRC | `u32` | CRC-32 over bytes 0--43 |

Readers start at EOF, validate the footer and index, and then seek only to a
requested record and its templates. Trailing bytes, a file-size mismatch, or an
index frame that does not end immediately before the footer are errors. There
is deliberately no whole-file CRC: it would require reading unrelated records
for random access.

## Template frame payload

A template contains exactly one canonical metadata category:

| Field | Encoding |
| --- | --- |
| template schema | `u16`, value `1` |
| flags | `u16`, value `0` |
| template ID | `u32`, range `1..template_count` |
| category BinaryCIF size | `varuint` |
| category BinaryCIF | bytes |

The BinaryCIF uses the existing all-string encoder and contains exactly one
block named `template` and one non-`atom_site` category. Thus it preserves
present-value text instead of inferring numeric column types. The index stores
SHA-256 of these canonical BinaryCIF bytes in addition to the frame CRC.

Template IDs are assigned by sorting the full canonical BinaryCIF bytes
lexicographically. The SHA-256 is an indexed integrity and lookup aid, not the
sort key. A reader verifies both the indexed hash and the actual bytes. Hash
equality alone is never used as proof that two categories match.

The automatic packer tracks a bounded set of repeated-category candidates,
promotes only exact canonical byte matches used at least twice, and requires a
positive estimated size saving after template-frame and reference overhead.
Candidate discovery is deterministic and bounded to 4,096 canonical variants
and 256 MiB of candidate bytes overall. Once either cap is reached, new
variants remain inline. Categories not selected as templates remain
inline. As a final global guard, automatic packing also constructs the
no-template baseline and emits it instead if templates do not reduce the final
collection bytes. This affects size only, never semantics.

## Record frame payload

The v1 record payload is:

| Field | Encoding |
| --- | --- |
| record schema | `u16`, value `1` |
| flags | `u16`, bit 0 means gzip-compressed inline BinaryCIF |
| record ID | string |
| ZAF core-prefix size | `varuint` |
| ZAF core prefix | bytes |
| base preset | `u8` |
| atom-site insertion index | `varuint` |
| metadata category count | `varuint` |
| category plan | repeated entries |
| inline BinaryCIF logical size | `varuint` |
| inline BinaryCIF stored size | `varuint` |
| inline BinaryCIF | raw or gzip bytes |

The core prefix begins with standalone magic `ZAF\x01` and ends immediately
after the coordinate stream. It includes the profile, wire preset, predictor,
scales, omission manifest, block name, chains, coordinates, and their section
lengths exactly as encoded in the source file. The record ID is the standalone
block name in v1. IDs must be unique and are compared bytewise.

The record always stores a base preset and atom-site insertion index so record
parsing is uniform. For a non-custom wire preset the base must equal the wire
preset. For minimal the insertion index, category count, and inline size must
all be zero. These record fields are not appended when reconstructing a
standalone minimal file. For archive, arena, and custom records, they describe
the replacement for the standalone metadata section; only a custom base byte
is emitted into the reconstructed standalone file.

Each category-plan entry is:

| Field | Encoding | Meaning |
| --- | --- | --- |
| source | `u8` | shared template `0`, inline category `1` |
| reference | `varuint` | template ID or zero-based inline category index |

Plan order is the original metadata category order. The atom-site insertion
index has the same meaning as in standalone ZAF and is relative to that plan.
The inline BinaryCIF, when nonempty, has one block named `inline` and
contains only non-template categories in their relative source order. Every
inline category must be referenced exactly once. A zero inline size is allowed
only for a minimal record. Metadata-bearing records always carry a valid
one-block inline BinaryCIF, including when that block has zero categories.

The packer gzip-compresses the inline BinaryCIF with the built-in best setting
and sets flag bit 0 only when the stored result is smaller. Otherwise it stores
the raw BinaryCIF with equal logical and stored sizes. The decoder enforces the
logical-size limit before decompression and requires the exact declared output
length. This compression is entry-local and therefore does not prevent random
record extraction; frame codec remains raw `0` in container v1.

Extraction resolves the plan, rejects missing references and duplicate
case-insensitive category names, and runs the existing standalone metadata and
core-consistency validators. It then encodes one all-string metadata BinaryCIF,
appends its length and bytes to the standalone prefix fields, and writes a new
standalone CRC. Alpha.1 minimal prefixes retain their wire `0x007f` manifest;
the index and current decoder report the normalized effective `0x01ff` policy.

## Index frame payload

The index payload is independently versioned:

| Field | Encoding |
| --- | --- |
| index schema | `u16`, value `1` |
| flags | `u16`, value `0` |
| template count | `u32` |
| record count | `u64` |
| template directory | `template_count` fixed entries |
| record-entry offsets | `(record_count + 1)` `u64` values |
| record-entry blob | bytes |

Each 56-byte template-directory entry is:

| Field | Encoding |
| --- | --- |
| template ID | `u32` |
| frame offset | `u64` |
| frame size | `u64` |
| payload CRC | `u32` |
| canonical category SHA-256 | 32 bytes |

Record-entry offsets are relative to the start of the entry blob. They are
monotonic, start at zero, and the final offset equals the blob size. This lets a
reader binary-search variable-length IDs without decoding all entries.

Record entries are sorted by bytewise record ID and contain:

| Field | Encoding |
| --- | --- |
| record ID | string |
| frame offset | `u64` |
| frame size | `u64` |
| payload CRC | `u32` |
| standalone packed profile/shape byte | `u8` |
| standalone wire preset | `u8` |
| effective omissions | `u16` |
| chain count | `u32` |
| residue count | `u64` |
| atom count | `u64` |

The ID inside the record frame must match its index entry. Template IDs and
template frames are emitted in template-ID order; record frames are emitted in
record-ID order. Given identical logical inputs and pack options, input argument
order does not affect the output bytes.

All indexed template and record frames must lie after the prologue and before
the index, must not overlap, and must be referenced exactly once by the index.

## Random access and validation modes

Opening a collection validates the prologue, footer, index frame CRC, index
schema, sorted unique IDs, offsets, sizes, and limits. It does not imply that
all record payloads were read.

The reusable library offers both an in-memory view and a seekable `FileView`.
The CLI uses `FileView`: opening performs three positional reads (prologue,
footer, and index frame), and extraction reads only the target record frame and
the templates referenced by its plan. The file handle remains owned by the
caller.

Extracting one record reads and verifies only its record frame and referenced
template frames, then validates the reconstructed logical standalone record.
Corruption in an unrelated record need not prevent this operation.

A full verification scans every indexed frame, validates all CRCs, hashes,
plans, reconstructed metadata documents, and standalone core/profile rules,
and rejects unindexed, overlapping, duplicate, or trailing content.

## Resource limits

The alpha library and CLI currently enforce these defaults:

| Resource | Default maximum |
| --- | ---: |
| prologue/header bytes | 1 MiB |
| UTF-8 record ID | 4,096 bytes |
| records | 1,000,000 |
| templates | 65,535 |
| metadata categories per record | 65,535 |
| stored or logical index payload | 512 MiB |
| logical template payload | 64 MiB |
| aggregate logical template payload | 1 GiB |
| ZAF core prefix | 1 GiB |
| complete logical record-frame payload | 2 GiB |
| inline metadata BinaryCIF | 512 MiB |
| pack-time template candidates | 4,096 |
| aggregate pack-time candidate bytes | 256 MiB |
| aggregate pack-time record-ID bytes | 256 MiB |
| aggregate CLI standalone input bytes | 1 GiB |

The existing standalone limits of 4,096 chains, 1,000,000 residues, and
20,000,000 atoms also apply to every record. A decoder checks counts, logical
sizes, `(count + 1) * element_size`, offsets, additions, and platform-size casts
before allocation. It checks frame bounds and non-overlap before following an
offset. Embedded BinaryCIF retains its MessagePack nesting, item, value,
encoding-depth, dimension, and transform-output limits.

## CLI semantics for the first release

The initial commands operate only on existing standalone ZAF inputs:

```text
zbcif zaf-collect pack [--templates auto|none] [--input-list FILE] OUT.zafc INPUT.zaf...
zbcif zaf-collect list [--long] FILE.zafc
zbcif zaf-collect extract FILE.zafc RECORD_ID OUT.zaf
zbcif zaf-collect unpack FILE.zafc OUT_DIR
zbcif zaf-collect verify [--full] FILE.zafc
```

`pack` accepts standalone `.zaf` and `.zaf.zst`, fully validates every input,
rejects duplicate block-name IDs, discovers bounded template candidates, and
writes templates and records in canonical order. The alpha CLI currently holds
one batch's inputs and output in memory and enforces a 1 GiB aggregate input
cap; larger datasets should use independently transferable batch/shard
collections. The footer-indexed wire itself does not require this limitation.
`--templates auto` is the default; `none` is the correctness and size
baseline. The collection layer has no preset, `--keep`, or `--drop` option.
Direct CIF-to-collection conversion must first use `zaf-encode` in this release.

`list` uses only the index and clearly labels counts and omission masks as
indexed metadata. `extract` writes a self-contained standalone `.zaf`.
`verify` without `--full` verifies only the container envelope and index;
`--full` verifies every logical record. Command output must not describe the
default mode as full data verification.

File outputs use a sibling temporary file, flush, sync, and atomic rename.
`pack` and `extract` refuse an existing destination. In-place append and update
are not supported; a changed collection is rebuilt. `unpack` requires a
nonexistent destination and removes its newly created tree after a failure.
The standalone ZAF block-name predicate permits only path-safe alphanumeric,
underscore, hyphen, and period bytes, and `unpack` appends `.zaf` itself.

The wire layout itself is append-only and requires no seek or header backpatch,
but the alpha CLI requires a file destination. A future stdout writer may emit
the same layout; an interrupted stream has no valid footer and is rejected.

Externally compressed `.zafc.zst` is not accepted because it destroys indexed
random access. Entry-local inline metadata gzip is part of record schema v1;
general frame codecs, trained dictionaries, and per-frame zstd remain future
container extensions.

## Validation matrix

The alpha validation program tracks the following matrix. The current release
covers mixed preset/legacy round trips, deterministic output, duplicate IDs,
indexed positional reads, unrelated-record corruption, strict frame/index/
footer checks, forged omission/count metadata, template corruption, resource
caps, and both 1,000-record corpora. The remaining exhaustive fault-injection
and every-boundary cases below are hardening gates before a stable compatibility
promise, not claims that every permutation is already tested:

1. mixed minimal, arena, archive, and custom records, including alpha.1
   minimal; extracted preset/manifest/core values must match and archive output
   must pass the independent CIF semantic comparator;
2. exact shared categories, interleaved template/inline category plans,
   category absence, multiple repeated families, inline exceptions, and a
   forced hash-collision path that still compares full bytes;
3. byte-identical deterministic output under permuted input order and rejection
   of duplicate record IDs;
4. counting-reader proof that random extraction reads only the index, target
   record, and referenced templates; unrelated record corruption is tolerated
   by extraction and found by full verification;
5. bit flips in every prologue, frame, index, and footer region, truncation at
   every boundary, trailing bytes, and CRC mismatches;
6. overflowing, out-of-range, overlapping, duplicated, and nonmonotonic
   offsets; invalid plans, missing templates, duplicate categories, unused or
   repeated inline references, and omission-manifest contradictions;
7. every resource limit immediately below, at, and above its boundary,
   canonical and overlong varints, and claimed logical-size bombs;
8. short writes and injected pack/extract failures proving footer rejection,
   temporary cleanup, and preservation of an existing destination;
9. all 1,000 heterodimer records and the deterministic homodimer sample, with
   collection size, pack time, full-verify time, and random-extract latency
   reported against standalone raw and independently zstd-compressed totals.

## Deferred features

The following are explicitly outside the first collection release:

- direct mmCIF/BCIF input and collection-level preset decisions;
- column-, row-, or cell-level template patches;
- in-place append, deletion, compaction, or mutable indexes;
- per-frame zstd or other codecs;
- paged/B-tree indexes and remote HTTP range APIs;
- signatures, authenticated hashes, encryption, or content-addressed trust;
- nonseekable CLI output and incremental collection consumption before the
  footer arrives.

Future prologue extensions may use length-framed TLVs, and future frames may
increase `header size` or introduce codecs. A reader must reject an unknown
major version or unknown required feature. A later minor version may be read
only when all required flags, frame schemas, and codecs are understood;
length-framed optional data may be skipped. The standalone ZAF version/profile,
record schema, template schema, index schema, and container version remain
independently versioned.
