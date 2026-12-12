# Distributing MFlow through GitHub Releases

MFlow will ship as a Developer ID–signed, notarized macOS app in a ZIP attached to a GitHub Release. This document describes the planned workflow and its local fallback.

## Tag-triggered release

A version tag such as `v0.1.0` identifies the source commit to release. Check that the tag matches `MARKETING_VERSION` in `Config/Version.xcconfig`. Use two GitHub Actions jobs to limit billed macOS time to the build, tests, and signing.

1. **Build on macOS.** Generate the Xcode project and run the Swift package and Mac app tests. Build the Release app with hardened runtime and secure timestamps. Sign the embedded `mflow` helper and `MFlowShare.appex` before signing the containing app. Use a Developer ID Application identity and preserve each target’s entitlements, including the shared App Group. Verify the signatures, package `MFlow.app` with `ditto`, and upload the signed ZIP as a workflow artifact. The macOS job ends here.
2. **Notarize and publish on Ubuntu.** Download the signed ZIP and run `asc notarization submit --file MFlow.zip --wait`. The Ubuntu runner handles the entire wait. On acceptance, extract the submitted app, run `rcodesign staple MFlow.app`, and create the release ZIP with the app’s executable modes and symlinks preserved. Attach the stapled ZIP to the GitHub Release for the same tag. On rejection, retain the submission ID and retrieve the notary log. Publish only after acceptance and successful packaging.

Use a temporary keychain for the macOS job’s Developer ID certificate and private key. Supply the Ubuntu job with an App Store Connect API key for notarization and a GitHub token with release write access. For the first release, download the published asset on a Mac and run `xcrun stapler validate MFlow.app` and `syspolicy_check distribution MFlow.app` on the extracted app. This checks the Linux packaging step without adding a recurring macOS job.

## Local fallback

Provide a single justfile entry point, proposed as `just publish-release v0.1.0`, for use when Actions is unavailable. The existing `just release` recipe builds the Release app and is also used by `just install`.

The fallback should build from the specified tag, run the same tests, sign and verify the app and its embedded components, submit the ZIP to Apple, and wait locally. After acceptance, staple the app, create the final ZIP, extract it for ticket and Gatekeeper checks, and publish it to the GitHub Release for that tag using the authenticated `gh` CLI. All processing runs on the developer’s Mac, with network access to Apple and GitHub. Use the local signing identity and notarization credentials. Share the build, signing, and release conventions with CI so either path produces the same kind of downloadable artifact.

## Tool references

- [Apple’s notarization and stapling workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)
- [App Store Connect CLI](https://github.com/rudrankriyam/App-Store-Connect-CLI)
- [Cross-platform stapling with rcodesign](https://github.com/indygreg/apple-platform-rs/tree/main/apple-codesign)
