#!/usr/bin/env bash
set -euo pipefail

script_directory="$(cd "$(dirname "$0")" && pwd)"
repository_root="$(dirname "$script_directory")"
cd "$repository_root"

swift test --parallel --enable-code-coverage --explicit-target-dependency-import-check error

coverage_json="$(swift test --show-codecov-path)"
coverage_directory="$(dirname "$coverage_json")"
build_directory="$(dirname "$coverage_directory")"
profile="$coverage_directory/default.profdata"
# SwiftPM names the test bundle after the test target or after the package, depending on its build system.
# When both exist, the newer one is the current build: -nt is also true when only the package-named bundle exists.
test_binary="$build_directory/SessionLogbookTests.xctest/Contents/MacOS/SessionLogbookTests"
package_test_binary="$build_directory/SessionLogbookPackageTests.xctest/Contents/MacOS/SessionLogbookPackageTests"
if [[ "$package_test_binary" -nt "$test_binary" ]]; then
  test_binary="$package_test_binary"
fi
mcp_binary="$build_directory/session-logbook-mcp"

for required_file in "$profile" "$test_binary" "$mcp_binary"; do
  if [[ ! -e "$required_file" ]]; then
    echo "error: coverage input is missing: $required_file" >&2
    exit 1
  fi
done

coverage_temporary_directory="$(mktemp -d "${TMPDIR:-/tmp}/session-logbook-coverage.XXXXXX")"
trap 'rm -rf "$coverage_temporary_directory"' EXIT

logic_report="$coverage_temporary_directory/logic.json"
mcp_report="$coverage_temporary_directory/mcp.json"

xcrun llvm-cov export "$test_binary" \
  -instr-profile="$profile" \
  -summary-only \
  -ignore-filename-regex='(^|/)(Tests|\.build)/|/Sources/(LogbookLive|SessionLogbookLauncher|SessionLogbookMCPLauncher)/|/Sources/SessionLogbook/(AboutView|ContentView|IntegrationsView)\.swift' \
  > "$logic_report"

xcrun llvm-cov export "$mcp_binary" \
  -instr-profile="$profile" \
  -summary-only \
  -ignore-filename-regex='(^|/)(Tests|\.build)/|/Sources/(LogbookCore|LogbookLive|SessionLogbook|SessionLogbookLauncher|SessionLogbookMCPLauncher)/' \
  > "$mcp_report"

"$script_directory/check-coverage.sh" "Core and application model" "$logic_report" 90 90 90
"$script_directory/check-coverage.sh" "MCP server" "$mcp_report" 90 90 90
