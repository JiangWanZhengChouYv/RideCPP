#!/bin/sh
# Builds the plugin next to this script, where the index expects it.
set -eu
cd "$(dirname "$0")"
xcrun swiftc -emit-library -module-name midnight -O main.swift -o midnight.dylib
echo "built $(pwd)/midnight.dylib"
