#!/bin/bash
# VeriCarry DMG packaging (fixed for the V1.6+ release flow).
# Usage: tools/package_dmg.sh <version, e.g. 1.6>
# Requires: xcodebuild build -derivedDataPath build/release-v2.1 done
# (from v2.1 the release build root = fresh build/release-v2.1; v1.7 retired)
# Effect: stamp the bundle dirs with pack time (removes Finder showing the old
#       creation date), produce VeriCarry-v<version>.dmg and hdiutil verify.
set -e
VER="$1"
[ -z "$VER" ] && { echo "用法: $0 <版本号>"; exit 1; }
DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP="$DIR/build/release-v2.1/Build/Products/Release/VeriCarry.app"
# Signing identity (2026-10-16): explicit env wins; else discover the only
# "Apple Development" identity at runtime from the keychain — no personal ids in the tree
# (aligned with the zero-exemption audit). Zero or many matches fail loudly listing candidates.
if [ -n "${CODE_SIGN_IDENTITY:-}" ]; then
    IDENTITY="$CODE_SIGN_IDENTITY"
else
    DISCOVERED="$(security find-identity -v -p codesigning \
        | awk -F'"' '/Apple Development/ {print $2}')"
    MATCHES="$(printf '%s\n' "$DISCOVERED" | grep -c .)"
    if [ "$MATCHES" -eq 1 ]; then
        IDENTITY="$DISCOVERED"
    elif [ "$MATCHES" -eq 0 ]; then
        echo "错误: 钥匙串中无 'Apple Development' 签名身份；请设置 CODE_SIGN_IDENTITY" >&2
        exit 1
    else
        echo "错误: 钥匙串中有 $MATCHES 个 'Apple Development' 身份；请设置 CODE_SIGN_IDENTITY 为其中之一:" >&2
        printf '%s\n' "$DISCOVERED" | sed 's/^/  /' >&2
        exit 1
    fi
fi
ENTITLEMENTS="$DIR/build/release-v2.1/Build/Intermediates.noindex/VeriCarry.build/Release/VeriCarry.build/VeriCarry.app.xcent"
[ -d "$APP" ] || { echo "构建产物不存在: $APP"; exit 1; }
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/VeriCarry.app"
# Stamp bundle dir and content mtimes with pack time (Finder shows real pack time)
touch "$STAGE/VeriCarry.app"
find "$STAGE/VeriCarry.app" -exec touch {} +

# Re-sign after touching every file; ad-hoc rebuilds kept invalidating the
# Keychain ACL for cloud.api-key and turned every launch into a password prompt.
ENTITLEMENT_ARGS=()
if [ -f "$ENTITLEMENTS" ]; then
    ENTITLEMENT_ARGS=(--entitlements "$ENTITLEMENTS")
fi
codesign --force --sign "$IDENTITY" --options runtime \
    "${ENTITLEMENT_ARGS[@]}" "$STAGE/VeriCarry.app"

hdiutil create -volname VeriCarry -srcfolder "$STAGE" -format UDZO -fs APFS \
    -ov "$DIR/VeriCarry-v$VER.dmg" | tail -1
hdiutil verify "$DIR/VeriCarry-v$VER.dmg" | tail -1
echo "完成: VeriCarry-v$VER.dmg"
