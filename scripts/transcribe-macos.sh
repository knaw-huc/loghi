#!/bin/bash
# Transcribe scans with Loghi on an Apple Silicon Mac, in one command.
#
#   scripts/transcribe-macos.sh [options] <image or folder of images>
#
# Laypa and Loghi HTR run natively (HTR on the GPU through tensorflow-metal);
# only loghi-tooling runs in Docker. Run scripts/setup-macos.sh once first, and
# make sure Docker Desktop is running.
#
# For every image <name>.jpg this writes, next to the image:
#   <name>.txt        the transcription, one line per text line
#   page/<name>.xml   PageXML with the line coordinates and the text
# A folder is processed non-recursively, as one batch.
#
# Options (each can also be set as an environment variable, or in the file
# loghi-macos.env in the repository root, see loghi-macos.env.example):
#   --laypa-model DIR   LAYPA_MODEL  Laypa model folder (config.yaml + *.pth)
#   --htr-model DIR     HTR_MODEL    Loghi HTR model folder (model.keras, charlist.txt)
#   --gpu N             GPU          GPU for HTR: 0 (default) or -1 for CPU
# Command-line options take precedence over environment variables, which take
# precedence over loghi-macos.env.

set -e
set -o pipefail

VERSION=2.3.2
TOOLING="loghi/docker.loghi-tooling:$VERSION"
MINIONS=/src/loghi-tooling/minions/target/appassembler/bin

LOGHIDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HTRPYTHON="$LOGHIDIR/.venv-macos-htr/bin/python"
LAYPAPYTHON="$LOGHIDIR/.venv-macos-laypa/bin/python"

function fail {
    echo "Error: $*" >&2
    exit 1
}

function usage {
    echo "Usage: $0 [options] <image or folder of images>"
    echo
    # Print the comment block at the top of this file, minus its first lines
    awk 'NR > 5 && /^#/ { sub(/^# ?/, ""); print; next } NR > 5 { exit }' "${BASH_SOURCE[0]}"
    exit "${1:-0}"
}

# --- Settings: config file < environment < command line ------------------------
ENV_LAYPA_MODEL="$LAYPA_MODEL"; ENV_HTR_MODEL="$HTR_MODEL"; ENV_GPU="$GPU"
if [[ -f "$LOGHIDIR/loghi-macos.env" ]]; then
    # shellcheck disable=SC1091
    source "$LOGHIDIR/loghi-macos.env"
fi
LAYPA_MODEL="${ENV_LAYPA_MODEL:-$LAYPA_MODEL}"
HTR_MODEL="${ENV_HTR_MODEL:-$HTR_MODEL}"
GPU="${ENV_GPU:-${GPU:-0}}"

INPUT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --laypa-model) [[ -n "$2" ]] || fail "$1 needs a value"; LAYPA_MODEL="$2"; shift 2 ;;
        --htr-model)   [[ -n "$2" ]] || fail "$1 needs a value"; HTR_MODEL="$2"; shift 2 ;;
        --gpu)         [[ -n "$2" ]] || fail "$1 needs a value"; GPU="$2"; shift 2 ;;
        -h|--help)     usage 0 ;;
        -*)            echo "Unknown option: $1" >&2; usage 1 ;;
        *)             [[ -z "$INPUT" ]] || fail "give one image or folder"; INPUT="$1"; shift ;;
    esac
done

# --- Checks -------------------------------------------------------------------
[[ -n "$INPUT" ]] || usage 1
[[ -e "$INPUT" ]] || fail "$INPUT does not exist"
[[ -x "$HTRPYTHON" && -x "$LAYPAPYTHON" ]] || fail "environments missing, run scripts/setup-macos.sh first"
[[ -n "$LAYPA_MODEL" ]] || fail "no Laypa model set: use --laypa-model, LAYPA_MODEL or loghi-macos.env"
[[ -n "$HTR_MODEL" ]] || fail "no HTR model set: use --htr-model, HTR_MODEL or loghi-macos.env"
[[ "$GPU" =~ ^-?[0-9]+$ ]] || fail "--gpu must be a number (0, 1, ... or -1 for CPU)"
[[ -d "$LAYPA_MODEL" ]] || fail "Laypa model folder not found: $LAYPA_MODEL"
LAYPA_MODEL="$(cd "$LAYPA_MODEL" && pwd)"
[[ -d "$HTR_MODEL" ]] || fail "HTR model folder not found: $HTR_MODEL"
HTR_MODEL="$(cd "$HTR_MODEL" && pwd)"
LAYPA_WEIGHTS="$(ls "$LAYPA_MODEL"/*.pth 2>/dev/null | head -1)"
[[ -f "$LAYPA_MODEL/config.yaml" && -n "$LAYPA_WEIGHTS" ]] || fail "$LAYPA_MODEL must contain config.yaml and a .pth file"
[[ -f "$HTR_MODEL/charlist.txt" ]] || fail "$HTR_MODEL is not a Loghi HTR model (no charlist.txt)"
docker info > /dev/null 2>&1 || fail "Docker is not running; start Docker Desktop"
if ! docker image inspect "$TOOLING" > /dev/null 2>&1; then
    echo "Pulling $TOOLING (one time, ~1.2 GB)"
    docker pull --platform linux/amd64 "$TOOLING"
fi

# --- Collect the images in a working directory ---------------------------------
WORK="$(cd "$(mktemp -d /tmp/loghi-transcribe.XXXXXX)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
IMAGES="$WORK/images"
mkdir -p "$IMAGES" "$WORK/snippets" "$WORK/htr"
LOG="$WORK/log.txt"

if [[ -d "$INPUT" ]]; then
    OUTDIR="$(cd "$INPUT" && pwd)"
    find "$OUTDIR" -maxdepth 1 -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' \
        -o -iname '*.tif' -o -iname '*.tiff' \) -exec cp {} "$IMAGES"/ \;
else
    OUTDIR="$(cd "$(dirname "$INPUT")" && pwd)"
    cp "$INPUT" "$IMAGES"/
fi
COUNT=$(ls "$IMAGES" | wc -l | tr -d ' ')
[[ $COUNT -gt 0 ]] || fail "no images (jpg, png, tif) found in $INPUT"
echo "Transcribing $COUNT image(s)"

function step {
    # $1 - description; rest - command. Output goes to the log; shown on failure.
    local name="$1"; shift
    echo "  - $name"
    if ! "$@" >> "$LOG" 2>&1; then
        tail -30 "$LOG" >&2
        fail "$name failed (log above)"
    fi
}

function tooling {
    docker run --rm --platform linux/amd64 -u "$(id -u):$(id -g)" \
        -v "$WORK":"$WORK" -v "$HTR_MODEL":"$HTR_MODEL" "$TOOLING" "$MINIONS/$1" "${@:2}"
}

# --- Pipeline ------------------------------------------------------------------
cd "$LOGHIDIR/laypa"
step "Detecting text lines (Laypa)" "$LAYPAPYTHON" inference.py \
    -c "$LAYPA_MODEL/config.yaml" -i "$IMAGES" -o "$IMAGES" \
    --opts MODEL.WEIGHTS "" TEST.WEIGHTS "$LAYPA_WEIGHTS"

step "Extracting baselines" tooling MinionExtractBaselines \
    -input_path_image "$IMAGES" -input_path_png "$IMAGES/page/" \
    -input_path_page "$IMAGES/page/" -output_path_page "$IMAGES/page/" \
    -recalculate_textline_contours_from_baselines -as_single_region -use_2013_namespace

step "Cutting out text lines" tooling MinionCutFromImageBasedOnPageXMLNew \
    -input_path "$IMAGES" -outputbase "$WORK/snippets/" -tmpdir "$WORK" \
    -output_type png -channels 4 -threads 4 -use_2013_namespace

find "$WORK/snippets" -type f -name '*.png' > "$WORK/lines.txt"
[[ -s "$WORK/lines.txt" ]] || fail "no text lines found"
echo "    $(wc -l < "$WORK/lines.txt" | tr -d ' ') lines"

cd "$LOGHIDIR/loghi-htr/src"
step "Recognising text (Loghi HTR)" env TF_USE_LEGACY_KERAS=0 "$HTRPYTHON" main.py \
    --model "$HTR_MODEL" --batch_size 64 --inference_list "$WORK/lines.txt" \
    --results_file "$WORK/results.txt" --gpu "$GPU" --output "$WORK/htr/" --beam_width 1

step "Writing PageXML" tooling MinionLoghiHTRMergePageXML \
    -input_path "$IMAGES/page" -results_file "$WORK/results.txt" \
    -config_file "$HTR_MODEL/config.json" -htr_code_config_file "$WORK/htr/config.json" \
    -use_2013_namespace

step "Recalculating reading order" tooling MinionRecalculateReadingOrderNew \
    -input_dir "$IMAGES/page/" -border_margin 50 -threads 4 -use_2013_namespace

# --- Results -------------------------------------------------------------------
mkdir -p "$OUTDIR/page"
for xml in "$IMAGES"/page/*.xml; do
    name="$(basename "${xml%.xml}")"
    cp "$xml" "$OUTDIR/page/$name.xml"
    "$HTRPYTHON" - "$xml" > "$OUTDIR/$name.txt" <<'EOF'
import sys
import xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
ns = root.tag.split("}")[0] + "}"
for line in root.iter(ns + "TextLine"):
    text = line.find(f"{ns}TextEquiv/{ns}Unicode")
    print(text.text if text is not None and text.text else "")
EOF
    echo
    echo "=== $name  ($OUTDIR/$name.txt)"
    cat "$OUTDIR/$name.txt"
done
