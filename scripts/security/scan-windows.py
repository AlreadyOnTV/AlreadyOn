#!/usr/bin/env python3
"""Scan the exact NSIS payload; static FFmpeg codec coverage remains a documented gap."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci"))
from windows_release import verify
from scan import evaluate_policy, counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--trivy", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    document = verify(args.directory, args.revision)
    args.output.mkdir(parents=True, exist_ok=True)
    installer = args.directory / document["artifacts"]["exe"]["file"]
    report_path = args.output / "windows.json"
    with tempfile.TemporaryDirectory(prefix="alreadyon-windows-scan-") as directory:
        subprocess.run(["7z", "x", "-y", f"-o{directory}", str(installer.resolve())], check=True,
                       stdout=subprocess.DEVNULL)
        if not (Path(directory) / "alreadyon-server.exe").is_file():
            raise ValueError("NSIS extraction did not produce the server payload")
        subprocess.run([args.trivy, "fs", "--scanners", "vuln,secret", "--list-all-pkgs",
                        "--ignorefile", "", "--format", "json", "--output", str(report_path),
                        directory], check=True)
    report = json.loads(report_path.read_text())
    if not any(result.get("Packages") and result.get("Type") == "gobinary"
               for result in report.get("Results", [])):
        raise ValueError("Windows scan did not inventory the shipped Go executable")
    assessment = evaluate_policy({"windows": report}, "release")
    vulnerabilities, secrets = counts(report)
    print(json.dumps({"installer": document["artifacts"]["exe"],
                      "source_revision": args.revision,
                      "vulnerabilities": vulnerabilities, "secret_matches": secrets,
                      "assessment": assessment}))
    if not assessment["passed"]:
        raise RuntimeError("Windows scan blocked: remediate findings before publication")


if __name__ == "__main__":
    main()
