# Playback

[![AlreadyOn](../web/public/branding/header-doc.svg)](../README.md)

Clients show “Tuning” while starting direct play, remux or transcoding. Browsers probe hls.js and native HLS. [Startup benchmarks](BACKGROUND_JOBS.md) gate playback.

## Controls

WebUI saves volume per profile and browser, including zero. Guide loads and profile switches start muted. Unmute with the mute button, `m` or fullscreen. Clearing site data resets volume.

The web overlay timer persists across programmes on the same channel. Changing profile or preferred audio language clears manual subtitles.

The playback settings menu shows the current quality. In Auto mode, the Quality entry includes the decoded quality tier (for example, `Quality (Auto 720p)`) once video dimensions are available.

In the WebUI, tablets use a large portrait player, compact landscape player and manual fullscreen. Portrait rotation restores the guide. Phones use the large guide and native or viewport fullscreen. Orientation stays unlocked.

Android mobile guide and picture-in-picture keep the display awake. Background playback respects mute, power and screen timeout. Pausing, exiting playback or dismissing the task ends it.

Device settings control brightness and typography. Legacy `fontLevel` and `brightnessLevel` fields are ignored. See [channel navigation](CHANNEL_NAVIGATION.md).

## Sessions

Tune leases and idempotent token revocation are scoped to the principal and channel. Dashboard programme times include commercials when available. See [OpenAPI](../api/openapi.yaml).

Android and WebUI check server health up to five times, five seconds apart. Recovery rejoins the channel. If checks fail, fullscreen closes and an offline message appears. **Retry** repeats the checks. **Close** exits Android or returns to the web guide. Stream errors retain distinct messages. If the server refuses a new stream for capacity for ten seconds, Android, Google TV, iPhone, Apple TV and WebUI show **Server is at capacity** and stop retrying until the viewer chooses a channel again or selects **Retry** (WebUI and Apple). The short retry covers a previous conversion still shutting down during a channel change.

Schedules use UTC. Playback runs eight seconds behind the server clock. Clients can prepare airings eight seconds early, honor retry hints and cancel obsolete tunes. See [scheduling](SCHEDULING.md).

## Auto quality

| Device | Minimum | Auto start before learning |
| --- | ---: | ---: |
| Android phone or tablet | 240p | 480p |
| Browser | 360p | 720p |
| Android TV | 360p | 720p |

The Android and web players sample every five seconds. The [Apple viewer](APPLE_CLIENTS.md) currently reports a starting ceiling without adaptive upgrades. Upgrades need six consecutive samples with at least two seconds buffered and no stall or significant frame loss. After a downshift or failed upgrade, twelve healthy samples are required. Two consecutive stall samples or three with significant frame loss can trigger a downshift.

Auto can reach 4K within source, client, bandwidth and capacity limits. An Auto step up that the server cannot plan above the playing rung (for example a 4K HDR source tone-mapped at 1080p) is refused without starting a conversion; the player keeps its picture and stops asking for more until the next programme. Capacity raises also stop at that rung. 4K conversion requires hardware encoding and compatible 4K H.264 decoding. Compatible HDR can direct-play at source quality on tune.

Viewers of the same programme share a conversion when their device can decode its output (H.264 profile, level, size, frame rate and bitrate), the connection budget allows it, and it uses the same audio track and loudness processing. Converted surround audio is 5.1 AAC, so a device must also accept 5.1 AAC; Android phones and Google TV advertise it (downmixing to stereo where needed) so they can join conversions browsers started. A new viewer joins the best compatible running conversion that is at least as good as the one it would start, up to its manual ceiling or, in Auto, its decoder's ceiling. When the server is full, a compatible conversion at or above the device's minimum is joined instead of refusing. A 1080p phone therefore shares a 1080p conversion but starts its own rather than join a 4K one. Joined viewers continue when the first leaves, and a viewer's quality change can be shared once it reaches the presented moment. Logs record joins as `stream shared`, and `stream not shared` explains why a device could not decode a running conversion of the same programme.

When full, the server lowers the highest conversions one rung at a time (newest first, new viewer included), never below 480p. A shared conversion is lowered as one stream: the first viewer to follow starts the replacement and the others join it. Raises stop at the lowest limit among its viewers. Lowered viewers follow `serverCeiling` from playback status. The new viewer retries on `makingRoom`, showing "Freeing up server capacity…"; its place is held 30 seconds. Older apps that ignore it are not asked again. Freed capacity raises lowered viewers: equally while everyone fits, otherwise one rung each, TVs first, then browsers, then phones, oldest first within each. If 480p for everyone would not fit, the viewer sees "Server is at capacity". Logs record `capacity shared`.

Android quality replacements can start preparing ahead of the current position; the player switches only after the active picture catches up. SDR replacements use a hidden surface until then.

Each device remembers its quality selection and last successfully played quality for that server across channels, app restarts and browser reloads. Auto starts at the remembered tier, within current decoder, network and server limits, and continues adjusting while watching. The table above applies to a device with no learned setting. A lower-resolution source alone does not erase a higher learned tier. Manual selections persist until changed; successful manual playback can inform the next Auto tune. Browser site-data removal or app-data removal resets these preferences.

At each video start, the menu lists only presets within the current source and device limits, including lower-resolution programmes. It marks the current output in manual mode.

When a manual selection exceeds the server's measured conversion capability, the player explains the downgrade in the same overlay used for Tuning, then continues at the supported output. The requested ceiling remains available for the next programme. Manual changes keep the working picture while preparing the replacement; Auto adaptation stays disabled outside Auto.

Server logs show tune outcomes, ceiling changes, buffer and frame samples. A viewer departure is logged when the player ends its activity; an expired activity is logged separately. Background rendition releases do not indicate that a viewer left. See [transcoding calibration](VIDEO_PROCESSING.md).

## Processing and validation

FFmpeg uses bounded workers and can pause competing background work for expensive HDR conversions. MPEG-TS HLS converts 7.1 audio to 5.1 AAC. Direct play can preserve supported layouts.

At airing boundaries, unmeasured conversions can fall back to one rendition within CPU, memory and slot budgets. Unsustainable pipelines are blocked. HDR requires a matching pipeline.

Keep media mounts read-only and restrict writers. FFmpeg reopens validated paths, leaving a risk of pathname races.

Use synthetic fixtures for tuning, seeking, transitions, lease cleanup and concurrency. Cover direct play, remux, transcode and GPU. See [runtime tests](../tests/integration/README.md) and [TLS](TLS.md).
