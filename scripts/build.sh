#!/bin/bash
# Builds build/reaper_mep_mpe.dylib (Apple Silicon + Intel). Needs Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p third_party build
[ -d third_party/reaper-sdk ] || git clone --depth 1 https://github.com/justinfrankel/reaper-sdk.git third_party/reaper-sdk
[ -d third_party/WDL ] || git clone --depth 1 https://github.com/justinfrankel/WDL.git third_party/WDL
[ -e third_party/reaper-sdk/WDL ] || ln -s ../WDL/WDL third_party/reaper-sdk/WDL
clang++ -std=c++17 -O2 -fno-objc-arc -Wall -Wno-unused-parameter -Wno-unused-function \
  -dynamiclib -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
  -Ithird_party/reaper-sdk/sdk -Isrc src/mep_mpe.mm -framework Cocoa \
  -o build/reaper_mep_mpe.dylib
codesign --force --sign - build/reaper_mep_mpe.dylib
echo "Built build/reaper_mep_mpe.dylib"
