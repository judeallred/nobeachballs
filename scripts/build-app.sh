#!/usr/bin/env bash
# Builds "build/No Beachballs.app" (release).
#
#   UNIVERSAL=1           build for Apple silicon and Intel (default: this Mac's architecture)
#   VERSION=x.y.z         stamp this version into the app (default: the one in Resources/Info.plist)
#   CODESIGN_IDENTITY=…   sign with this identity and the hardened runtime, ready to notarize
#                         (default: the local self-signed identity from scripts/setup-local-signing.sh
#                         if it has been set up, else ad-hoc)
#   LOCAL_SIGN_IDENTITY=…, LOCAL_SIGN_KEYCHAIN=…, LOCAL_SIGN_KEYCHAIN_PASSWORD=…
#                         locate the local identity; see scripts/setup-local-signing.sh
set -euo pipefail
cd "$(dirname "$0")/.."

ARCH_FLAGS=()
if [ "${UNIVERSAL:-}" = 1 ]; then ARCH_FLAGS=(--arch arm64 --arch x86_64); fi

swift build -c release --product nobeachballs ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN="$(swift build -c release --show-bin-path ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"})/nobeachballs"
APP="build/No Beachballs.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/nobeachballs"
cp Resources/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${GITHUB_RUN_NUMBER:-1}" "$APP/Contents/Info.plist"
if [ -n "${VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
fi

ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET"
swift scripts/make-icon.swift "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

LOCAL_IDENTITY="${LOCAL_SIGN_IDENTITY:-No Beachballs Local Signing}"
LOCAL_KEYCHAIN="${LOCAL_SIGN_KEYCHAIN:-$HOME/Library/Keychains/nobeachballs-signing.keychain-db}"
LOCAL_KEYCHAIN_PW="${LOCAL_SIGN_KEYCHAIN_PASSWORD:-$HOME/.config/nobeachballs/signing-keychain-password}"
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP"
elif [ -f "$LOCAL_KEYCHAIN" ] && [ -f "$LOCAL_KEYCHAIN_PW" ]; then
  # A stable self-signed identity (in its own keychain, so signing never prompts) keeps the
  # app's code identity the same across rebuilds, so launch-at-login and privacy permissions
  # survive reinstalling.
  security unlock-keychain -p "$(cat "$LOCAL_KEYCHAIN_PW")" "$LOCAL_KEYCHAIN"
  # codesign only finds identities in keychains on the user search list.
  SEARCH_LIST=()
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"; line="${line#\"}"; line="${line%\"}"
    [ -n "$line" ] && SEARCH_LIST+=("$line")
  done < <(security list-keychains -d user)
  if [[ " ${SEARCH_LIST[*]} " != *" $LOCAL_KEYCHAIN "* ]]; then
    security list-keychains -d user -s "${SEARCH_LIST[@]}" "$LOCAL_KEYCHAIN"
  fi
  # Self-signed certs aren't trusted, so codesign only accepts them by SHA-1 hash, not by name.
  LOCAL_HASH="$(security find-certificate -c "$LOCAL_IDENTITY" -Z "$LOCAL_KEYCHAIN" | awk '/SHA-1/ {print $NF}')"
  codesign --force --keychain "$LOCAL_KEYCHAIN" --sign "$LOCAL_HASH" "$APP"
else
  codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/nobeachballs"))"
