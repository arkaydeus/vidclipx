#!/usr/bin/env python3
"""Local install/uninstall regression tests with a fake app bundle.

Runs `mise run install` and `mise run uninstall` in a disposable checkout with a temporary HOME
and Applications folder. Xcode, the keychain, Apple events, Launch Services and `open` are
simulated, so nothing is built, quit, launched or installed outside the temp folder. codesign
(ad-hoc), ditto, plutil and hdiutil are real.
"""
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import time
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
        self.tmp = self.fixture / "tmp"
        for folder in (self.checkout, self.bin, self.home, self.apps, self.tmp):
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
            TMPDIR=str(self.tmp),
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
[[ "${FIXTURE_BUILD_FAIL:-0}" == 0 ]] || exit 65
if [[ "${FIXTURE_LATE_FOREIGN_APP:-0}" == 1 ]]; then
    ditto "$FIXTURE/foreign/VidClipX.app" "$FIXTURE/Applications/VidClipX.app"
fi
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
[[ "${FIXTURE_LOOKUP_FAIL:-0}" == 0 && ! -e "$FIXTURE/fail-lookup" ]] || exit 1
if [[ -e "$FIXTURE/running" ]]; then echo 'ASN:0x0-0x1-"VidClipX":'; fi
''')
        self.mock("osascript", r'''
installed=$( (find "$FIXTURE/Applications" "$HOME/Applications" -path "*/Applications/VidClipX.app/Contents/Resources/from-*" 2>/dev/null || true) | sort | tr '\n' ' ')
echo "osascript $* | installed: $installed" >> "$FIXTURE/log"
case "${QUIT_MODE:-ok}" in
    ok) rm -f "$FIXTURE/running" ;;
    stuck) ;;
    denied) echo "execution error: Not authorized to send Apple events to VidClipX. (-1743)" >&2; exit 1 ;;
    blocked|lookup-fails)
        echo "$$" > "$FIXTURE/helper-pid.tmp"
        mv "$FIXTURE/helper-pid.tmp" "$FIXTURE/helper-pid"
        if [[ "$QUIT_MODE" == lookup-fails ]]; then touch "$FIXTURE/fail-lookup"; fi
        exec /bin/sleep 60
        ;;
esac
''')
        self.mock("open", 'echo "open $*" >> "$FIXTURE/log"')
        self.mock("defaults", 'echo "defaults $*" >> "$FIXTURE/log"; [[ -n "${FIXTURE_LIBRARY:-}" ]] && echo "$FIXTURE_LIBRARY"')
        self.mock("xcrun", 'echo "xcrun $*" >> "$FIXTURE/log"; [[ "${FIXTURE_STAPLED:-1}" == 1 ]]')
        self.mock("spctl", r'''
echo "spctl $*" >> "$FIXTURE/log"
case "${FIXTURE_NOTARIZATION:-ok}" in
    ok) echo "source=Notarized Developer ID" >&2 ;;
    override) echo "source=User Override" >&2 ;;
    rejected) echo "rejected" >&2; exit 1 ;;
esac
''')
        self.mock("codesign", r'''
if [[ "$1" == --verify ]]; then
    if [[ "$*" == *" -R="* ]]; then
        echo "codesign $*" >> "$FIXTURE/log"
        [[ "$4" == *'certificate leaf[subject.OU] = "''' + TEAM + r'''"' ]] || exit 2
        if [[ "${FIXTURE_SIGNER:-expected}" == wrong ]]; then exit 1; fi
        if [[ "${FIXTURE_SIGNER:-expected}" == expected ]]; then
            # The fixture uses a real ad-hoc signature. Skip only the Developer ID requirement.
            set -- "$1" "$2" "$3" "$5"
        fi
    fi
    if [[ "${FIXTURE_FINAL_VERIFY_FAIL:-0}" == 1 && "${!#}" == "$FIXTURE/Applications/VidClipX.app" ]]; then
        exit 1
    fi
fi
exec /usr/bin/codesign "$@"
''')
        self.mock("find", r'''
if [[ "$*" == *' ! -user '* ]]; then
    case "${FIXTURE_OWNERSHIP:-ok}" in
        unreadable) exit 1 ;;
        foreign) echo "$1/Contents"; exit 0 ;;
    esac
fi
exec /usr/bin/find "$@"
''')
        self.mock("perl", r'''
if [[ "$2" == *'rename('* && "$3" == */.VidClipX-install.*/VidClipX.app &&
      "$4" == "$FIXTURE/Applications/VidClipX.app" ]]; then
    case "${FIXTURE_PROMOTION:-ok}" in
        fail) exit 1 ;;
        interrupted) kill -TERM "$PPID"; exit 1 ;;
        pause)
            touch "$FIXTURE/promotion-ready"
            while [[ ! -e "$FIXTURE/promotion-resume" ]]; do sleep 0.05; done
            ;;
    esac
fi
exec /usr/bin/perl "$@"
''')
        self.mock("hdiutil", r'''
if [[ "$1" == detach ]]; then
    echo "hdiutil detach $2" >> "$FIXTURE/log"
    case "${FIXTURE_DETACH:-ok}" in
        persistent) exit 1 ;;
        transient)
            if [[ ! -e "$FIXTURE/detach-attempted" ]]; then
                touch "$FIXTURE/detach-attempted"
                exit 1
            fi
            ;;
    esac
fi
exec /usr/bin/hdiutil "$@"
''')

    def make_release(self, *, manifest=True, with_app=True):
        release = self.checkout / "build/release"
        release.mkdir(parents=True)
        source = self.fixture / "dmg-source"
        if with_app:
            self.fake_app(source, "0.3.0", "9")
        else:
            source.mkdir()
            (source / "README.txt").touch()
        dmg = release / "VidClipX-0.3.0.dmg"
        subprocess.run(("/usr/bin/hdiutil", "create", "-quiet", "-volname", "VidClipX 0.3.0",
                        "-srcfolder", str(source), "-fs", "HFS+", "-format", "UDZO", str(dmg)), check=True)
        if manifest:
            digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
            (release / "manifest.txt").write_text(f"commit abc\nversion 0.3.0\nbuild 9\n{digest}  {dmg.name}\n")
        return dmg

    def assert_detached(self):
        mounted = subprocess.run(("/usr/bin/hdiutil", "info"), capture_output=True, text=True, check=True).stdout
        self.assertNotIn(str(self.tmp), mounted, "the dmg is still mounted")
        self.assertEqual(list(self.tmp.glob("vidclipx-install.*")), [])

    def start_script(self, task, env=None):
        process = subprocess.Popen((f"scripts/{task}.sh",), cwd=self.checkout, env=self.env | (env or {}),
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.addCleanup(self.reap_script, process)
        return process

    @staticmethod
    def reap_script(process):
        if process.poll() is None:
            process.terminate()
        process.communicate(timeout=10)

    def wait_for_fixture(self, name, process):
        marker = self.fixture / name
        deadline = time.monotonic() + 10
        while not marker.exists():
            if process.poll() is not None:
                self.fail(process.communicate()[0])
            if time.monotonic() >= deadline:
                self.fail(f"Timed out waiting for {marker}")
            time.sleep(0.05)
        return marker

    def run_task(self, *args, env=None, exit_code=0, checkout=None):
        result = subprocess.run((self.mise, "run", *args), cwd=checkout or self.checkout, env=self.env | (env or {}),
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

    def test_rechecks_destination_after_build(self):
        self.fake_app(self.fixture / "foreign", "9.9.9", "1", bundle_id="com.example.other")
        output = self.run_task("install", env={"FIXTURE_LATE_FOREIGN_APP": "1"}, exit_code=None)
        self.assertIn("is not VidClipX", output)
        self.assertEqual(self.version(self.apps / "VidClipX.app"), ("9.9.9", "1"))
        self.assert_no_staging(self.apps)

    def test_ownership_scan_failure_and_foreign_owner_preserve_app(self):
        old = self.fake_app(self.apps, "0.1.0", "3")
        for task in ("install", "uninstall"):
            for mode, expected in (("unreadable", "could not check ownership"),
                                   ("foreign", "files owned by another user")):
                with self.subTest(task=task, mode=mode):
                    output = self.run_task(task, env={"FIXTURE_OWNERSHIP": mode}, exit_code=None)
                    self.assertIn(expected, output)
                    self.assert_signed(old)
        self.assertEqual(self.calls("xcodebuild"), [])

    def test_failed_or_interrupted_replacement_restores_old_app(self):
        old = self.fake_app(self.apps, "0.1.0", "3")
        for env, expected in (({"FIXTURE_PROMOTION": "fail"}, "could not install"),
                              ({"FIXTURE_PROMOTION": "interrupted"}, None),
                              ({"FIXTURE_FINAL_VERIFY_FAIL": "1"}, "does not pass codesign")):
            with self.subTest(env=env):
                output = self.run_task("install", "--open", env=env, exit_code=None)
                if expected:
                    self.assertIn(expected, output)
                self.assertEqual(self.version(old), ("0.1.0", "3"))
                self.assert_signed(old)
                self.assert_no_staging(self.apps)
        self.assertEqual(self.calls("open"), [])

    def test_operations_in_another_checkout_cannot_overlap_promotion(self):
        old = self.fake_app(self.apps, "0.1.0", "3")
        other = self.fixture / "other-checkout"
        shutil.copytree(self.checkout, other)
        process = self.start_script("install", env={"FIXTURE_PROMOTION": "pause"})
        resume = self.fixture / "promotion-resume"
        try:
            self.wait_for_fixture("promotion-ready", process)
            for task in ("install", "uninstall"):
                with self.subTest(task=task):
                    output = self.run_task(task, checkout=other, exit_code=None,
                                           env={"MISE_TRUSTED_CONFIG_PATHS": str(other)})
                    self.assertIn(f"another VidClipX operation is active in {self.apps}", output)
                    self.assertFalse(old.exists(), "the second task touched the destination")
        finally:
            resume.touch()
        output = process.communicate(timeout=10)[0]
        self.assertEqual(process.returncode, 0, output)
        self.assertEqual(self.version(old), ("0.2.0", "7"))
        self.assert_signed(old)
        self.assertFalse((old / "VidClipX.app").exists())
        self.assert_no_staging(self.apps)
        self.run_task("uninstall")
        self.assertFalse(old.exists())

    def test_lookup_failure_before_quit_preserves_installed_app(self):
        old = self.fake_app(self.apps, "0.1.0", "3")
        (self.fixture / "running").touch()
        for task in ("install", "uninstall"):
            with self.subTest(task=task):
                output = self.run_task(task, env={"FIXTURE_LOOKUP_FAIL": "1"}, exit_code=None)
                self.assertIn("could not query Launch Services", output)
                self.assert_signed(old)
        self.assertEqual(self.calls("osascript"), [])
        self.assert_no_staging(self.apps)

    def test_lookup_failure_while_quitting_cleans_up_helper(self):
        old = self.fake_app(self.apps, "0.1.0", "3")
        (self.fixture / "running").touch()
        output = self.run_task("install", env={"QUIT_MODE": "lookup-fails"}, exit_code=None)
        self.assertIn("could not query Launch Services", output)
        self.assert_quit_helper_clean()
        self.assert_signed(old)
        self.assert_no_staging(self.apps)

    def assert_quit_helper_clean(self):
        helper = int((self.fixture / "helper-pid").read_text())
        with self.assertRaises(ProcessLookupError):
            os.kill(helper, 0)
        self.assertEqual(list(self.tmp.glob("vidclipx-quit.*")), [])

    def test_term_while_quitting_cleans_up_helper(self):
        old = self.fake_app(self.apps, "0.1.0", "3")
        (self.fixture / "running").touch()
        for task in ("install", "uninstall"):
            with self.subTest(task=task):
                process = self.start_script(task, env={"QUIT_MODE": "blocked", "VIDCLIPX_QUIT_TIMEOUT": "10"})
                marker = self.wait_for_fixture("helper-pid", process)
                process.terminate()
                output = process.communicate(timeout=5)[0]
                self.assertEqual(process.returncode, 143, output)
                self.assert_quit_helper_clean()
                self.assert_signed(old)
                marker.unlink()
        self.assert_no_staging(self.apps)

    def test_ad_hoc_override_with_developer_id_available(self):
        output = self.run_task("install", env={"VIDCLIPX_ADHOC": "1"})
        self.assertIn("VIDCLIPX_ADHOC=1, so signing ad-hoc", output)
        self.assertIn("CODE_SIGN_IDENTITY=-", self.calls("xcodebuild")[0])

    def test_failed_build_preserves_old_app_and_suggests_unlocking_keychain(self):
        old = self.fake_app(self.apps, "0.1.0", "3")
        for adhoc in ("0", "1"):
            with self.subTest(adhoc=adhoc):
                output = self.run_task("install", env={"FIXTURE_BUILD_FAIL": "1", "VIDCLIPX_ADHOC": adhoc},
                                       exit_code=None)
                self.assertIn("Release build failed", output)
                self.assertEqual("security unlock-keychain" in output, adhoc == "0")
                self.assert_signed(old)
        self.assertEqual(self.calls("osascript"), [])

    def test_install_from_release_dmg_without_building(self):
        output = self.run_task("install", "--from-release", exit_code=None)
        self.assertIn("run 'mise run release' first", output)

        self.make_release()
        output = self.run_task("install", "--from-release")

        dest = self.apps / "VidClipX.app"
        self.assertEqual(self.version(dest), ("0.3.0", "9"))
        self.assert_signed(dest)
        self.assertIn("Installed VidClipX 0.3.0 (9)", output)
        self.assertEqual(self.calls("xcodebuild") + self.calls("xcodegen"), [])
        self.assertTrue(any("stapler validate" in call for call in self.calls("xcrun")))
        self.assertEqual(len(self.calls("spctl")), 1)
        self.assert_detached()

    def test_release_without_manifest_requires_exactly_one_dmg(self):
        dmg = self.make_release(manifest=False)
        self.run_task("install", "--from-release")
        self.assert_detached()
        shutil.copyfile(dmg, dmg.with_name("VidClipX-0.4.0.dmg"))
        output = self.run_task("install", "--from-release", exit_code=None)
        self.assertIn("found 2", output)
        self.assertEqual(self.version(self.apps / "VidClipX.app"), ("0.3.0", "9"))

    def test_dmg_without_app_is_detached(self):
        self.make_release(with_app=False)
        output = self.run_task("install", "--from-release", exit_code=None)
        self.assertIn("does not contain VidClipX.app", output)
        self.assert_detached()

    def test_release_manifest_requires_matching_digest(self):
        manifest = self.make_release().parent / "manifest.txt"
        head = "\n".join(manifest.read_text().splitlines()[:3])
        for digest_record, expected in (("", "missing or invalid SHA-256"),
                                        (f"{'0' * 64}  VidClipX-0.3.0.dmg\n", "SHA-256 mismatch")):
            with self.subTest(expected=expected):
                manifest.write_text(f"{head}\n{digest_record}")
                output = self.run_task("install", "--from-release", "--open", exit_code=None)
                self.assertIn(expected, output)
                self.assert_detached()
        self.assertEqual(self.calls("open"), [])

    def test_release_rejects_ad_hoc_wrong_signer_or_failed_notarization(self):
        self.make_release()
        old = self.fake_app(self.apps, "0.1.0", "3")
        (self.fixture / "running").touch()
        for env, expected in (
            ({"FIXTURE_SIGNER": "real"}, "is not a valid Developer ID"),
            ({"FIXTURE_SIGNER": "wrong"}, "is not a valid Developer ID"),
            ({"FIXTURE_STAPLED": "0"}, "could not validate the stapled notarization ticket"),
            ({"FIXTURE_NOTARIZATION": "rejected"}, "Gatekeeper rejected"),
            ({"FIXTURE_NOTARIZATION": "override"}, "Gatekeeper did not identify"),
        ):
            with self.subTest(env=env):
                output = self.run_task("install", "--from-release", "--open", env=env, exit_code=None)
                self.assertIn(expected, output)
                self.assertEqual(self.version(old), ("0.1.0", "3"))
                self.assert_signed(old)
                self.assert_detached()
        self.assertEqual(self.calls("osascript") + self.calls("open"), [])

    def test_transient_detach_failure_is_retried(self):
        self.make_release()
        self.run_task("install", "--from-release", env={"FIXTURE_DETACH": "transient"})
        self.assertEqual(len(self.calls("hdiutil")), 2)
        self.assert_detached()
        self.assert_signed(self.apps / "VidClipX.app")

    def test_persistent_detach_failure_preserves_mount_and_installed_app(self):
        old = self.fake_app(self.apps, "0.1.0", "3")
        self.make_release()
        output = self.run_task("install", "--from-release", env={"FIXTURE_DETACH": "persistent"}, exit_code=None)
        [mount] = self.tmp.glob("vidclipx-install.*/mount")
        self.addCleanup(subprocess.run, ("/usr/bin/hdiutil", "detach", str(mount), "-quiet"), check=True)
        self.assertIn(f'run hdiutil detach "{mount}"', output)
        self.assertTrue((mount / "VidClipX.app").is_dir())
        self.assertEqual(self.version(old), ("0.1.0", "3"))
        self.assert_no_staging(self.apps)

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

    def test_user_uninstall_skips_protected_system_copy_and_prints_data(self):
        system = self.fake_app(self.apps, "0.1.0", "3")
        self.apps.chmod(0o555)
        self.addCleanup(self.apps.chmod, 0o755)
        support = self.home / "Library/Application Support/VidClipX"
        support.mkdir(parents=True)
        self.run_task("install", "--user")
        personal = self.home / "Applications/VidClipX.app"
        self.assertTrue(personal.exists())

        output = self.run_task("uninstall", exit_code=None)
        self.assertIn("mise run uninstall --user", output)
        self.assertTrue(personal.exists())
        output = self.run_task("uninstall", "--user")
        self.assertFalse(personal.exists())
        self.assert_signed(system)
        self.assertTrue(support.is_dir())
        self.assertIn(str(support), output)


@unittest.skipUnless(os.environ.get("VIDCLIPX_DEVELOPER_ID_SMOKE") == "1",
                     "set VIDCLIPX_DEVELOPER_ID_SMOKE=1 for a real build, launch and quit")
class DeveloperIDSmokeTest(unittest.TestCase):
    def test_developer_id_release_build_launch_and_quit(self):
        def running():
            return subprocess.check_output(
                ("/usr/bin/lsappinfo", "find", f"bundleid={BUNDLE_ID}"), text=True,
            ).strip()

        self.assertFalse(running(), "Quit VidClipX before running this smoke test")
        team = re.search(r"^\s*DEVELOPMENT_TEAM:\s*([A-Z0-9]{10})\s*$",
                         (ROOT / "project.yml").read_text(), re.MULTILINE)[1]
        identities = subprocess.check_output(
            ("/usr/bin/security", "find-identity", "-v", "-p", "codesigning"), text=True,
        )
        self.assertRegex(identities, rf'"Developer ID Application: [^"]+ \({team}\)"')
        fixture = Path(tempfile.mkdtemp(prefix="vidclipx-developer-id-smoke.")).resolve()
        apps = fixture / "Applications"
        apps.mkdir()
        dest = apps / "VidClipX.app"
        env = os.environ | {
            "VIDCLIPX_APPLICATIONS_DIR": str(apps),
            "VIDCLIPX_ADHOC": "0",
            "VIDCLIPX_QUIT_TIMEOUT": "30",
        }
        try:
            subprocess.run(("scripts/install.sh", "--open"), cwd=ROOT, env=env, check=True, timeout=600)
            signature = subprocess.run(("/usr/bin/codesign", "--display", "--verbose=4", str(dest)),
                                       capture_output=True, text=True, check=True).stderr.splitlines()
            self.assertIn(f"TeamIdentifier={team}", signature)
            self.assertTrue(any(line.startswith("Authority=Developer ID Application: ") for line in signature))
            deadline = time.monotonic() + 15
            while not running() and time.monotonic() < deadline:
                time.sleep(0.25)
            self.assertTrue(running(), "The Release app did not register with Launch Services")
            time.sleep(3)
            self.assertTrue(running(), "The Release app exited after launch")
        finally:
            # Scope uninstall to the temporary copy, including when launch or verification fails.
            subprocess.run(("scripts/uninstall.sh", "--user"), cwd=ROOT, env=env | {"HOME": str(fixture)},
                           check=True, timeout=45)
            shutil.rmtree(fixture)
        self.assertFalse(running(), "VidClipX was still running after uninstall")
        self.assertFalse(dest.exists())


if __name__ == "__main__":
    unittest.main()
