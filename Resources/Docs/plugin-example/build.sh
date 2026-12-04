#!/bin/sh
# Builds the example plugin into the layout the index expects.
#
#   ./build.sh            → hello.dylib beside this script
set -eu
cd "$(dirname "$0")"
xcrun swiftc -emit-library -module-name hello -O main.swift -o hello.dylib
echo "built $(pwd)/hello.dylib"
