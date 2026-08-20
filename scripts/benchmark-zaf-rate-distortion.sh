#!/bin/sh
set -eu

if [ "$#" -lt 2 ] || [ "$#" -gt 4 ]; then
    echo "usage: $0 <homodimer-cif.zst-directory> <heterodimer-cif.zst-directory> [output-directory] [sample-size]" >&2
    exit 2
fi

homodimer=$1
heterodimer=$2
sample_size=${4:-1000}
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output=${3:-"$root/results/zaf-rate-distortion"}

if [ ! -d "$homodimer" ] || [ ! -d "$heterodimer" ]; then
    echo "both corpus arguments must be directories" >&2
    exit 2
fi
homodimer=$(CDPATH= cd -- "$homodimer" && pwd)
heterodimer=$(CDPATH= cd -- "$heterodimer" && pwd)
mkdir -p "$output"
output=$(CDPATH= cd -- "$output" && pwd)

cd "$root"
zig build -Doptimize=ReleaseFast
exec uv run scripts/benchmark-zaf-rate-distortion.py \
    "$homodimer" "$heterodimer" \
    --zbcif "$root/zig-out/bin/zbcif" \
    --output-directory "$output" \
    --sample-size "$sample_size" --seed 0x5A46 \
    --steps 0.01 0.02 0.05 0.1 --zstd-level 19
