# Windows release gates

Windows shares the application's Nightly/Stable cycle, but **is not ready for publication** until the external signing and redistribution gates below are configured and verified. Do not mark the release PR ready or publish the website's availability claim early.

## Validation and provenance

Read-only PR validation builds an unsigned installer from the exact candidate, vets Windows code, scans the unpacked payload and tests native counters plus installation, upgrade and data-preserving uninstall on disposable Windows Server runners. Windows 11 browser/playback acceptance uses the local VM. Never point destructive installer tests at a machine containing an existing installation or database.

Nightly and Stable rebuild Windows artifacts from their selected source and version. Release validation requires corresponding-source materials, then signs the installer, repeats installer/runtime checks and scans the final signed payload. `windows-release.json` binds the source, version, installer and source-bundle checksums. Release `SHA256SUMS` includes those assets. New publications require Windows success alongside existing image, Linux and Android gates; historical Linux-only releases remain readable.

## Azure Artifact Signing

Create a protected GitHub environment named `windows-release`, restricted to approved `dev`/`main` runs with maintainer approval. Configure these environment variables (GitHub configuration variables, not application environment variables):

- `AZURE_SIGNING_CLIENT_ID`, `AZURE_SIGNING_TENANT_ID`, `AZURE_SIGNING_SUBSCRIPTION_ID`
- `AZURE_SIGNING_ENDPOINT`, `AZURE_SIGNING_ACCOUNT`, `AZURE_SIGNING_PROFILE`

In Azure, complete identity validation and create a public-trust certificate profile. Grant the federated identity only the signing role on that profile. Bind OIDC to `repo:AlreadyOnTV/AlreadyOn:environment:windows-release`; do not authorize PR refs. See [Microsoft's action](https://github.com/Azure/artifact-signing-action) for resource/region setup.

Both channels require valid, RFC3161-timestamped Authenticode signatures. There is no unsigned publication fallback. This signs the installer; bundled executables and the generated uninstaller are not independently Authenticode-signed. Signing does not guarantee SmartScreen reputation. Azure identity, billing, environment protection and a successful hosted signing run are maintainer-controlled prerequisites.

## FFmpeg redistribution

The current upstream archive includes binaries and a GPL license, but its upstream source link alone does not establish complete corresponding-source availability for statically linked dependencies.

Before publication, obtain and review a complete matching source bundle: FFmpeg, linked dependency sources, patches, configuration and build scripts. Add `packaging/windows/ffmpeg-sources.json` with `binary_sha256` matching the pinned FFmpeg archive, an HTTPS `url`, `sha256`, and a filename matching `ffmpeg-<identifier>-source.tar.xz`. The workflow verifies and publishes those exact bytes beside the installer. Missing metadata, a mismatch or failed download blocks publication. Do not substitute an unverified upstream tarball or a license-only approval flag.

Trivy covers recognized binaries/packages and secrets; static FFmpeg/codec vulnerability inventory remains a documented coverage gap, not a clean bill of health.
