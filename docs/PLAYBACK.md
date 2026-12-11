# Playback

[![AlreadyOn](../web/public/branding/header-doc.svg)](../README.md)

Clients show “Tuning” while opening the saved channel’s current airing via direct play, remux or bounded transcoding. Browsers probe hls.js and native HLS. [Startup benchmarks](BACKGROUND_JOBS.md) gate playback.

## Controls

WebUI saves volume per profile and browser, including zero. Guide loads and profile switches start muted. The mute button, `m` or entering fullscreen restores volume. Clearing site data resets it.

Web channel metadata starts the overlay timer, which persists across programmes on that channel. Changing profile or preferred audio language clears manual subtitles.

Tablets have a large portrait player, a compact landscape player and manual fullscreen. Rotating to portrait restores the guide. Phones use the large guide and native or viewport fullscreen. Orientation stays unlocked.

On Android phones and tablets, the guide and picture-in-picture keep the display awake. Playback continues when hidden, respecting mute, the power button and screen timeout. Pausing, exiting playback or dismissing the task ends background playback.

Device settings control brightness and typography. Clients ignore legacy `fontLevel` and `brightnessLevel` fields. See [channel navigation](CHANNEL_NAVIGATION.md).

## Sessions

Tunes use scoped credentials and leases. Token revocation is idempotent and scoped to the principal and channel. Dashboard programme times include commercials when available. See [OpenAPI](../api/openapi.yaml).

Android and WebUI players check server health up to five times, five seconds apart. Recovery rejoins the same live channel. If every check fails, fullscreen closes and an offline message appears. **Retry** repeats the checks. **Close** exits Android or returns to the web guide. Stream errors retain their own messages.

Schedules use UTC. Playback runs eight seconds behind the server clock. Clients can prepare airings eight seconds early, respect retry hints and cancel obsolete work on channel changes. See [scheduling](SCHEDULING.md).

## Auto quality

| Device | Minimum | Auto start |
| --- | ---: | ---: |
| Android phone or tablet | 240p | 480p |
| Browser | 360p | 720p |
| Android TV | 360p | 720p |

Web, Android phones and Android TV sample every five seconds. An upgrade needs six consecutive samples with at least two seconds buffered and no stalls or significant frame drops. After a downshift or failed upgrade, it needs twelve healthy samples. Two consecutive stall samples or three consecutive samples with significant frame loss can trigger a downshift.

Auto can step up to 4K when the source and client support it and the server can deliver it within the bandwidth and capacity limits. 4K conversion requires a hardware encoder and compatible 4K H.264 decoding. Compatible HDR can direct-play at source quality on the initial tune.

Manual quality is a ceiling carried across channel changes. The quality menu lists presets supported by the device and current source. In manual mode it marks the stream's output, which can be lower than the requested ceiling.

Server logs show tune outcomes, ceiling changes, buffer and frame samples. See [transcoding](VIDEO_PROCESSING.md) for Quick and Full calibration.

## Processing and validation

FFmpeg uses bounded workers and can pause competing background work for expensive HDR conversions. MPEG-TS HLS converts 7.1 audio to 5.1 AAC. Direct play can preserve supported layouts.

At airing boundaries, unmeasured conversions can use the single-rendition fallback within CPU, memory and slot budgets. Measured-unsustainable pipelines are blocked. HDR requires a matching conversion pipeline.

Keep media mounts read-only and restrict writers. FFmpeg reopens validated paths, so root confinement alone cannot eliminate pathname races.

Use synthetic fixtures for tuning, seeking, transitions, lease cleanup and concurrency. Test direct play, remux, transcode and GPU hardware. See [runtime tests](../tests/integration/README.md) and [TLS](TLS.md).
