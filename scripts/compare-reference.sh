#!/usr/bin/env bash
# Reproducible zbcif vs official Mol* BinaryCIF comparison.
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
MOLSTAR_VERSION=${MOLSTAR_VERSION:-5.11.0}
WORK_DIR=""
BUILD=1

usage() {
  cat <<'EOF'
usage: scripts/compare-reference.sh [options] INPUT.cif [INPUT.cif ...]

Options:
  --work-dir DIR       Keep generated BCIF/CIF/report files in DIR.
  --no-build           Use the existing zig-out/bin/zbcif executable.
  -h, --help           Show this help.

Environment:
  MOLSTAR_VERSION      Official npm molstar version (default: 5.11.0).

The script uses npx's package cache; it does not install anything globally or
add anything to this project. It exits nonzero on any structural, mask, or
value mismatch. Numeric spelling changes such as 10.0 -> 10 are accepted when
their exact decimal values agree and are printed separately.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --work-dir)
      [ "$#" -ge 2 ] || { echo "--work-dir requires a directory" >&2; exit 2; }
      WORK_DIR=$2
      shift 2
      ;;
    --no-build) BUILD=0; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) break ;;
  esac
done

[ "$#" -gt 0 ] || { usage >&2; exit 2; }
command -v zig >/dev/null || { echo "zig is required" >&2; exit 2; }
command -v npx >/dev/null || { echo "npx is required" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 2; }

if [ "$BUILD" -eq 1 ]; then
  (cd "$ROOT" && zig build -Doptimize=ReleaseFast)
fi
ZBCIF="$ROOT/zig-out/bin/zbcif"
[ -x "$ZBCIF" ] || { echo "missing executable: $ZBCIF (remove --no-build)" >&2; exit 2; }

cleanup=0
if [ -z "$WORK_DIR" ]; then
  WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/zbcif-compare.XXXXXX")
  cleanup=1
else
  mkdir -p "$WORK_DIR"
  WORK_DIR=$(CDPATH= cd -- "$WORK_DIR" && pwd)
fi
if [ "$cleanup" -eq 1 ]; then
  trap 'rm -rf "$WORK_DIR"' EXIT HUP INT TERM
fi

molstar() {
  npx --yes --package "molstar@$MOLSTAR_VERSION" cif2bcif "$1" "$2"
}

gzip_size() {
  python3 - "$1" <<'PY'
import gzip, pathlib, sys
data = pathlib.Path(sys.argv[1]).read_bytes()
print(len(gzip.compress(data, compresslevel=9, mtime=0)))
PY
}

printf 'Mol* reference: molstar@%s\n' "$MOLSTAR_VERSION"
printf 'work directory: %s%s\n' "$WORK_DIR" "$( [ "$cleanup" -eq 1 ] && printf ' (temporary)' || true )"
printf '\n%-24s %12s %12s %12s %9s %9s\n' 'input' 'mmCIF' 'Mol* BCIF' 'zbcif BCIF' 'z/ref' 'z/cif'
printf 'input\tmmcif_bytes\tmolstar_bcif_bytes\tzbcif_bcif_bytes\tmmcif_gzip9_bytes\tmolstar_bcif_gzip9_bytes\tzbcif_bcif_gzip9_bytes\tzbcif_over_molstar\tzbcif_over_mmcif\n' > "$WORK_DIR/sizes.tsv"

overall=0
for input in "$@"; do
  [ -f "$input" ] || { echo "input not found: $input" >&2; overall=1; continue; }
  input=$(CDPATH= cd -- "$(dirname -- "$input")" && pwd)/$(basename -- "$input")
  stem=$(basename -- "$input")
  stem=${stem%.*}
  case "$stem" in *[!A-Za-z0-9_.-]*) stem=$(printf '%s' "$stem" | tr -c 'A-Za-z0-9_.-' '_') ;; esac
  out="$WORK_DIR/$stem"
  mkdir -p "$out"

  "$ZBCIF" convert "$input" "$out/zbcif.bcif"
  molstar "$input" "$out/molstar.bcif"
  molstar "$out/zbcif.bcif" "$out/zbcif.roundtrip.cif"
  molstar "$out/molstar.bcif" "$out/molstar.roundtrip.cif"

  input_size=$(wc -c < "$input" | tr -d ' ')
  reference_size=$(wc -c < "$out/molstar.bcif" | tr -d ' ')
  zbcif_size=$(wc -c < "$out/zbcif.bcif" | tr -d ' ')
  ratios=$(python3 - "$zbcif_size" "$reference_size" "$input_size" <<'PY'
import sys
z, ref, cif = map(int, sys.argv[1:])
print(f"{z/ref:.3f} {z/cif:.3f}")
PY
)
  ratio_reference=${ratios%% *}
  ratio_input=${ratios##* }
  printf '%-24s %12d %12d %12d %9s %9s\n' "$(basename -- "$input")" "$input_size" "$reference_size" "$zbcif_size" "$ratio_reference" "$ratio_input"

  input_gz=$(gzip_size "$input")
  reference_gz=$(gzip_size "$out/molstar.bcif")
  zbcif_gz=$(gzip_size "$out/zbcif.bcif")
  printf '%-24s %12d %12d %12d\n' '  gzip -9 (mtime=0)' "$input_gz" "$reference_gz" "$zbcif_gz"
  printf '%s\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\n' \
    "$input" "$input_size" "$reference_size" "$zbcif_size" \
    "$input_gz" "$reference_gz" "$zbcif_gz" "$ratio_reference" "$ratio_input" \
    >> "$WORK_DIR/sizes.tsv"

  if ! python3 "$ROOT/scripts/compare_cif.py" "$input" "$out/zbcif.roundtrip.cif" \
      --label "$stem: source -> zbcif" --json "$out/source-vs-zbcif.json"; then
    overall=1
  fi
  if ! python3 "$ROOT/scripts/compare_cif.py" "$input" "$out/molstar.roundtrip.cif" \
      --label "$stem: source -> Mol*" --json "$out/source-vs-molstar.json"; then
    overall=1
  fi
  if ! python3 "$ROOT/scripts/compare_cif.py" "$out/molstar.roundtrip.cif" "$out/zbcif.roundtrip.cif" \
      --label "$stem: Mol* decoded -> zbcif decoded" --json "$out/molstar-vs-zbcif.json"; then
    overall=1
  fi
done

printf '\n'
if [ "$overall" -eq 0 ]; then
  echo 'All reference comparisons passed.'
else
  echo 'One or more reference comparisons failed.' >&2
fi
exit "$overall"
