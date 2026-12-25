#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "xcodegen bulunamadi. Kurmak icin: brew install xcodegen"
  exit 1
fi

rm -rf build SuperApp.xcodeproj
xcodegen generate

xcodebuild \
  -project SuperApp.xcodeproj \
  -scheme SuperApp \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  clean build

APP_PATH="build/DerivedData/Build/Products/Release-iphoneos/SuperApp.app"
mkdir -p build/Payload
cp -R "$APP_PATH" build/Payload/
(cd build && zip -qry SuperApp-unsigned.ipa Payload)

echo "Hazir: $(pwd)/build/SuperApp-unsigned.ipa"
