#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/image/GmailNotifier.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources" .build
cp Resources/Info.plist "$contents/"
cp Resources/{AppIcon.icns,Menu.png} "$contents/Resources/"
version=${1#v}
if [[ "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  plutil -replace CFBundleShortVersionString -string "$version" "$contents/Info.plist"
fi

xcrun swiftc -parse-as-library Sources/{GmailMetadata,Models,MIMEParser,IMAPParser,CredentialStore,OAuth}.swift Tests/RunTests.swift -o "$work/tests"
"$work/tests"
for arch in arm64 x86_64; do
  xcrun swiftc -O -parse-as-library -target "$arch-apple-macosx14.0" Sources/*.swift -o "$work/$arch"
done
binary="$contents/MacOS/GmailNotifier"
lipo -create "$work/arm64" "$work/x86_64" -output "$binary"
lipo -archs "$binary" | grep -qw arm64
lipo -archs "$binary" | grep -qw x86_64
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict --deep "$app"
ln -s /Applications "$work/image/Applications"
hdiutil create -volname "Gmail Notifier" -srcfolder "$work/image" -format UDZO -ov .build/GmailNotifier.dmg
hdiutil verify .build/GmailNotifier.dmg
