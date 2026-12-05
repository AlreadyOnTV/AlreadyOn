#!/usr/bin/env python3
"""Test the native package payload contract without requiring package managers."""
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).parents[1] / "package-native.py"
SPEC = importlib.util.spec_from_file_location("native_package", SCRIPT)
native_package = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(native_package)


class NativePackageTests(unittest.TestCase):
    def test_package_version_accepts_release_tags(self):
        version, revision = native_package.package_version("26.12.02-nightly")
        self.assertEqual(version, "26.12.02-nightly")
        self.assertRegex(revision, r"^[0-9a-f]{40}$")

    def test_package_version_rejects_unsafe_values(self):
        for version in ("26.12.02/evil", "latest", "26.12.02-x86_64"):
            with self.subTest(version=version):
                with self.assertRaises(ValueError):
                    native_package.package_version(version)

    def test_stage_payload_has_complete_runtime_layout(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            binary = work / "binary"
            binary.write_bytes(b"server")
            web = work / "web"
            web.mkdir()
            (web / "index.html").write_text("<html></html>\n")
            benchmark = work / "benchmark"
            benchmark.mkdir()
            (benchmark / "fixture.mkv").write_bytes(b"fixture")
            payload = work / "payload"

            native_package.stage_payload(
                payload, "26.12.02-nightly", "1" * 40, (binary, web, benchmark)
            )

            self.assertTrue((payload / "usr/bin/alreadyon-server").is_file())
            self.assertEqual(
                (payload / "usr/bin/alreadyon-tls").readlink(),
                Path("alreadyon-server"),
            )
            self.assertTrue(
                (payload / "usr/share/alreadyon/web/index.html").is_file()
            )
            self.assertTrue(
                (
                    payload
                    / "usr/share/alreadyon/benchmark-inputs/fixture.mkv"
                ).is_file()
            )
            self.assertTrue(
                (payload / "usr/lib/systemd/system/alreadyon.service").is_file()
            )
            self.assertTrue(
                (payload / "usr/libexec/alreadyon/firewall-19902").is_file()
            )
            self.assertTrue((payload / "var/lib/alreadyon").is_dir())
            self.assertIn(
                '"version": "26.12.02-nightly"',
                (payload / "usr/share/alreadyon/build.json").read_text(),
            )

    def test_service_runs_as_dedicated_non_root_identity(self):
        service = (native_package.ROOT / "packaging/linux/alreadyon.service").read_text()
        self.assertIn("User=alreadyon", service)
        self.assertIn("Group=alreadyon", service)
        self.assertIn("ReadWritePaths=/var/lib/alreadyon", service)
        self.assertIn("CapabilityBoundingSet=", service)

    def test_install_scripts_open_only_supported_managed_firewalls(self):
        postinst = (
            native_package.ROOT / "packaging/linux/debian/postinst.sh"
        ).read_text()
        spec = (native_package.ROOT / "packaging/linux/alreadyon.spec").read_text()
        for script in (postinst, spec):
            self.assertIn("--add-port=19900/tcp", script)
            self.assertIn("ufw allow 19900/tcp", script)
            self.assertIn("firewall-offline-cmd", script)
            self.assertIn("firewall-rule-owner", script)
            self.assertIn("no supported firewalld/ufw", script)
            self.assertIn("/usr/libexec/alreadyon/firewall-19902 add", script)

    def test_full_uninstall_is_destructive_but_upgrade_is_not(self):
        postrm = (native_package.ROOT / "packaging/linux/debian/postrm.sh").read_text()
        prerm = (native_package.ROOT / "packaging/linux/debian/prerm.sh").read_text()
        spec = (native_package.ROOT / "packaging/linux/alreadyon.spec").read_text()

        self.assertIn("case \"${1:-}\" in", postrm)
        self.assertIn("remove|purge)", postrm)
        self.assertIn("rm -rf /etc/alreadyon /var/lib/alreadyon", postrm)
        self.assertIn("userdel alreadyon", postrm)
        self.assertIn("groupdel alreadyon", postrm)
        self.assertIn(
            '[ "${1:-}" = "remove" ] || [ "${1:-}" = "purge" ]', prerm
        )
        self.assertIn("ufw --force delete", prerm)
        self.assertIn("/usr/libexec/alreadyon/firewall-19902 remove", prerm)
        self.assertIn("/usr/libexec/alreadyon/firewall-19902 remove", spec)
        self.assertIn('if [ "$1" -eq 0 ]; then', spec)
        self.assertIn('if [ "$1" -ge 1 ]; then', spec)
        self.assertIn("rm -rf /etc/alreadyon /var/lib/alreadyon", spec)
        self.assertIn("systemctl try-restart alreadyon.service", spec)


class ChallengeFirewallTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.config = self.root / "config"
        self.config.mkdir()
        self.state = self.root / "state"
        self.state.mkdir()
        for command in ("grep", "rm"):
            (self.bin / command).symlink_to(shutil.which(command))
        source = (native_package.ROOT / "packaging/linux/firewall-19902.sh").read_text()
        self.script = self.root / "firewall.sh"
        self.script.write_text(source.replace("dir=/etc/alreadyon", f"dir={self.config}"))
        self.env = {**os.environ, "PATH": str(self.bin), "TEST_STATE": str(self.state)}

    def fake(self, name, body):
        command = self.bin / name
        command.write_text(f"#!{sys.executable}\n" + body)
        command.chmod(0o755)

    def firewalld(self, running=True):
        self.fake("firewall-cmd", """
import os, pathlib, sys
root = pathlib.Path(os.environ["TEST_STATE"])
args = sys.argv[1:]
if "--state" in args:
    print("running" if (root / "running").exists() else "not running")
    sys.exit(0 if (root / "running").exists() else 1)
if "--get-default-zone" in args:
    print("public")
    sys.exit()
scope = "permanent" if "--permanent" in args else "runtime"
rule = root / scope
if "--query-port=19902/tcp" in args:
    sys.exit(0 if rule.exists() else 1)
if "--add-port=19902/tcp" in args:
    rule.touch()
elif "--remove-port=19902/tcp" in args:
    rule.unlink()
else:
    sys.exit(2)
""")
        self.fake("firewall-offline-cmd", """
import os, pathlib, sys
root = pathlib.Path(os.environ["TEST_STATE"])
args = sys.argv[1:]
if "--get-default-zone" in args:
    print("public")
    sys.exit()
rule = root / "permanent"
if "--query-port=19902/tcp" in args:
    sys.exit(0 if rule.exists() else 1)
if "--add-port=19902/tcp" in args:
    rule.touch()
elif "--remove-port=19902/tcp" in args:
    rule.unlink()
else:
    sys.exit(2)
""")
        if running:
            (self.state / "running").touch()

    def ufw(self):
        self.fake("ufw", """
import os, pathlib, sys
rule = pathlib.Path(os.environ["TEST_STATE"]) / "ufw"
args = sys.argv[1:]
if args == ["show", "added"]:
    if rule.exists():
        print("ufw allow 19902/tcp")
elif args[:2] == ["allow", "19902/tcp"]:
    rule.touch()
elif args == ["--force", "delete", "allow", "19902/tcp"]:
    rule.unlink()
else:
    sys.exit(2)
""")

    def run_firewall(self, action):
        return subprocess.run(
            ["/bin/sh", str(self.script), action], env=self.env,
            capture_output=True, text=True, check=True,
        )

    def test_firewalld_upgrade_and_remove_preserve_legacy_marker(self):
        self.firewalld()
        legacy = self.config / "firewall-rule-owner"
        legacy.write_text("firewalld:public:19900/tcp\n")
        self.run_firewall("add")
        self.run_firewall("add")
        self.assertTrue((self.state / "permanent").exists())
        self.assertTrue((self.state / "runtime").exists())
        self.run_firewall("remove")
        self.assertFalse((self.state / "permanent").exists())
        self.assertFalse((self.state / "runtime").exists())
        self.assertEqual(legacy.read_text(), "firewalld:public:19900/tcp\n")

    def test_firewalld_preserves_independently_existing_rules(self):
        for existing in ("permanent", "runtime"):
            with self.subTest(existing=existing):
                self.firewalld()
                (self.state / existing).touch()
                self.run_firewall("add")
                self.run_firewall("remove")
                self.assertTrue((self.state / existing).exists())
                (self.state / existing).unlink()

    def test_offline_firewalld_add_and_remove(self):
        self.firewalld(running=False)
        self.run_firewall("add")
        self.assertTrue((self.state / "permanent").exists())
        self.run_firewall("remove")
        self.assertFalse((self.state / "permanent").exists())

    def test_ufw_preserves_existing_and_removes_owned_rules(self):
        self.ufw()
        rule = self.state / "ufw"
        rule.touch()
        self.run_firewall("add")
        self.run_firewall("remove")
        self.assertTrue(rule.exists())
        rule.unlink()
        self.run_firewall("add")
        self.run_firewall("add")
        self.run_firewall("remove")
        self.assertFalse(rule.exists())

    def test_missing_firewall_warns(self):
        self.assertIn("open TCP 19902 manually", self.run_firewall("add").stderr)

    def test_firewalld_query_error_is_not_treated_as_missing_rule(self):
        self.fake("firewall-cmd", """
import sys
if "--state" in sys.argv:
    print("running")
elif "--get-default-zone" in sys.argv:
    print("public")
else:
    sys.exit(2)
""")
        result = subprocess.run(
            ["/bin/sh", str(self.script), "add"], env=self.env,
            capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("could not query", result.stderr)
        self.assertEqual(list(self.config.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
