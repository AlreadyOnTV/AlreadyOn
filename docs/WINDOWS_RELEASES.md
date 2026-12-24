# Windows release gates

Windows shares the application's Nightly/Stable cycle. Both channels currently permit **explicitly unsigned** Windows installers. Azure setup and Authenticode signing are deferred, not silently bypassed when signing fails. Android signing and image attestations remain unchanged.

## Unsigned installation

Release metadata records `signing: unsigned`. The [Windows installation guide](WINDOWS.md) describes publisher and SmartScreen warnings. Managed-device policies may block installation. Checksums bind downloaded bytes but do not establish an Authenticode publisher identity. Do not disable organizational security controls to install the application.

## Paired media runtime

[Windows Media Runtime](../.github/workflows/windows_media.yml) builds FFmpeg and its required CPU libraries from [checksummed sources](../packaging/windows/media/sources.json). It exports:

- Static Windows x64 FFmpeg/FFprobe binaries and license notices.
- Complete matching dependency source archives and the build recipe.
- Binary/source checksums, executable identities and a dependency/toolchain inventory.

The source archive is itself a container build context. It records compiler packages but does not promise bit-for-bit reproducibility. The isolated cross-builder uses Ubuntu 26.04 and its packaged CMake 4.x, supported by x265 4.2.

The supported media profile retains H.264/AAC output, 8/10/12-bit HEVC, AV1 software decoding, PNG thumbnails and CPU HDR tone mapping. Windows hardware transcoding remains unavailable. This is an application-specific runtime, not a promise of every optional third-party FFmpeg CLI feature.

Build locally with `make windows-media`, then `python3 scripts/package-windows.py installer`. Docker users can run `python3 packaging/windows/media/windows_media.py build --engine docker`. No compiler, Docker or source download is required on an end user's Windows machine.

CI caches by recipe/dependency hash and verifies cached bytes and source contents before reuse. Update source pins or the builder recipe to refresh dependencies/tooling; an application-only change need not rebuild media. No separate repository, manually assembled source index or external source-bundle approval flag is needed.

## Validation and publication

Read-only PR validation builds an installer from exact source, vets Windows code, scans the payload and tests counters plus installation, upgrade and data-preserving uninstall on disposable Windows runners. Synthetic media checks cover encoding, probing, thumbnails, HDR and AV1. The local Windows 11 VM complements hosted validation; never run destructive installer tests against its existing account or database.

Playback validation checks that a temporary Windows sharing violation during playlist replacement delays HLS timing capture until the next poll or FFmpeg exit. A sharing violation on the final read still fails the worker.

Both release channels require clean source, matching versions, explicit unsigned status, corresponding-source content verification and successful runtime/scanner gates. `windows-release.json` binds those identities; release `SHA256SUMS` includes the installer and source archive. Source materials are published alongside each installer, not left solely in expiring CI artifacts or a prunable base-image cache.

Each uploading job exposes its attempt-specific artifact name as a job output, and callers consume that output. Re-running only failed publication jobs therefore reuses the validated Windows artifact instead of looking for an upload from the new attempt.

This automates corresponding-source availability under [GPLv3 section 6](https://www.gnu.org/licenses/gpl-3.0.html#section6). A license file or FFmpeg-only tarball cannot replace the sources/build materials for the complete distributed build. Static codec vulnerability matching remains incomplete; inventory is not a security certification.
