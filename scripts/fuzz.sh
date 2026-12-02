#!/usr/bin/env bash
# Run one target per process so Zig reports its own iteration and coverage counts.
set -euo pipefail
case "${1:-}" in
  flac) target='fuzz FLAC reader' ;;
  wav) target='fuzz WAV reader' ;;
  mp3-decoder) target='fuzz MP3 decoder' ;;
  mp3-file) target='fuzz MP3 file' ;;
  *) echo "Usage: $0 {wav|mp3-decoder|mp3-file|flac} [iterations]" >&2; exit 2 ;;
esac
iterations=${2:-10000}
[[ $iterations =~ ^[1-9][0-9]*$ ]] || { echo "Expected a positive iteration count" >&2; exit 2; }
report=".zig-cache/fuzz-reports/$1.log"
mkdir -p .zig-cache/fuzz-reports
timeout --kill-after=10s "${FUZZ_TIMEOUT:-15m}" \
  zig build test "-Dtest-filter=$target" "--fuzz=$iterations" --color off --summary all 2>&1 | tee "$report"

# Zig 0.17.1 can print a fuzz worker failure after computing the build exit status.
# Verify the named worker actually finished its budget, even with a warm corpus.
awk -v target="parser_fuzz.test.$target" -v budget="$iterations" '
  /^error:/ { failed = 1 }
  /^Fuzz test:/ { selected = index($0, "\"" target "\"") != 0 }
  selected && /^Runs:/ { complete = $4 - $2 >= budget }
  END { if (failed || !complete) { print "Fuzz campaign failed or incomplete" > "/dev/stderr"; exit 1 } }
' "$report"
