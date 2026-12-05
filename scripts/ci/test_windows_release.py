"""Windows releases require explicit unsigned status, matching source and exact bytes."""
import json
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import yaml

import windows_release as windows
from test_windows_media import create_bundle

ROOT = Path(__file__).resolve().parents[2]
SHA = "a" * 40
VERSION = "26.12.04-nightly"


class WindowsReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.installer = self.root / f"AlreadyOn-{VERSION}-windows-x64.exe"
        self.installer.write_bytes(b"synthetic NSIS installer")
        recipe, media = create_bundle(self.root)
        mocked = patch.object(windows.windows_media, "RECIPE", recipe)
        mocked.start()
        self.addCleanup(mocked.stop)
        self.source = self.root / media["source"]["file"]
        self.manifest = {
            "source_revision": SHA, "source_dirty": False, "version": VERSION,
            "signing": "unsigned",
            "ffmpeg": {"sha256": media["binary"]["sha256"], "version": "9.1",
                       "recipe_sha256": media["recipe_sha256"]},
            "artifacts": {
                "exe": {"file": self.installer.name, "sha256": windows.digest(self.installer)},
                "source": {"file": self.source.name, "sha256": windows.digest(self.source)},
            },
        }
        self.write()

    def write(self):
        (self.root / windows.MANIFEST).write_text(json.dumps(self.manifest))

    def test_release_binds_exact_source_version_and_bytes(self):
        self.assertEqual(windows.verify(self.root, SHA, VERSION, release=True), self.manifest)
        for revision, version in (("c" * 40, VERSION), (SHA, "26.12.04-stable")):
            with self.assertRaises(ValueError):
                windows.verify(self.root, revision, version, release=True)
        self.installer.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "checksum"):
            windows.verify(self.root, SHA, VERSION, release=True)

    def test_implicit_policy_dirty_or_missing_source_blocks_release(self):
        for key in ("signing", "source_dirty"):
            saved = self.manifest.pop(key)
            self.write()
            with self.assertRaises(ValueError):
                windows.verify(self.root, SHA, VERSION, release=True)
            self.manifest[key] = saved
        self.manifest["artifacts"].pop("source")
        self.write()
        with self.assertRaisesRegex(ValueError, "corresponding source"):
            windows.verify(self.root, SHA, VERSION, release=True)
        self.manifest.pop("signing")
        self.write()
        windows.verify(self.root, SHA, VERSION)

    def test_rejects_partial_and_escaping_artifacts(self):
        (self.root / windows.MANIFEST).unlink()
        with self.assertRaisesRegex(ValueError, "missing"):
            windows.assets(self.root)
        for name in ("../outside.exe", r"..\outside.exe"):
            self.manifest["artifacts"]["exe"]["file"] = name
            self.write()
            with self.assertRaisesRegex(ValueError, "filename"):
                windows.assets(self.root)

    def test_source_bundle_is_required_and_bound_to_binary_archive(self):
        self.manifest["ffmpeg"]["sha256"] = "c" * 64
        self.write()
        with self.assertRaisesRegex(ValueError, "does not match"):
            windows.verify(self.root, SHA, VERSION, release=True)

    def test_publication_requires_windows_success_for_both_channels(self):
        build = yaml.safe_load((ROOT / ".github/workflows/build_publish.yml").read_text())["jobs"]
        self.assertIn("windows", build["record_validated_image"]["needs"])
        self.assertIn("needs.windows.result == 'success'", build["record_validated_image"]["if"])
        self.assertIn("stable_windows", build["stable_android"]["needs"])
        self.assertIn("needs.stable_windows.result == 'success'", build["stable_android"]["if"])
        for name, stage in (("windows", "nightly"), ("stable_windows", "stable")):
            self.assertTrue(build[name]["with"]["version"].endswith("-" + stage))
        workflow = (ROOT / ".github/workflows/windows_release.yml").read_text()
        prepared = yaml.safe_load(workflow)["jobs"]
        self.assertEqual(prepared["prepare"]["needs"], "validate")
        self.assertIn("github.event_name == 'workflow_dispatch'", prepared["prepare"]["if"])
        self.assertIn("--release", str(prepared["prepare"]["steps"]))
        self.assertNotIn("id-token: write", workflow)
        self.assertNotIn("azure/", workflow)
        validation = (ROOT / ".github/workflows/windows_validation.yml").read_text()
        self.assertIn("windows_media.yml", validation)
        self.assertIn("--release", validation)
        self.assertNotIn("id-token: write", validation)
        self.assertNotIn("secrets.", validation)

    def test_windows_artifact_names_survive_partial_reruns(self):
        # Reusable outputs are re-evaluated on rerun, so names must come from the uploading job's saved output.
        for name, producer in (("windows_media.yml", "build"), ("windows_validation.yml", "build"), ("windows_release.yml", "prepare")):
            workflow = yaml.safe_load((ROOT / ".github/workflows" / name).read_text())
            jobs = workflow["jobs"]
            self.assertEqual(workflow[True]["workflow_call"]["outputs"]["artifact"]["value"], "${{ jobs.%s.outputs.artifact }}" % producer)
            uploads = [step["with"]["name"] for step in jobs[producer]["steps"] if str(step.get("uses", "")).startswith("actions/upload-artifact@")]
            self.assertEqual(uploads, [jobs[producer]["outputs"]["artifact"]])
            for job in jobs.values():
                for step in job.get("steps", []):
                    if str(step.get("uses", "")).startswith("actions/download-artifact@"):
                        self.assertNotIn("run_attempt", step["with"]["name"])

    def test_release_checksums_and_download_inventory_include_windows(self):
        spec = importlib.util.spec_from_file_location("windows_release_integration", ROOT / "scripts/ci/android-release.py")
        release = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(release)
        phone = self.root / "alreadyon-android.apk"
        tv = self.root / "alreadyon-tv.apk"
        phone.write_bytes(b"synthetic phone")
        tv.write_bytes(b"synthetic TV")
        metadata = {
            "package": "io.github.alreadyonapp.alreadyon", "source_sha": SHA,
            "version_name": VERSION, "apk_sha256": windows.digest(phone),
            "tv_apk_sha256": windows.digest(tv),
        }
        (self.root / "android-release.json").write_text(json.dumps(metadata))
        names = ("alreadyon-android.apk", "android-release.json", "alreadyon-tv.apk", *windows.assets(self.root))
        (self.root / "SHA256SUMS").write_text("".join(
            f"{windows.digest(self.root / name)}  {name}\n" for name in names))
        release.verify_assets(self.root, SHA)
        self.assertIn(self.installer.name, release.release_assets(self.root))
        self.assertIn(self.source.name, release.release_assets(self.root))
        self.manifest["source_dirty"] = True
        self.write()
        with self.assertRaisesRegex(ValueError, "clean source"):
            release.verify_assets(self.root, SHA)
