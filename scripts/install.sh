#!/bin/bash
# Copies the plugin into REAPER's UserPlugins folder. Restart REAPER afterwards.
set -euo pipefail
cd "$(dirname "$0")/.."
dir="${1:-$HOME/Library/Application Support/REAPER/UserPlugins}"
mkdir -p "$dir"
cp build/reaper_mep_mpe.dylib "$dir/reaper_mep_mpe.dylib"
xattr -d com.apple.quarantine "$dir/reaper_mep_mpe.dylib" 2>/dev/null || true
echo "Installed in $dir. Restart REAPER."
