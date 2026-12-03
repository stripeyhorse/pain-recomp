#!/bin/bash
# Configure and build PAIN for iOS on a Mac, next to a ps3recomp checkout.
#   scripts/ios_build.sh sim      the iOS Simulator (arm64)
#   scripts/ios_build.sh device   iPhone with an A20 (iPhone 18 family, iPhone Duo)
# IOS_PREFIX holds the static SDL2, glslang and SPIRV-Cross made by scripts/ios_deps.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
case "${1:?sim|device}" in
sim)    sdk=iphonesimulator; cpu="" ;;
device) sdk=iphoneos; cpu="-mcpu=apple-a20" ;;
*) echo "unknown target $1" >&2; exit 2 ;;
esac
build="${IOS_BUILD:-$here/build-$sdk}"
prefix="${IOS_PREFIX:-$here/../prefix}-$sdk"
cmake -S "$here" -B "$build" -G Ninja \
      -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=$sdk -DCMAKE_OSX_ARCHITECTURES=arm64 \
      -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 -DCMAKE_BUILD_TYPE=Release -DCMAKE_MACOSX_BUNDLE=OFF \
      -DCMAKE_C_FLAGS="$cpu" -DCMAKE_CXX_FLAGS="$cpu" -DCMAKE_OBJC_FLAGS="$cpu" \
      -DPython3_EXECUTABLE="$(command -v python3)" \
      -DPAIN_USE_PREPARED_PPU=ON -DPORT_SPU_INPUTS= \
      -DCMAKE_PREFIX_PATH="$prefix" -DCMAKE_FIND_ROOT_PATH="$prefix" \
      -DPS3RECOMP_DIR="${PS3RECOMP_DIR:-$here/../ps3recomp}" \
      -DPAIN_LEVELSCRIPT_DIR="$here/prx/generated/full" | tail -20
cmake --build "$build" -j "${JOBS:-8}" ${TARGET:+--target "$TARGET"}
