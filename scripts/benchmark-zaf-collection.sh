#!/bin/sh
set -eu

# Benchmark contract for the experimental collection CLI:
#
#   zbcif zaf-collect pack OUT.zafc INPUT.zaf...
#   zbcif zaf-collect list COLLECTION.zafc
#   zbcif zaf-collect extract COLLECTION.zafc MEMBER OUT.zaf
#   zbcif zaf-collect verify --full COLLECTION.zafc
#
# The pack command may later gain --input-list.  Until then this script passes
# the discovered inputs as ordinary arguments; the measured 1,000-file corpus
# is comfortably below the macOS argument-size limit.

if [ "$#" -lt 1 ] || [ "$#" -gt 3 ]; then
    echo "usage: $0 <archive-zaf-directory> [output-directory] [extract-samples]" >&2
    echo "       ZAF_PATTERN and ZAF_COLLECTION_SEED may be set in the environment" >&2
    exit 2
fi

input_directory=$1
output=${2:-results/zaf-collection-benchmark}
sample_count=${3:-10}
pattern=${ZAF_PATTERN:-*.archive.zaf}
seed=${ZAF_COLLECTION_SEED:-23046}
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

case $sample_count in
    ''|*[!0-9]*)
        echo "extract-samples must be a non-negative integer" >&2
        exit 2
        ;;
esac

if [ ! -d "$input_directory" ]; then
    echo "input directory does not exist: $input_directory" >&2
    exit 2
fi
command -v zstd >/dev/null 2>&1 || {
    echo "zstd is required for the external compression reference" >&2
    exit 1
}

mkdir -p "$output"
input_directory=$(CDPATH= cd -- "$input_directory" && pwd)
output=$(CDPATH= cd -- "$output" && pwd)
input_list=$output/archive-inputs.txt
sample_list=$output/extract-samples.txt
collection=$output/archive.zafc
collection_zstd=$output/archive.zafc.zst
list_output=$output/collection.list.txt
pack_log=$output/collection.pack.log
verify_log=$output/collection.verify.log
extract_directory=$output/extracted
summary=$output/summary.tsv

# The AF corpus names contain neither newlines nor duplicate basenames.  The
# collection CLI is responsible for rejecting ambiguous member names.
find "$input_directory" -type f -name "$pattern" -print | LC_ALL=C sort > "$input_list"
input_count=$(awk 'END { print NR + 0 }' "$input_list")
if [ "$input_count" -eq 0 ]; then
    echo "no inputs matched $pattern below $input_directory" >&2
    exit 1
fi

archive_bytes=$(awk '
    {
        command = "wc -c < \"" $0 "\""
        command | getline bytes
        close(command)
        total += bytes
    }
    END { printf "%.0f\n", total }
' "$input_list")

cd "$root"
zig build -Doptimize=ReleaseFast
binary=$root/zig-out/bin/zbcif

set -- "$collection"
while IFS= read -r input; do
    set -- "$@" "$input"
done < "$input_list"
"$binary" zaf-collect pack "$@" > "$pack_log" 2>&1

"$binary" zaf-collect list "$collection" > "$list_output"
"$binary" zaf-collect verify --full "$collection" > "$verify_log" 2>&1
zstd -q -19 -f "$collection" -o "$collection_zstd"

collection_bytes=$(wc -c < "$collection" | tr -d ' ')
collection_zstd_bytes=$(wc -c < "$collection_zstd" | tr -d ' ')

# Generate a reproducible pseudo-random held-out subset without requiring GNU
# shuf.  The seed and chosen inputs are retained with the benchmark artifacts.
awk -v seed="$seed" 'BEGIN { srand(seed) } { printf "%.17f\t%s\n", rand(), $0 }' \
    "$input_list" | LC_ALL=C sort -n | head -n "$sample_count" | cut -f 2- > "$sample_list"
mkdir -p "$extract_directory"

verified_extracts=0
while IFS= read -r input; do
    [ -n "$input" ] || continue
    filename=$(basename -- "$input")
    member=${filename%.zaf}
    member=${member%.archive}
    extracted=$extract_directory/$filename
    "$binary" zaf-collect extract "$collection" "$member" "$extracted"
    cmp "$input" "$extracted"
    verified_extracts=$((verified_extracts + 1))
done < "$sample_list"

# list is intentionally kept as a human-readable artifact.  When the CLI
# reports the following stable key/value counters, copy them into summary.tsv;
# older experimental builds simply record "unreported".
read_counter() {
    key=$1
    value=$(awk -v key="$key" '
        $1 == key || $1 == key ":" {
            value = $2
            gsub(/^:|,$/, "", value)
            print value
            exit
        }
    ' "$list_output" "$pack_log")
    if [ -n "$value" ]; then
        printf '%s\n' "$value"
    else
        printf 'unreported\n'
    fi
}

template_count=$(read_counter template_count)
template_refs=$(read_counter template_refs)
inline_categories=$(read_counter inline_categories)

{
    printf 'metric\tvalue\n'
    printf 'archive_zaf_count\t%s\n' "$input_count"
    printf 'archive_zaf_bytes\t%s\n' "$archive_bytes"
    printf 'collection_raw_bytes\t%s\n' "$collection_bytes"
    printf 'collection_zstd19_bytes\t%s\n' "$collection_zstd_bytes"
    printf 'template_count\t%s\n' "$template_count"
    printf 'template_refs\t%s\n' "$template_refs"
    printf 'inline_categories\t%s\n' "$inline_categories"
    printf 'random_extract_requested\t%s\n' "$sample_count"
    printf 'random_extract_verified\t%s\n' "$verified_extracts"
    printf 'random_seed\t%s\n' "$seed"
} > "$summary"

cat "$summary"
