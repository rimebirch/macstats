#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -s) != Darwin ]]; then
    echo "请在 macOS 上运行。" >&2
    exit 1
fi
# 在临时目录中构建，编译或签名失败时保留上一版。
mkdir -p build
tmp=$(mktemp -d build/.macstats.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
app="$tmp/MacStats.app"
bin="$app/Contents/MacOS/macstats"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
plutil -lint Info.plist
cp Info.plist "$app/Contents/"
cp assets/AppIcon.icns "$app/Contents/Resources/"
xcrun swiftc -swift-version 6 -Osize -framework Cocoa -framework IOKit -target "$(uname -m)-apple-macosx26.0" MacStats.swift -o "$bin"
xcrun strip -x "$bin"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
out=build/MacStats.app
if [[ -e "$out" ]]; then
    test "$(plutil -extract CFBundleIdentifier raw -o - "$out/Contents/Info.plist")" = local.macstats.MacStats || exit 1
    mv "$out" "$tmp/previous.app"
fi
if ! mv "$app" "$out"; then
    if [[ -d "$tmp/previous.app" ]]; then mv "$tmp/previous.app" "$out"; fi
    exit 1
fi
du -sh "$out"
