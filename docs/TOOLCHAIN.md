# Toolchain

[![AlreadyOn](../web/public/branding/header-doc.svg)](../README.md)

The production baseline is defined by [the runtime Dockerfile](../deploy/Dockerfile), [build base](../deploy/base.Dockerfile), [CI base](../deploy/ci-base.Dockerfile), `server/go.mod` and `web/package.json`. Current build recipes use Go 1.27, Node 26 and Ubuntu 26.04.

Run `make check-toolchain` for consistency checks. `make check-ubuntu-lts` additionally requires network access to inspect the upstream Ubuntu baseline. A native workstation may differ during development. The PR Quality gate requires the shared Go and Node versions and Python 3 with PyYAML; validate runtime release behavior in the production image.

Use `npm ci` with the committed lockfile and normal Go module tooling. Do not replace dependencies or toolchain versions opportunistically during unrelated work. Explain upgrades and run affected checks.

SQLite schema changes use versioned migrations. Preserve existing data and test upgrades from supported older schemas. Avoid destructive migration shortcuts.

Android uses its committed Gradle wrapper and the versions in its build files; see [Android](ANDROID.md). FFmpeg build configuration and patches are maintained under `deploy/` and must retain their licensing and runtime checks.

## Validation caches

A read-only main-branch workflow warms runtime layers and Gradle caches without signing or publishing; its daily runtime build bypasses the cache to refresh upstream packages. GitHub isolates PR caches by merge ref, while PRs may read default-branch caches. The warmer runs every PR Gradle task. PR validation, Nightly and Stable builds, and standalone validation and inventory jobs restore the warmed Gradle dependencies read-only to reduce requests to Maven Central. Cold caches still resolve dependencies from the official repositories with bounded retries for throttling. Gradle's build cache applies to unsigned PR APK assembly; unit tests and lint are not task-cached.

BuildKit invalidates layers against Dockerfiles, upstream images and copied inputs. Layer exports do not include `RUN --mount=type=cache` contents. CI and application images use the local Docker builder because the containerized BuildKit builder cannot see images loaded only into the host daemon. Go module and build caches are mounted into the source-test container; test results are cleared before each run. The CI image already supplies Chromium matched to the web lockfile.

PR source tests extract the prebuilt synthetic calibration clips from the exact runtime candidate, verify the recipe and file checksums, and mount them read-only in the test container. This avoids regenerating HEVC inputs on the browser runner. Fixture generation logs each clip and fails if an encode exceeds three minutes. Source-test logs report dependency, test, fixture and server-startup timings. The browser harness shares mutable server state and is not sharded. Benchmark image archive compression and separate runtime-test jobs against transfer and runner cost before changing them.

Check both Android targets against the [plugin versions](../apps/android/build.gradle.kts) and the dependencies declared for [phone](../apps/android/app/build.gradle.kts) and [TV](../apps/android/tv/build.gradle.kts). Run unit tests and compile both instrumentation suites after updates. The [Go module](../server/go.mod) selects the Goose migration library.

Verify the [locked npm dependency tree](../deploy/npm-tooling/README.md) with a clean WebUI install and CLI smoke checks. The lockfile now resolves undici through node-gyp's declared dependency. Avoid forcing a single tar major across consumers that require different APIs.
