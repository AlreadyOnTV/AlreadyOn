# Household TestFlight work packages

Use the [root instructions](../AGENTS.md) for agent roles and budgeting. Each ID is one independently reviewable task, not an assertion of completion. Attach evidence to the private development tracker. A handoff names the ID, revision, behavior changed, actual checks, deferred verification, blocker and next ID. Split work at a testable boundary when needed.

## A · Contracts

A01 maintain agent instructions and guides. A02 compare [Android](ANDROID.md) behavior with the [Apple viewer](APPLE_CLIENTS.md). A03 reconcile models with [OpenAPI](../api/openapi.yaml). A04 test trigger isolation and source selection. Exit when the owner can identify exactly what a dispatch will build.

## B · Server

B01 migrate settings and validate private CIDRs. B02 enforce both discovery and login. B03 exercise the owner editor. B04 verify documentation, migration and Android compatibility. Require default and restricted cases from [pairing networks](TV_PAIRING_NETWORKS.md) before relying on cross-subnet sign-in.

## C · Foundations

C01 generate both targets from one XcodeGen specification. C02 run the independent simulator workflow. C03 isolate synthetic API and video fixtures. C04 verify models, cookies and CSRF. C05 check system trust, instance trust and certificate rotation. C06 test session persistence and revocation. C07 verify profile PINs, audience restrictions and preferences. Require both simulator launches and successful sign-in.

## D · Shared playback

D01 fetch the lineup and schedule. D02 verify guide clocks and rollover. D03 negotiate capabilities. D04 test direct MP4 and HLS. D05 verify scoped media and instance TLS. D06 exercise channel changes and airing boundaries. D07 test capacity, quality and retry behavior. D08 check audio and subtitle tracks. Require repeated handoffs with no stale leases.

## E and F · Platform journeys

Run E for iPhone and F for Apple TV. Use separate agent ownership for platform-specific changes. The suffixes apply to each platform.

| ID | Acceptance target |
| --- | --- |
| 01 | Branded onboarding with touch or remote navigation |
| 02 | Account sign-in, profiles, PINs and switching |
| 03 | Live guide with selection restoration |
| 04 | Fullscreen playback, rotation on phone and remote controls on TV |
| 05 | Settings, background, resume and reconnect |
| 06 | Simulator journey, accessibility and error states |

## G · Internal distribution

G01 prepare the [Apple account](APPLE_TESTFLIGHT.md) after simulator acceptance. G02 verify build numbering. G03 configure signing with owner approval. G04 verify both archives. G05 verify internal-only upload, processing and group assignment. G06 exercise dev and main dispatches. G07 observe an approved Stable handoff. G08 test duplicate prevention and partial failure recovery. G09 record [household device acceptance](APPLE_TESTING.md). No signed distribution gate passes on simulated evidence alone.

## H · Follow-up

H01 evaluate local discovery with manual fallback. H02 compare adaptive quality with Android. H03 evaluate iPhone picture-in-picture. H04 verify HDR, HEVC and 4K on physical hardware. H05 measure sustained playback and prioritize household feedback.

The demo server, external beta review, public TestFlight and App Store release are future projects. They require a separate distribution policy and new builds.
