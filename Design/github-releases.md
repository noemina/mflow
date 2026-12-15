# Distributing MFlow through GitHub Releases

MFlow will ship as a Developer ID–signed, notarized macOS app in a ZIP attached to a GitHub Release. The local recipe is available now. The GitHub Actions workflow below is planned.

## Tag-triggered release

A tag such as `v0.1.0+4` identifies the source commit and build. Check the version against `MARKETING_VERSION` and use the suffix as `CURRENT_PROJECT_VERSION`. Use two GitHub Actions jobs to limit billed macOS time to the build, tests, and signing.

1. **Build on macOS.** Generate the Xcode project and run the Swift package and Mac app tests. Build the Release app with hardened runtime and secure timestamps. Sign the embedded `mflow` helper and `MFlowShare.appex` before signing the containing app. Use a Developer ID Application identity and preserve each target’s entitlements, including the shared App Group. Verify the signatures, package `MFlow.app` with `ditto`, and upload the signed ZIP as a workflow artifact. The macOS job ends here.
2. **Notarize and publish on Ubuntu.** Download the signed ZIP and run `asc notarization submit --file MFlow.zip --wait`. The Ubuntu runner handles the entire wait. On acceptance, extract the submitted app, run `rcodesign staple MFlow.app`, and create the release ZIP with the app’s executable modes and symlinks preserved. Attach the stapled ZIP to the GitHub Release for the same tag. On rejection, retain the submission ID and retrieve the notary log. Publish only after acceptance and successful packaging.

Use a temporary keychain for the macOS job’s Developer ID certificate and private key. Supply the Ubuntu job with an App Store Connect API key for notarization and a GitHub token with release write access. For the first release, download the published asset on a Mac and run `xcrun stapler validate MFlow.app` and `syspolicy_check distribution MFlow.app` on the extracted app. This checks the Linux packaging step without adding a recurring macOS job.

## Local release

Run `just publish-release` from a clean checkout on a Mac. To change the marketing version, run `just set-version 0.2.0` with your chosen version and commit `Config/Version.xcconfig`. The recipe picks one more than the highest build in local and origin tags of the form `v0.1.0+4`, using the configured local build number as a floor. The sequence continues across marketing versions. Run one publisher at a time.

The recipe sets the build number only in a temporary snapshot of HEAD, tests and builds it, and verifies both versions in the app and Share extension. A failed notarization leaves the number available for retry. The recipe signs the embedded components and app, submits the ZIP to Apple and waits for acceptance. It staples the ticket, packages the app again and checks the extracted signature, ticket and Gatekeeper assessment.

Only after those checks pass does the recipe tag the built commit, push the tag to origin and create a GitHub Release with generated notes. Pushing the tag also publishes any local commits it references. If GitHub publishing fails, the verified ZIP remains in `DerivedData/Releases`. Check the local and remote tag before retrying publication. The recipe never replaces an existing tag.

Use the usual MFlow build tools plus Python 3, authenticated GitHub CLI and Git access to origin, a Developer ID Application identity for team `ZHKJ4NHK6F`, and the `asc` and `op` CLIs. The 1Password item `Private/App Store Connect` must provide `key-id`, `issuer-id` and `private-key`. The PEM may use real line breaks or literal `\n`. The recipe passes these credentials only to `asc` and disables its Keychain fallback.

## Tool references

- [Apple’s notarization and stapling workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)
- [App Store Connect CLI](https://github.com/rudrankriyam/App-Store-Connect-CLI)
- [Cross-platform stapling with rcodesign](https://github.com/indygreg/apple-platform-rs/tree/main/apple-codesign)
