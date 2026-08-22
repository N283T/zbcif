# Archive ZAFC transfer workflow

`scripts/archive-zafc-tree.py` creates resumable, transfer-ready collections
from a flat directory of `.cif.zst` structures. Every record uses exact ZAF
coordinates and the `archive` metadata preset. No reference codec is involved.

The pipeline sorts the input names bytewise, saves an immutable inventory, and
processes bounded shards sequentially. Within a shard, `zbcif
zaf-archive-shard` parses and archive-encodes files concurrently in one
process, then packs their in-memory ZAF records directly into one ZAFC. It does
not materialize a standalone ZAF file for every input.

```sh
zig build -Doptimize=ReleaseFast
scripts/archive-zafc-tree.py \
  --jobs 12 \
  --shard-jobs 4 \
  --shard-size 1000 \
  INPUT_DIRECTORY \
  TRANSFER_DIRECTORY
```

The transfer directory contains:

- `inventory.txt` and `inventory.json`: deterministic input plan and source
  stat fingerprint;
- `shards/shard-NNNNNN.zafc`: independently transferable collections;
- `receipts/shard-NNNNNN.json`: byte size, SHA-256, input range, and full
  verification claim;
- `manifest.json`: aggregate completion state and all receipts;
- `plans/` and `logs/`: per-shard input lists and command evidence.

Each collection is written through a sibling temporary file and atomic rename.
After persistence, the orchestrator opens it again, runs `zaf-collect verify
--full`, checks its record count, hashes it, writes its receipt atomically, and
only then marks the shard complete in `manifest.json`. A rerun skips a shard
only when the collection and receipt still match. An orphan collection without
a receipt is rejected for manual inspection rather than silently adopted or
overwritten. The output directory is protected by an advisory single-writer
lock, and the source stat fingerprint is checked both before and after a full
run so a completed manifest cannot silently combine changing source files.

The default 1,000 records per shard stays comfortably below the current 1 GiB
collection-pack input ceiling for the measured NVIDIA heterodimer corpus and
bounds retry cost. `--max-shards N` is useful for a pilot. `--plan-only` writes
and reports the inventory without encoding. `--reverify-existing` repeats full
semantic verification and refreshes receipts for already committed shards.
`--shard-jobs N` runs independent shard encode/pack/verify transactions in
parallel; `--jobs` is the total file-worker budget divided among those shard
transactions. Four concurrent shards used the same deterministic bytes while
reducing a measured 400-record run from 26.47 to 7.44 seconds.

After copying the complete transfer directory to another machine, verify both
the physical transfer and every reconstructed standalone record:

```sh
zig build -Doptimize=ReleaseFast
scripts/verify-zafc-transfer.py --jobs 8 TRANSFER_DIRECTORY
```

This checks every shard SHA-256 and runs persisted `zaf-collect verify --full`.
It also verifies the transferred input inventory, canonical shard/receipt set,
per-shard source range, and actual ZAFC record count.
`--jobs N` verifies independent shards concurrently (the default is up to 8).
If only a quick transport checksum pass is wanted first, use
`--checksums-only`; this is not a replacement for the full verification pass.
