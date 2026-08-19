# Initial design

`zbcif` treats losslessness as preservation of the CIF data model: block,
category and column names, row order, value semantics, and the distinct `.` and
`?` missing-value states. The in-memory mmCIF reader retains value text exactly.
The BinaryCIF writer may represent integers and plain decimals numerically when
it can do so exactly, so it does not preserve comments, whitespace, quoting, or
the lexical spelling of an equivalent value (for example, `1.0` versus `1.00`).

## Layering

1. `Document` is an owned, schema-independent in-memory representation.
2. Format modules translate mmCIF or BinaryCIF to and from `Document`.
3. Validation and inspection operate on `Document`, not parser internals.
4. The CLI is a thin client of the public library API.

The current implementation supports both directions through a complete
in-memory document. Streaming and column-oriented storage remain possible later
optimizations after representative heterodimer files have been measured.

## Initial compatibility policy

- Accept ordinary data blocks, key/value items, loops, comments, quoted values,
  and semicolon-delimited multiline text.
- Reject malformed tables, mixed-category loops, duplicate columns, save
  frames, and global blocks explicitly rather than interpreting them loosely.
- Keep all categories. No atom-site filtering or schema-specific coercion is
  performed.
- Use conservative type inference: strict ASCII integers and exact fixed-point
  decimal columns are numeric, while all other values use `StringArray`.
  `Delta`, `RunLength`, and `IntegerPacking` candidates are selected by encoded
  size and verified against Mol*.
