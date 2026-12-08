# Session Logbook Makefile

.PHONY: all build test coverage format lint app release clean help

# The sources both format and lint operate on, named once so the two cannot drift apart.
FORMAT_PATHS = Package.swift Sources Tests

# Default target
all: build

# Build the app and MCP server
build:
	swift build

# Run the test suite. Each test runs in a worker process of its own, and an import the test target
# does not declare fails the build.
test:
	swift test --parallel --explicit-target-dependency-import-check error

# Run the test suite and enforce the coverage thresholds (what CI runs)
coverage:
	./scripts/coverage.sh

# Format the sources in place
format:
	swift format --in-place --recursive $(FORMAT_PATHS)

# The check CI runs. --strict is what makes a finding fail: plain `lint` reports problems and
# still exits 0. Not every finding is fixable by `make format` — the documentation-comment
# rules need editing by hand.
lint:
	swift format lint --strict --recursive $(FORMAT_PATHS)

# Build Session Logbook.app for local use (ad-hoc signed)
app:
	./scripts/build-app.sh

# Build a distributable release and update the Homebrew cask
release:
	./scripts/release.sh

# Clean build artifacts
clean:
	rm -rf .build "Session Logbook.app" SessionLogbook.zip

# Show help
help:
	@echo "Available targets:"
	@echo "  build    - Build the app and MCP server"
	@echo "  test     - Run the test suite"
	@echo "  coverage - Run tests and enforce coverage thresholds"
	@echo "  format   - Format the sources in place"
	@echo "  lint     - Check formatting and lint rules (what CI runs)"
	@echo "  app      - Build Session Logbook.app (ad-hoc signed, local use)"
	@echo "  release  - Build a distributable release and update the cask"
	@echo "  clean    - Clean build artifacts"
	@echo "  help     - Show this help"
