# Native server update discovery

Server owners can see a compatible upgrade at the top of the WebUI guide on native DEB, RPM and Windows installations built with update discovery. The notice shows the release and build number. Dismiss lasts until reload. Dismiss for 30 Days is stored on the server for that owner. With installation disabled, the notice links to GitHub Releases. Docker deployments, non-owners and native builds without discovery stamps have no notice.

The server checks only its installed Stable or Nightly channel. It verifies a signed envelope with the Ed25519 public key built into the executable. The signed metadata records the release tag, exact source commit, increasing build number, validity window and each compatible GitHub release asset's ID, filename, size and SHA-256 digest. The server matches both package format and architecture and requires a newer build, including when the tag is reused on the same day. It does not show a candidate after the verified feed expires.

## Enable installation on a Linux server

The host administrator can opt in after installing a discovery-capable DEB or RPM:

```sh
sudo systemctl enable --now alreadyon-update.socket
```

Update Now asks the owner to confirm the interruption before starting. The systemd socket is accessible to the dedicated AlreadyOn service account. The worker rechecks the signed candidate against the installed build and checks the downloaded package's size, digest, package identity and version. It runs a single local-package transaction through APT or DNF and reports when the registered package and restarted service match. Package manager logs and verification failures are available in `journalctl -u alreadyon-update.service`. The package files include per-build package revisions so the package manager can apply a same-day upgrade.

To turn off in-app installations, wait for any active transaction to finish and then run `sudo systemctl disable --now alreadyon-update.socket`.

## Enable installation on Windows

After installing a discovery-capable release, run its installed executable in an administrator PowerShell. For the default path:

```powershell
& "$env:ProgramFiles\AlreadyOn\alreadyon-server.exe" enable-native-updates
```

The owner can then select **Update Now**. The unprivileged AlreadyOn service starts a separate on-demand Windows service with the candidate ID. The updater validates the registered installation path on a fixed local drive. The installation and its ancestors must be protected from non-administrative writes and free of junctions or symbolic links. For example, use a dedicated directory under Program Files. The worker independently verifies the signed release and downloaded bytes before running the NSIS installer in place. Success requires a matching installed build and a service that has finished startup.

Automatic upgrades are off by default. After provisioning, the owner can enable them in **Server → Automatic Windows Updates**. The maintenance window uses the server clock and can cross midnight. AlreadyOn waits for active viewers, new playback requests in progress, library maintenance and benchmarks to clear. After it commits to the upgrade, new tunes can retry after the restart. An automatic attempt starts at most once per maintenance window. A failed attempt can be retried manually.

Older installations need one manual in-place upgrade to a discovery-capable build before provisioning. Back up `%ProgramData%\AlreadyOn` with the service stopped before enabling unattended upgrades. The update status survives a restart, and failures are logged in `%ProgramFiles%\AlreadyOnUpdater\updater.log`. After an interrupted upgrade, check the service and installer logs, then rerun the current trusted installer in its registered directory if needed. Restore the matching pre-upgrade data backup if recovery requires an older binary because database migrations may prevent downgrades. To revoke the helper, run `disable-native-updates` in an administrator terminal after any active transaction finishes.

## Prepare a feed for release review

The existing [product website](WEBSITE.md) serves the metadata at `https://alreadyontv.com/updates/server/stable.json` and `https://alreadyontv.com/updates/server/nightly.json` after publication. The packages stay on [GitHub Releases](https://github.com/AlreadyOnTV/AlreadyOn/releases). The Build and Publish workflow stamps native releases whose source includes `packaging/native-update-key.pub`, using a shared workflow sequence number for Linux and Windows. It passes validation before publishing those packages.

Use a maintainer-controlled Ed25519 PKCS#8 PEM signing key. Keep the private key out of build systems and repositories. Only the public key is needed to build packages. For a local fixture, use a disposable key.

```sh
cd server
go run ./cmd/update-feed -key /path/to/signing.pem -public-key
```

For disposable tests, build both package sets from the repository root with matching `--update-build` and `--update-public-key` values. Use a strictly increasing positive integer per channel, including for same-day replacements. Reuse an allocated number only to refresh metadata for the exact same release assets and source. The package manifests record the embedded values.

```sh
python3 scripts/package-native.py deb rpm --version "$tag" \
  --update-build "$build" --update-public-key "$public_key"
python3 scripts/package-windows.py installer --version "$tag" \
  --update-build "$build" --update-public-key "$public_key"
```

After the packages and both provenance files reach the approved GitHub release, save the authenticated release API response. Pass the validated source commit and a directory containing the exact release packages and provenance. For an existing channel, retrieve its currently published envelope and include it with `-previous` even if it has expired. The signer checks provenance against the uploaded asset IDs and digests and rejects rollback or reuse of a build number with different assets.

```sh
gh api "repos/AlreadyOnTV/AlreadyOn/releases/tags/$tag" > release.json
cd server
go run ./cmd/update-feed -key /path/to/signing.pem -release ../release.json \
  -assets /path/to/validated-assets -source "$source_sha" > "$channel.json"
```

For an approved website publication, place the reviewed envelope under `website/updates/server/` in the website repository and verify the deployed bytes at the channel URL. Each envelope expires after 30 days. Re-sign and republish the same current release before expiration if its channel has no new build.
