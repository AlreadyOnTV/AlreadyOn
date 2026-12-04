#!/usr/bin/env python3
"""Verify Windows artifact provenance and stage reviewed corresponding source."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import urllib.request
import shutil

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
    """Release checks require clean source, matching versions, signatures and source materials."""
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
        if document.get("signing") != "azure-artifact-signing":
            raise ValueError("Windows publication requires verified Azure Authenticode signing")
        if "source" not in document["artifacts"]:
            raise ValueError("Windows publication requires matching FFmpeg corresponding source")
    return document


def stage_source(directory, index):
    """A maintainer-reviewed bundle must match the exact bundled FFmpeg binary archive."""
    if not index.is_file():
        raise ValueError("Missing reviewed FFmpeg source bundle index; see docs/WINDOWS_RELEASES.md")
    source = json.loads(index.read_text())
    manifest_path = directory / MANIFEST
    document = json.loads(manifest_path.read_text())
    binary_digest = document.get("ffmpeg", {}).get("sha256", "")
    if not re.fullmatch(r"[0-9a-f]{64}", binary_digest) or source.get("binary_sha256") != binary_digest:
        raise ValueError("FFmpeg source bundle does not match the pinned binary archive")
    if not re.fullmatch(r"[0-9a-f]{64}", source.get("sha256", "")):
        raise ValueError("FFmpeg source bundle requires a pinned SHA-256")
    name = source.get("file", "")
    if not re.fullmatch(r"ffmpeg-[A-Za-z0-9.-]+-source\.tar\.xz", name):
        raise ValueError("Invalid FFmpeg source bundle filename")
    if not source.get("url", "").startswith("https://"):
        raise ValueError("FFmpeg source bundle requires an HTTPS URL")
    target = directory / name
    with urllib.request.urlopen(source["url"], timeout=120) as response, target.open("wb") as stream:
        shutil.copyfileobj(response, stream)
    if digest(target) != source["sha256"]:
        target.unlink()
        raise ValueError("FFmpeg source bundle checksum mismatch")
    document["artifacts"]["source"] = {"file": name, "sha256": source["sha256"]}
    manifest_path.write_text(json.dumps(document, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("verify", "stage-source"))
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--revision")
    parser.add_argument("--version")
    parser.add_argument("--release", action="store_true")
    parser.add_argument("--index", type=Path, default=Path("packaging/windows/ffmpeg-sources.json"))
    args = parser.parse_args()
    if args.operation == "stage-source":
        stage_source(args.directory, args.index)
    else:
        verify(args.directory, args.revision, args.version, release=args.release)


if __name__ == "__main__":
    main()
