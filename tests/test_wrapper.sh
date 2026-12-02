#!/usr/bin/env bash
# Tests for files/rastertokpsl without a printer or CUPS.
# The wrapper must pass CUPS argument positions through unchanged (CUPS drops
# argv[0] for shebang scripts, so inside the wrapper $1 is the job id) and
# must sanitize the job title.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
root="$(dirname -- "$here")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Fake vendor filter captures the arguments it was called with.
mkdir -p "$tmp/filter"
cat >"$tmp/filter/rastertokpsl_amd64" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "$CAPTURE"
cat > /dev/null
EOF
chmod +x "$tmp/filter/rastertokpsl_amd64"

# Point the wrapper at the fake filter and a capture file.
sed "s#/usr/lib/cups/filter/rastertokpsl_amd64#$tmp/filter/rastertokpsl_amd64#" \
    "$root/files/rastertokpsl" > "$tmp/rastertokpsl"
chmod +x "$tmp/rastertokpsl"
export CAPTURE="$tmp/args.txt"

fail() { echo "FAIL: $1" >&2; exit 1; }

run() { printf 'raster' | "$tmp/rastertokpsl" "$@"; }

# CUPS calls: job user title copies options file
run 42 alice 'My Report.docx' 1 'media=A4' /var/spool/cups/d00042-001
mapfile -t args < "$CAPTURE"
[ "${args[0]}" = 42 ] || fail "job id lost: ${args[0]}"
[ "${args[1]}" = alice ] || fail "user lost: ${args[1]}"
[ "${args[2]}" = 'My Report.docx' ] || fail "ascii title changed: ${args[2]}"
[ "${args[3]}" = 1 ] || fail "copies lost: ${args[3]}"
[ "${args[4]}" = 'media=A4' ] || fail "options lost: ${args[4]}"
[ "${#args[@]}" = 5 ] || fail "unexpected argument count: ${#args[@]}"

# Cyrillic title must become plain ASCII.
run 7 alice 'Тест печати кириллица.txt' 2 '' /tmp/x
mapfile -t args < "$CAPTURE"
[[ "${args[2]}" =~ ^[A-Za-z0-9._\ -]+$ ]] || fail "title not ASCII: ${args[2]}"
[ "${args[3]}" = 2 ] || fail "copies lost after sanitizing: ${args[3]}"

# Title with no ASCII letters at all falls back to "job".
run 8 alice '###' 1 ''
mapfile -t args < "$CAPTURE"
[ "${args[2]}" = job ] || fail "fallback title wrong: ${args[2]}"

# Long titles are cut to 31 bytes.
run 9 alice "$(printf 'a%.0s' {1..80})" 1 ''
mapfile -t args < "$CAPTURE"
[ "${#args[2]}" -le 31 ] || fail "title not trimmed: ${#args[2]}"

echo "OK: wrapper tests passed"
