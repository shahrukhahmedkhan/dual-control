# Releasing Dual Control

A release is a Developer ID-signed, notarised and stapled DMG on GitHub Releases. The maintainer runs every step
below on their own Mac, in a plain Terminal, with their own Developer ID certificate and notarytool keychain
profile. An agent never runs them, and CI never signs. CI keeps building unsigned. No identity, Team ID or
profile is written into the repository. The scripts read them from the environment or the keychain when they run.

## Owner steps, in order

Steps 1 to 3 are done once (step 3 once ever, not once per Mac). Step 4 is every release. Each step needs the one
before it.

1. **Check the Developer ID certificate.** A Developer ID Application certificate must be in your login keychain
   (Xcode > Settings > Accounts > Manage Certificates, or developer.apple.com). Check it:

   ```sh
   security find-identity -v -p codesigning | grep "Developer ID Application"
   ```

   Exactly one line means the scripts find it themselves. More than one: set `DC_SIGN_IDENTITY` to the SHA-1 of the
   one to use. None: stop here, the scripts can't sign.
2. **Make the notarytool profile.** Choose its name, for example `dual-control-notary`:

   ```sh
   xcrun notarytool store-credentials dual-control-notary --apple-id <you> --team-id <team>
   ```

   It asks for an app-specific password and keeps it in the keychain.
3. **Make the Sparkle update key** (once, ever: every release must be signed with the same one). Sparkle's
   `generate_keys` makes an EdDSA key pair, keeps the private key in your login keychain and prints the public key.
   Fetch it at the version `Package.resolved` pins, from the checkout:

   ```sh
   xcrun xcodebuild -resolvePackageDependencies -project App/DualControl.xcodeproj -scheme DualControlApp \
       -clonedSourcePackagesDirPath /tmp/dc-sparkle -disableAutomaticPackageResolution
   /tmp/dc-sparkle/artifacts/sparkle/Sparkle/bin/generate_keys
   ```

   Put the printed public key in `tools/release/sparkle-public-key.txt` (one line, replacing `PLACEHOLDER`), commit
   it and get it merged: `build-release.sh` reads the key from the commit it builds, and stops on the placeholder.
   The key is public. The private key never leaves the keychain: back it up with `generate_keys -x <file>` somewhere
   safe and offline, because without it no installed copy accepts another update.
4. **Run the scripts**, below.

## Each release

From a clean checkout of the commit to release. `<version>` and the public key from step 3 must already be in that
commit (`DualControlCore.version` and `MARKETING_VERSION`).

```sh
export DC_NOTARY_PROFILE=dual-control-notary   # the name chosen in step 2
tools/release/build-release.sh <version> [<commit>]
tools/release/notarize.sh dist/<version>/DualControl.app
tools/release/make-dmg.sh <version>
tools/release/notarize.sh dist/<version>/DualControl-<version>.dmg
tools/release/vm-test.sh dist/<version>/DualControl-<version>.dmg 14   # then 15 and 26; see vm-test.md
tools/release/make-appcast.sh <version>
```

- `build-release.sh` builds Release for arm64 from the commit as committed (`git archive`), with packages from the
  committed `Package.resolved` only, and the Sparkle public key from `sparkle-public-key.txt` at that commit (a
  Developer ID build stops on the placeholder). Sparkle ships universal, so it is thinned to arm64. Then it signs
  inside-out: Sparkle's XPC services, `Autoupdate`, `Updater.app` and the framework, then `dualcontrol-shim`,
  `tmux`, then the app. Each part gets `--options runtime --timestamp`, no entitlements, and never `--deep`. Then it
  checks every Mach-O in the bundle: arm64 only, macOS 14 or newer (Sparkle's: 12, as Sparkle builds them), a recent
  SDK, hardened runtime, no entitlements, Developer ID, a timestamp, and one team, plus the update key. A Mach-O it
  does not know stops it. It signs with `DC_SIGN_IDENTITY` (SHA-1 or name) if set, otherwise the one Developer ID
  Application identity in the keychain. `DC_SIGN_IDENTITY=-` makes an ad-hoc test build that cannot be notarised.
- `notarize.sh` runs twice. First on the app, so the app is stapled and opens offline after it is copied out of the
  DMG. Then on the DMG, which is made from that stapled app. Each run submits and waits, then keeps Apple's log next
  to the file (`*.notary-log.json`, keep it with the release). It stops unless the status is Accepted with no issues,
  warnings included. Then it staples and checks with `stapler validate` and Gatekeeper (`spctl`). The DMG run prints
  the SHA-256.
- `make-dmg.sh` makes `DualControl-<version>.dmg` with the app and an Applications link and signs it. It refuses a
  Developer ID app that is not stapled yet.
- `make-appcast.sh` writes `appcast.xml` for the stapled DMG. It checks that the key in your keychain is the one
  the app trusts, signs the DMG and then the whole feed with `sign_update` (both are checked again), and takes the
  tools from the Sparkle version `Package.resolved` pins.
- Output goes to `dist/<version>/`, which git ignores. Set `DC_RELEASE_DIR` to build somewhere else.

Every script stops at the first failure and changes nothing outside `dist/<version>/`.

## Then

Make the GitHub release `v<version>` and upload the DMG and `appcast.xml` to it. Paste the SHA-256 and the
`codesign -dv` Team ID into the release notes. Keep the two notarisation logs and `build-info.txt` with the
release. Installed copies read the feed from `releases/latest/download/appcast.xml`, so publishing the release (not
a draft or pre-release) is what offers the update. The first notarised release is installed by hand: 1.0.x
has no updater.

## Homebrew cask

After the GitHub release is published, write the cask for your tap (`github.com/<owner>/homebrew-tap`):

```sh
tools/release/make-cask.sh <version>
```

It writes `dist/<version>/dual-control.rb` with the stapled DMG's SHA-256 and the release's download URL. Publish
it as `Casks/dual-control.rb` in the tap through the GitHub API, with no local clone (`gh` signed in as the tap's
owner; `base64` on macOS writes one line):

```sh
version=<version>
file=repos/<owner>/homebrew-tap/contents/Casks/dual-control.rb
old=$(gh api "$file" --jq .sha)   # the current cask's blob; leave out -f sha= below the first time
gh api -X PUT "$file" -f message="dual-control $version" -f sha="$old" \
	-f content="$(base64 -i "dist/$version/dual-control.rb")"
gh api "$file" --jq .content | base64 -D | grep -F "version \"$version\""
```

The last line reads the published cask back and prints its version line. (With a clone instead: copy the file to
`Casks/dual-control.rb`, commit and push.)

Homebrew installs from a tap only once the user has tapped it, so users install in two steps:

```sh
brew tap <owner>/tap
brew install --cask dual-control
```

`brew install --cask <owner>/tap/dual-control` alone, and `brew info` on it, stop with "This command requires the
tap <owner>/tap" until then. To check the cask, tap it and run `brew update`, then `brew style --cask
<owner>/tap/dual-control` and `brew audit --cask --online <owner>/tap/dual-control` (or with `--new`: that one also
says the repository is "not notable enough", a rule for homebrew/cask only, not for your own tap). Sparkle keeps
installed copies up to date (`auto_updates true`), so brew does not update the app itself; publish the new cask with
each release anyway, so new installs get the latest DMG.

The cask only installs and quits the app. The `claude-agent` user, its sudoers rule and the work area are removed
by the app's own Setup ▸ Uninstall…, and its caveats tell users to run that before `brew uninstall`. `zap` removes
the app's support folder, caches and settings in `~/Library`, never anything in `~/Developer` or the logs kept in
Documents.
