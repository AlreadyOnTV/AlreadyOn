# Browser end-to-end tests

[![AlreadyOn](../../web/public/branding/header-doc.svg)](../../README.md)

`make test-e2e` runs playback and management browser suites against an isolated synthetic server. Use temporary storage; never target live installations.

Use authenticated request polling for queue readiness; async Playwright predicates treat Promises as truthy.

Run `PLAYBACK_TEST_ONLY=admin,admin-metrics-logs make test-e2e` to check folder updates followed by dashboard/log access. Management scenarios sign in directly to their admin page; a playable guide is not a readiness requirement. Disk fixtures use per-mount bandwidth, IOPS and latency, including unavailable readings; assertions cover the four throughput lines, missing-sample gaps, capacity table and expanded-chart layout.
Activity checks cover concurrent sessions, client device and version labels, unavailable-value placeholders, hidden latency, and paired source/output formats.

Run `PLAYBACK_TEST_ONLY=browser-sign-out make test-e2e` to verify logout failure feedback, session revocation and the blank sign-in form when returning to the server.

Subtitle defaults select the language and mode by their visible labels. The profile scenario saves German with Always on, then checks playback captions and the C shortcut; selector order must not determine the setting being changed.

Run `PLAYBACK_TEST_ONLY=volume make test-e2e` for volume persistence, mute/fullscreen, profiles and browser restarts with disposable storage.

A test-only capacity fixture isolates ladder playback from runner speed; calibration/admission have separate tests. PR E2E runs use the verified calibration files extracted from their runtime candidate. Native runs generate missing clips with a per-clip timeout and progress logs.

For startup readiness tests, see [background work](../../docs/BACKGROUND_JOBS.md). Full release runs require maintainer approval. Record commands, exit status and failures. Keep screenshots/logs ignored and sanitized.

A browser pass does not certify every device, codec or GPU. Use [packaged-runtime tests](../integration/README.md) for image behavior and separate physical-device validation where necessary. See [delivery](../../docs/CI_CD.md).

Run `node tests/e2e/playback-capabilities.cjs https://localhost:5173 webkit` (or `chromium`) against the preview for isolated capability checks. All management requests are intercepted. Cases cover managed, standard and prefixed media-source APIs, native HLS without MSE, and unsupported playback. These API-availability scenarios do not emulate iOS codecs or certify iPhone playback. WebKit on Fedora can run in the matching Playwright Ubuntu container with host networking and the checkout mounted read-only.

For focused WebUI profile autosave checks, start the development preview and run `node tests/e2e/profile-autosave.cjs https://localhost:5173`. Every API request is intercepted with an in-memory synthetic profile; no preview profile or PIN is changed. Coverage includes unchanged-value suppression, PIN confirmation, five-second success feedback and fade, queued edits, failure/retry, and compact layout. This is browser behavior coverage; the existing isolated settings scenario covers persistence against the server.

Run `node tests/e2e/guide-live.cjs https://localhost:5173` or select `guide-live` in the isolated harness. Intercepted API calls preserve preview data. The controlled clock tests navigation pauses, deadline extension, resumed polling, quarter-hour and midnight rollover, fullscreen restoration, airing geometry and cached airings after failed refreshes.

Run `PLAYBACK_TEST_ONLY=library-paths make test-e2e` for Customize defaults, Cancel, atomic bulk saves, immediate acknowledgement, background progress/retry, group overrides, empty commercial selections, reload and Remove. GitHub Actions runs real persistence and intercepted failure/layout cases through `test-source` → `make test-e2e`. Intercepted cases also run with `node tests/e2e/library-path-customize-ui.cjs https://localhost:5173` without changing preview data. Worker regressions cover settings-save coalescing, cancellation, stale-commit rejection and recovery using isolated databases. Commercial autosave covers merged requests, validation and failure/retry. `make test` includes WebUI unit tests; lint rejects warnings.
