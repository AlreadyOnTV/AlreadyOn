# Server platforms

[![AlreadyOn](../web/public/branding/header-doc.svg)](../README.md)

AlreadyOn maintains one server for three targets, intended to share a commit, version and release cycle. Docker and Linux packages are published in Nightly and Stable releases. Windows installers are published in Nightly releases from 26.12.04 and must pass [Windows release gates](WINDOWS_RELEASES.md) in every release.

| Target | Artifact | Packaging source | Guide |
| --- | --- | --- | --- |
| Docker | Container image | [`deploy/`](../deploy/README.md) | [Deployment](../deploy/README.md) |
| Linux | `.deb` and `.rpm` with a systemd service | [`packaging/linux/`](../packaging/linux) | [Native packages](NATIVE_PACKAGES.md) |
| Windows | `AlreadyOn-<version>-windows-x64.exe` installer with a Windows service | [`packaging/windows/`](../packaging/windows) | [Windows](WINDOWS.md) |

The web UI, API, database schema and library behavior are the same everywhere. Only process control, host metrics, file locking, paths and installation differ by platform.

Server administration shows the installation type detected from the running executable and host package or service registration, and the installed Stable or Nightly channel when recorded by the native build. Copied binaries and development previews may appear as unsupported installations. The owner-only `GET /api/admin/server-updates` endpoint returns this identity and the full running source revision when available. Native builds with discovery support can show a signed, compatible upgrade in the owner’s guide. See [native server update discovery](SERVER_UPDATES.md) for eligibility and release metadata.

The WebUI guide has an owner-only notice for actionable native DEB, RPM and Windows upgrades. **Update Now** asks for confirmation because installation interrupts streams. **Dismiss** hides the offered candidate until the app or website reloads. **Dismiss for 30 Days** snoozes upgrade notices across the owner's devices. Docker and unsupported installations have no guide notice. The notice requires a trusted native update provider, which will be added with the package and installer workflows.

## Where platform code lives

Go selects files by suffix or build tag. New platform implementations carry a `// Platform:` comment; files without a platform suffix contain shared behavior.

| Suffix or tag | Used by |
| --- | --- |
| no suffix | Shared code for every target |
| `_linux.go` | Linux packages and Docker |
| `_unix.go` / `//go:build unix` | Linux and Docker; macOS for development only |
| `_windows.go` | The Windows server |
| `_other.go` (`!linux && !windows`) | Development fallbacks that disable host-specific features |

Windows system calls live in [`server/internal/winsys`](../server/internal/winsys/doc.go); other packages wrap them behind the same functions their Linux files provide. Examples:

- `governor`: low-priority FFmpeg, workload-specific admission, and shared CPU and network pacing

Owners can inspect the background governor under **Server → Background Processing**. CPU and hard memory/paging limits apply to all groups. Storage pressure limits probes, indexing, loudness, scheduling, and calibration. Metadata transfers have their own concurrency and network allowance, with observed background transfer bytes used to estimate protected demand. Library scans retain priority over media analysis, and calibration reserves the background pool. Measurements interrupted by host contention are discarded.

Storage ownership is conservative with incomplete device or process data. Native Windows can report physical disk busy time and enforce child pause/resume, but may fall back to a busy-time threshold when the process cannot be attributed to a physical device. Background reads may fill a known device when latency and throughput still indicate room for them.
- `metrics`: host CPU, memory, disk and network samples
- `playback`: cache locks, sidecar opening and memory checks
- `cmd/server`: in-app restart and the Windows service

Keep behavior in shared files. Add a platform file only when the operating system needs a different implementation, and give every target an implementation so `GOOS=linux`, `GOOS=windows` and `GOOS=darwin` builds keep compiling.

Installed paths are set at link time. Windows builds use the `{exe}` and `{programdata}` placeholders resolved by `config.ExpandPath`, so the install directory can be moved. Web code must accept POSIX, drive-letter and UNC server paths; see [`folderPaths.ts`](../web/src/pages/admin/folderPaths.ts).

## Checks

Before changing platform code, run:

```sh
cd server
for os in linux windows darwin; do GOOS=$os go build ./...; done
GOOS=windows go vet ./...
```

Then run the usual `make lint` and `make test`. Linux and Docker retain their runtime suites. Windows PR checks cross-build, scan the exact installer payload and exercise counters, install/upgrade/uninstall on disposable Windows runners. The [local Windows VM](WINDOWS.md#development-vm) complements CI with Windows 11 browser/playback testing; do not run destructive installer tests against its existing account.
