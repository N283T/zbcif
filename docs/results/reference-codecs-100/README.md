# Reference-codec 100 + 100 result artifact

This directory preserves the machine-readable evidence summarized in
[`../../reference-codec-comparison.md`](../../reference-codec-comparison.md).

- Zbcif commit: `19f22097dbb145c0ccb1d5133fe7f0630419a5a6`
- Zbcif worktree at run time: clean
- Deterministic seed: `0x5A46`
- Population: 100 NVIDIA AF2 homodimers + 100 NVIDIA AF2 heterodimers
- PAE JSON: ignored

`manifest.json` records all benchmark/support script hashes, codec binary
hashes, pinned external source revisions, population hashes, and the run-time
dirty flags. The PDC source reports dirty only because the locally built `pdc`
and `pdd` binaries were untracked in that checkout; their exact executable
hashes are also recorded in the manifest.

`records.jsonl.zst` is the zstd-19-compressed form of the manifest's
`records.jsonl`. Recover it with:

```sh
zstd -d records.jsonl.zst -o records.jsonl
```

Artifact SHA-256 values:

| file | SHA-256 |
| --- | --- |
| `manifest.json` | `5e5815909de46b94722b61a349cb0a172944e833f20dbef52b9058e6198ef468` |
| `records.jsonl.zst` | `d5a37f5fcf2d233d443f6e4bd6f22e9d1bf64c54f58ea7bc02e41aa31d08b779` |
| `report.md` | `6c16d035bf93c40cbfde0b30c9c56e0be7851ad6c86da3d6516e26eea0127752` |
| `summary.json` | `c55c7c4740f696ef28fc54ca1140416bc24e5a2660cf95281e2fc31b9d4e30b4` |

