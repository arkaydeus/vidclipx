#!/usr/bin/env python3
"""Local install/uninstall regression tests with a fake app bundle.

Runs `mise run install` and `mise run uninstall` in a disposable checkout with a temporary HOME
and Applications folder. Xcode, the keychain, Apple events, Launch Services and `open` are
simulated, so nothing is built, quit, launched or installed outside the temp folder. codesign
(ad-hoc), ditto, plutil and hdiutil are real.
"""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[2]
BUNDLE_ID = "com.arktech.vidclipx"
TEAM = "FIXTURE123"
IDENTITY = f"Developer ID Application: Fixture Ltd. ({TEAM})"


class InstallWorkflowTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.fixture = Path(temporary.name).resolve()
        self.checkout = self.fixture / "source"
        self.bin = self.fixture / "bin"
        self.home = self.fixture / "home"
        self.apps = self.fixture / "Applications"
        for folder in (self.checkout, self.bin, self.home, self.apps):
            folder.mkdir()
        self.log = self.fixture / "log"
        self.log.touch()
        shutil.copytree(ROOT / "scripts", self.checkout / "scripts", ignore=shutil.ignore_patterns("tests"))
        shutil.copy2(ROOT / "mise.toml", self.checkout / "mise.toml")
        (self.checkout / "project.yml").write_text(f"        Release:\n          DEVELOPMENT_TEAM: {TEAM}\n")
        self.template = self.fake_app(self.fixture / "template", "0.2.0", "7")
        self.mocks()

        tools = tomllib.loads((self.checkout / "mise.toml").read_text())["tools"]
        env = {key: value for key, value in os.environ.items() if not key.startswith(("MISE_", "VIDCLIPX_"))}
        self.env = env | dict(
            PATH=f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin",
            HOME=str(self.home),
            FIXTURE=str(self.fixture),
            VIDCLIPX_APPLICATIONS_DIR=str(self.apps),
            VIDCLIPX_QUIT_TIMEOUT="2",
            # Load the real tasks with fixture executables and no user or system mise config.
            MISE_TRUSTED_CONFIG_PATHS=str(self.checkout),
            MISE_CONFIG_DIR=str(self.fixture / "mise/config"),
            MISE_SYSTEM_CONFIG_DIR=str(self.fixture / "mise/system"),
            MISE_DATA_DIR=str(self.fixture / "mise/data"),
            MISE_CACHE_DIR=str(self.fixture / "mise/cache"),
            MISE_STATE_DIR=str(self.fixture / "mise/state"),
            MISE_DISABLE_TOOLS=",".join(tools),
            MISE_OFFLINE="1",
        )
        self.mise = shutil.which("mise")
        self.assertIsNotNone(self.mise, "mise is required for the task integration tests")

    # --- Fixture helpers ----------------------------------------------------------------

    def fake_app(self, parent, version, build, bundle_id=BUNDLE_ID):
        app = parent / "VidClipX.app"
        contents = app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Resources").mkdir()
        shutil.copyfile("/usr/bin/true", contents / "MacOS/VidClipX")
        (contents / "MacOS/VidClipX").chmod(0o755)
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": bundle_id,
            "CFBundleExecutable": "VidClipX",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
        }))
        (contents / "Resources" / f"from-{version}.txt").write_text(version)
        subprocess.run(("/usr/bin/codesign", "--force", "--sign", "-", str(app)), check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return app

    def mock(self, name, script):
        path = self.bin / name
        path.write_text("#!/bin/bash\nset -euo pipefail\n" + script + "\n")
        path.chmod(0o755)

    def mocks(self):
        self.mock("xcodegen", 'echo "xcodegen $*" >> "$FIXTURE/log"')
        # "Builds" the template app into the derived data folder named on the command line.
        self.mock("xcodebuild", r'''
echo "xcodebuild $*" >> "$FIXTURE/log"
while [[ "$1" != -derivedDataPath ]]; do shift; done
mkdir -p "$2/Build/Products/Release"
rm -rf "$2/Build/Products/Release/VidClipX.app"
ditto "$FIXTURE/template/VidClipX.app" "$2/Build/Products/Release/VidClipX.app"
''')
        self.mock("security", f'''
if [[ "${{FIXTURE_IDENTITY:-1}}" == 1 ]]; then
    echo '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Apple Development: Someone (OTHER12345)"'
    echo '  2) 89ABCDEF0123456789ABCDEF0123456789ABCDEF "{IDENTITY}"'
    echo '     2 valid identities found'
else
    echo '     0 valid identities found'
fi''')
        # The app "runs" while $FIXTURE/running exists.
        self.mock("lsappinfo", r'''
[[ "$*" == "find bundleid=''' + BUNDLE_ID + r'''" ]] || { echo "unexpected lsappinfo $*" >&2; exit 2; }
if [[ -e "$FIXTURE/running" ]]; then echo 'ASN:0x0-0x1-"VidClipX":'; fi
''')
        self.mock("osascript", r'''
installed=$( (find "$FIXTURE/Applications" "$HOME/Applications" -path "*/Applications/VidClipX.app/Contents/Resources/from-*" 2>/dev/null || true) | sort | tr '\n' ' ')
echo "osascript $* | installed: $installed" >> "$FIXTURE/log"
case "${QUIT_MODE:-ok}" in
    ok) rm -f "$FIXTURE/running" ;;
    stuck) ;;
    denied) echo "execution error: Not authorized to send Apple events to VidClipX. (-1743)" >&2; exit 1 ;;
esac
''')
        self.mock("open", 'echo "open $*" >> "$FIXTURE/log"')
        self.mock("defaults", 'echo "defaults $*" >> "$FIXTURE/log"; [[ -n "${FIXTURE_LIBRARY:-}" ]] && echo "$FIXTURE_LIBRARY"')
        self.mock("xcrun", 'echo "xcrun $*" >> "$FIXTURE/log"; [[ "${FIXTURE_STAPLED:-1}" == 1 ]]')

    def run_task(self, *args, env=None, exit_code=0):
        result = subprocess.run((self.mise, "run", *args), cwd=self.checkout, env=self.env | (env or {}),
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60)
        if exit_code is None:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        else:
            self.assertEqual(result.returncode, exit_code, result.stdout)
        return result.stdout

    def calls(self, tool):
        return [line for line in self.log.read_text().splitlines() if line.startswith(tool + " ")]

    def version(self, app):
        with open(app / "Contents/Info.plist", "rb") as plist:
            info = plistlib.load(plist)
        return info["CFBundleShortVersionString"], info["CFBundleVersion"]

    def assert_signed(self, app):
        subprocess.run(("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)), check=True)

    def assert_no_staging(self, folder):
        self.assertEqual([p.name for p in folder.iterdir() if p.name.startswith(".VidClipX-install")], [])

    # --- install ------------------------------------------------------------------------

    def test_install_builds_release_quits_then_replaces_the_old_copy(self):
        old = self.fake_app(self.apps, "0.1.0", "3")
        (self.fixture / "running").touch()

        output = self.run_task("install")

        dest = self.apps / "VidClipX.app"
        self.assertEqual(self.version(dest), ("0.2.0", "7"))
        self.assertFalse((old / "Contents/Resources/from-0.1.0.txt").exists(), "stale files from the old copy remain")
        self.assert_signed(dest)
        self.assert_no_staging(self.apps)
        self.assertIn(f"Installed VidClipX 0.2.0 (7) at {dest}", output)
        self.assertIn("codesign --verify --deep --strict passed", output)
        self.assertIn(f"signing: {IDENTITY}", output)

        self.assertEqual(self.calls("xcodegen"), ["xcodegen generate"])
        [build] = self.calls("xcodebuild")
        self.assertIn("-configuration Release -derivedDataPath build/InstallDerivedData", build)
        self.assertNotIn("CODE_SIGN_IDENTITY", build, "Developer ID builds keep the Release signing settings")
        # The running app was asked to quit while the old copy was still in place.
        [quit] = self.calls("osascript")
        self.assertIn(f'tell application id "{BUNDLE_ID}" to quit', quit)
        self.assertIn("installed: " + str(old / "Contents/Resources/from-0.1.0.txt"), quit)
        self.assertFalse((self.fixture / "running").exists())
        self.assertEqual(self.calls("open"), [])

    def test_install_ad_hoc_into_user_applications_and_open(self):
        output = self.run_task("install", "--user", "--open", env={"FIXTURE_IDENTITY": "0"})

        dest = self.home / "Applications/VidClipX.app"
        self.assertEqual(self.version(dest), ("0.2.0", "7"))
        self.assert_signed(dest)
        self.assertFalse((self.apps / "VidClipX.app").exists())
        self.assertIn(f"no Developer ID Application certificate for team {TEAM}", output)
        self.assertIn("signing: ad-hoc", output)
        [build] = self.calls("xcodebuild")
        self.assertIn("CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= OTHER_CODE_SIGN_FLAGS= ENABLE_HARDENED_RUNTIME=NO", build)
        self.assertEqual(self.calls("osascript"), [], "nothing was running, so nothing is quit")
        self.assertEqual(self.calls("open"), [f"open {dest}"])

    def test_unwritable_applications_suggests_user_before_building(self):
        self.apps.chmod(0o555)
        self.addCleanup(self.apps.chmod, 0o755)

        output = self.run_task("install", exit_code=None)

        self.assertIn("is not writable", output)
        self.assertIn("mise run install --user", output)
        self.assertEqual(self.calls("xcodebuild"), [])
        self.assertFalse((self.home / "Applications").exists())

    def test_app_that_will_not_quit_keeps_the_old_copy(self):
        for mode, message in [("stuck", "did not quit within 2s"),
                              ("denied", "could not quit VidClipX: execution error: Not authorized")]:
            with self.subTest(mode=mode):
                old = self.apps / "VidClipX.app"
                shutil.rmtree(old, ignore_errors=True)
                self.fake_app(self.apps, "0.1.0", "3")
                (self.fixture / "running").touch()

                output = self.run_task("install", env={"QUIT_MODE": mode}, exit_code=None)

                self.assertIn(message, output)
                self.assertEqual(self.version(old), ("0.1.0", "3"))
                self.assertTrue((old / "Contents/Resources/from-0.1.0.txt").exists())
                self.assert_no_staging(self.apps)

    def test_install_refuses_to_replace_another_app(self):
        self.fake_app(self.apps, "9.9.9", "1", bundle_id="com.example.other")

        output = self.run_task("install", exit_code=None)

        self.assertIn("is not VidClipX (bundle ID 'com.example.other')", output)
        self.assertEqual(self.version(self.apps / "VidClipX.app"), ("9.9.9", "1"))
        self.assertEqual(self.calls("xcodebuild"), [])

    def test_install_from_release_dmg_without_building(self):
        output = self.run_task("install", "--from-release", exit_code=None)
        self.assertIn("run 'mise run release' first", output)

        release = self.checkout / "build/release"
        release.mkdir(parents=True)
        source = self.fixture / "dmg-source"
        self.fake_app(source, "0.3.0", "9")
        subprocess.run(("hdiutil", "create", "-quiet", "-volname", "VidClipX 0.3.0", "-srcfolder", str(source),
                        "-fs", "HFS+", "-format", "UDZO", str(release / "VidClipX-0.3.0.dmg")), check=True)
        (release / "manifest.txt").write_text("commit abc\nversion 0.3.0\nbuild 9\n")

        output = self.run_task("install", "--from-release")

        dest = self.apps / "VidClipX.app"
        self.assertEqual(self.version(dest), ("0.3.0", "9"))
        self.assert_signed(dest)
        self.assertIn("Installed VidClipX 0.3.0 (9)", output)
        self.assertEqual(self.calls("xcodebuild") + self.calls("xcodegen"), [])
        self.assertTrue(any("stapler validate" in call for call in self.calls("xcrun")))
        mounted = subprocess.run(("hdiutil", "info"), capture_output=True, text=True, check=True).stdout
        self.assertNotIn(str(self.fixture), mounted, "the dmg is still mounted")

        # An unstapled app still installs, with a warning.
        output = self.run_task("install", "--from-release", env={"FIXTURE_STAPLED": "0"})
        self.assertIn("no stapled notarization ticket", output)

    def test_install_argument_handling(self):
        output = self.run_task("install", "--bogus", exit_code=None)
        self.assertIn("--bogus", output)
        self.assertEqual(self.calls("xcodebuild"), [])

        result = subprocess.run(("scripts/install.sh", "--bogus"), cwd=self.checkout, env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 64)
        self.assertIn("usage: mise run install [--open] [--from-release] [--user]", result.stderr)

    # --- uninstall ----------------------------------------------------------------------

    def test_uninstall_quits_removes_both_copies_and_keeps_user_data(self):
        self.fake_app(self.apps, "0.1.0", "3")
        self.fake_app(self.home / "Applications", "0.1.0", "3")
        (self.fixture / "running").touch()
        support = self.home / "Library/Application Support/VidClipX"
        caches = self.home / "Library/Caches/VidClipX"
        prefs = self.home / f"Library/Preferences/{BUNDLE_ID}.plist"
        library = self.fixture / "My Library"
        for folder in (support / "tools", caches, library):
            folder.mkdir(parents=True)
        prefs.parent.mkdir(parents=True)
        prefs.write_bytes(plistlib.dumps({}))

        output = self.run_task("uninstall", env={"FIXTURE_LIBRARY": str(library)})

        self.assertFalse((self.apps / "VidClipX.app").exists())
        self.assertFalse((self.home / "Applications/VidClipX.app").exists())
        self.assertEqual(len(self.calls("osascript")), 1)
        for kept in (support / "tools", caches, prefs, library):
            self.assertTrue(kept.exists())
            self.assertIn(str(kept if kept != support / "tools" else support), output)
        self.assertNotIn("HTTPStorages", output, "only existing locations are listed")

        output = self.run_task("uninstall", env={"FIXTURE_LIBRARY": str(library)})
        self.assertIn("VidClipX is not installed", output)

    def test_uninstall_refuses_another_app(self):
        self.fake_app(self.apps, "1.0", "1", bundle_id="com.example.other")
        output = self.run_task("uninstall", exit_code=None)
        self.assertIn("is not VidClipX", output)
        self.assertTrue((self.apps / "VidClipX.app").exists())


if __name__ == "__main__":
    unittest.main()
