#!/usr/bin/env bash
# Recursively convert an mmCIF tree to gzip-compressed BinaryCIF.
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ZBCIF="$ROOT/zig-out/bin/zbcif"

usage() {
  cat <<'EOF'
usage: scripts/convert-tree.sh [options] INPUT_DIR OUTPUT_DIR

Options:
  --jobs N       Run up to N conversions in parallel (default: min(CPU count, 4)).
  --force        Replace existing .bcif.gz outputs instead of skipping them.
  -h, --help     Show this help.

The input tree is searched recursively for .cif, .mmcif, .cif.gz, and
.mmcif.gz files. Relative directories are preserved below OUTPUT_DIR.
EOF
}

record_status() {
  status_dir=$1
  status=$2
  input=$3
  record=$(mktemp "$status_dir/$status/item.XXXXXX")
  printf '%s\0' "$input" > "$record"
}

worker() {
  input_root=$1
  output_root=$2
  force=$3
  status_dir=$4
  executable=$5
  input=$6

  relative=${input#"$input_root"/}
  case "$relative" in
    *.mmcif.gz) output_relative=${relative%.mmcif.gz}.bcif.gz ;;
    *.cif.gz)   output_relative=${relative%.cif.gz}.bcif.gz ;;
    *.mmcif)    output_relative=${relative%.mmcif}.bcif.gz ;;
    *.cif)      output_relative=${relative%.cif}.bcif.gz ;;
    *)
      printf 'FAIL (unsupported suffix): %s\n' "$input" >&2
      record_status "$status_dir" failed "$input"
      return 1
      ;;
  esac

  output="$output_root/$output_relative"
  if [ "$force" -eq 0 ] && [ -f "$output" ]; then
    printf 'SKIP %s\n' "$output_relative"
    record_status "$status_dir" skipped "$input"
    return 0
  fi

  output_parent=$(dirname -- "$output")
  if ! mkdir -p -- "$output_parent"; then
    printf 'FAIL (mkdir): %s\n' "$input" >&2
    record_status "$status_dir" failed "$input"
    return 1
  fi

  # Keep the .gz suffix: zbcif selects output compression from the filename.
  temporary="${output%.bcif.gz}.tmp.$$.bcif.gz"
  trap 'rm -f -- "$temporary"' EXIT HUP INT TERM
  if "$executable" convert "$input" "$temporary"; then
    if mv -f -- "$temporary" "$output"; then
      trap - EXIT HUP INT TERM
      printf 'OK   %s\n' "$output_relative"
      record_status "$status_dir" converted "$input"
      return 0
    fi
  fi

  rm -f -- "$temporary"
  trap - EXIT HUP INT TERM
  printf 'FAIL %s\n' "$input" >&2
  record_status "$status_dir" failed "$input"
  return 1
}

# xargs invokes one isolated worker per input path. Keeping this mode internal
# lets the parent pass NUL-delimited names without relying on exported shell
# functions, and works with the Bash version shipped by macOS.
if [ "${1:-}" = "--worker" ]; then
  [ "$#" -eq 7 ] || exit 2
  worker "$2" "$3" "$4" "$5" "$6" "$7"
  exit $?
fi

cpu_count() {
  count=""
  if command -v getconf >/dev/null 2>&1; then
    count=$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)
  fi
  if [ -z "$count" ] && command -v sysctl >/dev/null 2>&1; then
    count=$(sysctl -n hw.ncpu 2>/dev/null || true)
  fi
  case "$count" in
    ''|*[!0-9]*|0) count=1 ;;
  esac
  # Parsing and encoding currently hold a complete document in memory. Avoid
  # surprising OOM failures on high-core machines; users can opt in to more.
  if [ "$count" -gt 4 ]; then count=4; fi
  printf '%s\n' "$count"
}

JOBS=$(cpu_count)
FORCE=0
declare -a positional=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --jobs)
      [ "$#" -ge 2 ] || { echo '--jobs requires a positive integer' >&2; exit 2; }
      JOBS=$2
      shift 2
      ;;
    --force)
      FORCE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        positional[${#positional[@]}]=$1
        shift
      done
      ;;
    -*)
      printf 'unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
    *)
      positional[${#positional[@]}]=$1
      shift
      ;;
  esac
done

case "$JOBS" in
  ''|*[!0-9]*|0)
    echo '--jobs requires a positive integer' >&2
    exit 2
    ;;
esac
[ "${#positional[@]}" -eq 2 ] || { usage >&2; exit 2; }
[ -x "$ZBCIF" ] || {
  printf 'missing executable: %s (run `zig build -Doptimize=ReleaseFast`)\n' "$ZBCIF" >&2
  exit 2
}

INPUT_DIR=${positional[0]}
OUTPUT_DIR=${positional[1]}
[ -d "$INPUT_DIR" ] || { printf 'input directory not found: %s\n' "$INPUT_DIR" >&2; exit 2; }
INPUT_DIR=$(CDPATH= cd -- "$INPUT_DIR" && pwd)
mkdir -p -- "$OUTPUT_DIR"
OUTPUT_DIR=$(CDPATH= cd -- "$OUTPUT_DIR" && pwd)

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/zbcif-tree.XXXXXX")
trap 'rm -rf -- "$WORK_DIR"' EXIT HUP INT TERM
mkdir -p "$WORK_DIR/status/converted" "$WORK_DIR/status/skipped" "$WORK_DIR/status/failed"
MANIFEST="$WORK_DIR/inputs.bin"

find "$INPUT_DIR" -type f \( \
  -name '*.cif' -o -name '*.mmcif' -o \
  -name '*.cif.gz' -o -name '*.mmcif.gz' \
\) -print0 > "$MANIFEST"

found=$(tr -cd '\000' < "$MANIFEST" | wc -c | tr -d ' ')
printf 'Input:  %s\nOutput: %s\nFiles:  %s (jobs: %s)\n' "$INPUT_DIR" "$OUTPUT_DIR" "$found" "$JOBS"

xargs_status=0
if [ "$found" -gt 0 ]; then
  xargs -0 -n 1 -P "$JOBS" "$0" --worker \
    "$INPUT_DIR" "$OUTPUT_DIR" "$FORCE" "$WORK_DIR/status" "$ZBCIF" \
    < "$MANIFEST" || xargs_status=$?
fi

converted=$(find "$WORK_DIR/status/converted" -type f | wc -l | tr -d ' ')
skipped=$(find "$WORK_DIR/status/skipped" -type f | wc -l | tr -d ' ')
failed=$(find "$WORK_DIR/status/failed" -type f | wc -l | tr -d ' ')
accounted=$((converted + skipped + failed))

printf '\nSummary: found=%s converted=%s skipped=%s failed=%s\n' \
  "$found" "$converted" "$skipped" "$failed"

if [ "$failed" -gt 0 ]; then
  echo 'Failed inputs:' >&2
  find "$WORK_DIR/status/failed" -type f -exec cat {} + | \
    while IFS= read -r -d '' input; do printf '  %s\n' "$input" >&2; done
fi

if [ "$xargs_status" -ne 0 ] || [ "$accounted" -ne "$found" ] || [ "$failed" -ne 0 ]; then
  [ "$accounted" -eq "$found" ] || \
    printf 'internal error: only %s of %s inputs reported a status\n' "$accounted" "$found" >&2
  exit 1
fi
