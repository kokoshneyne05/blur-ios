#!/bin/bash
set -eu
cd "$(dirname "$0")"
: "${ANDROID_HOME:?Use Android SDK 35}" "${KEYSTORE:?Set path to your private Android keystore}" "${BLUR_IPA:?Set path to BLUR 14.1 IPA}"
tools="$ANDROID_HOME/build-tools/35.0.0"
export PATH="$tools:$PATH"
sdk="$ANDROID_HOME/platforms/android-35/android.jar"
mkdir -p build/assets build/classes build/dex
unzip -p "$BLUR_IPA" Payload/BLUR.app/BLURRaceServer.txt >build/assets/online
test -s build/assets/online
aapt2 compile --dir res -o build/res.zip
aapt2 link -I "$sdk" --manifest AndroidManifest.xml -A build/assets --java build -o build/base.apk build/res.zip
javac -encoding UTF-8 -source 8 -target 8 -bootclasspath "$sdk:$tools/core-lambda-stubs.jar" -d build/classes src/*.java build/com/personal/blurlauncher/R.java
d8 --min-api 26 --lib "$sdk" --output build/dex build/classes/com/personal/blurlauncher/*.class
zip -qj build/base.apk build/dex/classes.dex
zipalign -f 4 build/base.apk build/aligned.apk
apksigner sign --ks "$KEYSTORE" --out build/BLUR.apk build/aligned.apk
apksigner verify --verbose build/BLUR.apk
