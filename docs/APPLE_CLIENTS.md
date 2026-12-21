# Apple viewer development

The [SwiftUI targets](../apps/apple/project.yml) for iOS 17+ and tvOS 17+ share a [Swift package](../apps/apple/Shared/Package.swift). XcodeGen creates the project in [GitHub Actions](APPLE_RELEASES.md).

## Connect to the household server

Follow the server, sign-in and profile steps. Allow local network access when prompted. Enter the hostname or IP and optional port, for example `media.local:19900`. HTTPS defaults to port 443. Bracket IPv6 addresses with ports. Manual entry works across [routed networks](TV_PAIRING_NETWORKS.md). Change Server returns to the address field.

The viewer tries normal HTTPS first. For private certificates, it retrieves a public trust offer without credentials and verifies the server. Compare the fingerprint with the owner before approving. Renewals under the same authority work automatically. A changed authority requires new approval on an allowed network. Going back preserves the old authority. Approving a replacement clears the local session. Never install device-wide exceptions.

Sign in with your username and 6–12 digit TV PIN from the WebUI. Both apps clear rejected PINs. The viewer stores the server cookie in Keychain and validates it before restoring an unlocked profile. Sign Out clears the local session and profile selection before requesting logout. Revoke remaining sessions on the server if unreachable.

Login sends no saved cookie and requires authenticated status and an instance cookie. Management writes use the exact HTTPS origin. Account revocation returns to sign-in. Playback token expiry allows retuning.

## Profiles and preferences

Select the guide’s profile name to switch. On Apple TV, press Back from a channel, then Right for Settings. This clears the previous selection without signing out. A locked profile needs its own 4–6 digit PIN. An incorrect PIN keeps you at the prompt. Repeated mistakes can trigger a wait set by the server. The guide follows the selected audience tier. Unknown tiers use the youngest filter. These viewing controls do not change account permissions.

A missing profile or changed tier or PIN requirement stops playback. Edit preferences in the WebUI. Defaults are English audio and a 12-hour clock. Automatic subtitles depend on the selected audio language and stay off for unknown audio.

Guide Settings shows server and profile details. Adjust quality, reconnect or sign out there. Reconnect validates the saved session and requires locked profiles to unlock again.

Backgrounding releases playback. Returning checks your account, profile and lineup before rejoining live. Paused playback stays paused. If offline, use Try Again after reconnecting. A required password change signs you out so you can update it on the web.

## Watch

The guide requests 12 hours from `GET /api/guide` for the selected audience. Only live channels play. Each profile resumes its last successful tune or the first live channel in number order. A refresh stops playback if the channel disappears or goes off air.

Both guides reveal the selected row on entry and return from fullscreen. Apple TV keeps the preview visible while browsing live rows. On iPhone, progress bars follow the current program. Pull down to refresh without losing your place. Larger text sizes stack channel and program details. VoiceOver identifies selected channels and locked profiles.

Ended programs are history only. Up Next skips commercials and resumed segments of the same show while keeping later reruns.

Guide rows, clock and preview follow device-local time and profile format. They update at minute and program boundaries, on return and during 30-second refreshes. UTC intervals exclude their end, distinguishing repeated daylight saving hours.

Select a channel for fullscreen playback. Next and Previous skip off-air channels and wrap in guide order. Preview and fullscreen share one player. Only the active view shows captions.

On iPhone, tap video to toggle controls. Rotation preserves playback. The preview stays muted.

On Apple TV, choose Hide Controls for unobstructed video. Select restores controls. Play/Pause releases the stream or rejoins live. Back returns to the guide.

MP4 (H.264/AAC stereo) and HLS capability checks cache for 24 hours. Retry if none succeed. Auto reuses this device's learned quality per server (initially 480p on iPhone or 720p on Apple TV). Manual selections persist. Ceilings range from 240p/360p to the decoder limit (1080p maximum).

A stalled playback clock triggers recovery after 15 seconds. Temporary failures allow five retries with fresh leases and server delays. Capacity refusals keep **Tuning…** for up to ten seconds, then show **Server is at capacity** and stop until **Retry**. Account limits require a free stream. If conversion exceeds server capacity, try a lower quality in Playback Options.

The viewer renews a channel lease for the selected profile. It sends account cookies only on management requests. Direct media, HLS and subtitles use channel tokens on the connected HTTPS origin. For private certificates, a loopback-only relay verifies upstream HTTPS and gives AVPlayer a random per-lease path without server tokens. Channel changes and airing transitions wait for lease cleanup. The viewer skips entries that expire during preparation. Live position follows the server schedule, presentation delay and source cuts. HLS seeks require the muxer’s program date. Sidecar and embedded text cues use source time.

Back dismisses TV Playback Options. The Quality heading shows the active Auto quality once video dimensions are available, or the selected manual ceiling. A checkmark identifies the active audio and subtitle tracks. Quality changes preserve manual choices, including Off, for the same file. Switching audio reapplies profile subtitle rules. Changing channels or files restores profile defaults.

## Differences from Android

| Area | Apple development target |
| --- | --- |
| Discovery | Manual address entry across routed networks. Automatic discovery needs separate validation. |
| Login | Same LAN PIN and profile rules. Explicit trust approval and explicit sign-out. |
| Quality | Conservative H.264 SDR and AAC stereo capabilities with manual ceilings and server Auto startup. Advanced adaptation and HDR require [device evidence](APPLE_TESTING.md). |
| Updates | Internal TestFlight handles installation. No APK updater. |
| Device features | Verify PiP, sleep, rotation and remote controls independently of Android results. |

The [work packages](APPLE_ROADMAP.md) separate implementation from physical acceptance. Do not infer Apple codec or certificate compatibility from browser WebKit or Android tests.
