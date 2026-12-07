#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/common.sh

assemble_bundle

echo "==> Code-signing (ad-hoc)"
codesign --force --sign - "$APP/Contents/MacOS/$MCP_NAME"
codesign --force --sign - "$APP/Contents/MacOS/$APP_NAME"
codesign --force --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> Done: $APP"
echo "    Launch with: open \"$APP\""
