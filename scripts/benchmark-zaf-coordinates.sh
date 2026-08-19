#!/bin/sh
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "usage: $0 <input.cif[.zst]> [output-directory]" >&2
    exit 2
fi

input=$1
output=${2:-results/zaf-coordinate-benchmark}
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
mkdir -p "$output"
input=$(CDPATH= cd -- "$(dirname -- "$input")" && pwd)/$(basename -- "$input")
output=$(CDPATH= cd -- "$output" && pwd)

cd "$root"
zig build -Doptimize=ReleaseFast
binary=zig-out/bin/zbcif

for predictor in raw axis_delta axis_delta2; do
    "$binary" zaf-coordinate-stream "$predictor" "$input" "$output/$predictor.bin"
    "$root/scripts/verify-zaf-coordinate-stream.py" "$predictor" "$input" "$output/$predictor.bin" >&2
    zstd -q -19 -f "$output/$predictor.bin" -o "$output/$predictor.bin.zst"
done

"$binary" convert "$input" "$output/full.bcif"
zstd -q -19 -f "$output/full.bcif" -o "$output/full.bcif.zst"

if [ "${input%.zst}" != "$input" ]; then
    source_zstd_bytes=$(wc -c < "$input" | tr -d ' ')
else
    zstd -q -19 -f "$input" -o "$output/source.cif.zst"
    source_zstd_bytes=$(wc -c < "$output/source.cif.zst" | tr -d ' ')
fi

printf 'artifact\tbytes\n'
for artifact in raw.bin raw.bin.zst axis_delta.bin axis_delta.bin.zst axis_delta2.bin axis_delta2.bin.zst full.bcif full.bcif.zst; do
    bytes=$(wc -c < "$output/$artifact" | tr -d ' ')
    printf '%s\t%s\n' "$artifact" "$bytes"
done
printf 'source.cif.zst\t%s\n' "$source_zstd_bytes"
