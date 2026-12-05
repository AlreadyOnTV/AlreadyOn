"""Verify paired Windows media artifacts using isolated synthetic archives."""
import hashlib
import io
import json
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "packaging/windows/media"))
import windows_media as media


def create_bundle(directory):
    """Create a miniature binary/source pair and return its isolated recipe."""
    recipe = directory / "recipe"
    recipe.mkdir()
    dependency = b"synthetic dependency source archive"
    components = {"ffmpeg": {"version": "9.1", "archive": "ffmpeg.tar.xz",
                           "sha256": hashlib.sha256(dependency).hexdigest(),
                           "url": "https://example.invalid/ffmpeg.tar.xz"}}
    for name in media.RECIPE_FILES:
        (recipe / name).write_text("synthetic recipe")
    (recipe / "sources.json").write_text(json.dumps(components))
    binary = directory / "ffmpeg-windows-x64.zip"
    executables = {"ffmpeg.exe": b"synthetic ffmpeg", "ffprobe.exe": b"synthetic ffprobe"}
    with zipfile.ZipFile(binary, "w") as archive:
        for name, data in executables.items():
            archive.writestr(name, data)
    with patch.object(media, "RECIPE", recipe):
        info = {
            "schema": 1, "recipe_sha256": media.recipe_digest(), "components": components, "version": "9.1",
            "executables": {name: hashlib.sha256(data).hexdigest() for name, data in executables.items()},
            "binary": {"file": binary.name, "sha256": media.digest(binary)},
            "toolchain": ["synthetic compiler"], "imports": {},
        }
    source = directory / "ffmpeg-9.1-synthetic-source.tar.xz"
    files = {name: (recipe / name).read_bytes() for name in media.RECIPE_FILES}
    files["build-info.json"] = json.dumps(info).encode()
    files["sources/ffmpeg.tar.xz"] = dependency
    with tarfile.open(source, "w:xz") as archive:
        for name, data in files.items():
            member = tarfile.TarInfo(name)
            member.size = len(data)
            archive.addfile(member, io.BytesIO(data))
    info["source"] = {"file": source.name, "sha256": media.digest(source)}
    (directory / media.MANIFEST).write_text(json.dumps(info))
    return recipe, info


class WindowsMediaTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        recipe, self.document = create_bundle(self.root)
        self.recipe = recipe
        mocked = patch.object(media, "RECIPE", recipe)
        mocked.start()
        self.addCleanup(mocked.stop)

    def test_exact_paired_sources_and_binaries_are_verified(self):
        self.assertEqual(media.verify(self.root), self.document)

    def test_wrong_binary_or_recipe_binding_is_rejected(self):
        source = self.root / self.document["source"]["file"]
        for binary, recipe in (("a" * 64, media.recipe_digest()),
                               (self.document["binary"]["sha256"], "a" * 64)):
            with self.assertRaisesRegex(ValueError, "does not match"):
                media.verify_source(source, binary, recipe)

    def test_missing_or_changed_sources_and_recipe_are_rejected(self):
        source = self.root / self.document["source"]["file"]
        with tarfile.open(source) as archive:
            members = {member.name: archive.extractfile(member).read()
                       for member in archive.getmembers()}
        for name, content in (("sources/ffmpeg.tar.xz", b"changed"), ("Dockerfile", b"changed")):
            broken = self.root / "broken.tar.xz"
            with tarfile.open(broken, "w:xz") as archive:
                for member_name, data in {**members, name: content}.items():
                    member = tarfile.TarInfo(member_name)
                    member.size = len(data)
                    archive.addfile(member, io.BytesIO(data))
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "mismatch"):
                media.verify_source(broken, self.document["binary"]["sha256"], media.recipe_digest())

    def test_changed_binary_and_cache_recipe_are_rejected(self):
        binary = self.root / self.document["binary"]["file"]
        binary.write_bytes(b"replaced")
        with self.assertRaisesRegex(ValueError, "artifact"):
            media.verify(self.root)
        (self.recipe / "Dockerfile").write_text("new recipe")
        with self.assertRaisesRegex(ValueError, "recipe"):
            media.verify(self.root)
