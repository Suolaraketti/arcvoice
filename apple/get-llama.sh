#!/bin/sh
# Downloads llama.cpp's official Apple library, which runs the natural voice
# (LFM3-Audio, see ArcVoice/Services/NaturalVoice.swift), into the ignored
# Frameworks folder. About 280 MB unpacked. It has builds for iPhone and Mac
# but none for the iPhone simulator, where the natural voice is left out.
set -e
VERSION=b13435
cd "$(dirname "$0")/Frameworks"
[ -d llama.xcframework ] && { echo "llama.xcframework is already here"; exit 0; }
curl -L -o llama.zip "https://github.com/ggml-org/llama.cpp/releases/download/$VERSION/llama-$VERSION-xcframework.zip"
unzip -q -o llama.zip
mv build-apple/llama.xcframework .
rm -rf llama.zip build-apple
