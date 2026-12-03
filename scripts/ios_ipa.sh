#!/bin/bash
# Pack a device build as an IPA for AltStore, SideStore or Sideloadly, which re-sign it with your
# own Apple ID. The ad-hoc signature here only carries the entitlements to ask for.
#   scripts/ios_ipa.sh [PAIN.app] [PAIN.ipa]
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:-$here/build-iphoneos/PAIN.app}"
out="${2:-$here/build-iphoneos/PAIN.ipa}"
case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/Payload"
cp -R "$app" "$work/Payload/PAIN.app"
strip -S -x "$work/Payload/PAIN.app/PAIN"
codesign --force --sign - --entitlements "$here/ios/PAIN.entitlements" "$work/Payload/PAIN.app"
codesign --verify --strict "$work/Payload/PAIN.app"
rm -f "$out"
(cd "$work" && zip -qry "$out" Payload)
ls -lh "$out"
