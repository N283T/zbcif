# Standalone archive ZAF batch

`scripts/archive-zaf-tree.py` preserves the input tree as one independently
usable archive ZAF per source file:

```text
input/a/model.cif.zst -> output/a/model.zaf.zst
```

It does not create a ZAFC collection. Every output can be passed directly to
`zbcif zaf-inspect` or `zbcif zaf-decode` and can be processed by ordinary
recursive file-based batch tools.

Build the optimized executable and encode a tree with zstd level 19:

```sh
zig build -Doptimize=ReleaseFast
scripts/archive-zaf-tree.py \
  --jobs 12 \
  --zstd-level 19 \
  INPUT_DIRECTORY \
  OUTPUT_DIRECTORY
```

`--jobs N` is the number of concurrent end-to-end file workers. The default is
the logical CPU count. An explicit value is deliberately not clamped to the CPU
count, so an I/O-bound run may test overcommit. Each worker runs external zstd
with `-T1`; there is no nested zstd thread pool. More workers can increase RSS
and process/filesystem contention and must be benchmarked rather than assumed
to be faster.

Outputs are first written to unique sibling temporary files, fsynced, and
published with an atomic no-clobber hard link. A rerun validates existing
outputs as complete archive ZAF before skipping them. `--trust-existing` omits
semantic inspection only when the caller explicitly accepts the risk; the
recorded SHA-256 is still checked. Source size/mtime inventory is checked during
encoding and revalidated at completion. The self-contained output directory
also has `_zbcif_archive_zaf_manifest.sqlite3`, which binds each source snapshot
to the expected output path, size, and SHA-256 and must be transferred with the
`.zaf.zst` files. A published output missing a committed receipt after an
interruption is discarded and deterministically regenerated on resume.

After encoding, validate that the output tree has exactly one valid archive
ZAF for every input and no extra `.zaf.zst` files:

```sh
scripts/archive-zaf-tree.py \
  --jobs 12 \
  --verify-only \
  INPUT_DIRECTORY \
  OUTPUT_DIRECTORY
```

For a bounded pilot, use a separate output directory with `--max-files N`.
On a measured 1,000-file NVIDIA heterodimer pilot at zstd level 19, 12 workers
completed in 6.69 seconds; 16 and 24 workers took 6.69 and 6.83 seconds. The
same population was 48,428,470 bytes at level 19 versus 52,704,148 bytes at
level 9. These are workload-specific measurements, not a general worker-count
or compression-level guarantee.
