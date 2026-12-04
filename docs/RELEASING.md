# Releasing VidClipX

VidClipX ships outside the App Store as a Developer ID signed, notarized and stapled `.dmg`.
Installed copies update themselves with [Sparkle 2](https://sparkle-project.org) from an
appcast hosted on GitHub Releases.

| What | Value |
| --- | --- |
| Bundle ID | `com.arktech.vidclipx` |
| Signing identity | `Developer ID Application: Digital Insight Consulting Ltd. (QWD87G9T3P)` |
| Team ID | `QWD87G9T3P` (`DEVELOPMENT_TEAM` in the Release configuration, `project.yml`) |
| Notarization | notarytool keychain profile `orkestrator-notary` |
| Sparkle | 2.10.1, Swift Package Manager, pinned with `exactVersion` in `project.yml` |
| Feed URL | `https://github.com/arkaydeus/vidclipx/releases/latest/download/appcast.xml` (`SPARKLE_FEED_URL`) |
| EdDSA public key | `SPARKLE_PUBLIC_ED_KEY` in `project.yml`; private key in the login keychain |
| Version | `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` in `project.yml` |

`SPARKLE_FEED_URL` and `SPARKLE_PUBLIC_ED_KEY` are build settings; `App/Resources/Info.plist`
copies them into `SUFeedURL` and `SUPublicEDKey`. Sparkle requires an EdDSA-signed feed
and verifies update archives before extracting them.

Debug builds (`mise run build`, `mise run run`, `mise run test-app`) are ad-hoc signed and
need none of the credentials below. Only `mise run release` needs them.

## Installing on this Mac

`mise run install` (`scripts/install.sh`) puts a Release build in `/Applications` without
going through a release:

- It generates the project and builds the Release configuration into `build/InstallDerivedData`,
  leaving the Debug build in `build/DerivedData` alone.
- It signs with the `Developer ID Application` certificate for team `QWD87G9T3P` when the
  keychain has it (hardened runtime and secure timestamp, as in a release). Otherwise, or with
  `VIDCLIPX_ADHOC=1`, it signs ad-hoc and prints a note. For an ad-hoc Release install, the
  task turns off the hardened runtime so the app can load the embedded Sparkle framework.
  This build can't install Sparkle updates. Local builds are unnotarized,
  so `spctl` reports "Unnotarized Developer ID"; a locally built copy carries no quarantine
  flag, so it opens normally. In an SSH session the login keychain is locked and codesign
  fails with `errSecInternalComponent`: run `security unlock-keychain` in that session first,
  or use `VIDCLIPX_ADHOC=1`.
- It quits a running VidClipX through Apple events (`quit app id "com.arktech.vidclipx"`), as
  Cmd-Q would, waits up to 30 seconds for it to exit and stops if it doesn't. It never
  force-quits.
- It stages and verifies the new app next to the destination with `ditto` and
  `codesign --verify --deep --strict`. After rechecking the destination, it moves the old
  bundle aside, installs the new one and verifies it in place. It restores the old bundle
  if the swap or verification fails and prints the version, build and signing authority
  on success.

Flags (`mise run install --help`):

- `--open` launches the installed app.
- `--from-release` installs from a read-only dmg in `build/release/`. It selects the version
  from `manifest.txt` and verifies that image's SHA-256. Without a manifest, it requires
  exactly one matching dmg. The app must have a valid Developer ID Application signature
  for the project team, a valid stapled ticket, and a notarized Gatekeeper assessment.
- `--user` installs into `~/Applications`, creating it if needed. The task never uses sudo:
  if `/Applications` isn't writable, or the installed copy has files owned by another user,
  it stops and suggests `--user`.

`mise run uninstall` (`scripts/uninstall.sh`) quits VidClipX and removes `VidClipX.app` from
`/Applications` and `~/Applications`. Use `mise run uninstall --user` to remove only the copy
in `~/Applications` when the system copy is protected or should be kept.
Uninstall leaves user data alone and prints the locations that
exist: `~/Library/Application Support/VidClipX` (managed tools and autosaves),
`~/Library/Caches/VidClipX` and `~/Library/Caches/com.arktech.vidclipx`, the preferences
(`defaults delete com.arktech.vidclipx` clears them) and the library folder (`~/Movies/VidClipX`
unless changed in Settings).

Both scripts refuse to replace or delete a `VidClipX.app` whose bundle ID isn't
`com.arktech.vidclipx`.

## One-time setup (per Mac)

1. **Developer ID certificate** in the login keychain:
   `security find-identity -v -p codesigning | grep "Developer ID Application"`
2. **Notarization profile** `orkestrator-notary`:
   `xcrun notarytool history --keychain-profile orkestrator-notary | head -3` should print
   "Successfully received submission history". If not, create it (it prompts for an
   app-specific password from account.apple.com):
   `xcrun notarytool store-credentials orkestrator-notary --apple-id <apple-id> --team-id QWD87G9T3P`
3. **Sparkle EdDSA key** in the login keychain. Sparkle's tools are downloaded with the
   package, so run `mise run build` once, then:

   ```sh
   build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys -p
   ```

   It prints the public key; it must equal `SPARKLE_PUBLIC_ED_KEY` in `project.yml`
   (`mise run release` checks this). If there is no key yet, run `generate_keys` without `-p`
   to create one and put the printed public key in `project.yml`. Never commit the private
   key. To move it to another Mac, `generate_keys -x private-key-file` exports it and
   `generate_keys -f private-key-file` imports it; delete the file afterwards.

   **Do not lose the private key.** Installed copies use it to verify the appcast and update ZIPs.
   Keep an exported copy in a password manager.
4. **GitHub CLI and Git credentials.** `gh` is pinned in `mise.toml` (`mise install`).
   Check `mise exec -- gh auth status`. If needed, sign in with `mise exec -- gh auth login`.
   The publish script pushes the tag over HTTPS. Run `mise exec -- gh auth setup-git` if Git
   does not already have credentials for GitHub. If you use the GitHub CLI credential helper,
   rerun that setup command after changing the `gh` pin so Git uses the new executable path.

## Releasing a version

1. **Bump the version** on `main` (or a release branch that you merge first):

   ```sh
   mise run bump 0.2.0            # sets MARKETING_VERSION, increments CURRENT_PROJECT_VERSION
   git commit -am "chore: release 0.2.0"
   git push
   ```

   Choose a new `MARKETING_VERSION` for every published release because it defines the
   Git tag (`v<version>`) and download URLs. Also increase `CURRENT_PROJECT_VERSION`
   (`CFBundleVersion`), which Sparkle compares. To set it explicitly, pass the build number
   as the second argument, for example `mise run bump 0.2.0 10`. Use an unpadded decimal
   integer greater than the current build number.

2. **Optional release notes.**
   - `docs/release-notes/<version>.html` is embedded in the appcast and shown in Sparkle's
     update window.
   - `docs/release-notes/<version>.md` becomes the GitHub release notes (otherwise GitHub
     generates them from the commits).

3. **Build the release:**

   ```sh
   mise run release
   ```

   Start from a clean checkout with the version bump and any release notes committed.
   `scripts/release.sh` snapshots that commit and then:
   - archives the Release configuration and exports it with the Developer ID certificate.
     Xcode re-signs the embedded `Sparkle.framework` (including `Autoupdate`, `Updater.app`
     and the `Downloader`/`Installer` XPC services) with the hardened runtime and a secure
     timestamp. The script checks every nested piece of code for our Team ID, a timestamp
     and the hardened runtime;
   - notarizes the app (`notarytool submit --wait`) and staples it;
   - zips the stapled app for Sparkle (`VidClipX-<version>.zip`);
   - builds `VidClipX-<version>.dmg` (app plus an Applications link), signs, notarizes and
     staples it;
   - writes `appcast.xml`, EdDSA-signed by Sparkle's `generate_appcast` with the keychain
     key. It verifies the currently published feed and retains every earlier item.
     A confirmed first-release 404 starts an empty feed. Download failures, other HTTP
     statuses, and a missing appcast on an existing latest GitHub release stop the build.
     The script verifies the generated feed and the new enclosure signature independently.
     The new item points at
     `https://github.com/arkaydeus/vidclipx/releases/download/v<version>/VidClipX-<version>.zip`;
   - runs `spctl -a -vv` and `xcrun stapler validate` on the app, the dmg and the app inside
     the mounted dmg and the app extracted from the update ZIP.

   After verification, the dmg, zip, `appcast.xml`, `notarization.txt` and the source
   and SHA-256 manifest (`manifest.txt`) appear together in `build/release/`. A failed
   attempt leaves any previously verified set available. Run release and publish one at a
   time in a checkout. If a process was forcibly killed, confirm neither command is active
   before removing the empty `build/.release-lock` directory with `rmdir`.

   If notarization fails, the script prints the notary log. To read it again:
   `xcrun notarytool log <submission-id> --keychain-profile orkestrator-notary`.

4. **Smoke test** the downloaded dmg. Open it, drag VidClipX to Applications, and launch it.
   `mise run install --from-release --open` also verifies and opens the packaged app. For a
   first release or a new Mac, use a second Mac to check the Gatekeeper experience on first launch
   from a downloaded disk image.

5. **Publish** (you run this; the build never does):

   ```sh
   mise run publish
   ```

   Publish verifies the manifest and all three asset digests against the clean checkout
   and checks that the packaged commit is reachable from `main` on `arkaydeus/vidclipx`.
   An existing release or a tag pointing to another commit stops publication. After
   confirmation (`YES=1` skips the prompt), the script creates the tag if needed, verifies
   its commit, then uses `gh release create --verify-tag --latest` to upload the three assets.
   If the upload fails after tag creation, retry with the same commit and verified assets.
   GitHub's latest-release feed URL follows the release marked latest.

6. **Check the feed:**
   `curl -fsSL https://github.com/arkaydeus/vidclipx/releases/latest/download/appcast.xml`
   should list the new version. Then use **VidClipX ▸ Check for Updates…** in an older
   installed copy.

## Release and install workflow tests

After resolving the pinned Sparkle tools with `mise run build` or `mise run test-app`, run
`mise exec -- python scripts/tests/release-workflow.py -v` (the Python pinned in `mise.toml`).
The tests use a disposable signing key, local Git repositories, and simulated Apple and GitHub
commands. They also exercise the mise task arguments, publish confirmation, and the network
test task's Swift invocation in disposable checkouts.
`mise exec -- python scripts/tests/install-workflow.py -v` runs `mise run install` and
`mise run uninstall` against a fake, ad-hoc signed app bundle in a temporary HOME and
Applications folder (`VIDCLIPX_APPLICATIONS_DIR`). Xcode, the keychain, Apple events and `open`
are simulated, as are release identity and notarization assessments. The tests use real
disk images and exercise digest checks, rollback, lock contention, quit errors, disk image
cleanup, and uninstall with a protected system copy.

To smoke-test a real Developer ID Release build, sign in to a macOS test account with the
Developer ID Application certificate, Xcode, and the pinned mise tools. Close VidClipX
before starting. The smoke test installs into a temporary Applications folder, verifies
the installed signing team, observes the app after launch, and uninstalls through the real
Apple-event quit flow. Allow Automation if macOS prompts for it.

```sh
VIDCLIPX_DEVELOPER_ID_SMOKE=1 mise exec -- python scripts/tests/install-workflow.py -v DeveloperIDSmokeTest
```

`mise run test-app` covers the app's signed-feed policy, preference synchronization, and
manual update actions using the Sparkle client and hosted SwiftUI buttons.

## In the app

- **VidClipX ▸ Check for Updates…** starts a manual check (`App/Updater/`).
- **Settings ▸ Updates** has the "Automatically check for updates" preference. Sparkle also
  asks once, on the second launch, whether to check automatically.
- Until the first release is published, the feed URL returns 404 and a manual check reports
  an error. That is expected.
- Debug builds include Sparkle but are ad-hoc signed, so they can't install updates.

## Changing things

- **Sparkle version:** change `exactVersion` in `project.yml`, run `mise run build`, and check
  the [release notes](https://github.com/sparkle-project/Sparkle/releases).
- **Feed URL** (for example a custom domain): change `SPARKLE_FEED_URL`. Copies already
  installed keep using the old URL, so keep serving an appcast there.
- **Signing key:** follow [Sparkle's signing-key rotation procedure](https://sparkle-project.org/documentation/#rotating-signing-keys)
  before changing `SPARKLE_PUBLIC_ED_KEY`. With Sparkle 2.10.1 and verification before
  extraction, changing EdDSA keys requires a transition update delivered as a Developer ID
  signed DMG. Keep the existing Developer ID identity and sign the enclosure with the new
  EdDSA key. Prepare the transition separately from the normal ZIP workflow. If the old
  key is available, use it to sign the transition feed at the older app's existing
  URL and give the transition app a new feed URL for new-key updates. If the old key is
  lost, signed-feed
  clients enter Sparkle's restricted fallback after the default 20-day validation
  failure interval. Rehearse on a staging feed with an installed old-key app and verify
  that it installs the transition DMG, then accepts a later release signed with the new
  key. Exercise the failed-feed fallback in a test build with a shortened
  `SUSignedFeedFailureExpirationInterval` if recovery from key loss is required.
- **App icon:** the icon is a placeholder drawn by `scripts/make-icon.swift`. Replace
  `App/Resources/Assets.xcassets/AppIcon.appiconset` with designed artwork, or edit the
  script and run `mise run icon`.
