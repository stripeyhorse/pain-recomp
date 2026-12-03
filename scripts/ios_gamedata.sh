#!/bin/bash
# Make the GameData folder the iPhone app reads, from your own prepared dump (scripts/prepare_deploy.sh first).
#   GAME_DIR=<dump>/PS3_GAME HDD0_ROOT=<hdd0> scripts/ios_gamedata.sh [output folder]
# The default output is build-iphoneos/GameData, where scripts/ios_install.sh finds it.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
game="${GAME_DIR:?set GAME_DIR to the PS3_GAME folder of your dump}"
hdd0="${HDD0_ROOT:-$here/../hdd0}"
modules="${PAIN_LEVELSCRIPT_DIR:-$here/prx/generated/full}/modules"
out="${1:-$here/build-iphoneos/GameData}"
elf="$game/USRDIR/EBOOT.elf"
want=411d00aa3809706376bc8fe55e309844310e37e69152bdbb15627be5833fe40b   # BCES00548 01.00, decrypted

for need in "$elf" "$hdd0/game/BCES00548/USRDIR/CacheFlags/CacheDone.flg" "$modules"; do
  [ -e "$need" ] || { echo "missing $need: run scripts/prepare_deploy.sh first" >&2; exit 1; }
done
have="$({ sha256sum "$elf" 2> /dev/null || shasum -a 256 "$elf"; } | cut -d' ' -f1)"
[ "$have" = "$want" ] || { echo "$elf is not BCES00548 01.00 (SHA-256 $have)" >&2; exit 1; }

mkdir -p "$out/PS3_GAME" "$out/hdd0/game/BCES00548" "$out/levels/modules"
rsync -rt "$game/" "$out/PS3_GAME/"
rsync -rt "$hdd0/game/BCES00548/" "$out/hdd0/game/BCES00548/"
rsync -rt "$modules/" "$out/levels/modules/"
cp -p "$elf" "$out/EBOOT.elf"
du -sh "$out"
