# Container deployment

[![AlreadyOn](../web/public/branding/header-doc.svg)](../README.md)

Use [docker-compose.example.yml](../docker-compose.example.yml) as a starting point. Review mounts, ports and identity before starting. Images are published at `ghcr.io/alreadyontv/alreadyon`.

For a direct systemd installation without Docker, build and install the equivalent Debian or RPM package described in [native packages](../docs/NATIVE_PACKAGES.md). Native packages and container deployments use the same service port and TLS state contract but must not share the same live data directory.

`nightly` is the manually published development channel; `latest` points to the Nightly selected for Stable, and `stable` is a legacy alias. Pin a validated digest for reproducible deployments.

## Configure

Persist writable application configuration and database storage. Mount library media read-only at `/data/media`. Configure the actual media root in the application. GPU access must match host and container permissions.

The runtime uses HTTPS port 19900 for UI, API and media. Port 19902 is reserved for HTTP-01 challenges when needed. See [TLS](../docs/TLS.md) for local trust and public certificates. Create the owner through first-run setup.

Native clients discover servers by scanning the current IPv4 LAN's published HTTPS port 19900 for up to 30 seconds. Standard Docker bridge networking supports discovery. Publish 19900 on a LAN-reachable host address. Guest isolation and firewalls can prevent discovery. Port 19901 is unused.

For direct public access, map host port 443 to container HTTPS port 19900 and forward WAN TCP/443 to host TCP/443. If AlreadyOn manages certificates with HTTP-01, map host port 80 to container challenge port 19902 and forward WAN TCP/80 to host TCP/80. External port 80 is required for HTTP-01. The challenge listener serves only ACME validation requests, not application traffic or general redirects. Native LAN pairing connects directly to 19900. AlreadyOn can run as a single Compose service on the default bridge without Traefik, a tunnel or an external Docker network. A reverse proxy is optional; preserve the application certificate with TLS passthrough when AlreadyOn owns TLS.

The example documents supported identity/timezone/port settings. Keep tokens, custom domains and private host configuration in local files excluded from Git. Do not add undocumented environment variables.

## Validate and update

Verify image digest/revision, UI, mounts and relevant codec behavior. For compose-only validation, use `docker compose config --quiet` followed by `docker compose up -d --force-recreate --pull never alreadyon` to retain the installed image. Verify public and LAN HTTPS, container health and restart count before accepting the new configuration. Preserve live data during updates. Use one service per installation.

The optional `alreadyon-nightly-sync` timer checks hourly for a newer Nightly image, then stages and health-checks the replacement before retaining it. Review its host paths and image target before enabling it.

For development builds, `make image` builds locally and `make test-container` validates a disposable runtime. Full release checks and maintainer-controlled publication are described in [delivery](../docs/CI_CD.md). Review timing and targets before enabling automatic updates.

Review [LICENSE](../LICENSE) and third-party codec/dependency obligations before redistributing images.
