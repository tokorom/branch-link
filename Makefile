SWIFT ?= swift
INSTALL_DIR ?= $(HOME)/.local/bin

BUILD_ARGS := --scratch-path build
RELEASE_ARGS := $(BUILD_ARGS) --configuration release
ARCHIVE := dist/branchlink-macos-$(shell uname -m).tar.gz

.PHONY: build install uninstall release test clean

build:
	$(SWIFT) build $(RELEASE_ARGS) --product branchlink
	mkdir -p bin
	@set -e; \
		products="$$($(SWIFT) build $(RELEASE_ARGS) --show-bin-path)"; \
		install -m 755 "$$products/branchlink" bin/branchlink

install: build
	mkdir -p "$(INSTALL_DIR)"
	install -m 755 bin/branchlink "$(INSTALL_DIR)/branchlink"

uninstall:
	rm -f -- "$(INSTALL_DIR)/branchlink"

release: build
	mkdir -p dist
	@set -e; \
		archive="$$(mktemp dist/.branchlink.XXXXXX)"; \
		trap 'rm -f "$$archive"' EXIT; \
		COPYFILE_DISABLE=1 tar -czf "$$archive" -C bin branchlink; \
		chmod 644 "$$archive"; \
		mv -f "$$archive" "$(ARCHIVE)"
	@printf '%s\n' "$(ARCHIVE)"

test:
	$(SWIFT) test $(BUILD_ARGS)

clean:
	rm -rf -- build bin dist
