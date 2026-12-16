# Distributing MFlow through GitHub Releases

Each release ships a signed and notarized disk image such as `MFlow-v0.1.0+4.dmg`. Finder shows the app beside an Applications shortcut with an arrow and drag-to-install instructions.

## Writing release notes

Add a file such as `changelog.d/automatic-updates.md` with one or more Markdown bullets. Keep each bullet on one line and start it with `- `. Commit it with the change. Preview the release body with `just release-notes` from a checkout with the release tags and authenticated GitHub access.

The publisher compares the selected commit with the most recent stable GitHub Release in its ancestry, ordered by build number. A tag from a failed publish cannot consume a note. Git picks up new and reworded lines and ignores deletions and pure renames. Builds without new bullets get a short maintenance message. Each body includes a comparison link when there is a previous release. Publishing leaves fragments in place. When the marketing version changes, `just set-version` removes unchanged published fragments and keeps unpublished work.

GitHub release bodies are the permanent changelog. What’s New reads them directly, including later edits. The signed feed includes an HTML snapshot of the release bodies with the newest first. Sparkle hides the installed build and older entries. Corrections on GitHub appear in the next signed feed.

## Update signing

Use 1Password desktop integration with biometric authorization enabled for the CLI. The Password item `Private/MFlow Sparkle` holds a base64-encoded 32-byte Ed25519 seed in its password field. Its public key matches `SUPublicEDKey` in `Mac/Info.plist`. Preserve this item across machines and releases. Generating an unrelated key breaks updates for installed clients.

Each signing run gives `op read` a fresh controlling terminal for [1Password authorization](https://www.1password.dev/cli/app-integration-security). The publisher excludes inherited session tokens and service credentials for this read. It derives and checks the public key, then passes the seed to Sparkle through standard input. Approve the signing prompt after notarization. Previewing, building and testing do not need this secret.

## Local release

Run `just publish-release` from a clean checkout on a Mac. To change the marketing version, run `just set-version 0.2.0` with your chosen version and commit `Config/Version.xcconfig` with the deleted fragments. The recipe picks one more than the highest build in local and origin tags of the form `v0.1.0+4`, using the configured local build number as a floor. The sequence continues across marketing versions. Run one publisher at a time.

The recipe sets the build number only in a temporary snapshot of HEAD, tests and builds it, and verifies both versions in the app and Share extension. A failed notarization leaves the number available for retry. The recipe signs the frameworks, helper, Share extension and app with Developer ID. It renders the Finder background at standard and Retina resolutions, builds the compressed image with `dmgbuild`, signs the image and submits it to Apple. After acceptance it staples the ticket to the DMG and verifies the signature, ticket and Gatekeeper assessment. It mounts the image read-only to check the Applications shortcut, the embedded signatures and Gatekeeper acceptance of the app.

Sparkle signs the final stapled DMG and the appcast, then verifies both signatures. The recipe tags the built commit, pushes the tag to origin and creates a GitHub Release with the Markdown notes, DMG and `appcast.xml`. The latest release must include both assets because MFlow checks `https://github.com/paulgessinger/mflow/releases/latest/download/appcast.xml`. Pushing the tag also publishes any local commits it references. If GitHub publishing fails, the verified DMG, feed and Markdown remain in `DerivedData/Releases`. Check the local and remote tag before retrying publication. The recipe never replaces an existing tag.

Use the usual MFlow build tools plus Python 3, `uv` (for `uvx`), authenticated GitHub CLI and Git access to origin, a Developer ID Application identity for team `ZHKJ4NHK6F`, and the `asc` and `op` CLIs. The 1Password item `Private/App Store Connect` must provide `key-id`, `issuer-id` and `private-key`. The PEM may use real line breaks or literal `\n`. The recipe passes these credentials only to `asc` and disables its Keychain fallback.

## Testing

Run `just test-release` for Git history and feed tests. After `just release` this also exercises Sparkle signature verification with a disposable key. For an end-to-end test, use a separate test feed and two notarized builds. Install the older app in Applications, check for updates, confirm the notes omit its own build, install and verify the relaunched version, CLI and Share extension.

## Planned GitHub Actions workflow

Keep Sparkle signing and publication on the maintainer’s Mac for interactive 1Password approval. Build and sign the app and DMG on macOS using a temporary keychain. An Ubuntu runner can submit the signed image with `asc notarization submit --file MFlow.dmg --wait` and retrieve the log on rejection. After acceptance, return the exact image to macOS for stapling and verification. Create the tag and publish only after the same checks as the local recipe pass.

## Tool references

- [Apple’s notarization and stapling workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)
- [App Store Connect CLI](https://github.com/rudrankriyam/App-Store-Connect-CLI)
- [dmgbuild](https://github.com/dmgbuild/dmgbuild)
