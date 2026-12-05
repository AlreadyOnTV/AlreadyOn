#!/usr/bin/env python3
"""Verify explicitly unsigned Windows artifacts and their matching source materials."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "packaging/windows/media"))
import windows_media

MANIFEST = "windows-release.json"


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def assets(directory):
    """Keep historical Linux-only releases readable, but reject partial Windows assets."""
    installers = sorted(directory.glob("AlreadyOn-*-windows-x64.exe"))
    if not (directory / MANIFEST).exists():
        if installers:
            raise ValueError("Windows installer is missing its provenance manifest")
        return ()
    document = json.loads((directory / MANIFEST).read_text())
    entries = document.get("artifacts", {})
    if set(entries) not in ({"exe"}, {"exe", "source"}):
        raise ValueError("Incomplete Windows artifact manifest")
    if "source" in entries and not re.fullmatch(
            r"ffmpeg-[A-Za-z0-9.-]+-source\.tar\.xz", entries["source"].get("file", "")):
        raise ValueError("Invalid FFmpeg source bundle filename")
    names = []
    for entry in entries.values():
        name = entry.get("file", "")
        if not name or Path(name).name != name or "\\" in name:
            raise ValueError("Windows artifact name must be a filename")
        if entry.get("sha256") != digest(directory / name):
            raise ValueError(f"Windows artifact checksum mismatch: {name}")
        names.append(name)
    if installers != [directory / entries["exe"]["file"]]:
        raise ValueError("Expected exactly the manifest's Windows installer")
    return (*names, MANIFEST)


def verify(directory, revision, version=None, *, release=False):
    """Release checks require clean source, explicit signing status and matching sources."""
    if not assets(directory):
        raise ValueError("Windows artifacts are required")
    document = json.loads((directory / MANIFEST).read_text())
    if not re.fullmatch(r"\d+\.\d+\.\d+(?:-[A-Za-z0-9.]+)?", document.get("version", "")):
        raise ValueError("Invalid Windows release version")
    if document.get("source_revision") != revision or document.get("source_dirty") is not False:
        raise ValueError("Windows artifacts must come from this clean source revision")
    if version is not None and document.get("version") != version:
        raise ValueError("Windows version does not match the release")
    if document["artifacts"]["exe"]["file"] != f"AlreadyOn-{document['version']}-windows-x64.exe":
        raise ValueError("Windows installer name does not match its version")
    if release:
        if document.get("signing") != "unsigned":
            raise ValueError("Windows publication requires explicit unsigned signing status")
        if "source" not in document["artifacts"]:
            raise ValueError("Windows publication requires matching FFmpeg corresponding source")
        if (document["ffmpeg"].get("recipe_sha256") != windows_media.recipe_digest()
                or document["ffmpeg"].get("version") != windows_media.sources()["ffmpeg"]["version"]):
            raise ValueError("Windows media recipe or version mismatch")
        windows_media.verify_source(
            directory / document["artifacts"]["source"]["file"],
            document["ffmpeg"]["sha256"], windows_media.recipe_digest())
    return document


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("verify",))
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--revision")
    parser.add_argument("--version")
    parser.add_argument("--release", action="store_true")
    args = parser.parse_args()
    verify(args.directory, args.revision, args.version, release=args.release)


if __name__ == "__main__":
    main()
