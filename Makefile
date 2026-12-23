SHELL := /bin/bash

.PHONY: check-ubuntu-lts doctor dev test test-integration test-e2e lint quality check-web-storage build image test-container container-build check-toolchain check-public-docs package-deb package-rpm package-native package-windows

doctor:
	@scripts/doctor.sh

dev:
	@scripts/preview.sh start

test:
	@cd server && go test ./...
	@cd web && npm test
	@echo "web: browser coverage runs separately with make test-e2e"

test-integration: test-container

test-e2e:
	@timeout 3600 tests/e2e/playback.sh

lint: check-web-storage check-toolchain check-public-docs
	@cd server && unformatted=$$(gofmt -l .) && \
	  { test -z "$$unformatted" || { printf 'Run gofmt on:\n%s\n' "$$unformatted"; exit 1; }; } && go vet ./...
	@cd web && npm run lint

# Run the PR Quality gate before committing or pushing; use the intended PR base.
quality:
	@python3 scripts/check-toolchain.py --installed
	@python3 -c 'import yaml' || { echo 'Quality requires PyYAML in the selected Python 3 environment.'; exit 1; }
	@npm ci --prefix web
	@$(MAKE) --no-print-directory lint
	@cd web && npx tsc -b --pretty false
	@CI_BASE="$${CI_BASE:-origin/main}" python3 scripts/ci/check-documentation.py
	@python3 scripts/ci/check-syntax.py
	@go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.12
	@python3 -m unittest discover -s scripts/ci -p 'test_*.py'

check-public-docs:
	@python3 scripts/ci/check-public-docs.py

check-web-storage:
	@scripts/check-web-storage.sh

build:
	@cd server && go build -ldflags "-X github.com/alreadyonapp/alreadyon/server/internal/httpapi.nativeBuildVersion=$$(TZ=America/New_York date +%y.%m.%d)_$$(git rev-parse --short=7 HEAD)" -o alreadyon-server ./cmd/server
	@cd web && npm run build

package-deb:
	@python3 scripts/package-native.py deb

package-rpm:
	@python3 scripts/package-native.py rpm

package-native:
	@python3 scripts/package-native.py deb rpm

# Windows installer (cross-compiled; requires makensis). See docs/WINDOWS.md.
package-windows:
	@python3 scripts/package-windows.py installer

check-toolchain:
	@python3 scripts/check-toolchain.py

# Needs network and a container engine; fails when ubuntu:latest has moved to a newer LTS.
check-ubuntu-lts:
	@python3 scripts/check-toolchain.py --check-latest-lts

image: container-build

# Approved release checks use synthetic data and disposable packaged-runtime storage.
.PHONY: release-check test-go-runtime local-bases refresh-local-bases
release-check:
	@test -z "$$(git status --porcelain)" || { echo 'Commit and push build changes before release checks'; exit 1; }
	@$(MAKE) --no-print-directory quality
	@$(MAKE) --no-print-directory image
	@$(MAKE) --no-print-directory test-go-runtime
	@$(MAKE) --no-print-directory test-e2e
	@CONTAINER_ENGINE=podman $(MAKE) --no-print-directory test-container

test-go-runtime:
	@scripts/test-go-runtime.sh

.PHONY: windows-media
windows-media:
	@python3 packaging/windows/media/windows_media.py build

local-bases:
	@python3 scripts/local-bases.py

refresh-local-bases:
	@python3 scripts/local-bases.py --refresh

container-build:
	@scripts/container.sh build

test-container:
	@scripts/container.sh test

# Checkout preview services outlive agent turns and retain the existing local DB.
.PHONY: preview preview-status preview-stop preview-build preview-login
preview-build:
	@scripts/generate-benchmark-inputs.sh .private/benchmark-inputs
	@cd server && go build -tags=preview -ldflags "-X github.com/alreadyonapp/alreadyon/server/internal/httpapi.nativeBuildVersion=$$(TZ=America/New_York date +%y.%m.%d)_$$(git rev-parse --short=7 HEAD)" -o alreadyon-server ./cmd/server
	@cd web && npm run build
preview-login:
	@cd server && go run ./cmd/preview-account --reset
preview:
	@scripts/preview.sh start
preview-status:
	@scripts/preview.sh status
preview-stop:
	@scripts/preview.sh stop

# Legacy contributor commands, outside the shared maintainer workflow (see AGENTS.md).
.PHONY: deploy-local deploy-local-status deploy-local-stop local-release
deploy-local:
	@scripts/container.sh deploy
deploy-local-status:
	@scripts/container.sh status
deploy-local-stop:
	@scripts/container.sh stop
local-release: deploy-local test-e2e

# Legacy isolated CI helper; shared releases use make image then approved deployment
# only after the maintainer requests release.
.PHONY: ci-local
ci-local:
	@CI_BASE=origin/dev $(MAKE) --no-print-directory quality
	@$(MAKE) --no-print-directory test
	@$(MAKE) --no-print-directory local-release

# Optional maintainer operations stay in ignored local configuration.
-include .private/Makefile
