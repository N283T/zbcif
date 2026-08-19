# Experimental ZAF v1 minimal format

This document describes the byte layout implemented by the development branch.
It is an experimental format, not a stable compatibility promise.  The first
public prerelease tag will freeze this layout for that prerelease only.

All multibyte fixed-width integers are little-endian.  `varuint` is unsigned
LEB128.  Text is UTF-8 prefixed by a `varuint` byte length.  Array and section
sizes are checked before allocation or access.

## File layout

| Field | Encoding | Current value |
| --- | --- | --- |
| magic/version | 4 bytes | `ZAF\x01` |
| profile | `u8` | `1` = AF2 standard-AA |
| preset | `u8` | `2` = minimal |
| coordinate predictor | `u8` | `1` = axis delta |
| coordinate decimal places | `u8` | file-adaptive |
| pLDDT decimal places | `u8` | file-adaptive |
| omission manifest | `u16` | `0x007f` for minimal |
| data-block name | length + bytes | source block name |
| chain count | `varuint` | at least one |
| chains | repeated record | described below |
| coordinate stream length | `varuint` | bytes |
| coordinate stream | bytes | ZigZag/LEB128 residuals |
| checksum | `u32` | CRC-32/ISO-HDLC over every preceding byte |

Each chain record contains:

1. chain ID string;
2. entity ID string;
3. residue count as `varuint`;
4. one byte per residue selecting one of the built-in 20 amino acids;
5. one `varuint` scaled pLDDT value per residue.

Atom count, names, elements, residue/component identity, and atom ordering are
derived from the sequence and built-in AlphaFold heavy-atom topology.  The file
does not store a ModelCIF dictionary.

Coordinates are interleaved by atom as x/y/z.  The first value of each axis is
stored directly.  Following values store `current - previous` on that axis.
Every signed integer uses ZigZag followed by unsigned LEB128.  Decoding uses
checked integer arithmetic and must consume the coordinate section exactly.

## Minimal omission manifest

The seven set bits explicitly report omission of:

| Bit | Omitted feature |
| ---: | --- |
| 0 | optional identifier metadata |
| 1 | cross-references |
| 2 | global confidence metrics |
| 3 | provenance/audit data |
| 4 | citations |
| 5 | software and protocol data |
| 6 | secondary-structure annotations |

Sequence, chain/entity mapping, exact decimal coordinates, and residue-local
pLDDT are retained.  Encoding requires the literal CLI option
`--preset minimal`; there is deliberately no lossy default.

## Decoder checks

The decoder rejects bad magic/version/profile/preset/predictor, checksum
failure, truncated or trailing data, oversized counts, invalid residue codes,
invalid confidence ranges, duplicate chain IDs, conflicting sequences for a
shared entity ID, coordinate arithmetic overflow, and coordinate count
mismatch.

The reconstructed minimal mmCIF uses the original atom identity and author/
label mappings required by the profile.  Decimal values are formatted at the
file scale.  Thus an input spelling such as `1.2` may become `1.200`, while its
decimal numeric value remains exactly equal.
