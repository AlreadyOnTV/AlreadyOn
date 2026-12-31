# Validation and delivery

[![AlreadyOn](../web/public/branding/header-doc.svg)](../README.md)

Release titles are `YY.MM.DD-nightly` and `YY.MM.DD-stable`; see [release notes](RELEASE_NOTES.md).

## Development and releases

Dates use `America/New_York`.

Work on `dev`, validate the HTTPS preview, disposable Docker tests and phone/TV builds, then open a PR to `main`. PRs run CodeQL, dependency review, Android and e2e/runtime checks. Drafts validate without auto-merging. Dependabot opens grouped weekly PRs; see [maintenance](DEPENDENCY_MAINTENANCE.md).

Merging a same-repository `dev` PR into `main` dispatches Nightly. Other branches and unmerged closures do not publish. Manual Nightly from `dev` or `main` remains available. Validation precedes publication; same-date reruns require all gates, higher APK codes and an advanced date tag.

After Nightly acceptance, dispatch **Build and Publish** with `operation: stable` on `main`. It selects the newest published Nightly reachable from `main` and verifies that release's tag, assets and image provenance. Verification failure blocks promotion. Stable reuses the selected image digest for `latest` and builds fresh Stable APKs from that commit.

When enabled, successful Stable image promotion dispatches [Apple Build and Publish](APPLE_RELEASES.md) independently for the selected commit. Manual Apple dispatch targets dev or main. Both paths are internal TestFlight only.

## Local Quality checks

Run the complete PR Quality gate before the first commit and before pushing if either the candidate or its base changed. Fetch the intended base, stage new files so diff checks include them, and use the [shared toolchain](TOOLCHAIN.md) with Python 3 and PyYAML installed (for example, the system Python with the `python3-yaml` package on Ubuntu).

```sh
git fetch origin main
CI_BASE=origin/main make quality
```

For PRs targeting dev, use `CI_BASE=origin/dev`. CI calls the same Make target with the PR base SHA. It verifies installed Go and Node versions, installs locked WebUI dependencies, checks public Markdown length and links (1,000 words per guide), formatting, Go vet, WebUI lint and TypeScript, documentation and explanatory source comments against the full PR diff, script/workflow syntax and CI policy tests. Fix failures and rerun the entire target. This gate runs locally without launching release, deployment or device-test jobs. Run the relevant behavioral tests separately.

## Approved release validation

`make release-check` requires a clean checkout and performs:

1. Static, documentation, syntax and CI policy checks.
2. Production-image build (`make image`).
3. Go regressions using patched production FFmpeg (`make test-go-runtime`).
4. Full synthetic browser suite (`make test-e2e`).
5. Disposable packaged-runtime checks (`make test-container`).

PRs build and scan exact DEB/RPM payloads. Nightly reuses them; Stable rebuilds from validated source. See [native packages](NATIVE_PACKAGES.md).

Windows adds mandatory read-only media/candidate builds, payload scanning and disposable installer/runtime checks. Both channels currently publish explicitly unsigned installers with automatically paired FFmpeg source materials and final-byte validation. Azure signing is deferred; Android/image signing is unchanged. See [Windows release gates](WINDOWS_RELEASES.md).

Resolve failures. Record the commit, digest and actual results. Live checks are non-destructive; synthetic suites use isolated data.

Refresh bases: `make refresh-local-bases`.

## Delivery

On approval, deploy the tested image and verify revision, health, service count, mounts and playback. `scripts/deploy-production.sh <ssh-host> [compose-directory]` transfers it with updates paused, using the host's configured Compose tag. Digest-pinned references require maintainer review; preserve live data.

Preserve the tested source and image digest. The merge job squash-merges the checked SHA only after every gate succeeds; failure or a changed head leaves the PR open. Do not replace signed APKs or tags outside the validated same-date workflow.

Dev changes reach users only after the reviewed main PR merges. See [retention](IMAGE_RETENTION.md).

## Public automation

PR validation scans the exact unpublished candidate with read-only credentials. It covers the image, Android and native payloads, not CI/build tools. Critical/High findings block publication; secrets require private review. New cycles require [signed evidence](ARTIFACT_PROVENANCE.md); [weekly Dependabot PRs](DEPENDENCY_MAINTENANCE.md) use the same gates.

PR image and unsigned Android builds run independently; E2E starts with the image, while merge requires the combined scan and all other gates. See [toolchain caching](TOOLCHAIN.md#validation-caches).

CodeQL analyzes Go/TypeScript only on PRs to `dev` or `main`; the [website](WEBSITE.md) has its own independent validation and Pages workflow. Nightly and Stable APKs are published by Build and Publish; see [Android policy](ANDROID_RELEASES.md).

Images use `ghcr.io/alreadyontv/alreadyon`; Go module and Android identities remain compatible. **Daily Build Base Image** refreshes shared bases and removes stale versions after 30 days; CI bases pin their runtime digest.
