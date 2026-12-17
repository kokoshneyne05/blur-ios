#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
products="${RUNNER_TEMP:-$PWD/build}/BLUR-DerivedData/Build/Products/Release-iphoneos"
app=$(find "$products" -type d -name BLUR.app -prune -print)
test -d "$app"
plist="$app/Info.plist"
plutil -lint "$plist" "$app/PrivacyInfo.xcprivacy"
value() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist"; }
test "$(value CFBundleIdentifier)" = com.personal.blurlauncher
test "$(value CFBundleShortVersionString)" = 1.0.0
test "$(value CFBundleVersion)" = "${GITHUB_RUN_NUMBER:-1}"
test "$(value MinimumOSVersion)" = 27.0
test "$(value DTPlatformName)" = iphoneos
test "$(value CFBundleExecutable)" = BLUR
test -s "$app/Assets.car"
test -x "$app/BLUR"
test -s "$app/BLUR"
test "$(lipo -archs "$app/BLUR")" = arm64
otool -L "$app/BLUR" > "$products/linked.txt"
cat "$products/linked.txt"
grep -q 'WebKit.framework/WebKit' "$products/linked.txt"
grep -q 'UIKit.framework/UIKit' "$products/linked.txt"
while read -r dependency; do
    test -s "$app/Frameworks/${dependency#@rpath/}" || {
        echo "Missing embedded framework $dependency" >&2
        exit 1
    }
done < <(awk '$1 ~ /^@rpath\// && $1 !~ /^@rpath\/libswift/ {print $1}' "$products/linked.txt")
stage=$(mktemp -d)
mkdir -p "$stage/Payload" dist
ditto "$app" "$stage/Payload/BLUR.app"
gh release download v1.0.0-build.10.1-online -R kokoshneyne05/blur-ios -p BLUR.ipa -D "$stage/previous"
python3 Scripts/configure_online.py "$stage/previous/BLUR.ipa" "$stage/Payload/BLUR.app"
(cd "$stage" && /usr/bin/zip -qry BLUR.ipa Payload)
mv "$stage/BLUR.ipa" dist/BLUR.ipa
cd dist
unzip -tq BLUR.ipa
python3 - <<'PY'
import plistlib, zipfile
with zipfile.ZipFile("BLUR.ipa") as z:
    base = "Payload/BLUR.app/"
    assert all(n == "Payload/" or n.startswith(base) for n in z.namelist())
    assert not any(n.endswith((".html",".mjs",".swift",".c")) or "/Fixture/" in n for n in z.namelist())
    assert z.read(base+"BLURRaceServer.txt").decode() == plistlib.loads(z.read(base+"Info.plist"))["BLURRaceServer"]
    assert z.getinfo(base+"BLUR").external_attr >> 16 & 0o111
    assert z.getinfo(base+"Assets.car").file_size > 0
    assert plistlib.loads(z.read(base+"Info.plist"))["CFBundleExecutable"] == "BLUR"
PY
shasum -a 256 BLUR.ipa > BLUR.ipa.sha256
shasum -a 256 -c BLUR.ipa.sha256
{
    echo "sha=$(awk '{print $1}' BLUR.ipa.sha256)"
    echo "size=$(stat -f %z BLUR.ipa)"
} | tee -a "${GITHUB_OUTPUT:-/dev/null}"
