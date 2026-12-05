#!/usr/bin/env python3
"""Scan the exact NSIS payload; static FFmpeg codec coverage remains a documented gap."""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci"))
from windows_release import verify, digest
import windows_media
from scan import VERSION, evaluate_policy, counts
from public_inventory import inventory, package_component


def go_components(build):
    """Read dependencies from the shipped PE, not from a possibly different go.mod."""
    settings = {entry["Key"]: entry["Value"] for entry in build.get("Settings", [])}
    if settings.get("GOOS") != "windows" or settings.get("GOARCH") != "amd64":
        raise ValueError("Expected Windows amd64 Go build metadata")
    if build.get("Path") != "github.com/alreadyonapp/alreadyon/server/cmd/server":
        raise ValueError("Unexpected Windows server executable identity")
    version = build.get("GoVersion", "")
    if not re.fullmatch(r"go\d+\.\d+\.\d+", version) or not build.get("Deps"):
        raise ValueError("Missing versioned Windows Go dependency inventory")
    modules = [{"Path": "stdlib", "Version": "v" + version[2:]}]
    for dependency in build["Deps"]:
        module = dependency.get("Replace") or dependency
        if not module.get("Path") or not module.get("Version"):
            raise ValueError("Unversioned Windows Go dependency")
        modules.append(module)
    return [package_component(module["Path"], module["Version"],
                              f"pkg:golang/{quote(module['Path'], safe='/')}@{quote(module['Version'], safe='')}")
            for module in modules]


def verify_go_coverage(components, report):
    expected = {(component["name"], component["version"]) for component in components}
    detected = {(package.get("Name"), package.get("Version"))
                for result in report.get("Results", []) for package in result.get("Packages", [])}
    if not expected or not expected <= detected:
        raise ValueError("Windows scan did not cover every embedded Go dependency and version")


def verify_media_payload(payload, release_directory, document):
    info = windows_media.verify_source(
        release_directory / document["artifacts"]["source"]["file"],
        document["ffmpeg"]["sha256"], windows_media.recipe_digest())
    if set(info["executables"]) != {"ffmpeg.exe", "ffprobe.exe"}:
        raise ValueError("Incomplete media executable source binding")
    for name, checksum in info["executables"].items():
        if digest(payload / name) != checksum:
            raise ValueError(f"Installed media does not match corresponding source: {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--trivy", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    document = verify(args.directory, args.revision, release=True)
    version = json.loads(subprocess.check_output([args.trivy, "version", "--format", "json"], text=True))
    if version.get("Version") != VERSION:
        parser.error("Reviewed scanner version required")
    extractor = shutil.which("7zz") or shutil.which("7z")
    if not extractor:
        parser.error("7-Zip is required to extract the exact Windows installer")
    args.output.mkdir(parents=True, exist_ok=True)
    installer = args.directory / document["artifacts"]["exe"]["file"]
    report_path = args.output / "windows.json"
    module_report = args.output / "windows-go.json"
    with tempfile.TemporaryDirectory(prefix="alreadyon-windows-scan-") as directory:
        subprocess.run([extractor, "x", "-y", f"-o{directory}", str(installer.resolve())], check=True,
                       stdout=subprocess.DEVNULL)
        verify_media_payload(Path(directory), args.directory, document)
        binary = Path(directory) / "alreadyon-server.exe"
        if not binary.is_file():
            raise ValueError("NSIS extraction did not produce the server payload")
        # Trivy 0.75 does not recognize this PE's Go build info. Go's own reader
        # does; scan an artifact-bound SBOM rather than silently accepting zero packages.
        build = json.loads(subprocess.check_output(
            ["go", "version", "-m", "-json", str(binary)], text=True))
        settings = {entry["Key"]: entry["Value"] for entry in build.get("Settings", [])}
        if settings.get("vcs.revision") != args.revision or settings.get("vcs.modified") != "false":
            raise ValueError("Embedded Windows source provenance does not match the clean candidate")
        components = go_components(build)
        bom = inventory("alreadyon-server.exe", digest(binary), args.revision, components,
                        "Exact PE embedded Go dependencies and compiler; excludes static FFmpeg codecs.")
        bom_path = args.output / "windows-go.cdx.json"
        bom_path.write_text(json.dumps(bom, indent=2) + "\n")
        subprocess.run([args.trivy, "fs", "--scanners", "vuln,secret", "--list-all-pkgs",
                        "--ignorefile", "", "--format", "json", "--output", str(report_path),
                        directory], check=True)
        subprocess.run([args.trivy, "sbom", "--scanners", "vuln", "--list-all-pkgs",
                        "--ignorefile", "", "--format", "json",
                        "--output", str(module_report), str(bom_path)], check=True)
    report = json.loads(report_path.read_text())
    go_report = json.loads(module_report.read_text())
    verify_go_coverage(components, go_report)
    assessment = evaluate_policy({"windows": report, "windows-go": go_report}, "release")
    vulnerabilities, secrets = counts(report)
    print(json.dumps({"installer": document["artifacts"]["exe"],
                      "source_revision": args.revision,
                      "vulnerabilities": vulnerabilities, "secret_matches": secrets,
                      "go_vulnerabilities": counts(go_report)[0], "assessment": assessment}))
    if not assessment["passed"]:
        raise RuntimeError("Windows scan blocked: remediate findings before publication")


if __name__ == "__main__":
    main()
