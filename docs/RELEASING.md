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
copies them into `SUFeedURL` and `SUPublicEDKey`, so each lives in one place.

Debug builds (`make build`, `make run`, `make test-app`) are ad-hoc signed and need none of
the credentials below. Only `make release` needs them.

## One-time setup (per Mac)

1. **Developer ID certificate** in the login keychain:
   `security find-identity -v -p codesigning | grep "Developer ID Application"`
2. **Notarization profile** `orkestrator-notary`:
   `xcrun notarytool history --keychain-profile orkestrator-notary | head -3` should print
   "Successfully received submission history". If not, create it (it prompts for an
   app-specific password from account.apple.com):
   `xcrun notarytool store-credentials orkestrator-notary --apple-id <apple-id> --team-id QWD87G9T3P`
3. **Sparkle EdDSA key** in the login keychain. Sparkle's tools are downloaded with the
   package, so run `make build` once, then:

   ```sh
   build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys -p
   ```

   It prints the public key; it must equal `SPARKLE_PUBLIC_ED_KEY` in `project.yml`
   (`make release` checks this). If there is no key yet, run `generate_keys` without `-p`
   to create one and put the printed public key in `project.yml`. Never commit the private
   key. To move it to another Mac, `generate_keys -x private-key-file` exports it and
   `generate_keys -f private-key-file` imports it; delete the file afterwards.

   **Do not lose the private key.** Installed copies only accept updates signed with it.
   Keep an exported copy in a password manager.
4. **GitHub CLI** signed in for publishing: `gh auth status`.

## Releasing a version

1. **Bump the version** on `main` (or a release branch that you merge first):

   ```sh
   make bump VERSION=0.2.0        # sets MARKETING_VERSION, increments CURRENT_PROJECT_VERSION
   git commit -am "chore: release 0.2.0"
   git push
   ```

   `CURRENT_PROJECT_VERSION` (`CFBundleVersion`) is what Sparkle compares, so it must
   increase with every release, even if `MARKETING_VERSION` does not change. Pass
   `BUILD=n` to set it explicitly.

2. **Optional release notes.**
   - `docs/release-notes/<version>.html` is embedded in the appcast and shown in Sparkle's
     update window.
   - `docs/release-notes/<version>.md` becomes the GitHub release notes (otherwise GitHub
     generates them from the commits).

3. **Build the release:**

   ```sh
   make release
   ```

   `scripts/release.sh` then:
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
     key. It starts from the currently published appcast, so earlier releases stay listed,
     and points the new item at
     `https://github.com/arkaydeus/vidclipx/releases/download/v<version>/VidClipX-<version>.zip`;
   - runs `spctl -a -vv` and `xcrun stapler validate` on the app, the dmg and the app inside
     the mounted dmg.

   Outputs are in `build/release/`: the dmg, the zip, `appcast.xml`, and
   `notarization.txt` with the notarization submission IDs. Nothing is uploaded.

   If notarization fails, the script prints the notary log. To read it again:
   `xcrun notarytool log <submission-id> --keychain-profile orkestrator-notary`.

4. **Smoke test** the dmg: open it, drag VidClipX to Applications, launch it. For a new Mac
   or a first release, also check on a second Mac that Gatekeeper opens it without warnings.

5. **Publish** (you run this; the build never does):

   ```sh
   make publish
   ```

   `scripts/publish.sh` checks that the three files exist and match the version in
   `project.yml`, the dmg is stapled, the working tree is clean and `HEAD` is pushed, and
   that release `v<version>` does not exist yet. After a confirmation prompt (`YES=1` skips
   it), it runs:

   ```sh
   gh release create v<version> --repo arkaydeus/vidclipx --target <HEAD> \
     --title "VidClipX <version>" --generate-notes \
     build/release/VidClipX-<version>.dmg build/release/VidClipX-<version>.zip build/release/appcast.xml
   ```

   This creates the tag on GitHub. The release must be a normal release (not a draft or a
   prerelease): the feed URL uses `releases/latest/download/appcast.xml`, which always
   serves the newest release's `appcast.xml`.

6. **Check the feed:**
   `curl -fsSL https://github.com/arkaydeus/vidclipx/releases/latest/download/appcast.xml`
   should list the new version. Then use **VidClipX ▸ Check for Updates…** in an older
   installed copy.

## In the app

- **VidClipX ▸ Check for Updates…** starts a manual check (`App/Updater/`).
- **Settings ▸ Updates** has the "Automatically check for updates" preference. Sparkle also
  asks once, on the second launch, whether to check automatically.
- Until the first release is published, the feed URL returns 404 and a manual check reports
  an error. That is expected.
- Debug builds include Sparkle but are ad-hoc signed, so they can't install updates.

## Changing things

- **Sparkle version:** change `exactVersion` in `project.yml`, run `make build`, and check
  the [release notes](https://github.com/sparkle-project/Sparkle/releases).
- **Feed URL** (for example a custom domain): change `SPARKLE_FEED_URL`. Copies already
  installed keep using the old URL, so keep serving an appcast there.
- **Signing key:** rotating the EdDSA key needs a release signed with both keys; follow
  Sparkle's key rotation documentation before changing `SPARKLE_PUBLIC_ED_KEY`.
- **App icon:** the icon is a placeholder drawn by `scripts/make-icon.swift`. Replace
  `App/Resources/Assets.xcassets/AppIcon.appiconset` with designed artwork, or edit the
  script and run `make icon`.
