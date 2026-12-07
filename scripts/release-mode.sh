#!/usr/bin/env bash

select_release_mode() {
  local requested_identity="$1"
  local allow_unsigned="$2"

  IDENTITY="$requested_identity"
  NOTARIZE=1
  if [ -n "$IDENTITY" ]; then return 0; fi
  if [ "$allow_unsigned" = "1" ]; then
    echo "==> No Developer ID certificate; producing an ad-hoc signed prototype"
    IDENTITY="-"
    NOTARIZE=0
    return 0
  fi
  echo "ERROR: No Developer ID Application certificate found." >&2
  echo "Set ALLOW_UNSIGNED=1 for a local prototype release." >&2
  return 1
}
