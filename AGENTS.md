# zbcif — BinaryCIF I/O and AF2 ZAF / ZAF-Q / ZAFC archive codecs in Zig

## Checks

```bash
zig fmt --check src/ build.zig
zig build test --summary all
zig build -Doptimize=ReleaseFast
scripts/compare-reference.sh test-data/minimal.cif   # Mol* BinaryCIF cross-check
```

## Reference & data

- BinaryCIF oracle: Mol* (`scripts/compare-reference.sh`); prior-art notes in `docs/prior-art.md`.
- Archive/codec benchmarks: Foldcomp, PDC, PIC, ProteStAr (`docs/reference-codec-comparison.md`).
- Structure data: `$HOME/pdb` (AFDB under `$HOME/pdb/afdb`), read-only.

## Invariants

- BinaryCIF 0.3.x codec (`document`, `encode`, `decode`) comes from `zbiokit-commons`'s `bcif` module; `zbcif` owns mmCIF text I/O, ZAF, ZAF-Q, ZAFC collections, and the CLI.
- `.zaf` is strictly exact (lossless scaled-integer coordinates and explicit omission manifest).
- Lossy coordinate quantization lives exclusively in `.zafq` (`zafq-encode`), has no default step, and requires the literal `--accept-coordinate-loss` flag.
- Archive transfer pipelines stream `.cif.zst` directly to `.zafc` shards (no intermediate `.zaf` explosion); committed shards carry a SHA-256 receipt verified via `zaf-collect verify --full`.

## Do not

- Introduce silent coordinate loss into `.zaf` or add a default quantization step to `zafq-encode`.
- Commit `zig-pkg/` or modify `$HOME/pdb`.
