# Reference-codec 100 + 100 result artifact

This directory preserves the machine-readable evidence summarized in
[`../../reference-codec-comparison.md`](../../reference-codec-comparison.md).

- Zbcif commit: `20e2c2c27539f6d0c021a6e76cd2385e003f6404`
- Zbcif worktree at run time: clean
- Deterministic seed: `0x5A46`
- Population: 100 NVIDIA AF2 homodimers + 100 NVIDIA AF2 heterodimers
- PAE JSON: ignored

`manifest.json` records all benchmark/support script hashes, codec binary
hashes, pinned external source revisions, population hashes, and the run-time
dirty flags. The PDC source reports dirty only because the locally built `pdc`
and `pdd` binaries were untracked in that checkout; their exact executable
hashes are also recorded in the manifest.

`archive.json` bridges the manifest's raw `records.jsonl` name to the committed
compressed stream and records its raw/compressed hashes and sizes. It also
records the zstd, uv, Python, NumPy, jsonschema, and Pillow runtime identities
used by the run.

`records.jsonl.zst` is the zstd-19-compressed form of the manifest's
`records.jsonl`. Recover it with:

```sh
zstd -d records.jsonl.zst -o records.jsonl
```

Artifact SHA-256 values:

| file | SHA-256 |
| --- | --- |
| `archive.json` | `2f4ccdc6eb15913bc1e8654ec9ff6652a8dd4fa6aa7572382616b4ce95e4feb2` |
| `manifest.json` | `27fb9231d8c120d9821b5fa0488339020554c0f53a55cfd17d93c7e42c9e08b1` |
| `records.jsonl.zst` | `fa418aecc45f851bfc310aa3b876743e3291d80d9bc64faebad1cd91fa043bc2` |
| `report.md` | `6c16d035bf93c40cbfde0b30c9c56e0be7851ad6c86da3d6516e26eea0127752` |
| `summary.json` | `36eed14588b131dc335b203817a9eb4ca0b4da7681773f59755fd400691c04d6` |
