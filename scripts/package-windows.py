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
import zipfile


ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("package_native", ROOT / "scripts/package-native.py")
native = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(native)

_media_spec = importlib.util.spec_from_file_location("windows_media", ROOT / "packaging/windows/media/windows_media.py")
media = importlib.util.module_from_spec(_media_spec)
_media_spec.loader.exec_module(media)
SERVER = "alreadyon-server.exe"
# Placeholders are resolved by config.ExpandPath at run time, so the install
# directory can be chosen freely while data stays under %ProgramData%.
LINK_PATHS = {
    "config.dataDir": "{programdata}/AlreadyOn",
    "config.webDir": "{exe}/web",
    "playback.BenchmarkInputsDir": "{exe}/benchmark-inputs",
    "httpapi.openAPISpecPath": "{exe}/openapi.yaml",
}


def stage_ffmpeg(directory, root):
    """Install verified self-built media binaries and their redistribution notices."""
    document = media.verify(directory)
    with zipfile.ZipFile(directory / document["binary"]["file"]) as bundle:
        for member in bundle.namelist():
            if (member not in ("ffmpeg.exe", "ffprobe.exe") and not member.startswith("licenses/")) or (
                    ".." in Path(member).parts or "\\" in member):
                raise ValueError(f"Unexpected Windows media payload member: {member}")
            target = root / member
            target.parent.mkdir(parents=True, exist_ok=True)
            with bundle.open(member) as source, target.open("wb") as out:
                shutil.copyfileobj(source, out)
    (root / "licenses/FFmpeg-SOURCE.txt").write_text(
        f"AlreadyOn Windows FFmpeg {document['version']} (GPLv3).\n"
        f"Complete matching sources and build recipe: {document['source']['file']}\n"
        "Available alongside the installer on the AlreadyOn GitHub release page.\n"
    )
    return document


def build_server(output, version, revision, update=None):
    """Cross-compile the relocatable Windows server executable."""
    package = "github.com/alreadyonapp/alreadyon/server/internal/"
    ldflags = ["-s", "-w"] + [f"-X {package}{name}={value}" for name, value in LINK_PATHS.items()]
    ldflags.append(f"-X {package}httpapi.nativeBuildVersion={version}_{revision[:7]}")
    ldflags.extend(native.update_link_flags(update))
    native.run(
        ["go", "build", "-trimpath", "-ldflags", " ".join(ldflags), "-o", str(output), "./cmd/server"],
        cwd=ROOT / "server",
        env={**os.environ, "CGO_ENABLED": "0", "GOOS": "windows", "GOARCH": "amd64", "GOAMD64": "v1"},
    )


def stage(root, version, revision, *, prebuilt, media_directory, update=None):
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
        build_server(root / SERVER, version, revision, update)
        native.copy_tree(web, root / "web")
        native.copy_tree(benchmark, root / "benchmark-inputs")
    shutil.copy2(ROOT / "api/openapi.yaml", root / "openapi.yaml")
    (root / "licenses").mkdir()
    shutil.copy2(ROOT / "LICENSE", root / "licenses/AlreadyOn-LICENSE.txt")
    document = stage_ffmpeg(media_directory, root)
    dirty = native.source_dirty()
    stamp = {"source_revision": revision, "version": version, "source_dirty": dirty, "ffmpeg": document["version"]}
    if update:
        stamp["update_build"] = update["update_build"]
    (root / "build.json").write_text(json.dumps(stamp, indent=2) + "\n")
    return stamp


def build_installer(payload, output, version, revision, media_directory, update=None):
    """Wrap the staged payload in the NSIS installer and record its digest."""
    numeric = ".".join(str(int(part)) for part in version.split("-")[0].split(".")) + ".0"
    installer = output / f"AlreadyOn-{version}-windows-x64.exe"
    native.run([
        "makensis", "-V2", "-INPUTCHARSET", "UTF8",
        f"-DVERSION={version}", f"-DVIVERSION={numeric}",
        f"-DPAYLOAD={payload}", f"-DOUTFILE={installer}",
        str(ROOT / "packaging/windows/alreadyon.nsi"),
    ])
    document = media.verify(media_directory)
    source = document["source"]
    shutil.copy2(media_directory / source["file"], output / source["file"])
    manifest = {
        "source_revision": revision,
        "version": version,
        "source_dirty": native.source_dirty(),
        "signing": "unsigned",
        **(update or {}),
        "ffmpeg": {"version": document["version"], "sha256": document["binary"]["sha256"],
                   "recipe_sha256": document["recipe_sha256"]},
        "artifacts": {"exe": {"file": installer.name, "sha256": native.file_digest(installer)},
                      "source": source},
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
    native.add_update_arguments(parser)
    parser.add_argument("--output", type=Path, default=ROOT / "dist/windows")
    parser.add_argument("--media-directory", type=Path, default=ROOT / "dist/windows-media",
                        help="verified paired media bundle produced by make windows-media")
    parser.add_argument(
        "--prebuilt",
        action="store_true",
        help="reuse web/dist and .private/benchmark-inputs instead of rebuilding them",
    )
    args = parser.parse_args()
    version, revision = native.package_version(args.version)
    update = native.update_stamp(parser, args, version)
    output = args.output.resolve()
    payload = output / "AlreadyOn"
    media.verify(args.media_directory)
    stamp = stage(payload, version, revision, prebuilt=args.prebuilt, media_directory=args.media_directory, update=update)
    if args.target == "installer":
        stamp["installer"] = str(build_installer(payload, output, version, revision, args.media_directory, update))
    print(json.dumps(stamp))


if __name__ == "__main__":
    main()
