#!/bin/zsh
# dev_install.sh — build VeriCarry and deploy to build/VeriCarry.app (dev entry point).
# Usage: tools/dev_install.sh [--release]
# Flow: xcodebuild (product lands in DerivedData) → copy to build/VeriCarry.app.
# Quit the old instance first (two instances share port 8000 and cross the streams).
set -e
cd "$(dirname "$0")/.."

CONFIG=Debug
[ "$1" = "--release" ] && CONFIG=Release

xcodebuild -project VeriCarry.xcodeproj \
    -scheme VeriCarry \
    -configuration "$CONFIG" \
    -destination 'platform=macOS' \
    build 2>&1 | grep -E "error:|BUILD (SUCCEEDED|FAILED)" | tail -3

BUILT=$(xcodebuild -project VeriCarry.xcodeproj \
    -scheme VeriCarry \
    -configuration "$CONFIG" \
    -destination 'platform=macOS' \
    -showBuildSettings 2>/dev/null | awk '/ BUILT_PRODUCTS_DIR = /{print $3; exit}')

rm -rf build/VeriCarry.app
cp -R "$BUILT/VeriCarry.app" build/VeriCarry.app

echo "✅ build/VeriCarry.app ($CONFIG) — 先退出旧实例，然后: open build/VeriCarry.app"
