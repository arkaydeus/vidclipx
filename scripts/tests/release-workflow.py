#!/usr/bin/env python3
"""Local release regression tests. GitHub, Apple, and signing credentials are never used."""
import base64
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time
import tomllib
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
TOOLS = ROOT / "build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
REPO = "https://github.com/arkaydeus/vidclipx"
FEED = REPO + "/releases/latest/download/appcast.xml"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
# Public RFC 8032 test vector. Used only for disposable archives and feeds.
SEED = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
PUBLIC_KEY = base64.b64encode(bytes.fromhex(
    "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
)).decode()


class ReleaseWorkflowTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.fixture = Path(temporary.name)
        self.checkout = self.fixture / "source"
        self.checkout.mkdir()
        self.bin = self.fixture / "bin"
        self.bin.mkdir()
        self.key = self.fixture / "public-test-vector"
        self.key.write_bytes(base64.b64encode(bytes.fromhex(SEED)))
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", YES="1",
                        GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1",
                        GIT_ALLOW_PROTOCOL="file", GIT_CONFIG_COUNT="0",
                        FIXTURE=str(self.fixture), SPARKLE_TOOLS=str(TOOLS))
        self.output = self.checkout / "build/release"
        self.seed_feed = self.fixture / "published.xml"
        shutil.copytree(ROOT / "scripts", self.checkout / "scripts", ignore=shutil.ignore_patterns("tests"))
        (self.checkout / ".gitignore").write_text("/build/\n")
        (self.checkout / "project.yml").write_text(
            '    MARKETING_VERSION: "0.1.0"\n    CURRENT_PROJECT_VERSION: "1"\n'
        )
        self.command("git", "init", "-q", "-b", "main")
        self.command("git", "config", "user.name", "Release fixture")
        self.command("git", "config", "user.email", "fixture@example.invalid")
        self.command("git", "add", ".")
        self.command("git", "commit", "-qm", "Initial release")
        self.initial = self.commit()

    def command(self, *args, error=None, env=None, stdin=None, exit_code=None):
        result = subprocess.run(args, cwd=self.checkout, env=self.env | (env or {}),
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                input=stdin, text=True, timeout=30)
        if exit_code is not None or error is None:
            self.assertEqual(result.returncode, 0 if exit_code is None else exit_code, result.stdout)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        if error is not None:
            self.assertIn(error, result.stdout)
        return result.stdout.strip()

    def commit(self):
        return self.command("git", "rev-parse", "HEAD")

    def mock(self, name, script, directory=None):
        path = (directory or self.bin) / name
        path.write_text("#!/bin/bash\nset -euo pipefail\n" + script + "\n")
        path.chmod(0o755)

    def mise_tasks(self):
        mise = shutil.which("mise")
        self.assertIsNotNone(mise, "mise is required for the task integration tests")
        config = self.checkout / "mise.toml"
        shutil.copy2(ROOT / config.name, config)
        self.command("git", "add", config.name)
        self.command("git", "commit", "-qm", "Use project mise tasks")

        # Load the real tasks with fixture executables and no user or system mise config.
        self.env = {key: value for key, value in self.env.items() if not key.startswith("MISE_")}
        tools = tomllib.loads(config.read_text())["tools"]
        self.env.update(
            PATH=f"{self.bin}:/usr/bin:/bin",
            MISE_TRUSTED_CONFIG_PATHS=str(self.checkout),
            MISE_CONFIG_DIR=str(self.fixture / "mise/config"),
            MISE_SYSTEM_CONFIG_DIR=str(self.fixture / "mise/system"),
            MISE_DATA_DIR=str(self.fixture / "mise/data"),
            MISE_CACHE_DIR=str(self.fixture / "mise/cache"),
            MISE_STATE_DIR=str(self.fixture / "mise/state"),
            MISE_DISABLE_TOOLS=",".join(tools),
            MISE_OFFLINE="1",
        )
        return (mise, "run")

    def fixture_app(self, version, build):
        app = self.fixture / f"app-{version}" / "VidClipX.app"
        contents = app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Frameworks").mkdir()
        shutil.copyfile("/usr/bin/true", contents / "MacOS/VidClipX")
        (contents / "MacOS/VidClipX").chmod(0o755)
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "com.example.release-fixture",
            "CFBundleExecutable": "VidClipX",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "LSMinimumSystemVersion": "15.0",
            "SUPublicEDKey": PUBLIC_KEY,
            "SURequireSignedFeed": True,
            "SUVerifyUpdateBeforeExtraction": True,
            "SUFeedURL": FEED,
        }))
        subprocess.run(("/usr/bin/codesign", "--force", "--sign", "-", str(app)), check=True)
        return app

    def fixture_zip(self, version, build):
        archive = self.fixture / f"VidClipX-{version}.zip"
        self.command("ditto", "-c", "-k", "--keepParent", str(self.fixture_app(version, build)), str(archive))
        return archive

    def sparkle_fixture_tools(self):
        for tool in ("generate_appcast", "sign_update"):
            self.assertTrue((TOOLS / tool).is_file(), f"Run 'mise run build' first to resolve Sparkle: {TOOLS}")
            self.mock(tool, f'exec "$SPARKLE_TOOLS/{tool}" --ed-key-file "$FIXTURE/public-test-vector" "$@"')
        self.mock("generate_keys", f'echo "{PUBLIC_KEY}"')
        self.mock("curl", r'''
while [[ "$1" != --output ]]; do shift; done
output="$2"
url="${@: -1}"
if [[ "$url" == */releases/latest ]]; then
    printf '%s' "${LATEST_STATUS:-404}"
elif [[ "${FEED_STATUS:-404}" == timeout ]]; then
    echo "fixture timeout" >&2
    exit 28
elif [[ "${FEED_STATUS:-404}" == 200 ]]; then
    cp "$FIXTURE/published.xml" "$output"
    printf '200'
else
    printf '%s' "${FEED_STATUS:-404}"
fi
''')

    def test_appcast_history_signatures_and_fetch_errors(self):
        self.sparkle_fixture_tools()
        first = self.fixture_zip("0.1.0", "1")
        second = self.fixture_zip("0.2.0", "2")
        notes = self.fixture / "notes.html"
        appcast = self.fixture / "appcast.xml"
        args = ("bash", "scripts/release-appcast.sh", str(self.bin), FEED, REPO)
        self.command(*args, "0.1.0", "1", str(first), str(notes), str(appcast), PUBLIC_KEY)
        shutil.copy2(appcast, self.seed_feed)
        first_enclosure = ET.parse(appcast).find("./channel/item/enclosure").attrib.copy()

        notes.write_text("<!doctype html><html><body><p>New fixture notes</p></body></html>")
        new_args = (*args, "0.2.0", "2", str(second), str(notes), str(appcast), PUBLIC_KEY)
        self.command(*new_args, env={"FEED_STATUS": "200"})
        items = {item.findtext(SPARKLE + "version"): item for item in ET.parse(appcast).findall("./channel/item")}
        self.assertEqual(set(items), {"1", "2"})
        self.assertEqual(items["1"].find("enclosure").attrib, first_enclosure)
        self.assertEqual(first_enclosure["url"], REPO + "/releases/download/v0.1.0/" + first.name)
        self.assertEqual(items["2"].find("enclosure").attrib["url"], REPO + "/releases/download/v0.2.0/" + second.name)
        self.assertIn("New fixture notes", items["2"].findtext("description"))

        signature = items["2"].find("enclosure").attrib[SPARKLE + "edSignature"]
        self.command(str(self.bin / "sign_update"), "--verify", str(appcast))
        self.command(str(self.bin / "sign_update"), "--verify", str(second), signature)
        verify = ("swift", "scripts/verify-sparkle-signature.swift", PUBLIC_KEY)
        self.command(*verify, str(appcast))
        self.command(*verify, str(second), signature)
        second.write_bytes(second.read_bytes() + b"tampered")
        self.command(*verify, str(second), signature, error="signatureMismatch")
        self.command(str(self.bin / "sign_update"), "--verify", str(second), signature,
                     error="failed to pass signing verification")
        appcast.write_bytes(appcast.read_bytes().replace(b"New fixture notes", b"Bad fixture notes"))
        self.command(str(self.bin / "sign_update"), "--verify", str(appcast),
                     error="failed to pass signing verification")
        self.command(*verify, str(appcast), error="signatureMismatch")
        shutil.copy2(appcast, self.seed_feed)
        self.command(*new_args, env={"FEED_STATUS": "200"}, error="published appcast has an invalid signature")
        self.command(*new_args, env={"FEED_STATUS": "503"}, error="returned HTTP 503")
        self.command(*new_args, env={"FEED_STATUS": "timeout"}, error="fixture timeout")
        self.command(*new_args, env={"LATEST_STATUS": "200"}, error="latest-release lookup returned HTTP 200")

    def test_build_number_parsing_and_rewrite(self):
        bump = ("scripts/bump-version.sh",)
        project = self.checkout / "project.yml"
        original = project.read_text()
        self.command(*bump, "0.2", error="usage:")
        self.command(*bump, "0.2.0", "010", error="unpadded decimal integer")
        self.command(*bump, "0.2.0", "1", error="greater than 1")
        self.assertEqual(project.read_text(), original)
        self.command(*bump, "0.2.0", "10")
        self.assertIn('MARKETING_VERSION: "0.2.0"', project.read_text())
        self.assertIn('CURRENT_PROJECT_VERSION: "10"', project.read_text())
        self.command(*bump, "0.3.0")
        self.assertIn('CURRENT_PROJECT_VERSION: "11"', project.read_text())
        project.write_text(original.replace('VERSION: "1"', 'VERSION: "010"'))
        self.command(*bump, "0.2.0")
        self.assertIn('CURRENT_PROJECT_VERSION: "11"', project.read_text())

    def test_bump_task_usage_and_argument_forwarding(self):
        self.mock("bump-version.sh", 'printf "%s\\n" "$@" > "$FIXTURE/bump-args"',
                  directory=self.checkout / "scripts")
        bump = (*self.mise_tasks(), "bump")
        args_file = self.fixture / "bump-args"
        self.command(*bump, error="usage: mise run bump <x.y.z> [build]", exit_code=64)
        self.assertFalse(args_file.exists())
        for args in [("1.2.3",), ("1.2.3", "5")]:
            with self.subTest(args=args):
                self.command(*bump, *args)
                self.assertEqual(args_file.read_text().splitlines(), list(args))

    def test_network_task_passes_opt_in_filter_and_working_directory(self):
        package = self.checkout / "Packages/VidClipXCore"
        package.mkdir(parents=True)
        self.mock("swift", 'printf "%s\\n" "$PWD" "${VIDCLIPX_NETWORK_TESTS:-}" "$@" > "$FIXTURE/swift-args"')
        self.command(*self.mise_tasks(), "test-network", env={"VIDCLIPX_NETWORK_TESTS": "0"})
        self.assertEqual((self.fixture / "swift-args").read_text().splitlines(),
                         [str(package.resolve()), "1", "test", "--filter", "PinnedToolsNetworkTests"])

    def remote(self, name):
        remote = self.fixture / f"{name}.git"
        self.command("git", "init", "--bare", "-q", str(remote))
        self.command("git", "remote", "add", name, str(remote))
        return remote

    def verified_output(self, commit):
        self.output.mkdir(parents=True, exist_ok=True)
        manifest = f"commit {commit}\nversion 0.1.0\nbuild 1\n"
        for name in ("VidClipX-0.1.0.dmg", "VidClipX-0.1.0.zip", "appcast.xml"):
            (self.output / name).write_text(name)
            manifest += f"{hashlib.sha256(name.encode()).hexdigest()}  {name}\n"
        (self.output / "manifest.txt").write_text(manifest)

    def publish_remote(self):
        upstream = self.remote("upstream")
        self.command("git", "config", f"url.{upstream}.insteadOf", REPO + ".git")
        self.command("git", "push", "-q", "upstream", "main")
        self.mock("xcrun", "true")
        self.mock("gh", r'''
case "$1 $2" in
    'auth status') exit "${FIXTURE_GH_AUTH_EXIT:-0}" ;;
    'release view') exit 1 ;;
    'release create') printf '%s\n' "$*" > "$FIXTURE/upload" ;;
    *) exit 2 ;;
esac
''')
        return upstream

    def test_publish_preflight_against_local_git_remotes(self):
        upstream = self.publish_remote()
        self.remote("other")
        publish = ("scripts/publish.sh",)
        self.command(*publish, error="no verified release manifest")
        self.verified_output(self.initial)
        appcast = self.output / "appcast.xml"
        appcast.write_text("tampered")
        self.command(*publish, error="do not match")
        self.verified_output(self.initial)
        self.command(*publish, env={"FIXTURE_GH_AUTH_EXIT": "1"},
                     error="run 'mise exec -- gh auth login' first")

        self.command("git", "commit", "--allow-empty", "-qm", "Second commit, same versions")
        current = self.commit()
        self.command(*publish, error="do not match")
        self.verified_output(current)
        self.command("git", "push", "-q", "other", "HEAD:refs/heads/main")
        self.command("git", "fetch", "-q", "other")
        self.command(*publish, error="not reachable from main")
        self.command("git", "push", "-q", "upstream", "main")

        self.command("git", "tag", "-am", "wrong target", "v0.1.0", self.initial)
        self.command("git", "push", "-q", "upstream", "v0.1.0")
        self.command(*publish, error="points to")
        self.assertFalse((self.fixture / "upload").exists())
        self.command("git", "push", "-q", "upstream", ":refs/tags/v0.1.0")

        self.command(*publish)
        upload = (self.fixture / "upload").read_text()
        self.assertIn("release create v0.1.0 --repo arkaydeus/vidclipx --verify-tag --latest", upload)
        self.assertEqual(self.command("git", "--git-dir", str(upstream), "rev-parse", "refs/tags/v0.1.0"), current)

        self.command("git", "push", "-q", "upstream", ":refs/tags/v0.1.0")
        self.command("git", "tag", "-fam", "matching annotated tag", "v0.1.0", current)
        self.command("git", "push", "-q", "upstream", "v0.1.0")
        self.command(*publish)

    def assert_publish_confirmation(self, env=None):
        publish = (*self.mise_tasks(), "publish")
        self.env.pop("YES")
        upstream = self.publish_remote()
        commit = self.commit()
        self.verified_output(commit)
        upload = self.fixture / "upload"

        self.command(*publish, env=env, stdin="n\n", error="error: cancelled")
        self.assertEqual(self.command("git", "--git-dir", str(upstream), "tag", "--list"), "")
        self.assertFalse(upload.exists())

        self.command(*publish, env=env, stdin="y\n")
        self.assertEqual(self.command("git", "--git-dir", str(upstream), "rev-parse", "refs/tags/v0.1.0"), commit)
        self.assertIn("release create v0.1.0 --repo arkaydeus/vidclipx --verify-tag --latest", upload.read_text())

    def test_publish_task_confirmation(self):
        self.assert_publish_confirmation()

    def test_publish_task_confirmation_with_prefix_output(self):
        self.assert_publish_confirmation(env={"MISE_TASK_OUTPUT": "prefix"})

    def test_release_requires_xcodegen_before_creating_build_directory(self):
        for tool in ("security", "xcrun", "xcodebuild"):
            self.mock(tool, "exit 99")
        self.command("scripts/release.sh", env={"PATH": f"{self.bin}:/usr/bin:/bin"},
                     error="XcodeGen not found; run 'mise run release'", exit_code=1)
        self.assertFalse((self.checkout / "build").exists())

    def test_late_release_failure_and_concurrent_release_and_publish(self):
        self.sparkle_fixture_tools()
        self.fixture_app("0.1.0", "1")
        self.mock("security", 'echo \'  1) FIXTURE "Developer ID Application: Fixture (TESTTEAM)"\'')
        self.mock("xcodegen", "true")
        self.mock("codesign", r'''
if [[ "$1" == -dvv ]]; then
    printf '%s\n' TeamIdentifier=TESTTEAM Timestamp=Test 'flags=0x10000(runtime)'
fi
''')
        self.mock("xcodebuild", f'''
case "$1" in
    -exportArchive)
        while [[ "$1" != -exportPath ]]; do shift; done
        mkdir -p "$2"
        ditto "$FIXTURE/app-0.1.0/VidClipX.app" "$2/VidClipX.app"
        ;;
    *)
        if [[ "${{@: -1}}" == -showBuildSettings ]]; then
            cat <<SETTINGS
    MARKETING_VERSION = 0.1.0
    CURRENT_PROJECT_VERSION = 1
    DEVELOPMENT_TEAM = TESTTEAM
    SPARKLE_FEED_URL = {FEED}
    SPARKLE_PUBLIC_ED_KEY = {PUBLIC_KEY}
SETTINGS
        else
            while [[ "$1" != -derivedDataPath ]]; do shift; done
            mkdir -p "$2/SourcePackages/artifacts/sparkle/Sparkle"
            ln -s "$FIXTURE/bin" "$2/SourcePackages/artifacts/sparkle/Sparkle/bin"
        fi
        ;;
esac
''')
        self.mock("xcrun", r'''
if [[ "$1 $2" == 'notarytool submit' ]]; then
    if [[ "$3" == *-notarize.zip ]]; then
        touch "$FIXTURE/notarizing"
        for ((attempt=0; attempt<300; attempt++)); do
            [[ -f "$FIXTURE/continue" ]] && break
            sleep 0.05
        done
        [[ -f "$FIXTURE/continue" ]]
    fi
    echo '{"id":"fixture","status":"Accepted"}'
fi
''')
        self.mock("hdiutil", r'''
if [[ "$1" == create ]]; then
    touch "${@: -1}"
fi
''')
        self.mock("spctl", r'''
if [[ "${@: -1}" == */mount/VidClipX.app ]]; then
    echo "fixture Gatekeeper failure on mounted app" >&2
    exit 1
fi
''')
        (self.checkout / "dirty").touch()
        self.command("scripts/release.sh", error="working tree is not clean")
        (self.checkout / "dirty").unlink()

        log = self.fixture / "release.log"
        with log.open("w") as output:
            with subprocess.Popen(("scripts/release.sh",), cwd=self.checkout, env=self.env,
                                  stdout=output, stderr=subprocess.STDOUT) as release:
                try:
                    for _ in range(100):
                        if (self.fixture / "notarizing").exists() or release.poll() is not None:
                            break
                        time.sleep(0.05)
                    self.assertTrue((self.fixture / "notarizing").exists(), log.read_text())
                    self.command("scripts/release.sh", error="already active")
                    self.command("scripts/publish.sh", error="already active")
                    self.assertFalse(self.output.exists())
                finally:
                    (self.fixture / "continue").touch()
                self.assertNotEqual(release.wait(timeout=30), 0)

        self.assertIn("fixture Gatekeeper failure on mounted app", log.read_text())
        self.assertFalse(self.output.exists())
        self.command("scripts/publish.sh", error="no verified release manifest")
        self.assertFalse((self.checkout / "build/.release-lock").exists())


if __name__ == "__main__":
    unittest.main()
