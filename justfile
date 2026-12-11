set shell := ["bash", "-euo", "pipefail", "-c"]

install_dir := "/Applications"
cli_dir := env("HOME") / ".local/bin"

alias g := generate
alias o := open

generate:
    xcodegen generate

open: generate
    open MFlow.xcodeproj

build: generate
    xcodebuild -project MFlow.xcodeproj -scheme MFlow -configuration Debug -destination 'platform=macOS' -derivedDataPath DerivedData build | xcbeautify

run: build
    open DerivedData/Build/Products/Debug/MFlow.app

release products_dir="DerivedData/Build/Products/Release": generate
    xcodebuild -project MFlow.xcodeproj -scheme MFlow -configuration Release -destination 'generic/platform=macOS' -derivedDataPath DerivedData CONFIGURATION_BUILD_DIR={{quote(absolute_path(products_dir))}} build | xcbeautify

# Build the signed Release app, quit MFlow if running, and install it.
install: release
    if [[ -n "$(lsappinfo find bundleid=com.paulgessinger.MFlow)" ]]; then osascript -e 'tell application id "com.paulgessinger.MFlow" to quit'; fi
    mkdir -p {{quote(install_dir / "MFlow.app")}}
    /usr/bin/rsync --archive --extended-attributes --checksum --delete-after DerivedData/Build/Products/Release/MFlow.app/ {{quote(install_dir / "MFlow.app")}}/
    @echo Installed {{quote(install_dir / "MFlow.app")}}

# Link the helper from an installed copy of MFlow into your local bin directory.
install-cli:
    #!/usr/bin/env bash
    set -euo pipefail
    helper={{quote(install_dir / "MFlow.app/Contents/Helpers/mflow")}}
    destination={{quote(cli_dir / "mflow")}}
    [[ -x "$helper" ]] || { echo "Run just install first." >&2; exit 1; }
    mkdir -p {{quote(cli_dir)}}
    if [[ -L "$destination" && "$(readlink "$destination")" == "$helper" ]]; then exit 0; fi
    ln -s "$helper" "$destination"

test: generate
    swift test
    xcodebuild -project MFlow.xcodeproj -scheme MFlow -configuration Debug -destination 'platform=macOS' -derivedDataPath DerivedData test | xcbeautify
