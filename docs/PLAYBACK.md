# Playback

[![AlreadyOn](../web/public/branding/header-doc.svg)](../README.md)

Tuning selects the persisted current airing. Clients show “Tuning” until playback begins via direct play, remux or bounded transcoding. Browsers check hls.js and native HLS. [Startup benchmarks](BACKGROUND_JOBS.md) gate playback.

## Controls

WebUI saves volume per profile and browser, including zero. Guide loads and profile switches start muted. The mute button, `m` or fullscreen entry unmutes at the saved level. Clearing site data resets volume.

On the web, channel metadata starts the overlay timer. Programme changes on the same channel leave it running. Profile or preferred audio language changes clear manual subtitle selection.

Tablets use a large portrait player and compact landscape player. Enter fullscreen explicitly. Portrait rotation exits fullscreen and restores the guide. Phones use the large guide and native fullscreen or a viewport fallback. Orientation stays unlocked.

On Android phones and tablets, the visible guide and picture-in-picture keep the display awake. The power button still turns it off. Playback continues when hidden, respecting mute and screen timeout. Pausing, exiting playback or dismissing the app task ends background playback.

Device brightness and accessibility settings control display and typography. Current clients ignore the legacy `fontLevel` and `brightnessLevel` API fields. See [channel navigation](CHANNEL_NAVIGATION.md).

## Sessions

Tunes require scoped credentials. Status and leases govern activity and cleanup. Token revocation is idempotent and scoped to the principal and channel. The Dashboard shows elapsed and total program time through commercials when available. See [OpenAPI](../api/openapi.yaml).

After a connection loss, Android phone, Android TV and WebUI players check server health up to five times, starting immediately and then every five seconds. A reachable server gets a fresh live tune on the same channel. If every check fails, playback leaves fullscreen and shows **Retry** and **Close**. Retry starts another five checks. Close exits the Android app or returns the WebUI to the guide. Stream-specific errors retain their own messages.

Schedule times are UTC. Playback presents eight seconds behind the server clock. Clients may prepare the next airing up to eight seconds early. Respect retry hints and cancel obsolete work on channel changes. See [scheduling](SCHEDULING.md).

## Auto quality

| Device | Minimum | Start | Maximum |
| --- | ---: | ---: | ---: |
| Android phone or tablet | 240p | 480p | 720p |
| Browser | 360p | 720p | 1080p |
| Android TV | 360p | 720p | 1080p, or 2160p with compatible display, decoder and server |

Auto conversions share a ceiling. Admission pressure, repeated buffering or dropped frames can lower it. Healthy players can upgrade after about 30 seconds, or a minute after a downshift. A departure or a one-minute settling window clears temporary pressure. Source, device, connection and measured pipeline limits still apply.

Server logs show tune outcomes, ceiling changes, buffer and frame samples. See [transcoding](VIDEO_PROCESSING.md) for Quick and Full calibration.

## Processing and validation

FFmpeg uses bounded workers and can pause competing background work for expensive HDR conversions. MPEG-TS HLS converts 7.1 audio to 5.1 AAC. Direct play can preserve supported layouts.

At airing boundaries, unmeasured conversions can use the single-rendition fallback within CPU, memory and slot budgets. Measured-unsustainable pipelines are blocked. HDR requires a matching conversion pipeline.

Keep media mounts read-only and restrict writers. FFmpeg reopens validated paths, so root confinement alone cannot eliminate pathname races.

Use synthetic fixtures to test tuning, seeking, transitions, lease cleanup and concurrency. Validate direct play, remux and transcode separately, including GPU hardware. See [runtime tests](../tests/integration/README.md) and [TLS](TLS.md).
