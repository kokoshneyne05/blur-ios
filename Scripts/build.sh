#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
project=BLUR.xcodeproj
scheme=BLUR
derived="${RUNNER_TEMP:-$PWD/build}/BLUR-DerivedData"
plutil -lint "$project/project.pbxproj" BLUR/Info.plist BLUR/PrivacyInfo.xcprivacy
test -s "$project/xcshareddata/xcschemes/$scheme.xcscheme"
xcodebuild -list -project "$project" -json > schemes.json
python3 -c 'import json; assert "BLUR" in json.load(open("schemes.json"))["project"]["schemes"]'
args=(-project "$project" -scheme "$scheme" -derivedDataPath "$derived")
xcodebuild "${args[@]}" -resolvePackageDependencies
xcodebuild "${args[@]}" -configuration Release -sdk iphoneos \
    -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" CURRENT_PROJECT_VERSION="${GITHUB_RUN_NUMBER:-1}" build
