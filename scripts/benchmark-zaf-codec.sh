#!/bin/sh
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "usage: $0 <input.cif[.zst]> [output-directory]" >&2
    exit 2
fi

input=$1
output=${2:-results/zaf-codec-benchmark}
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
mkdir -p "$output"
input=$(CDPATH= cd -- "$(dirname -- "$input")" && pwd)/$(basename -- "$input")
output=$(CDPATH= cd -- "$output" && pwd)

cd "$root"
zig build -Doptimize=ReleaseFast
binary=zig-out/bin/zbcif

"$binary" zaf-encode --preset minimal "$input" "$output/model.zaf"
"$binary" zaf-decode "$output/model.zaf" "$output/model.decoded.cif"
"$root/scripts/verify-zaf-minimal.py" "$input" "$output/model.decoded.cif" >&2
zstd -q -19 -f "$output/model.zaf" -o "$output/model.zaf.zst"

"$binary" convert "$input" "$output/model.bcif"
zstd -q -19 -f "$output/model.bcif" -o "$output/model.bcif.zst"

if [ "${input%.zst}" != "$input" ]; then
    source_zstd_bytes=$(wc -c < "$input" | tr -d ' ')
else
    zstd -q -19 -f "$input" -o "$output/source.cif.zst"
    source_zstd_bytes=$(wc -c < "$output/source.cif.zst" | tr -d ' ')
fi

printf 'artifact\tbytes\n'
for artifact in model.zaf model.zaf.zst model.bcif model.bcif.zst; do
    bytes=$(wc -c < "$output/$artifact" | tr -d ' ')
    printf '%s\t%s\n' "$artifact" "$bytes"
done
printf 'source.cif.zst\t%s\n' "$source_zstd_bytes"
