# Native server update discovery

Server owners can see a compatible upgrade at the top of the WebUI guide on native DEB, RPM and Windows installations built with update discovery. The notice shows the release and build number. Dismiss lasts until reload. Dismiss for 30 Days is stored on the server for that owner. With installation disabled, the notice links to GitHub Releases. Docker deployments, non-owners and native builds without discovery stamps have no notice.

The server checks only its installed Stable or Nightly channel. It verifies a signed envelope with the Ed25519 public key built into the executable. The signed metadata records the release tag, exact source commit, increasing build number, validity window and each compatible GitHub release asset's ID, filename, size and SHA-256 digest. The server matches both package format and architecture and requires a newer build, including when the tag is reused on the same day. It does not show a candidate after the verified feed expires.

## Enable installation on a Linux server

The host administrator can opt in after installing a discovery-capable DEB or RPM:

```sh
sudo systemctl enable --now alreadyon-update.socket
```

Update Now asks the owner to confirm the interruption before starting. The systemd socket is accessible to the dedicated AlreadyOn service account. The worker rechecks the signed candidate against the installed build and checks the downloaded package's size, digest, package identity and version. It runs a single local-package transaction through APT or DNF and reports when the registered package and restarted service match. Package manager logs and verification failures are available in `journalctl -u alreadyon-update.service`. The package files include per-build package revisions so the package manager can apply a same-day upgrade.

To turn off in-app installations, wait for any active transaction to finish and then run `sudo systemctl disable --now alreadyon-update.socket`. Windows discovery is read-only while its updater service is in development.

## Prepare a feed for release review

The existing [product website](WEBSITE.md) is the destination for the two small metadata files at `https://alreadyontv.com/updates/server/stable.json` and `https://alreadyontv.com/updates/server/nightly.json`. The packages stay on [GitHub Releases](https://github.com/AlreadyOnTV/AlreadyOn/releases). Preparing a feed does not publish it. The standard release workflows currently build without discovery stamps.

Use a maintainer-controlled Ed25519 PKCS#8 PEM signing key. Keep the private key out of build systems and repositories. Only the public key is needed to build packages. For a local fixture, use a disposable key.

```sh
cd server
go run ./cmd/update-feed -key /path/to/signing.pem -public-key
```

From the repository root, build both package sets with matching `--update-build` and `--update-public-key` values on the validated source commit. Use a strictly increasing positive integer per channel, including for same-day replacements. Reuse an allocated number only to refresh metadata for the exact same release assets and source. Use a new number when publishing new assets. The package manifests record the embedded values.

```sh
python3 scripts/package-native.py deb rpm --version "$tag" \
  --update-build "$build" --update-public-key "$public_key"
python3 scripts/package-windows.py installer --version "$tag" \
  --update-build "$build" --update-public-key "$public_key"
```

After the packages and both provenance files reach the approved GitHub release, save the authenticated release API response. Pass the validated source commit and a directory containing the exact release packages and provenance retained from the build. The signer checks the files and their provenance against the published asset IDs and digests. Its standard output is the signed envelope, ready for review and separate publication to the corresponding website path.

```sh
gh api "repos/AlreadyOnTV/AlreadyOn/releases/tags/$tag" > release.json
cd server
go run ./cmd/update-feed -key /path/to/signing.pem -release ../release.json \
  -assets /path/to/validated-assets -source "$source_sha" > "$channel.json"
```

For an approved website publication, place each envelope under `website/updates/server/` in the website repository. Each envelope expires after 30 days. Re-sign and republish the same current release before expiration if its channel has no new build.
