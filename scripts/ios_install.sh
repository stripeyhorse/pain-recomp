#!/bin/bash
# Sign PAIN.ipa with the Apple account in Xcode (a free one will do), install it on the connected iPhone and copy the
# GameData folder that sits beside the IPA. Run it again to renew the signature or after a new build.
#   ios_install.sh [PAIN.ipa]
# Once, in Xcode: Settings > Apple Accounts > add your account. On the phone: Developer Mode on, this Mac trusted.
# PAIN_TEAM picks the team when the account has several, PAIN_DEVICE the phone, PAIN_BUNDLE_ID another app ID.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
ipa="${1:-$here/PAIN.ipa}"
[ -f "$ipa" ] || ipa="$here/../build-iphoneos/PAIN.ipa"
[ -f "$ipa" ] || { echo "no PAIN.ipa" >&2; exit 1; }
data="$(cd "$(dirname "$ipa")" && pwd)/GameData"
xcodebuild -version > /dev/null || { echo "open Xcode once and let it finish installing, then: sudo xcode-select -s /Applications/Xcode.app" >&2; exit 1; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The team ID is in the signing certificate, or else in the team list Xcode keeps in its settings.
defaults export com.apple.dt.Xcode "$work/xcode.plist" 2> /dev/null || true
security find-certificate -a -c "Apple Development" -p > "$work/certs.pem" 2> /dev/null || true
team="${PAIN_TEAM:-$(python3 - "$work" <<'P'
import plistlib, re, subprocess, sys
work, teams = sys.argv[1], []
for pem in re.findall(r"-----BEGIN.*?END CERTIFICATE-----", open(work + "/certs.pem").read(), re.S):
    r = subprocess.run(["openssl", "x509", "-noout", "-subject", "-checkend", "0"], input=pem, capture_output=True, text=True)
    if r.returncode == 0: teams += re.findall(r"OU ?= ?([A-Z0-9]{10})\b", r.stdout)
def walk(v):
    if isinstance(v, dict):
        for k, x in v.items():
            if k.lower() in ("teamid", "teamidentifier") and isinstance(x, str) and re.fullmatch(r"[A-Z0-9]{10}", x): teams.append(x)
            walk(x)
    elif isinstance(v, list):
        for x in v: walk(x)
try: walk(plistlib.load(open(work + "/xcode.plist", "rb")))
except Exception: pass
print(teams[0] if teams else "")
P
)}"
[ -n "$team" ] || { echo "No signing certificate yet. In Xcode > Settings > Apple Accounts > your account > Personal Team," \
  "choose Manage Certificates, then + > Apple Development. Then run this again." >&2; exit 1; }
echo "Team $team"

xcrun devicectl list devices --json-output "$work/devices.json" > /dev/null
device="$(python3 - "$work/devices.json" "${PAIN_DEVICE:-}" <<'P'
import json, re, sys
found, devices = [], json.load(open(sys.argv[1]))["result"]["devices"]
def d_transport(udid):
    return next(d.get("connectionProperties", {}).get("transportType") for d in devices if d["hardwareProperties"].get("udid") == udid)
for d in devices:
    h, name = d["hardwareProperties"], d["deviceProperties"].get("name", "")
    if sys.argv[2] in (name, h.get("udid")) if sys.argv[2] else h.get("reality") == "physical" and h.get("platform") == "iOS":
        found.append((d.get("connectionProperties", {}).get("tunnelState") == "unavailable", h, name))
if not found: sys.exit("No iPhone found. Plug it in, unlock it and tap Trust.")
_, h, name = sorted(found, key=lambda f: f[0])[0]
model = re.match(r"iPhone(\d+),", h.get("productType", ""))
if not model or int(model[1]) < 19:
    sys.exit(f"{name} is an {h.get('marketingName', h.get('productType'))}. This build needs an A20: an iPhone 18 or iPhone Duo.")
print(h["udid"])
wired = d_transport(h["udid"]) == "wired"
print(f"{name}, {h.get('marketingName')}" + ("" if wired else " (over Wi-Fi: plug in the cable for a faster, steadier copy)"), file=sys.stderr)
P
)"

ditto -xk "$ipa" "$work"
app="$work/Payload/PAIN.app"
id="${PAIN_BUNDLE_ID:-$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")}"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier $id" "$app/Info.plist"
codesign -d --entitlements "$work/wanted.entitlements" --xml "$app" 2> /dev/null

# Xcode only makes a provisioning profile for a project, so build an empty app with the same ID and entitlements.
mkdir -p "$work/Stub.xcodeproj"
echo 'int main(void) { return 0; }' > "$work/main.c"
cat > "$work/Stub.xcodeproj/project.pbxproj" <<X
// !\$*UTF8*\$!
{ archiveVersion = 1; objectVersion = 56; rootObject = P0; classes = {}; objects = {
  P0 = { isa = PBXProject; buildConfigurationList = L0; compatibilityVersion = "Xcode 14.0"; mainGroup = G0;
         targets = (T0); attributes = { TargetAttributes = { T0 = { ProvisioningStyle = Automatic; }; }; }; };
  G0 = { isa = PBXGroup; children = (F0, F1); sourceTree = "<group>"; };
  F0 = { isa = PBXFileReference; lastKnownFileType = sourcecode.c.c; path = main.c; sourceTree = "<group>"; };
  F1 = { isa = PBXFileReference; explicitFileType = wrapper.application; path = Stub.app; sourceTree = BUILT_PRODUCTS_DIR; };
  B0 = { isa = PBXBuildFile; fileRef = F0; };
  S0 = { isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (B0); runOnlyForDeploymentPostprocessing = 0; };
  T0 = { isa = PBXNativeTarget; name = Stub; productName = Stub; productReference = F1; buildConfigurationList = L1;
         productType = "com.apple.product-type.application"; buildPhases = (S0); buildRules = (); dependencies = (); };
  L0 = { isa = XCConfigurationList; buildConfigurations = (C0); defaultConfigurationName = Release; };
  L1 = { isa = XCConfigurationList; buildConfigurations = (C1); defaultConfigurationName = Release; };
  C0 = { isa = XCBuildConfiguration; name = Release; buildSettings = { SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 26.0; }; };
  C1 = { isa = XCBuildConfiguration; name = Release; buildSettings = { PRODUCT_NAME = Stub; GENERATE_INFOPLIST_FILE = YES;
         PRODUCT_BUNDLE_IDENTIFIER = "$id"; DEVELOPMENT_TEAM = "$team"; CODE_SIGN_STYLE = Automatic;
         CODE_SIGN_IDENTITY = "Apple Development"; CODE_SIGN_ENTITLEMENTS = wanted.entitlements; }; };
}; }
X
profile() {
  (cd "$work" && xcodebuild -project Stub.xcodeproj -scheme Stub -configuration Release -destination "id=$device" \
     -derivedDataPath "$work/derived" -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
     ${XCODEBUILD_ARGS:-} build > "$work/xcodebuild.log" 2>&1)
}
echo "Asking Apple for a signing profile..."
ok=1; profile || ok=
if [ -z "$ok" ] && grep -q "do not support the" "$work/xcodebuild.log"; then
  grep -o "do not support the.*capabilit[a-z]*" "$work/xcodebuild.log" | sort -u
  echo "Trying again without it..."
  echo '<plist version="1.0"><dict/></plist>' > "$work/wanted.entitlements"
  ok=1; profile || ok=
fi
[ -n "$ok" ] || { grep -E "error:|errSec" "$work/xcodebuild.log" | sort -u >&2 || tail -20 "$work/xcodebuild.log" >&2; exit 1; }
stub="$(find "$work/derived/Build/Products" -name Stub.app -maxdepth 2 | head -1)"
[ -f "$stub/embedded.mobileprovision" ] || { echo "Xcode made no provisioning profile" >&2; exit 1; }

cp "$stub/embedded.mobileprovision" "$app/"
codesign -d --entitlements "$work/signed.entitlements" --xml "$stub" 2> /dev/null
security cms -D -i "$stub/embedded.mobileprovision" > "$work/profile.plist"
security find-identity -v -p codesigning > "$work/identities"
identity="$(python3 - "$work/profile.plist" "$work/identities" <<'P'
import hashlib, plistlib, sys
have = open(sys.argv[2]).read()
hashes = [hashlib.sha1(c).hexdigest().upper() for c in plistlib.load(open(sys.argv[1], "rb"))["DeveloperCertificates"]]
print(next((h for h in hashes if h in have), ""))
P
)"
[ -n "$identity" ] || { echo "The signing key for this profile is not in the keychain." >&2; exit 1; }
codesign --force --sign "$identity" --entitlements "$work/signed.entitlements" "$app"
codesign --verify --strict "$app"
grep -q increased-memory-limit "$work/signed.entitlements" && echo "granted: higher memory limit" ||
  echo "NOT granted: higher memory limit"

echo "Installing..."
xcrun devicectl device install app --device "$device" "$app" | tail -3
if [ -d "$data" ]; then
  # From a local copy: a slow share stalls the transfer and the phone closes the connection.
  local="$HOME/Library/Caches/PAIN/GameData"
  mkdir -p "$local"
  echo "Copying the game data to this Mac (2.3 GB the first time)..."
  rsync -rt "$data/" "$local/"
  # devicectl skips files that are already there, so another try carries on from the last one.
  for try in 1 2 3 4 5 6; do
    echo "Copying the game data to the phone, try $try. Keep it unlocked..."
    copied=1
    caffeinate -i xcrun devicectl device copy to --device "$device" --domain-type appDataContainer --domain-identifier "$id" \
      --timeout 3600 --source "$local" --destination Documents/GameData > "$work/copy.log" 2>&1 || copied=
    [ -z "$copied" ] || break
    grep -m 2 "ERROR" "$work/copy.log" || tail -3 "$work/copy.log"
    sleep 5
  done
  [ -n "$copied" ] || { tail -20 "$work/copy.log" >&2
    echo "The copy kept failing. PAIN is installed, so copy the folder by hand: in Finder select the iPhone, open Files," \
      "and drag this folder onto PAIN: $local" >&2; open "$HOME/Library/Caches/PAIN"; exit 1; }
  xcrun devicectl device info files --device "$device" --domain-type appDataContainer --domain-identifier "$id" \
    --subdirectory Documents/GameData --no-recurse > "$work/files" 2>&1 || true
  grep -q EBOOT.elf "$work/files" || { echo "The game data did not land in Documents/GameData:" >&2; head -20 "$work/files" >&2; exit 1; }
fi
echo "Done. If the phone will not open PAIN, trust your account in Settings > General > VPN & Device Management."
