#!/bin/bash
VERSION=2.3.2
set -e
set -o pipefail

# User-configurable parameters
# Stop on error, if set to 1 will exit program if any of the docker commands fail
STOPONERROR=1

# set to 1 if you want to enable the baseline or region prediction, 0 otherwise
BASELINELAYPA=1
REGIONLAYPA=0

# Set the path to the yaml file and the pth file for the Laypa baseline model. Not required if BASELINELAYPA is 0
LAYPABASELINEMODEL=INSERT_FULL_PATH_TO_YAML_HERE
LAYPABASELINEMODELWEIGHTS=INSERT_FULL_PATH_TO_PTH_HERE

# Set the path to the yaml file and the pth file for the Laypa region model. Not required if REGIONLAYPA is 0
LAYPAREGIONMODEL=INSERT_FULL_PATH_TO_YAML_HERE
LAYPAREGIONMODELWEIGHTS=INSERT_FULL_PATH_TO_PTH_HERE

# Set to 1 if you want to enable the HTR step, 0 otherwise
HTRLOGHI=1
# Set the path to the htr model. Not required if HTRLOGHI is 0
HTRLOGHIMODEL=INSERT_FULL_PATH_TO_LOGHI_HTR_MODEL_HERE

# Set this to 1 for recalculating reading order, line clustering and cleaning.
# WARNING this will remove regions found by Laypa
RECALCULATEREADINGORDER=1
# If the edge of baseline is closer than x pixels...
RECALCULATEREADINGORDERBORDERMARGIN=50
# Clean borders if 1
RECALCULATEREADINGORDERCLEANBORDERS=0
# How many threads to use for recalculating reading order
RECALCULATEREADINGORDERTHREADS=4

# experimental: create a searchable pdf from the results. Result will be placed in images dir and called "output.pdf"
# set to 1 to create pdf
createpdf=0

# set to 1 to create txt files alongside pagexml
createtxt=0

# Detect language of pagexml, set to 1 to enable, 0 otherwise
DETECTLANGUAGE=1
# Interpolate word locations
SPLITWORDS=1
# BEAMWIDTH: higher makes results slightly better at the expense of lot of computation time. In general don't set higher than 10
BEAMWIDTH=1
# Used gpu ids, set to "-1" to use CPU, "0" for first, "1" for second, etc
GPU=0

# macOS (Apple Silicon) only: Docker cannot use the Apple GPU, so on macOS the
# HTR step runs natively with tensorflow-metal instead of in Docker. Point this
# at the loghi-htr checkout and the python of the environment created by
# scripts/setup-macos.sh. The other steps still run in Docker (on CPU).
MACOSHTRDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/loghi-htr"
MACOSHTRPYTHON="$MACOSHTRDIR/../.venv-macos-htr/bin/python"

# Use 2013 PageXML namespace, set to 1 to enable, 0 otherwise
USE2013NAMESPACE=1

# DO NOT MODIFY BELOW THIS LINE
# ------------------------------

function check_error_and_exit {
    # $1 - The error message to display
    # $2 - The status of the last command executed before the function was called

    if [[ $STOPONERROR -eq 1 && $2 -ne 0 ]]; then
        echo "$1 has failed"
        exit 1
    fi
}

# Check for proper command-line arguments
if [ "$#" -ne 1 ]; then
    echo "Usage: $0 <path_to_images>"
    exit 1
fi


DOCKERLOGHITOOLING=loghi/docker.loghi-tooling:$VERSION
DOCKERLAYPA=loghi/docker.laypa:$VERSION
DOCKERLOGHIHTR=loghi/docker.htr:$VERSION

MACOS=0
if [[ "$(uname -s)" == "Darwin" ]]; then
    MACOS=1
fi

DOCKERGPUPARAMS=""
if [[ $MACOS -eq 1 ]]; then
    # Docker on macOS has no GPU passthrough; only the native HTR step uses the GPU
    echo "Running on macOS: Docker steps use CPU, HTR runs natively (GPU ${GPU} via tensorflow-metal)"
elif [[ $GPU -gt -1 ]]; then
    DOCKERGPUPARAMS="--gpus device=${GPU}"
    echo "Using GPU ${GPU}"
fi

if [[ $MACOS -eq 1 && $HTRLOGHI -eq 1 && ( ! -x "$MACOSHTRPYTHON" || ! -f "$MACOSHTRDIR"/src/main.py ) ]]; then
    echo "Error: native Loghi HTR environment not found at $MACOSHTRPYTHON"
    echo "Run scripts/setup-macos.sh first, or set MACOSHTRPYTHON in this script."
    exit 1
fi

IMAGES_PATH=`realpath "$1"`

tmpdir=$(mktemp -d "$IMAGES_PATH"/tmp.loghi-inference-XXXXXX)
echo "Temporary directory created at: $tmpdir"

mkdir -p "$tmpdir"/imagesnippets/
mkdir -p "$tmpdir"/output

# Housekeeping: remove any existing *.done files
find "$IMAGES_PATH" -name '*.done' -delete

if [[ $BASELINELAYPA -eq 1 && ($LAYPABASELINEMODEL == *"INSERT_FULL_PATH_TO_YAML_HERE"* || $LAYPABASELINEMODELWEIGHTS == *"INSERT_FULL_PATH_TO_PTH_HERE"*) ]]; then
    echo "Error: Please set the LAYPABASELINEMODEL and LAYPABASELINEMODELWEIGHTS variables in the script before running."
    exit 1
fi
if [[ $REGIONLAYPA -eq 1 && ($LAYPAREGIONMODEL == *"INSERT_FULL_PATH_TO_YAML_HERE"* || $LAYPAREGIONMODELWEIGHTS == *"INSERT_FULL_PATH_TO_PTH_HERE"*) ]]; then
    echo "Error: Please set the LAYPAREGIONMODEL and LAYPAREGIONMODELWEIGHTS variables in the script before running."
    exit 1
fi
if [[ $HTRLOGHI -eq 1 && ($HTRLOGHIMODEL == *"INSERT_FULL_PATH_TO_LOGHI_HTR_MODEL_HERE"*) ]]; then
    echo "Error: Please set the HTRLOGHIMODEL variable in the script before running."
    exit 1
fi

if [[ $USE2013NAMESPACE -eq 1 ]]; then
    namespace=" -use_2013_namespace "
fi

# First step: Laypa
if [[ $BASELINELAYPA -eq 1 ]]; then
    echo "Running Laypa baseline detection"

    LAYPADIR="$(dirname "${LAYPABASELINEMODEL}")"

    docker run $DOCKERGPUPARAMS --rm -it -u $(id -u "${USER}"):$(id -g "${USER}") -m 32000m --shm-size 10240m \
        -v "$LAYPADIR":"$LAYPADIR" \
        -v "$IMAGES_PATH":"$IMAGES_PATH" \
        $DOCKERLAYPA \
            python run.py \
            -c $LAYPABASELINEMODEL \
            -i "$IMAGES_PATH" \
            -o "$IMAGES_PATH" \
            --opts MODEL.WEIGHTS "" TEST.WEIGHTS $LAYPABASELINEMODELWEIGHTS | tee -a "$tmpdir"/log.txt

    # Check if failed
    status=$?
    check_error_and_exit "Laypa baseline detection" $status

    # Set as_single_region flag by default
    as_single_region=" -as_single_region "
    echo "Laypa baseline detection done"

    if [[ $REGIONLAYPA -eq 1 ]]; then
        echo "Running Laypa region detection"
        LAYPAREGIONDIR="$(dirname "${LAYPAREGIONMODEL}")"

        docker run $DOCKERGPUPARAMS --rm -it -u $(id -u "${USER}"):$(id -g "${USER}") -m 32000m --shm-size 10240m \
        -v "$LAYPAREGIONDIR":"$LAYPAREGIONDIR" \
        -v "$IMAGES_PATH":"$IMAGES_PATH" \
        $DOCKERLAYPA \
            python run.py \
            -c $LAYPAREGIONMODEL \
            -i "$IMAGES_PATH" \
            -o "$IMAGES_PATH" \
            --opts MODEL.WEIGHTS "" TEST.WEIGHTS $LAYPAREGIONMODELWEIGHTS | tee -a $tmpdir/log.txt

        # Check if failed
        status=$?
        check_error_and_exit "Laypa region detection" $status

        as_single_region=""
        echo "Laypa region detection done"
    fi

    # Second step: extract baselines and regions
    echo "Extracting baselines and regions"

    docker run --rm -u $(id -u "${USER}"):$(id -g "${USER}") \
        -v "$IMAGES_PATH":"$IMAGES_PATH" \
        $DOCKERLOGHITOOLING \
            /src/loghi-tooling/minions/target/appassembler/bin/MinionExtractBaselines \
            -input_path_image "$IMAGES_PATH" \
            -input_path_png "$IMAGES_PATH"/page/ \
            -input_path_page "$IMAGES_PATH"/page/ \
            -output_path_page "$IMAGES_PATH"/page/ \
            -recalculate_textline_contours_from_baselines \
            $as_single_region \
            $namespace | tee -a "$tmpdir"/log.txt

    # Check if failed
    status=$?
    check_error_and_exit "MinionExtractBaselines" $status

    echo "Extracting baselines and regions done"
fi

# Third step: cut out snippets
if [[ $HTRLOGHI -eq 1 ]]; then
    echo "Cutting out snippets"

    docker run -u $(id -u "${USER}"):$(id -g "${USER}") --rm \
       -v "$IMAGES_PATH"/:"$IMAGES_PATH"/ \
       $DOCKERLOGHITOOLING /src/loghi-tooling/minions/target/appassembler/bin/MinionCutFromImageBasedOnPageXMLNew \
           -input_path "$IMAGES_PATH" \
           -outputbase "$tmpdir"/imagesnippets/ \
           -tmpdir "$tmpdir" \
           -output_type png \
           -channels 4 \
           -threads 4 $namespace| tee -a "$tmpdir"/log.txt

    # Check if failed
    status=$?
    check_error_and_exit "MinionCutFromImageBasedOnPageXMLNew" $status

    # Collect all the snippets in a file
    find "$tmpdir"/imagesnippets/ -type f -name '*.png' > "$tmpdir"/lines.txt

    echo "Running HTR"
    LOGHIDIR="$(dirname "${HTRLOGHIMODEL}")"

    if [[ $MACOS -eq 1 ]]; then
    (cd "$MACOSHTRDIR"/src && TF_USE_LEGACY_KERAS=0 "$MACOSHTRPYTHON" main.py \
            --model "$HTRLOGHIMODEL" \
            --batch_size 64 \
            --inference_list "$tmpdir"/lines.txt \
            --results_file "$tmpdir"/results.txt \
            --gpu $GPU \
            --output "$tmpdir"/output/ \
            --beam_width $BEAMWIDTH) | tee -a "$tmpdir"/log.txt
    else
    echo docker run $DOCKERGPUPARAMS -u $(id -u "${USER}"):$(id -g "${USER}") --rm -m 32000m --shm-size 10240m -ti \
        -v "$tmpdir":"$tmpdir" \
        -v "$LOGHIDIR":"$LOGHIDIR" \
        $DOCKERLOGHIHTR \
            bash -c "TF_USE_LEGACY_KERAS=0 LD_PRELOAD=/usr/lib/`arch`-linux-gnu/libtcmalloc_minimal.so.4 python3 /src/loghi-htr/src/main.py \
            --model $HTRLOGHIMODEL  \
            --batch_size 64 \
            --inference_list \"$tmpdir\"/lines.txt \
            --results_file \"$tmpdir\"/results.txt \
            --gpu $GPU \
            --output \"$tmpdir\"/output/ \
            --beam_width $BEAMWIDTH " | tee -a "$tmpdir"/log.txt


    docker run $DOCKERGPUPARAMS -u $(id -u "${USER}"):$(id -g "${USER}") --rm -m 32000m --shm-size 10240m -ti \
        -v "$tmpdir":"$tmpdir" \
        -v "$LOGHIDIR":"$LOGHIDIR" \
        $DOCKERLOGHIHTR \
            bash -c "TF_USE_LEGACY_KERAS=0 LD_PRELOAD=/usr/lib/`arch`-linux-gnu/libtcmalloc_minimal.so.4 python3 /src/loghi-htr/src/main.py \
            --model $HTRLOGHIMODEL  \
            --batch_size 64 \
            --inference_list \"$tmpdir\"/lines.txt \
            --results_file \"$tmpdir\"/results.txt \
            --gpu $GPU \
            --output \"$tmpdir\"/output/ \
            --beam_width $BEAMWIDTH " | tee -a "$tmpdir"/log.txt
    fi

    # Check if failed
    status=$?
    check_error_and_exit "Loghi HTR" $status

    echo "Loghi HTR done"

    # Fourth step: merge results back into PageXML
    docker run -u $(id -u "${USER}"):$(id -g "${USER}") --rm \
        -v "$LOGHIDIR":"$LOGHIDIR" \
        -v "$IMAGES_PATH"/:"$IMAGES_PATH"/ \
        $DOCKERLOGHITOOLING /src/loghi-tooling/minions/target/appassembler/bin/MinionLoghiHTRMergePageXML \
            -input_path "$IMAGES_PATH"/page \
            -results_file "$tmpdir"/results.txt \
            -config_file $HTRLOGHIMODEL/config.json \
            -htr_code_config_file "$tmpdir"/output/config.json \
            $namespace | tee -a "$tmpdir"/log.txt

    # Check if failed
    status=$?
    check_error_and_exit "MinionLoghiHTRMergePageXML" $status
    
    echo "Merging HTR results into PageXML done"
fi

# Fifth step: Recalculate reading order
if [[ $RECALCULATEREADINGORDER -eq 1 ]]; then
    echo "Recalculating reading order"
    clean_borders=""

    if [[ $RECALCULATEREADINGORDERCLEANBORDERS -eq 1 ]]; then
        echo "and cleaning borders"
        clean_borders=" -clean_borders "
    fi
    docker run -u $(id -u "${USER}"):$(id -g "${USER}") --rm \
        -v "$IMAGES_PATH"/:"$IMAGES_PATH"/ \
        $DOCKERLOGHITOOLING /src/loghi-tooling/minions/target/appassembler/bin/MinionRecalculateReadingOrderNew \
            -input_dir "$IMAGES_PATH"/page/ \
            -border_margin $RECALCULATEREADINGORDERBORDERMARGIN \
            -threads $RECALCULATEREADINGORDERTHREADS \
            $clean_borders \
            $namespace| tee -a "$tmpdir"/log.txt

    # Check if failed
    status=$?
    check_error_and_exit "MinionRecalculateReadingOrder" $status
fi


if [[ $DETECTLANGUAGE -eq 1 ]]; then
    echo "Detecting language..."
    docker run -u $(id -u "${USER}"):$(id -g "${USER}") --rm \
        -v "$IMAGES_PATH"/:"$IMAGES_PATH"/ \
        $DOCKERLOGHITOOLING /src/loghi-tooling/minions/target/appassembler/bin/MinionDetectLanguageOfPageXml \
            -page "$IMAGES_PATH"/page/ \
            $namespace | tee -a "$tmpdir"/log.txt

    # Check if failed
    status=$?
    check_error_and_exit "MinionDetectLanguageOfPageXml" $status
fi


if [[ $SPLITWORDS -eq 1 ]]; then
    echo "MinionSplitPageXMLTextLineIntoWords..."
    docker run -u $(id -u "${USER}"):$(id -g "${USER}") --rm \
        -v "$IMAGES_PATH"/:"$IMAGES_PATH"/ \
        $DOCKERLOGHITOOLING /src/loghi-tooling/minions/target/appassembler/bin/MinionSplitPageXMLTextLineIntoWords \
            -input_path "$IMAGES_PATH"/page/ \
            $namespace | tee -a "$tmpdir"/log.txt

    # Check if failed
    status=$?
    check_error_and_exit "MinionSplitPageXMLTextLineIntoWords" $status
fi

if [[ $createpdf -eq 1 ]]; then
    echo "Creating PDF..."
    docker run -u $(id -u "${USER}"):$(id -g "${USER}") --rm \
        -v "$IMAGES_PATH"/:"$IMAGES_PATH"/ \
        $DOCKERLOGHITOOLING /src/loghi-tooling/minions/target/appassembler/bin/MinionConvertToPdf \
            "$IMAGES_PATH"/output.pdf "$IMAGES_PATH" | tee -a "$tmpdir"/log.txt

    # Check if failed
    status=$?
    check_error_and_exit "MinionConvertToPdf" $status
fi

if [[ $createtxt -eq 1 ]]; then
    echo "Creating TXT files..."
    docker run -u $(id -u "${USER}"):$(id -g "${USER}") --rm \
        -v "$IMAGES_PATH"/:"$IMAGES_PATH"/ \
        $DOCKERLOGHITOOLING /src/loghi-tooling/minions/target/appassembler/bin/MinionConvertPageToTxt \
            -pagexmldir "$IMAGES_PATH"/page/ | tee -a "$tmpdir"/log.txt

    # Check if failed
    status=$?
    check_error_and_exit "MinionConvertPageToTxt" $status
fi

# cleanup results
rm -rf "$tmpdir"
