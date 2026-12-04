# Native server packages

[![AlreadyOn](../web/public/branding/header-doc.svg)](../README.md)

Native Debian and RPM packages install `/usr/bin/alreadyon-server`, the web UI and API definition under `/usr/share/alreadyon`, and state under `/var/lib/alreadyon`. They create an `alreadyon` system account and non-root systemd service.

Windows and Docker builds are covered in [server platforms](PLATFORMS.md). The supported validation targets are Ubuntu 26.04 LTS for the Debian package and Fedora 45 for the RPM. Other systemd Linux distributions must provide equivalent FFmpeg, certificate, timezone and package-manager dependencies.

## Build

Install Go and Node versions from [the toolchain guide](TOOLCHAIN.md), a full FFmpeg/FFprobe build with H.264 and HEVC encoders, and `dpkg-deb` for Debian packages or `rpmbuild` for RPMs. Build one or both formats from the repository root:

```sh
make package-deb
make package-rpm
make package-native
```

Outputs and a provenance manifest are written to `dist/native/`. Override the generated version with `python3 scripts/package-native.py deb rpm --version YY.MM.DD-nightly` for a controlled release build. A complete build regenerates deterministic calibration fixtures, web assets and the Go server from the current checkout. GitHub candidate validation builds and scans both formats from the exact source commit; release publication attaches those verified Nightly bytes.

## Install and verify

On Debian-family hosts:

```sh
sudo apt install ./dist/native/alreadyon_*_amd64.deb
```

On Fedora-family hosts:

```sh
sudo dnf install ./dist/native/alreadyon-*.x86_64.rpm
```

Installation enables and starts `alreadyon.service`. It opens TCP 19900 and 19902 with `firewalld` or `ufw` and tracks new rules independently. Other firewalls require manual rules. Pre-existing 19902 rules are retained, including separate firewalld runtime and permanent rules. Current 19900 handling cannot reliably distinguish pre-existing runtime-only firewalld or disabled ufw rules; check those rules after removal. Verify `systemctl status alreadyon` and open `https://SERVER_IP:19900`. The first browser visit creates the owner account. ACME HTTP-01 public validation also requires forwarding external TCP 80 to 19902.

Use `sudo systemctl restart alreadyon` after editing `/etc/alreadyon/alreadyon.env`. The only startup variable is `ALREADYON_WEB_PORT`, which defaults to 19900. Changing it requires a matching manual firewall update. Package upgrades preserve state, identity, configuration and firewall rules. Full package removal is destructive: it stops and disables the service, closes package-owned firewall rules, removes the `alreadyon` user/group, and deletes `/etc/alreadyon` and `/var/lib/alreadyon`. Back up the state directory before uninstalling.

## Media access and FFmpeg

Grant the `alreadyon` account read access to configured media roots. Do not run the service as root or grant it recursive write access to media. Debian packages install the full `ffmpeg` dependency. Fedora's package recommends `ffmpeg-free`; install RPM Fusion's full `ffmpeg` when the dashboard reports unsupported codecs. Full FFmpeg is also required to build the packaged calibration fixtures. The package adds `alreadyon` to `render` and `video` when those groups exist, but existing hardware permissions still apply.

Administrative commands are packaged as `alreadyon-access-key`, `alreadyon-clear-browser-sessions`, `alreadyon-reset-password` and `alreadyon-tls`. Run them as the `alreadyon` account so CLI changes use the same persistent state as the service:

```sh
sudo -u alreadyon alreadyon-tls health
```

Native package releases retain the same source revision and public checks as container releases. Package-manager signatures and repository hosting remain separate maintainer-controlled publication gates.
