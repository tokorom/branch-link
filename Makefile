SWIFT ?= swift
INSTALL_DIR ?= $(HOME)/.local/bin

BUILD_ARGS := --scratch-path build
RELEASE_ARGS := $(BUILD_ARGS) --configuration release
ARCHIVE := dist/branchlink-macos-$(shell uname -m).tar.gz

bump_type=minor
deploy_branch=deploy

app_name := "branch-link"
github_repo := "tokorom/$(app_name)"
github_token := "${GITHUB_TOKEN}"

changelog := "./Changelog.txt"
xcconfig := "./Version.xcconfig"
increment_version_script := "./scripts/increment_version.zsh"
build_number_key := "APP_BUILD_NUMBER"
marketing_version_key := "APP_VERSION"

github_release_script := "./scripts/github_release.zsh"

bin_path := "./bin/branchlink"

build_number = $$(zsh -c "source $(increment_version_script) && get_build_number $(xcconfig) $(build_number_key)")
marketing_version = $$(zsh -c "source $(increment_version_script) && get_marketing_version $(xcconfig) $(marketing_version_key)")

.PHONY: build install uninstall release test clean bump_version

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

bump_version:
	@set -e; \
		draft="$$(mktemp "$${TMPDIR:-/tmp}/branchlink-changelog.XXXXXX")"; \
		trap 'rm -f "$$draft"' EXIT; \
		if branchlink commit --show --last-branch > "$$draft" 2>/dev/null && [ -s "$$draft" ]; then \
			cat "$$draft" > $(changelog); \
		fi
	${EDITOR} $(changelog)
	git add $(changelog)
	git commit -m "Update changelog" || true
	zsh -c "source $(increment_version_script) && increment_marketing_version $(xcconfig) $(marketing_version_key) $(bump_type)"
	zsh -c "source $(increment_version_script) && increment_build_number $(xcconfig) $(build_number_key)"
	git add $(xcconfig)
	git commit -m "Bump up app version to $(marketing_version) ($(build_number))" || true
	@if command -v branchlink >/dev/null 2>&1; then \
		branchlink meta version "$(marketing_version)" --last-branch; \
	fi
	git push origin @

deploy: build bump_version
	zsh -c "source $(github_release_script) && github_release $(github_repo) $(marketing_version) $(github_token) $(changelog) $(bin_path)"

