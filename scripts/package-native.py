#!/usr/bin/env python3
"""Build identical native payloads as Debian and RPM packages."""
import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
VERSION_PATTERN = re.compile(r"\d+\.\d+\.\d+(?:-[A-Za-z0-9.]+)?\Z")
ALIASES = (
    "alreadyon-access-key",
    "alreadyon-clear-browser-sessions",
    "alreadyon-reset-password",
    "alreadyon-tls",
)


def run(command, *, cwd=ROOT, env=None):
    """Run a package build step with the caller's environment visible."""
    subprocess.run(command, cwd=cwd, env=env, check=True)


def package_version(value=None):
    """Normalize and validate the package version supplied by a release build."""
    revision = subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True
    ).strip()
    selected = value or f"{datetime.now().astimezone().strftime('%y.%m.%d')}-dev.{revision}"
    if not VERSION_PATTERN.fullmatch(selected):
        raise ValueError("version must be MAJOR.MINOR.PATCH with an optional release suffix")
    return selected, revision


def architectures():
    """Map Go's native architecture names to Debian and RPM package names."""
    machine = platform.machine().lower()
    names = {
        "x86_64": ("amd64", "x86_64"),
        "amd64": ("amd64", "x86_64"),
        "aarch64": ("arm64", "aarch64"),
        "arm64": ("arm64", "aarch64"),
    }
    if machine not in names:
        raise ValueError(f"native packaging does not support architecture {machine!r}")
    return names[machine]


def source_dirty():
    """Report whether package contents include work outside the recorded commit."""
    return bool(subprocess.check_output(
        ["git", "status", "--porcelain"], cwd=ROOT, text=True
    ).strip())


def copy_tree(source, destination):
    """Copy build outputs into the staged root after verifying they exist."""
    if not source.is_dir():
        raise FileNotFoundError(f"required build directory is missing: {source}")
    shutil.copytree(source, destination, dirs_exist_ok=True)


def build_artifacts(work, version, revision):
    """Compile web, server, and synthetic calibration inputs for one package."""
    benchmark = work / "benchmark-inputs"
    binary = work / "alreadyon-server"
    web = work / "web"
    run(["npm", "ci", "--prefix", "web"])
    run(["npm", "run", "build", "--prefix", "web"])
    copy_tree(ROOT / "web" / "dist", web)
    run(["scripts/generate-benchmark-inputs.sh", str(benchmark)])
    ldflags = " ".join((
        "-s", "-w",
        "-X github.com/alreadyonapp/alreadyon/server/internal/config.dataDir=/var/lib/alreadyon",
        "-X github.com/alreadyonapp/alreadyon/server/internal/playback.BenchmarkInputsDir=/usr/share/alreadyon/benchmark-inputs",
        "-X github.com/alreadyonapp/alreadyon/server/internal/config.webDir=/usr/share/alreadyon/web",
        "-X github.com/alreadyonapp/alreadyon/server/internal/httpapi.openAPISpecPath=/usr/share/alreadyon/openapi.yaml",
        f"-X github.com/alreadyonapp/alreadyon/server/internal/httpapi.nativeBuildVersion={version}_{revision[:7]}",
    ))
    run(
        ["go", "build", "-trimpath", "-ldflags", ldflags, "-o", str(binary), "./cmd/server"],
        cwd=ROOT / "server",
        env={**os.environ, "CGO_ENABLED": "0", "GOAMD64": "v1"},
    )
    return binary, web, benchmark


def stage_payload(root, version, revision, artifacts, *, dirty=False):
    """Create the shared FHS payload consumed by both package formats."""
    binary, web, benchmark = artifacts
    for path in (
        root / "usr/bin",
        root / "usr/share/alreadyon",
        root / "usr/share/doc/alreadyon",
        root / "usr/lib/systemd/system",
        root / "usr/libexec/alreadyon",
        root / "etc/alreadyon",
        root / "var/lib/alreadyon",
    ):
        path.mkdir(parents=True, exist_ok=True)
    shutil.copy2(binary, root / "usr/bin/alreadyon-server")
    (root / "usr/bin/alreadyon-server").chmod(0o755)
    for alias in ALIASES:
        (root / "usr/bin" / alias).symlink_to("alreadyon-server")
    copy_tree(web, root / "usr/share/alreadyon/web")
    copy_tree(benchmark, root / "usr/share/alreadyon/benchmark-inputs")
    shutil.copy2(ROOT / "api/openapi.yaml", root / "usr/share/alreadyon/openapi.yaml")
    shutil.copy2(ROOT / "LICENSE", root / "usr/share/doc/alreadyon/LICENSE")
    shutil.copy2(ROOT / "packaging/linux/alreadyon.service", root / "usr/lib/systemd/system/alreadyon.service")
    shutil.copy2(ROOT / "packaging/linux/alreadyon.env", root / "etc/alreadyon/alreadyon.env")
    firewall = root / "usr/libexec/alreadyon/firewall-19902"
    shutil.copy2(ROOT / "packaging/linux/firewall-19902.sh", firewall)
    firewall.chmod(0o755)
    stamp = {
        "source_revision": revision,
        "version": version,
        "source_dirty": dirty,
    }
    (root / "usr/share/alreadyon/build.json").write_text(json.dumps(stamp, indent=2) + "\n")


def file_digest(path):
    """Return the SHA-256 value recorded for a package asset."""
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build_deb(stage, output, version, deb_arch):
    """Build the staged payload into one installable Debian package."""
    root = stage / "deb-root"
    shutil.copytree(stage / "root", root, symlinks=True)
    control = root / "DEBIAN"
    control.mkdir()
    (control / "control").write_text(
        "\n".join((
            "Package: alreadyon",
            f"Version: {version}",
            "Section: video",
            "Priority: optional",
            f"Architecture: {deb_arch}",
            "Depends: adduser, ca-certificates, ffmpeg, passwd, systemd, tzdata",
            "Maintainer: AlreadyOn <maintainers@alreadyon.app>",
            "Homepage: https://github.com/AlreadyOnTV/AlreadyOn",
            "Description: Personal media channel server",
            " AlreadyOn schedules local media into channels with a web guide and continuous playback.",
            "",
        ))
    )
    for name in ("postinst", "prerm", "postrm"):
        target = control / name
        shutil.copy2(ROOT / f"packaging/linux/debian/{name}.sh", target)
        target.chmod(0o755)
    (root / "etc/alreadyon/alreadyon.env").chmod(0o640)
    package = output / f"alreadyon_{version}_{deb_arch}.deb"
    run(["dpkg-deb", "--root-owner-group", "--build", str(root), str(package)])
    return package


def build_rpm(stage, output, version, rpm_arch):
    """Build the staged payload into one installable RPM package."""
    rpm_version, separator, release = version.partition("-")
    rpm_release = release if separator else "1"
    top = stage / "rpmbuild"
    for directory in ("BUILD", "BUILDROOT", "RPMS", "SOURCES", "SPECS", "SRPMS"):
        (top / directory).mkdir(parents=True, exist_ok=True)
    run([
        "rpmbuild", "-bb",
        "--define", f"_topdir {top}",
        "--define", f"package_root {stage / 'root'}",
        "--define", f"package_version {rpm_version}",
        "--define", f"package_release {rpm_release.replace('-', '.')}",
        "--define", f"package_arch {rpm_arch}",
        str(ROOT / "packaging/linux/alreadyon.spec"),
    ])
    candidates = list((top / "RPMS").rglob("*.rpm"))
    if len(candidates) != 1:
        raise RuntimeError(f"expected one RPM output, found {len(candidates)}")
    package = output / f"alreadyon-{version}.{rpm_arch}.rpm"
    shutil.copy2(candidates[0], package)
    return package


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("formats", nargs="+", choices=("deb", "rpm"))
    parser.add_argument("--version")
    parser.add_argument("--output", type=Path, default=ROOT / "dist/native")
    parser.add_argument(
        "--prebuilt",
        action="store_true",
        help="reuse server/alreadyon-server, web/dist, and .private/benchmark-inputs",
    )
    args = parser.parse_args()
    version, revision = package_version(args.version)
    deb_arch, rpm_arch = architectures()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="alreadyon-package-") as directory:
        work = Path(directory)
        if args.prebuilt:
            artifacts = (
                ROOT / "server/alreadyon-server",
                ROOT / "web/dist",
                ROOT / ".private/benchmark-inputs",
            )
        else:
            artifacts = build_artifacts(work, version, revision)
        dirty = source_dirty()
        stage_payload(work / "root", version, revision, artifacts, dirty=dirty)
        packages = []
        for package_format in args.formats:
            packages.append(
                build_deb(work, output, version, deb_arch)
                if package_format == "deb"
                else build_rpm(work, output, version, rpm_arch)
            )
        manifest = {
            "source_revision": revision,
            "version": version,
            "source_dirty": dirty,
            "artifacts": {
                path.suffix.removeprefix("."): {
                    "file": path.name,
                    "sha256": file_digest(path),
                }
                for path in packages
            },
        }
        (output / "native-release.json").write_text(json.dumps(manifest, indent=2) + "\n")
    for package in packages:
        print(package)


if __name__ == "__main__":
    main()
