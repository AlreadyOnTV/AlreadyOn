# Apple viewer acceptance

Use [Apple Build and Publish](APPLE_RELEASES.md) for every Apple compilation and automated Apple test. Keep release suites and real-device acceptance under maintainer control. Store evidence with the development work item.

## First unsigned run

Once the workflow is on the default branch, confirm that `APPLE_DISTRIBUTION_ENABLED` is unset. With approval, dispatch **Apple Build and Publish** on dev with all inputs blank. Check that the resolved revision matches the dispatch commit and that delivery was skipped.

Runners prefer iPhone 17 and Apple TV 4K (3rd generation) on the newest compatible runtime (17+). Check both summaries for the correct revision, passing tests and household journeys before recording C02 acceptance. Missing results, zero passes or failures block delivery. For missing results, inspect project generation and build logs.

## Automated checks

- Repository policy tests inspect workflow triggers, permissions, provenance and distribution rules without invoking Apple tools.
- Both simulator targets exercise address parsing, cookie requirements, scoped URLs, direct and HLS timing and caption boundaries.
- Check the AVFoundation MIME results and compare the encoded Apple report with the Go planner’s shared capability fixture. Cover unsupported profiles, cache expiry, Auto startup, manual ceilings and recovery. A successful MIME check does not prove sustained decoding or live HLS playback.
- UI tests use `-SyntheticHousehold` and intercept requests with an in-memory session. Test Keychain on devices. The runner generates the simulator movie, which signed archives omit. Verify server entry, login, profile selection, channel list and player readiness. Both platforms test incorrect and correct profile PINs, a teen lineup excluding the last watched adult channel, preferred audio in the tune request and a tier change during viewing. Check stream limits, offline retry, Settings, reconnect and foreground recovery. Verify Auto-first quality ordering and select a visible manual option. Check TV remote focus, Play/Pause and control visibility.
- Verify inline iPhone tuning, timeline gaps, repeated local hours, fixed labels, live-time return, remembered channels, live fallback and disabled off-air rows. Verify captions disappear after selecting Off. Refresh iPhone controls before tapping or checking the fullscreen channel label. Check TV Back during fullscreen playback.
- Verify midnight, noon, daylight-saving transitions, fractional program boundaries and gaps with fixed dates. A single simulator guide response provides both sides of the rollover. Check that the preview and Up Next advance before the next network poll. On devices, check the clock after changing time zones and returning from fullscreen or the background.
- Saved-session journeys seed an isolated in-memory credential and remembered profile. They cover an already revoked session, a locked profile, explicit sign-out and revocation during playback renewal. Unit tests check cookie serialization, offline logout and late responses after account changes. Test actual Keychain persistence by quitting and relaunching on a device.
- Before timing playback, check credential-free HTTPS readiness on 127.0.0.1. The runner serves an extensionless MP4 with ranges and dated MPEG-TS HLS. Management requests stay in memory. Only simulator unit tests receive its port, temporary public CA and fingerprint. The server requires the channel token on MP4, playlists and segments and rejects account credentials. Verify the unapproved CA fails and approved byte ranges succeed. AVPlayer reads through the per-lease loopback relay. Check that the local asset URL omits the server token. Check direct, remux and delayed-ready transcode plans for seek position adjusted for preparation before the seek, advancing video and lease cleanup. Both HLS plans share a finite playlist without live transcoding.
- Verify channel wrapping and rapid switches with delayed grants, tunes, renewals and cleanup. Check expired entries and MP4-to-HLS handoff on a fresh lease.
- The UI fixture accepts only `https://fixture.alreadyon.test:443`, handles unknown routes locally, ignores saved preferences and keeps cookies in memory. Playback applies scope checks and requires the bundled MP4 without network fallback. Project generation rejects preexisting fixtures. Archive verification rejects bundled fixture media.
- Both unit test bundles use temporary public certificates generated on the runner. Offline Apple trust evaluation checks private CA rejection, explicit approval, renewal, expiry, hostname checks and replacement. A simulated profile request failure verifies the reconnect screen. The certificate fixtures are excluded from viewer targets.
- Runner tests cannot establish household network compatibility, remote hardware behavior or physical device performance. Treat simulator and device results separately.

## Household checks

Use authorized test accounts and non-sensitive media. Record OS, model, revision and build number for each run.

1. Check first use, denied network access, approved certificate, changed certificate and a trusted public certificate. Confirm the second connection reuses only matching trust.
2. Try a direct connection from each [approved subnet](TV_PAIRING_NETWORKS.md) and an unapproved test network with a fresh session. Check an Android device against the same policy. A preexisting session does not exercise PIN eligibility.
3. Exercise invalid and valid TV PINs, locked profiles, switching, viewer permissions, sign-out and revocation. Verify the server labels iPhone and Apple TV sessions correctly.
4. Check the current slot and programme changes against server time. Switch channels quickly. Exercise direct MP4, remux and transcoded HLS. Check audio, subtitles, quality controls, offline recovery and capacity errors.
5. On iPhone test inline controls, mute, fullscreen rotation and both PiP methods. Check PiP pause, restore, stop and lease cleanup. On Apple TV, scroll past the first screen. Check that the ruler stays aligned and the thin red outline follows one program. Try short slots and long titles. Verify Up/Down tuning and Back. Check focus after dismissing Playback Options and after an incorrect pairing PIN. Check for an unobstructed picture after the controls fade or are dismissed. Verify three-second auto-hide, reveal, VoiceOver and large text on both.
6. Watch across multiple programme and commercial boundaries. Check lease cleanup after exit. Record any decoder and display limitations, especially 4K, HDR and HEVC.
7. Confirm manual dev, manual main and the next approved Stable build show the expected source and revision. Check both processed platform builds are available to the intended internal group only.

Document failed scenarios and retest fixes on the affected platform. No public demo, external invitation or App Store submission belongs in this acceptance pass.
