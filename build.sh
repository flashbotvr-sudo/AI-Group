#!/bin/bash
# Makes AI-Group-Chat.ipa without a signature. Sideloadly or AltStore signs it with your Apple ID.
set -euo pipefail
cd "$(dirname "$0")"
APP=out/Payload/AIGroupChat.app; rm -rf out; mkdir -p "$APP"
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun --sdk iphoneos swiftc -swift-version 5 -O -parse-as-library -module-name AIGroupChat -target arm64-apple-ios16.4 -sdk "$SDK" -framework UIKit -framework WebKit App.swift -o "$APP/AIGroupChat"
cp ../page.html icon*.png "$APP/"
plutil -convert binary1 -o "$APP/Info.plist" Info.plist
printf 'APPL????' > "$APP/PkgInfo"
(cd out && zip -qry ../../AI-Group-Chat.ipa Payload)
echo "made AI-Group-Chat.ipa"
