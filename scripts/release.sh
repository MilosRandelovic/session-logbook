#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/common.sh
source scripts/release-mode.sh

ALLOW_UNSIGNED="${ALLOW_UNSIGNED:-0}"
# Made once on a Mac with `xcrun notarytool store-credentials Logbook-notary`. One with the earlier name can be passed in instead.
NOTARY_PROFILE="${NOTARY_PROFILE:-Logbook-notary}"
detected_identity="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/{print $2; exit}')}"
select_release_mode "$detected_identity" "$ALLOW_UNSIGNED"

assemble_bundle

if [ "$NOTARIZE" = "1" ]; then
  SIGN_ARGS=(--force --options runtime --timestamp --sign "$IDENTITY")
else
  SIGN_ARGS=(--force --sign -)
fi

echo "==> Code-signing"
codesign "${SIGN_ARGS[@]}" "$APP/Contents/MacOS/$MCP_NAME"
codesign "${SIGN_ARGS[@]}" "$APP/Contents/MacOS/$APP_NAME"
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

ZIP="$APP_NAME.zip"
rm -f "$ZIP"
/usr/bin/ditto -c -k --keepParent "$APP" "$ZIP"

if [ "$NOTARIZE" = "1" ]; then
  echo "==> Submitting to Apple notary service"
  if [ -n "${NOTARY_APPLE_ID:-}" ]; then
    xcrun notarytool submit "$ZIP" --apple-id "$NOTARY_APPLE_ID" \
      --team-id "$NOTARY_TEAM_ID" --password "$NOTARY_PASSWORD" --wait
  else
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  fi
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  rm -f "$ZIP"
  /usr/bin/ditto -c -k --keepParent "$APP" "$ZIP"
fi

SHA="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
CASK="${TAP_CASK:-../homebrew-session-logbook/Casks/session-logbook.rb}"
if [ -f "$CASK" ]; then
  /usr/bin/sed -i '' -E "s/^  version \".*\"/  version \"$SHORT_VERSION\"/" "$CASK"
  /usr/bin/sed -i '' -E "s/^  sha256 \".*\"/  sha256 \"$SHA\"/" "$CASK"
  echo "==> Updated $CASK"
fi

echo "==> Release artifact: $(pwd)/$ZIP"
echo "    version: $SHORT_VERSION"
echo "    sha256:  $SHA"
