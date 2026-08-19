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

for preset in minimal arena archive; do
    "$binary" zaf-encode --preset "$preset" "$input" "$output/model.$preset.zaf"
    "$binary" zaf-decode "$output/model.$preset.zaf" "$output/model.$preset.decoded.cif"
    "$root/scripts/verify-zaf-minimal.py" "$input" "$output/model.$preset.decoded.cif" >&2
    zstd -q -19 -f "$output/model.$preset.zaf" -o "$output/model.$preset.zaf.zst"
done

if [ "${input%.zst}" != "$input" ]; then
    zstd -q -d -c "$input" > "$output/source.cif"
    archive_source="$output/source.cif"
else
    archive_source="$input"
fi
"$root/scripts/compare_cif.py" "$archive_source" "$output/model.archive.decoded.cif" \
    --label archive --allow-numeric-lexical-in atom_site >&2

"$binary" convert "$input" "$output/model.bcif"
zstd -q -19 -f "$output/model.bcif" -o "$output/model.bcif.zst"

if [ "${input%.zst}" != "$input" ]; then
    source_zstd_bytes=$(wc -c < "$input" | tr -d ' ')
else
    zstd -q -19 -f "$input" -o "$output/source.cif.zst"
    source_zstd_bytes=$(wc -c < "$output/source.cif.zst" | tr -d ' ')
fi

printf 'artifact\tbytes\n'
for artifact in \
    model.minimal.zaf model.minimal.zaf.zst \
    model.arena.zaf model.arena.zaf.zst \
    model.archive.zaf model.archive.zaf.zst \
    model.bcif model.bcif.zst; do
    bytes=$(wc -c < "$output/$artifact" | tr -d ' ')
    printf '%s\t%s\n' "$artifact" "$bytes"
done
printf 'source.cif.zst\t%s\n' "$source_zstd_bytes"
