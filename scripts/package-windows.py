#!/usr/bin/env python3
"""Stage the native Windows server (amd64) from a Linux build host.

Platform: Windows. Cross-compiles the server, bundles the web UI, synthetic
benchmark inputs, the OpenAPI document and a pinned, checksummed FFmpeg build
so the installed server needs no other software. The staged directory is the
installer payload and is what scripts/windows/dev-vm.sh deploy copies to the
local development VM.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import tempfile
import urllib.request
import zipfile


ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("package_native", ROOT / "scripts/package-native.py")
native = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(native)

# FFmpeg 9.1 includes the -readrate_initial_burst fix that Linux images patch
# into 8.0.x. Gyan.dev builds are GPLv3; the license and the matching source
# reference are copied beside the executables for redistribution.
FFMPEG = {
    "version": "9.1",
    "url": "https://github.com/GyanD/codexffmpeg/releases/download/9.1/ffmpeg-9.1-essentials_build.zip",
    "sha256": "b9bbbb3acece000cbeec994f856649354e52c773807841e78908374b24d658fd",
    "source": "https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz",
}
SERVER = "alreadyon-server.exe"
# Placeholders are resolved by config.ExpandPath at run time, so the install
# directory can be chosen freely while data stays under %ProgramData%.
LINK_PATHS = {
    "config.dataDir": "{programdata}/AlreadyOn",
    "config.webDir": "{exe}/web",
    "playback.BenchmarkInputsDir": "{exe}/benchmark-inputs",
    "httpapi.openAPISpecPath": "{exe}/openapi.yaml",
}


def fetch_ffmpeg(cache):
    """Download the pinned FFmpeg archive once and verify its SHA-256."""
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / Path(FFMPEG["url"]).name
    if not archive.exists() or native.file_digest(archive) != FFMPEG["sha256"]:
        partial = archive.with_suffix(".part")
        with urllib.request.urlopen(FFMPEG["url"]) as response, partial.open("wb") as out:
            shutil.copyfileobj(response, out)
        partial.replace(archive)
    digest = native.file_digest(archive)
    if digest != FFMPEG["sha256"]:
        archive.unlink()
        raise RuntimeError(f"FFmpeg archive checksum mismatch: {digest}")
    return archive


def stage_ffmpeg(archive, root):
    """Copy ffmpeg.exe, ffprobe.exe and their license into the payload."""
    wanted = {"bin/ffmpeg.exe": root / "ffmpeg.exe", "bin/ffprobe.exe": root / "ffprobe.exe", "LICENSE": root / "licenses/FFmpeg-LICENSE.txt"}
    with zipfile.ZipFile(archive) as bundle:
        for member in bundle.namelist():
            _, _, inner = member.partition("/")
            if inner in wanted:
                target = wanted.pop(inner)
                target.parent.mkdir(parents=True, exist_ok=True)
                with bundle.open(member) as source, target.open("wb") as out:
                    shutil.copyfileobj(source, out)
    if wanted:
        raise RuntimeError(f"FFmpeg archive is missing {sorted(wanted)}")
    (root / "licenses/FFmpeg-SOURCE.txt").write_text(
        f"FFmpeg {FFMPEG['version']} (GPLv3 build from {FFMPEG['url']}).\n"
        f"Corresponding source: {FFMPEG['source']}\n"
    )


def build_server(output, version, revision):
    """Cross-compile the relocatable Windows server executable."""
    package = "github.com/alreadyonapp/alreadyon/server/internal/"
    ldflags = ["-s", "-w"] + [f"-X {package}{name}={value}" for name, value in LINK_PATHS.items()]
    ldflags.append(f"-X {package}httpapi.nativeBuildVersion={version}_{revision[:7]}")
    native.run(
        ["go", "build", "-trimpath", "-ldflags", " ".join(ldflags), "-o", str(output), "./cmd/server"],
        cwd=ROOT / "server",
        env={**os.environ, "CGO_ENABLED": "0", "GOOS": "windows", "GOARCH": "amd64", "GOAMD64": "v1"},
    )


def stage(root, version, revision, *, prebuilt, cache):
    """Create the Windows payload directory consumed by the installer."""
    if root.exists():
        shutil.rmtree(root)
    root.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix="alreadyon-windows-") as directory:
        work = Path(directory)
        if prebuilt:
            web, benchmark = ROOT / "web/dist", ROOT / ".private/benchmark-inputs"
        else:
            web, benchmark = work / "web", work / "benchmark-inputs"
            native.run(["npm", "ci", "--prefix", "web"])
            native.run(["npm", "run", "build", "--prefix", "web"])
            native.copy_tree(ROOT / "web/dist", web)
            native.run(["scripts/generate-benchmark-inputs.sh", str(benchmark)])
        build_server(root / SERVER, version, revision)
        native.copy_tree(web, root / "web")
        native.copy_tree(benchmark, root / "benchmark-inputs")
    shutil.copy2(ROOT / "api/openapi.yaml", root / "openapi.yaml")
    (root / "licenses").mkdir()
    shutil.copy2(ROOT / "LICENSE", root / "licenses/AlreadyOn-LICENSE.txt")
    stage_ffmpeg(fetch_ffmpeg(cache), root)
    dirty = native.source_dirty()
    stamp = {"source_revision": revision, "version": version, "source_dirty": dirty, "ffmpeg": FFMPEG["version"]}
    (root / "build.json").write_text(json.dumps(stamp, indent=2) + "\n")
    return stamp


def build_installer(payload, output, version, revision):
    """Wrap the staged payload in the NSIS installer and record its digest."""
    numeric = ".".join(str(int(part)) for part in version.split("-")[0].split(".")) + ".0"
    installer = output / f"AlreadyOn-{version}-windows-x64.exe"
    native.run([
        "makensis", "-V2", "-INPUTCHARSET", "UTF8",
        f"-DVERSION={version}", f"-DVIVERSION={numeric}",
        f"-DPAYLOAD={payload}", f"-DOUTFILE={installer}",
        str(ROOT / "packaging/windows/alreadyon.nsi"),
    ])
    manifest = {
        "source_revision": revision,
        "version": version,
        "source_dirty": native.source_dirty(),
        "ffmpeg": FFMPEG,
        "artifacts": {"exe": {"file": installer.name, "sha256": native.file_digest(installer)}},
    }
    (output / "windows-release.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return installer


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument(
        "target",
        choices=("stage", "installer"),
        help="stage: build the payload directory; installer: also build the NSIS installer",
    )
    parser.add_argument("--version")
    parser.add_argument("--output", type=Path, default=ROOT / "dist/windows")
    parser.add_argument(
        "--prebuilt",
        action="store_true",
        help="reuse web/dist and .private/benchmark-inputs instead of rebuilding them",
    )
    args = parser.parse_args()
    version, revision = native.package_version(args.version)
    output = args.output.resolve()
    payload = output / "AlreadyOn"
    stamp = stage(payload, version, revision, prebuilt=args.prebuilt, cache=output / "cache")
    if args.target == "installer":
        stamp["installer"] = str(build_installer(payload, output, version, revision))
    print(json.dumps(stamp))


if __name__ == "__main__":
    main()
