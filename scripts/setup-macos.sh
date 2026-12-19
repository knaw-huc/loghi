#!/bin/bash
# Set up native Python environments for running Loghi on Apple Silicon Macs:
#   .venv-macos-htr    Loghi HTR, GPU-accelerated through tensorflow-metal
#   .venv-macos-laypa  Laypa (PyTorch + detectron2)
#
# Docker on macOS cannot access the Apple GPU, so scripts/transcribe-macos.sh
# and scripts/inference-pipeline.sh run these steps natively on macOS. Only
# loghi-tooling still runs in Docker.
#
# Usage: scripts/setup-macos.sh [path_to_python3.12]

set -e
set -o pipefail

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "Error: this script is for Apple Silicon (arm64) Macs only."
    exit 1
fi

LOGHIDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HTRVENV="$LOGHIDIR/.venv-macos-htr"
LAYPAVENV="$LOGHIDIR/.venv-macos-laypa"

# tensorflow-metal only ships wheels up to Python 3.12
PYTHON="${1:-python3.12}"
if ! command -v "$PYTHON" > /dev/null; then
    echo "Error: $PYTHON not found. Install it with 'brew install python@3.12'"
    echo "or pass the path to a Python 3.12 interpreter as the first argument."
    exit 1
fi
if [[ "$("$PYTHON" -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}")')" != "3.12" ]]; then
    echo "Error: $PYTHON is not Python 3.12, which tensorflow-metal requires."
    exit 1
fi

for module in loghi-htr laypa; do
    if [[ -z "$(ls -A "$LOGHIDIR/$module" 2>/dev/null)" ]]; then
        echo "Fetching the $module submodule"
        git -C "$LOGHIDIR" submodule update --init --depth 1 "$module"
    fi
done

echo "=== Loghi HTR: creating $HTRVENV"
"$PYTHON" -m venv "$HTRVENV"
"$HTRVENV"/bin/pip install --upgrade pip
# word-beam-search uses std::random_shuffle, which Apple clang's default C++17
# no longer provides, so build it as C++14
CXXFLAGS="-std=c++14 ${CXXFLAGS}" "$HTRVENV"/bin/pip install -r "$LOGHIDIR/loghi-htr/requirements-macos.txt"

echo "=== Laypa: creating $LAYPAVENV"
"$PYTHON" -m venv "$LAYPAVENV"
"$LAYPAVENV"/bin/pip install --upgrade pip
# torch is pinned to the version in laypa/environment.yml: newer releases drop
# torch.jit.script, which detectron2 still uses
"$LAYPAVENV"/bin/pip install torch==2.9.1 torchvision==0.24.1 \
    numpy opencv-python matplotlib scipy shapely natsort tqdm scikit-image \
    imagesize pillow pi-heif ultralytics fvcore iopath pycocotools
# detectron2 compiles against the installed torch, so no build isolation.
# Pinned to the commit this setup was tested with.
DETECTRON2_COMMIT=8b61e102e7708427e039ecd9691bf159f4d34e5d
"$LAYPAVENV"/bin/pip install --no-build-isolation \
    "git+https://github.com/facebookresearch/detectron2.git@$DETECTRON2_COMMIT"

echo "=== Checking the environments"
"$LAYPAVENV"/bin/python -c "import torch, detectron2; print('Laypa: torch', torch.__version__)"
GPUS=$("$HTRVENV"/bin/python -c \
    "import tensorflow as tf; print(len(tf.config.list_physical_devices('GPU')))" 2>/dev/null | tail -1)
if [[ "$GPUS" -lt 1 ]]; then
    echo "Warning: TensorFlow does not see the Metal GPU; HTR will run on CPU."
    exit 1
fi
echo "Loghi HTR: TensorFlow sees $GPUS Metal GPU(s)."
if [[ ! -f "$LOGHIDIR/loghi-macos.env" ]]; then
    cp "$LOGHIDIR/loghi-macos.env.example" "$LOGHIDIR/loghi-macos.env"
    echo "Created loghi-macos.env: fill in the paths to your Laypa and HTR models."
fi
echo "Done. Transcribe with: scripts/transcribe-macos.sh <image or folder>"
