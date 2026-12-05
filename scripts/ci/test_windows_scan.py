"""Verify Windows PE inventory extraction cannot silently lose dependency coverage."""
import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from test_windows_media import create_bundle

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/security"))
SPEC = importlib.util.spec_from_file_location("windows_scan", ROOT / "scripts/security/scan-windows.py")
scanner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(scanner)


class WindowsScanTests(unittest.TestCase):
    def setUp(self):
        self.build = {
            "Path": "github.com/alreadyonapp/alreadyon/server/cmd/server",
            "GoVersion": "go1.27.4",
            "Settings": [{"Key": "GOOS", "Value": "windows"}, {"Key": "GOARCH", "Value": "amd64"}],
            "Deps": [{"Path": "example.com/runtime", "Version": "v1.2.3"}],
        }

    def test_inventory_uses_embedded_compiler_and_modules(self):
        components = scanner.go_components(self.build)
        self.assertEqual([(item["name"], item["version"]) for item in components],
                         [("stdlib", "v1.27.4"), ("example.com/runtime", "v1.2.3")])
        self.assertEqual(components[1]["purl"], "pkg:golang/example.com/runtime@v1.2.3")

    def test_missing_inventory_and_wrong_binary_fail_closed(self):
        for field in ("GoVersion", "Path", "Settings", "Deps"):
            build = dict(self.build)
            build.pop(field)
            with self.subTest(field=field), self.assertRaises(ValueError):
                scanner.go_components(build)

    def test_replacements_require_their_actual_shipped_version(self):
        self.build["Deps"][0]["Replace"] = {"Path": "example.com/patched", "Version": "v2.0.0"}
        self.assertEqual(scanner.go_components(self.build)[1]["name"], "example.com/patched")
        self.build["Deps"][0]["Replace"] = {"Path": "../local"}
        with self.assertRaisesRegex(ValueError, "Unversioned"):
            scanner.go_components(self.build)

    def test_scanner_must_detect_every_dependency_version(self):
        components = scanner.go_components(self.build)
        packages = [{"Name": item["name"], "Version": item["version"]} for item in components]
        scanner.verify_go_coverage(components, {"Results": [{"Packages": packages}]})
        for detected in ([], packages[:1], [dict(package, Version="v0.0.0") for package in packages]):
            with self.subTest(detected=detected), self.assertRaisesRegex(ValueError, "every embedded"):
                scanner.verify_go_coverage(components, {"Results": [{"Packages": detected}]})

    def test_exact_extracted_media_must_match_source_archive(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            recipe, media = create_bundle(root)
            payload = root / "payload"
            payload.mkdir()
            (payload / "ffmpeg.exe").write_bytes(b"synthetic ffmpeg")
            (payload / "ffprobe.exe").write_bytes(b"synthetic ffprobe")
            document = {"ffmpeg": {"sha256": media["binary"]["sha256"]},
                        "artifacts": {"source": media["source"]}}
            with patch.object(scanner.windows_media, "RECIPE", recipe):
                scanner.verify_media_payload(payload, root, document)
                (payload / "ffmpeg.exe").write_bytes(b"other media build")
                with self.assertRaisesRegex(ValueError, "does not match"):
                    scanner.verify_media_payload(payload, root, document)
