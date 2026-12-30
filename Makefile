# GUI-launched hooks can have a PATH that omits Homebrew.
SWIFTLINT ?= $(or $(shell command -v swiftlint),$(firstword $(wildcard /opt/homebrew/bin/swiftlint /usr/local/bin/swiftlint)),swiftlint)

.PHONY: lint lint-ci linux-runtime

lint:
	$(SWIFTLINT) lint --config .swiftlint.yml --quiet --no-cache

lint-ci:
	$(SWIFTLINT) lint --config .swiftlint.yml --reporter github-actions-logging --quiet --no-cache

# Build a test archive for the server's CPU, e.g. make linux-runtime ARCH=x86_64
linux-runtime:
	@bash Runtime/ci/local.sh
