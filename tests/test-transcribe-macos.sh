#!/bin/bash
# Smoke test for scripts/transcribe-macos.sh on an Apple Silicon Mac.
#
#   tests/test-transcribe-macos.sh <scan.jpg>
#
# Needs scripts/setup-macos.sh to have been run, models configured in
# loghi-macos.env (or LAYPA_MODEL / HTR_MODEL), and Docker Desktop running.
# Use any scan of a handwritten page. The scan is copied; nothing is written
# next to it.
#
# Checks:
#   1. argument and model errors are reported and exit non-zero
#   2. a single image is transcribed on the GPU and on the CPU
#   3. a folder (with spaces in the names) is transcribed as one batch
#   4. no temporary working directories are left behind

set -o pipefail

[[ $# -eq 1 && -f "$1" ]] || { echo "Usage: $0 <scan.jpg>"; exit 1; }
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/transcribe-macos.sh"
SCAN="$1"
TMP="$(mktemp -d /tmp/loghi-test.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

function pass { echo "PASS: $*"; }
function fail { echo "FAIL: $*"; FAILURES=$((FAILURES + 1)); }

function expect_error {
    # $1 - description, $2 - expected message; rest - command
    local name="$1" message="$2"; shift 2
    local output
    if output=$("$@" 2>&1); then
        fail "$name: expected a non-zero exit"
    elif [[ "$output" != *"$message"* ]]; then
        fail "$name: expected '$message', got: $output"
    else
        pass "$name"
    fi
}

function check_outputs {
    # $1 - description, $2 - folder, rest - image base names
    local name="$1" dir="$2"; shift 2
    local base ok=1
    for base in "$@"; do
        if [[ ! -s "$dir/$base.txt" ]]; then
            fail "$name: $base.txt missing or empty"; ok=0
        elif [[ ! -s "$dir/page/$base.xml" ]] || ! grep -q "<Unicode>" "$dir/page/$base.xml"; then
            fail "$name: page/$base.xml missing or without text"; ok=0
        fi
    done
    [[ $ok -eq 1 ]] && pass "$name ($(cat "$dir"/*.txt | wc -l | tr -d ' ') lines)"
}

before=$(ls -d /tmp/loghi-transcribe.* 2>/dev/null | wc -l)

# Errors
expect_error "no arguments" "Usage" "$SCRIPT"
expect_error "missing input" "does not exist" "$SCRIPT" "$TMP/nope.jpg"
expect_error "unknown option" "Unknown option" "$SCRIPT" --nope "$SCAN"
expect_error "bad Laypa model" "Laypa model folder not found" "$SCRIPT" --laypa-model "$TMP/nope" "$SCAN"
expect_error "bad HTR model" "HTR model folder not found" "$SCRIPT" --htr-model "$TMP/nope" "$SCAN"
expect_error "bad GPU value" "must be a number" "$SCRIPT" --gpu x "$SCAN"
mkdir -p "$TMP/empty"
expect_error "folder without images" "no images" "$SCRIPT" "$TMP/empty"

# Single image, GPU and CPU
for gpu in 0 -1; do
    dir="$TMP/single$gpu"; mkdir -p "$dir"; cp "$SCAN" "$dir/scan.jpg"
    if "$SCRIPT" --gpu "$gpu" "$dir/scan.jpg" > "$dir.log" 2>&1; then
        check_outputs "single image, --gpu $gpu" "$dir" scan
    else
        fail "single image, --gpu $gpu: exited non-zero (see below)"; tail -20 "$dir.log"
    fi
done
if cmp -s "$TMP/single0/scan.txt" "$TMP/single-1/scan.txt"; then
    pass "GPU and CPU transcriptions are identical"
else
    echo "NOTE: GPU and CPU transcriptions differ slightly (mixed precision):"
    diff "$TMP/single0/scan.txt" "$TMP/single-1/scan.txt" | head -10
fi

# Folder with two images and spaces in the path
dir="$TMP/batch dir"; mkdir -p "$dir"
cp "$SCAN" "$dir/page one.jpg"; cp "$SCAN" "$dir/page two.jpg"
if "$SCRIPT" "$dir" > "$TMP/batch.log" 2>&1; then
    check_outputs "folder of images" "$dir" "page one" "page two"
else
    fail "folder of images: exited non-zero (see below)"; tail -20 "$TMP/batch.log"
fi

# Clean-up
after=$(ls -d /tmp/loghi-transcribe.* 2>/dev/null | wc -l)
[[ $after -eq $before ]] && pass "no temporary directories left" || fail "temporary directories left in /tmp"

echo
if [[ $FAILURES -eq 0 ]]; then echo "All checks passed"; else echo "$FAILURES check(s) failed"; exit 1; fi
