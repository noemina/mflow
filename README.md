# MFlow

MFlow is a native SwiftUI client for CERN Mattermost on macOS 14 or later. It connects directly to CERN and keeps the Mattermost session, conversation history, and drafts in memory. Sign in again after quitting.

## Run

Build and open the macOS app from the project directory.

```sh
just run
```

Development uses Xcode, XcodeGen, just, and xcbeautify. The project was built with Xcode 27.2. `just open` generates the project and opens it in Xcode. Build and launch the signed Release app with the following commands.

```sh
just release
open DerivedData/Build/Products/Release/MFlow.app
```

Run `just install` to build the signed release, quit MFlow if it is running, and install it in `/Applications/MFlow.app`. Quitting ends the current sign-in session and clears drafts. For a per-user installation, run `just install_dir="$HOME/Applications" install`.

Choose **Sign in with CERN** and complete CERN SSO in your browser. Search the sidebar for an existing channel, direct message, or group DM. Press **Return** to send text. The open conversation checks for new posts every four seconds. **Load older messages** pages back through history, and **⌘R** refreshes both the sidebar and the conversation. **Sign out** clears the local session and requests revocation on Mattermost.

## Project and signing

`Package.swift` defines the Swift 6 `MFlowCore` library for authentication and the Mattermost API. The XcodeGen spec in `project.yml` defines the SwiftUI application in `Mac/` and its hosted tests in `MacTests/`. Edit the spec and run `just generate` to regenerate `MFlow.xcodeproj`.

`Config/Version.xcconfig` supplies the version, build number, and bundle ID `com.paulgessinger.MFlow`. Xcode signs local builds automatically with an Apple Development identity for team `ZHKJ4NHK6F`. The app uses the macOS App Sandbox and grants outgoing network access for CERN. The previous `./Scripts/build-app.sh` entry point also builds the signed release, at `.build/MFlow.app`.

## How sign-in works

CERN’s public client configuration identifies its **Log in with CERN Single Sign-On** button as the Mattermost GitLab provider. On December 11, 2026, its server reported version 11.7.16. The desktop login endpoint returned an HTTP 302 to `mm-auth.web.cern.ch` with a return address on CERN Mattermost. [CERN client configuration](https://mattermost.web.cern.ch/api/v4/config/client?format=old)

1. MFlow opens `/oauth/gitlab/login` in a macOS web authentication session with a fresh random desktop token.
2. After sign-in, Mattermost hands a short-lived server token and the original desktop token back to the browser session. MFlow verifies the scheme, CERN host, path, and original token.
3. MFlow exchanges the server token at `/api/v4/users/login/desktop_token`. The returned Mattermost session authorizes subsequent API requests to CERN. The app needs no separately registered OAuth client or embedded client secret.

The implementation follows the server and web client shipped with the corresponding Mattermost release. [SSO handler](https://github.com/mattermost/mattermost/blob/v11.7.16/server/channels/web/oauth.go) · [Desktop callback](https://github.com/mattermost/mattermost/blob/v11.7.16/webapp/channels/src/components/desktop_auth_token.tsx) · [Session exchange](https://github.com/mattermost/mattermost/blob/v11.7.16/server/channels/api4/user.go#L2152-L2189) · [Apple web authentication sessions](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/)

## Verification

Run `just test` for both suites. `swift test` covers the core sign-in callbacks, session exchange, API requests, and pagination. Xcode then runs the app-hosted tests for sending and receiving text, retries, history refresh, and session expiry. The live check reached CERN’s authentication redirect. Completing SSO and confirming message delivery on CERN requires a signed-in account. A round-trip check is to send a message in an existing self-DM, open it in CERN’s web client, and reply there while the same conversation is open in MFlow.

## Existing clients

**MattCha** is the closest existing match. It is a native Mac client that connects directly to Mattermost, supports channels and DMs, and lists GitLab SSO and OpenID Connect. It requires macOS 26 or later. CERN-specific compatibility remains unverified. [App Store listing and version history](https://apps.apple.com/au/app/mattcha-for-mattermost/id6782971560)

The official **Mattermost Desktop** uses Electron and supports browser SSO. **Matterhorn** offers a terminal interface with documented session-token authentication for external identity providers. [Mattermost Desktop architecture](https://developers.mattermost.com/contribute/more-info/desktop/) · [Mattermost Desktop sign-in](https://docs.mattermost.com/install/desktop) · [Matterhorn authentication](https://github.com/matterhorn-chat/matterhorn/blob/master/docs/UserGuide.md#authentication)
