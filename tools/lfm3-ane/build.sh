#!/bin/bash
# Builds the Neural Engine voice from the original model into .cache/app:
#   lanes/first, lanes/second   the language model, 4 bits, four lanes
#   lanes/depth-in-2, depth-pass-2  the depth decoder, 8 bits, four lanes
#   coreml, assets              the codec and tables, as FluidInference made them
# Needs about 10 GB free and 20 minutes. Run it with nothing else heavy open:
# with 8 GB of memory only one step may run at a time.
set -e
cd "$(dirname "$0")"
bits=${BITS:-4} lanes=${LANES:-4} span=${SPAN:-512}
python=.cache/venv/bin/python
[ -x $python ] || { python3 -m venv .cache/venv; .cache/venv/bin/pip install -q torch coremltools numpy scikit-learn; }
mkdir -p .cache/original .cache/bin .cache/step .cache/app/lanes
from=https://huggingface.co/LiquidAI/LFM3-Audio-2B/resolve/9d49701c372d6011d900f6abb40c6b296fb706dd
for file in config.json model.safetensors; do
    [ -f .cache/original/$file ] || curl -fL -o .cache/original/$file $from/$file
done
[ -d .cache/model/assets ] || python3 download.py
[ -f .cache/calib/codes.txt ] || { echo "First record what the model reads: see record.swift"; exit 1; }
clang -O3 -ffast-math -shared -DACCELERATE_NEW_LAPACK -o .cache/bin/round.dylib round.c -framework Accelerate
[ -f .cache/shrunk/q$bits/23.w2.npz ] || $python shrink.py .cache/shrunk/q$bits --bits $bits --limit 70
make() { # name, convert.py options
    local name=$1; shift
    $python convert.py .cache/step/$name.mlpackage --lanes $lanes "$@"
    for made in .cache/step/$name*.mlpackage; do
        xcrun coremlcompiler compile "$made" .cache/app/lanes > /dev/null
    done
}
make first --layers 0 12 --span $span --weights .cache/shrunk/q$bits
make second --layers 12 24 --span $span --weights .cache/shrunk/q$bits
# Large kernels in this part crash Apple's converter on some devices, so they
# are cut into pieces of at most 4 MB. The answers stay exactly the same.
make depth --depth --bits 8 --piece 4
for part in in pass; do
    rm -rf .cache/app/lanes/depth-$part-2.mlmodelc
    mv .cache/app/lanes/depth-$part.mlmodelc .cache/app/lanes/depth-$part-2.mlmodelc
done
for part in coreml/CodecDecoder-fp16.mlmodelc assets; do
    mkdir -p "$(dirname .cache/app/$part)"; ln -sfn "$PWD/.cache/model/$part" .cache/app/$part
done
du -shL .cache/app
