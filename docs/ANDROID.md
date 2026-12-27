# Android

[![AlreadyOn](../web/public/branding/header-doc.svg)](../README.md)

The Android clients use Kotlin, Compose and Media3. Phone/tablet and TV discover local HTTPS servers for 30 seconds while offering [manual entry](SERVER_CONNECTION.md). Choosing a server stops discovery. They accept the instance certificate, sign in with username and the WebUI-configured 6–12 digit TV PIN, and share profiles, guide browsing and playback.

Use [the app guide](../apps/android/README.md) to build. Keep `io.github.alreadyonapp.alreadyon`; signing keys and update credentials remain private.

## Boundaries

Server owners can [limit new TV PIN sign-ins to selected private subnets](TV_PAIRING_NETWORKS.md).

Management calls use authenticated sessions; media delivery uses scoped credentials. Profile and account permissions remain server-enforced. Persist only necessary session state and review storage, backup and logout behavior before release.

Native onboarding accepts the instance certificate on first connection without a fingerprint confirmation screen and validates subsequent HTTPS requests against that instance certificate. PIN sign-in requires a direct LAN connection. Phone/tablet and TV use the installed numeric keyboard for **TV Pairing PIN (6–12 digits)**. Username Next moves to the PIN. Done dismisses the keyboard and focuses Connect when the fields are valid. **Connect**, **Go Back** and **Help** share one row. Go Back retains the address draft. Help explains WebUI Settings and the separate profile PIN. Phone **Check Server / Rescan** actions also share a row, with matching extra spacing above both sign-on button rows.

## Validation

Check sign-in, profiles/PINs, channel changes, transitions, tracks, rotation and recovery. Phone and TV quality options follow the verified decoder. Compatible HDR files can play directly; 4K conversion requires a hardware encoder. Auto quality replacements warm silently and align to the current source position before switching. Test picture-in-picture only on phones; TV and WebUI omit it. Use synthetic fixtures and record codec limitations.

On the phone APK, rotating to landscape opens fullscreen and rotating back to portrait restores the guide. Tapping Fullscreen in portrait switches to landscape until you exit fullscreen with the player button or Back. The Picture in Picture button sits beside Fullscreen on supported phones.

Phone and TV playback controls hide after three seconds of inactivity during live playback. Tap the video or use the TV remote to show them again.

On phones, tap the picture-in-picture video to reveal Android’s menu. Use Play or Pause and Mute or Unmute in the bottom row. Resuming playback rejoins the current live airing. Controls stay visible while tuning. Tap Play to retry after errors.

See [emulator setup](ANDROID_EMULATOR.md), [playback](PLAYBACK.md) and [OpenAPI](../api/openapi.yaml).

See [Google TV](GOOGLE_TV.md) and [TV review](TV_DEVICE_REVIEW.md).

## App updates

Signed releases offer verified APK updates while preserving settings; debug packages skip update checks. Android installation still requires user approval. See [update behavior and synthetic tests](ANDROID_UPDATES.md) for download, validation, replacement and recovery contracts.

See [subtitle modes](SUBTITLES.md).

Phone and TV Sign Out clears the saved account session and keeps the server address and trust settings. Selecting the recent server prompts for a username and pairing PIN. WebUI revocation, expiry and account restrictions also require fresh authentication. Network, TLS and scoped playback failures retain the cookie during ordinary playback recovery.

Active clients refresh shared profile settings and avatars every five minutes and on app resume, preserving local settings drafts and playback choices.

Phone and TV guide headers show the current device-local time in the profile’s time format. The clock updates on minute boundaries and immediately on resume. Its left inset matches the channel numbers below.

Fullscreen guides stay current. Returning restores the watched row as close to the top as the lineup allows, current slot leftmost and live airing in red. The final channel stays at the bottom when the guide reaches its end.
