#!/bin/sh
set -eu

if [ "$#" -lt 2 ] || [ "$#" -gt 4 ]; then
    echo "usage: $0 <homodimer-cif.zst-directory> <heterodimer-cif.zst-directory> [output-json] [sample-size]" >&2
    exit 2
fi

homodimer=$1
heterodimer=$2
output=${3:-results/zaf-dimer-predictors/aggregate.json}
sample_size=${4:-1000}
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

if [ ! -d "$homodimer" ] || [ ! -d "$heterodimer" ]; then
    echo "both corpus arguments must be directories" >&2
    exit 2
fi
homodimer=$(CDPATH= cd -- "$homodimer" && pwd)
heterodimer=$(CDPATH= cd -- "$heterodimer" && pwd)

mkdir -p "$(dirname -- "$output")"
output=$(CDPATH= cd -- "$(dirname -- "$output")" && pwd)/$(basename -- "$output")

cd "$root"
zig build -Doptimize=ReleaseFast
exec uv run scripts/benchmark-zaf-dimer-predictors.py \
    "$homodimer" "$heterodimer" \
    --sample-size "$sample_size" --seed 0x5A46 --output "$output" \
    --zbcif "$root/zig-out/bin/zbcif"
