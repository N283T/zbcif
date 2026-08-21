#!/bin/sh
set -eu

if [ "$#" -lt 2 ] || [ "$#" -gt 4 ]; then
    echo "usage: $0 HOMODIMER_DIR HETERODIMER_DIR [OUTPUT_DIR [WORKSPACE_DIR]]" >&2
    exit 2
fi

output=${3:-results/reference-collections}
workspace=${4:-${TMPDIR:-/tmp}/zaf-reference-collections-work}
sample_size=${SAMPLE_SIZE:-100}
zbcif=${ZBCIF_BIN:-zig-out/bin/zbcif}

set -- uv run scripts/benchmark-reference-collections.py \
    "$1" "$2" \
    --zbcif "$zbcif" \
    --sample-size "$sample_size" \
    --output-directory "$output" \
    --workspace-directory "$workspace"

if [ -n "${FOLDCOMP_BIN:-}" ]; then
    set -- "$@" --foldcomp "$FOLDCOMP_BIN"
fi
if [ -n "${PDC_BIN:-}" ]; then
    set -- "$@" --pdc "$PDC_BIN"
fi
if [ -n "${PDD_BIN:-}" ]; then
    set -- "$@" --pdd "$PDD_BIN"
fi
if [ -n "${PROTESTAR_BIN:-}" ]; then
    set -- "$@" --protestar "$PROTESTAR_BIN"
fi

exec "$@"
