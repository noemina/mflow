# Distributing MFlow through GitHub Releases

Each release ships a signed and notarized disk image such as `MFlow-v0.1.0+4.dmg`. Finder shows the app beside an Applications shortcut with an arrow and drag-to-install instructions.

## Local release

Run `just publish-release` from a clean checkout on a Mac. To change the marketing version, run `just set-version 0.2.0` with your chosen version and commit `Config/Version.xcconfig`. The recipe picks one more than the highest build in local and origin tags of the form `v0.1.0+4`, using the configured local build number as a floor. The sequence continues across marketing versions. Run one publisher at a time.

The recipe sets the build number only in a temporary snapshot of HEAD, tests and builds it, and verifies both versions in the app and Share extension. A failed notarization leaves the number available for retry. The recipe signs the frameworks, helper, Share extension and app with Developer ID. It renders the Finder background at standard and Retina resolutions, builds the compressed image with `dmgbuild`, signs the image and submits it to Apple. After acceptance it staples the ticket to the DMG and verifies the signature, ticket and Gatekeeper assessment. It mounts the image read-only to check the Applications shortcut, the embedded signatures and Gatekeeper acceptance of the app.

Only after those checks pass does the recipe tag the built commit, push the tag to origin and create a GitHub Release with generated notes. Pushing the tag also publishes any local commits it references. If GitHub publishing fails, the verified DMG remains in `DerivedData/Releases`. Check the local and remote tag before retrying publication. The recipe never replaces an existing tag.

Use the usual MFlow build tools plus Python 3, `uv` (for `uvx`), authenticated GitHub CLI and Git access to origin, a Developer ID Application identity for team `ZHKJ4NHK6F`, and the `asc` and `op` CLIs. The 1Password item `Private/App Store Connect` must provide `key-id`, `issuer-id` and `private-key`. The PEM may use real line breaks or literal `\n`. The recipe passes these credentials only to `asc` and disables its Keychain fallback.

## Planned GitHub Actions workflow

Build and sign the app and DMG on macOS using a temporary keychain. An Ubuntu runner can submit the signed image with `asc notarization submit --file MFlow.dmg --wait` and retrieve the log on rejection. After acceptance, return the exact image to macOS for stapling and verification. Create the tag and publish only after the same checks as the local recipe pass.

## Tool references

- [Apple’s notarization and stapling workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)
- [App Store Connect CLI](https://github.com/rudrankriyam/App-Store-Connect-CLI)
- [dmgbuild](https://github.com/dmgbuild/dmgbuild)
