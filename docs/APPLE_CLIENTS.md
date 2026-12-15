# Apple viewer development

The [Apple project](../apps/apple/project.yml) targets iPhone on iOS 17+ and Apple TV on tvOS 17+. The two SwiftUI targets use one [Swift package](../apps/apple/Shared/Package.swift) for the viewer protocol and playback. XcodeGen creates the project in [GitHub Actions](APPLE_RELEASES.md). Neither application is a server or an administration tool.

## Connect to the household server

Enter the server hostname or IP and optional port. For example, use `media.local:19900` for a server listening on 19900. A missing port uses HTTPS port 443. Bracket IPv6 addresses when supplying a port. On iPhone, allow local network access. Manual entry is useful when a router separates devices into [different subnets](TV_PAIRING_NETWORKS.md).

For a new server the viewer tries normal HTTPS trust first. For a private certificate it retrieves the public trust offer without credentials, checks its fingerprint and retries against that instance. Compare the displayed fingerprint with the owner's server information before approval. A renewed server certificate signed by the same approved authority can reconnect without a new prompt. If verification fails during profile loading, guide refresh or playback, reconnect from the server screen. A different authority requires a new fingerprint check and approval on a network allowed to pair. Going back preserves the saved authority. Approving its replacement clears the old local session and requires a new sign-in. Never install a device-wide trust exception.

Use the account username and 6–12 digit TV PIN set in the WebUI. A profile PIN is a separate check. The client keeps an origin-specific session cookie in Keychain and remembers the selected server and profile in app preferences. The viewer validates a saved session with the server before loading profiles. It reopens the guide only if the last profile still exists and has no PIN. Otherwise it shows the profile picker. Sign Out clears the local cookie and last profile before requesting server logout. If the server was unreachable, use session management to revoke any remaining remote session.

Login sends no saved cookie and requires authenticated status and an instance cookie. Management writes use the exact HTTPS origin. Account revocation returns to sign-in. Playback token expiry allows retuning.

## Profiles and preferences

A locked profile needs its own 4–6 digit PIN. An incorrect PIN keeps you at the prompt. Repeated mistakes can trigger a wait set by the server. The viewer requests the guide for the selected household audience tier. Unknown tiers use the youngest filter. These viewing controls do not change account permissions.

The viewer checks profiles on guide refresh. If the active profile disappears or its tier or PIN requirement changes, playback stops and the profile picker returns. Only an on-air channel from the filtered lineup can resume. Set the clock format, audio language and subtitle preferences in the WebUI. The defaults are a 12-hour clock and English audio. For other audio, automatic subtitles depend on the selected track’s language. Unknown audio leaves them off.

## Watch

Both viewers request 12 hours of programs for the selected audience from `GET /api/guide`. Channels appear in number order. Off-air channels stay visible when the server includes them, but only live channels can play. If the remembered channel is unavailable, the viewer starts the first live channel. A refresh that removes the playing channel or shows it off air stops playback.

Ended programs are history only. Up Next skips commercials and resumed segments of the same show while keeping later reruns.

Guide rows, clock and preview follow device-local time and profile format. They update at minute and program boundaries, on return and during 30-second refreshes. UTC intervals exclude their end, distinguishing repeated daylight saving hours.

Select a channel for fullscreen playback. Next and Previous skip off-air channels and wrap in guide order. Preview and fullscreen share one player. Only the active view shows captions.

The viewer checks H.264 with AAC stereo in MP4 and checks HLS playlist support separately. It reuses the results in memory for up to 24 hours. If no compatible pair is available, Retry checks again before requesting a stream. Auto starts at up to 480p on iPhone and 720p on Apple TV. Manual ceilings start at 240p and 360p respectively and stop at the reported decoder limit, at most 1080p.

A stalled playback clock triggers recovery after 15 seconds. Temporary failures allow five retries with fresh leases and server delays. Account limits require a free stream. If conversion exceeds server capacity, try a lower quality in Playback Options.

The viewer renews a channel lease for the selected profile. It sends account cookies only on management requests. Direct media, HLS and subtitles use channel tokens on the connected HTTPS origin. For private certificates, a loopback-only relay verifies upstream HTTPS and gives AVPlayer a random per-lease path without server tokens. Channel changes and airing transitions wait for lease cleanup. The viewer skips entries that expire during preparation. Live position follows the server schedule, presentation delay and source cuts. HLS seeks require the muxer’s program date. Sidecar and embedded text cues use source time.

On Apple TV, move up or down through Playback Options and press Back to dismiss. A checkmark identifies the active audio and subtitle tracks. Quality changes preserve manual choices, including Off, for the same file. Switching audio reapplies profile subtitle rules. Changing channels or files restores profile defaults.

## Differences from Android

| Area | Apple development target |
| --- | --- |
| Discovery | Manual address entry across routed networks. Automatic discovery needs separate validation. |
| Login | Same LAN PIN and profile rules. Explicit trust approval and explicit sign-out. |
| Quality | Conservative H.264 SDR and AAC stereo capabilities with manual ceilings and server Auto startup. Advanced adaptation and HDR require [device evidence](APPLE_TESTING.md). |
| Updates | Internal TestFlight handles installation. No APK updater. |
| Device features | Verify PiP, sleep, rotation and remote controls independently of Android results. |

The [work packages](APPLE_ROADMAP.md) separate implementation from physical acceptance. Do not infer Apple codec or certificate compatibility from browser WebKit or Android tests.
