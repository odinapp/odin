# Odin — use FVM-pinned Flutter/Dart (run `fvm install` first).
FLUTTER := fvm flutter
DART    := fvm dart

# Optional: `make run DEVICE=linux` or `make run ARGS='-d chrome'`
DEVICE ?=
ARGS   ?=

# `make cli-run upload ./file.txt` — extra words are CLI args, not Make targets.
ifneq (,$(filter cli-run,$(MAKECMDGOALS)))
  CLI_RUN_POSITIONAL := $(wordlist 2,$(words $(MAKECMDGOALS)),$(MAKECMDGOALS))
  ifneq (,$(strip $(CLI_RUN_POSITIONAL)))
    $(eval $(CLI_RUN_POSITIONAL):;@:)
  endif
endif

.PHONY: help get format fmt format-check analyze analyze-strict fix test check cli-get cli-analyze cli-test cli-run cli-compile build-ipa-release release-preflight release-notes-commits release-worktree release-smoke release-selftest
.DEFAULT_GOAL := help

help: ## Show this help
	@echo "Odin (FVM) — common targets"
	@echo ""
	@grep -hE '^[a-zA-Z0-9_.-]+:.*?##' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}'

# --- Dependencies ---

get: ## Resolve packages (`fvm flutter pub get`)
	@test -f .env || touch .env
	$(FLUTTER) pub get

deps: get ## Alias for `get`

upgrade: ## Upgrade dependencies (`fvm flutter pub upgrade`)
	$(FLUTTER) pub upgrade

outdated: ## List outdated packages
	$(DART) pub outdated

# --- Run ---

run: get ## Run the app (`DEVICE=linux` or `ARGS='-d macos'` to override)
	@if [ -n "$(DEVICE)" ]; then $(FLUTTER) run -d $(DEVICE) $(ARGS); else $(FLUTTER) run $(ARGS); fi

doctor: ## Flutter doctor (SDK from FVM)
	$(FLUTTER) doctor -v

# --- Quality ---

format: get ## Format Dart code (`lib/`, `test/`)
	$(DART) format lib test

fmt: format ## Alias for `format`

format-check: get ## Fail if Dart code is not formatted
	$(DART) format --output=none --set-exit-if-changed lib test

analyze: get cli-get ## Analyze the app and packages/ (infos non-fatal; matches README verify)
	$(FLUTTER) analyze --no-fatal-infos

analyze-strict: get cli-get ## Analyze with default analyzer severity (infos fatal)
	$(FLUTTER) analyze

fix: get cli-get ## Apply automated fixes (`dart fix --apply`)
	$(DART) fix --apply

# --- Tests ---

test: get ## Run tests
	$(FLUTTER) test

# --- Codegen ---

codegen: get ## Run build_runner (auto_route, etc.)
	$(DART) run build_runner build --delete-conflicting-outputs

build-runner: codegen ## Alias for `codegen`

codegen-watch: get ## build_runner in watch mode
	$(DART) run build_runner watch --delete-conflicting-outputs

# --- Android release signing ---

android-keystore: ## Create android/odin-release.keystore (interactive keytool; gitignored)
	@test ! -f android/odin-release.keystore || (echo "android/odin-release.keystore already exists; remove it first." >&2 && exit 1)
	keytool -genkey -v -keystore android/odin-release.keystore -keyalg RSA -keysize 2048 -validity 10000 -alias odin

# --- Assets / tooling ---

icons: ## Remake every launcher icon from tool/icons/*.svg (macOS, Xcode 26+)
	tool/icons/make_icons.sh

splash: get ## Regenerate native splash screens
	$(DART) run flutter_native_splash:create

# --- Clean ---

clean: ## `flutter clean`
	$(FLUTTER) clean

# --- Builds ---

build-apk-debug: get ## Debug APK
	$(FLUTTER) build apk --debug

build-apk-release: get ## Release APK (fat APK, all ABIs)
	$(FLUTTER) build apk --release

build-apk-split-release: get ## Release split APKs (one per ABI, smaller downloads)
	$(FLUTTER) build apk --release --split-per-abi

build-aab-release: get ## Release App Bundle (AAB) for Google Play
	$(FLUTTER) build appbundle --release

build-appbundle-release: build-aab-release ## Same as build-aab-release (Play Store bundle)

build-linux-debug: get ## Debug Linux binary
	$(FLUTTER) build linux --debug

build-linux-release: get ## Release Linux binary
	$(FLUTTER) build linux --release

build-macos: get ## Release macOS app
	$(FLUTTER) build macos --release

build-windows: get ## Release Windows app
	$(FLUTTER) build windows --release

fix-ios-archive-dsyms: ## Generate missing framework dSYMs inside build/ios/archive/Runner.xcarchive
	./scripts/fix_ios_archive_dsyms.sh build/ios/archive/Runner.xcarchive

build-ios-ipa-unsigned: get ## Build unsigned iOS archive+IPA from pubspec version and patch missing framework dSYMs
	@version=$$(sed -n 's/^version: //p' pubspec.yaml | head -n 1); \
	build_name=$${version%%+*}; \
	build_number=$${version##*+}; \
	$(FLUTTER) build ipa --release --build-name $$build_name --build-number $$build_number --no-codesign; \
	./scripts/fix_ios_archive_dsyms.sh build/ios/archive/Runner.xcarchive; \
	mkdir -p build/ios/ipa build/ios/unsigned-ipa/Payload; \
	rm -rf build/ios/unsigned-ipa/Payload/Runner.app; \
	cp -R build/ios/archive/Runner.xcarchive/Products/Applications/Runner.app build/ios/unsigned-ipa/Payload/Runner.app; \
	(cd build/ios/unsigned-ipa && zip -qry ../ipa/Odin-$$build_name+$$build_number-unsigned.ipa Payload); \
	echo "Built build/ios/ipa/Odin-$$build_name+$$build_number-unsigned.ipa"

build-ipa-release: get ## Signed App Store ipa from pubspec version (prism API key, team X2955Z4CKQ)
	tool/release/build_ipa.sh

# --- Release (see docs/release.md and .claude/skills/odin-release) ---

release-preflight: ## Read-only release preflight; ARGS='--ios-only --no-gates' etc.
	@tool/release/preflight.sh $(ARGS)

release-notes-commits: ## Commits since the last v* tag (input for release notes)
	@tool/release/notes_commits.sh

release-worktree: ## Create or reset the release worktree at origin/main with the key files
	@tool/release/worktree.sh

release-smoke: ## Smoke-test the production worker (BASE=http://127.0.0.1:8787 to override)
	@tool/release/smoke.sh $(BASE)

release-selftest: ## Offline self-check of tool/release
	@tool/release/selftest.sh

# --- CI-style pipeline ---

check: format-check analyze test ## format (check only) + analyze + test

# --- Odin CLI ---

cli-get: ## Resolve packages for odin_core + odin_cli
	cd packages/odin_core && $(DART) pub get
	cd packages/odin_cli && $(DART) pub get

cli-analyze: cli-get ## Analyze odin_core + odin_cli
	cd packages/odin_core && $(DART) analyze
	cd packages/odin_cli && $(DART) analyze

cli-test: cli-get ## Run odin_core tests
	cd packages/odin_core && $(DART) test

cli-run: cli-get ## Run odin CLI: `make cli-run upload ./f` or `make cli-run ARGS='upload ./f'`
	cd packages/odin_cli && $(DART) run bin/odin.dart --env-file ../../.env $(CLI_RUN_POSITIONAL) $(ARGS)

cli-compile: cli-get ## Build odin CLI executable bundle (with native crypto lib)
	cd packages/odin_cli && $(DART) build cli -t bin/odin.dart -o build/odin
