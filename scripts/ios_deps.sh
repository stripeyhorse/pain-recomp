#!/bin/bash
# Build the static SDL2, glslang and SPIRV-Cross the iOS app links, on a Mac.
#   DEPS_SRC=<dir with the unpacked SDL2, glslang and SPIRV-Cross sources> \
#       scripts/ios_deps.sh iphonesimulator|iphoneos
# Installs into $IOS_PREFIX-<sdk>, where scripts/ios_build.sh looks.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
sdk="${1:?iphonesimulator|iphoneos}"
src="${DEPS_SRC:?set DEPS_SRC}"
prefix="${IOS_PREFIX:-$here/../prefix}-$sdk"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

source_dir() { find "$src" -maxdepth 1 -type d -name "$1" | sort | tail -1; }
build() {
  local name=$1 from
  from="$(source_dir "$2")"; shift 2
  [ -n "$from" ] || { echo "no $name source in $src" >&2; exit 1; }
  { cmake -S "$from" -B "$work/$name" -G Ninja \
      -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_ARCHITECTURES=arm64 \
      -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX="$prefix" -DBUILD_SHARED_LIBS=OFF -DCMAKE_MACOSX_BUNDLE=OFF "$@" &&
    cmake --build "$work/$name" -j "${JOBS:-6}" &&
    cmake --install "$work/$name"; } > "$work/$name.log" 2>&1 ||
    { tail -40 "$work/$name.log" >&2; exit 1; }
  echo "built $name"
}
build sdl "SDL*2.*" -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_TEST=OFF
build glslang "glslang*" -DENABLE_OPT=OFF -DENABLE_GLSLANG_BINARIES=OFF -DGLSLANG_TESTS=OFF -DENABLE_HLSL=ON
build spirv-cross "SPIRV-Cross*" -DSPIRV_CROSS_CLI=OFF -DSPIRV_CROSS_SHARED=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF
