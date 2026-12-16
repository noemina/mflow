"""Publish a verified snapshot of HEAD without changing the working tree."""

import base64
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import termios

import changelog
from changelog import RELEASE_TAG, VERSION, output


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


IDENTITY = "Developer ID Application: Paul Gessinger (ZHKJ4NHK6F)"


def sign(source, app):
    contents = app / "Contents"
    if any(contents.rglob("*.xctest")):
        sys.exit("Refusing to distribute an app containing test bundles.")

    def sign_target(target, entitlements=None, preserve=False):
        args = ["codesign", "--force", "--timestamp", "--options", "runtime",
                "--sign", IDENTITY]
        if preserve:
            args.append("--preserve-metadata=entitlements")
        if entitlements:
            args.extend(["--entitlements", source / entitlements])
        run(*args, target)

    sparkle = contents / "Frameworks/Sparkle.framework/Versions/Current"
    sign_target(sparkle / "XPCServices/Installer.xpc")
    sign_target(sparkle / "XPCServices/Downloader.xpc", preserve=True)
    sign_target(sparkle / "Autoupdate")
    sign_target(sparkle / "Updater.app")
    for framework in contents.rglob("*.framework"):
        sign_target(framework)
    sign_target(contents / "Helpers/mflow", "CLI/CLI.entitlements")
    sign_target(contents / "PlugIns/MFlowShare.appex", "Share/Share.entitlements")
    sign_target(app, "Mac/MFlow.entitlements")
    run("codesign", "--verify", "--deep", "--strict", app)


def build_dmg(source, app, image):
    packaging = source / "Packaging"
    run("swift", packaging / "DiskImageBackground.swift", image.parent)
    run("uvx", "dmgbuild==1.6.7", "-s", packaging / "dmg.py",
        "-D", f"app={app}", "-D", f"background={image.parent / 'Install.png'}",
        "MFlow", image)
    run("codesign", "--timestamp", "--sign", IDENTITY, image)
    run("codesign", "--verify", "--strict", image)


def verify_dmg(image):
    run("xcrun", "stapler", "validate", image)
    run("codesign", "--verify", "--strict", image)
    run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", image)
    mount = image.parent / "mounted"
    mount.mkdir(exist_ok=True)
    run("hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, image)
    try:
        if os.readlink(mount / "Applications") != "/Applications":
            sys.exit("The disk image has an invalid Applications shortcut.")
        app = mount / "MFlow.app"
        run("codesign", "--verify", "--deep", "--strict", app)
        run("spctl", "--assess", "--type", "execute", app)
    finally:
        run("hdiutil", "detach", mount)


def notarize(archive):
    # Keep the key in memory and restrict it to asc subprocesses.
    item = json.loads(output("op", "item", "get", "App Store Connect",
                             "--vault", "Private", "--format=json"))
    fields = {f["label"].lower().replace("_", "-").replace(" ", "-"): f.get("value")
              for f in item["fields"] if f.get("label")}
    env = {k: v for k, v in os.environ.items() if not k.startswith("ASC_")}
    env.update(ASC_CONFIG_PATH=str(archive.parent / "asc.json"),
               ASC_BYPASS_KEYCHAIN="true", ASC_STRICT_AUTH="true",
               ASC_KEY_ID=fields["key-id"].strip(),
               ASC_ISSUER_ID=fields["issuer-id"].strip(),
               ASC_PRIVATE_KEY=fields["private-key"].replace("\\n", "\n").strip() + "\n")
    asc = ["asc", "--no-telemetry", "notarization"]
    result = subprocess.run([*asc, "submit", "--file", archive, "--wait", "--output", "json"],
                            env=env, stdout=subprocess.PIPE)
    if not result.stdout:
        result.check_returncode()
        sys.exit("No notarization response from Apple.")
    data = json.loads(result.stdout)["data"]
    status = data["attributes"]["status"]
    print(f"Notarization {data['id']} — {status}", flush=True)
    if status in ("Invalid", "Rejected"):
        run(*asc, "log", "--id", data["id"], "--fetch", env=env)
    result.check_returncode()
    if status != "Accepted":
        sys.exit("Notarization was not accepted.")


def release_builds():
    local = output("git", "tag", "--list", "v*+*").splitlines()
    remote = output("git", "ls-remote", "--refs", "--tags", "origin", "v*+*")
    tags = local + [line.split("refs/tags/", 1)[1] for line in remote.splitlines()]
    return [int(match[1]) for tag in tags if (match := RELEASE_TAG.fullmatch(tag))]


def next_build(settings):
    current = re.search(r"(?m)^CURRENT_PROJECT_VERSION[ \t]*=[ \t]*([0-9]+)[ \t]*$", settings)
    if not current:
        sys.exit("Expected a numeric CURRENT_PROJECT_VERSION in Config/Version.xcconfig.")
    build = max([int(current[1]), *release_builds()]) + 1
    return build, settings[:current.start(1)] + str(build) + settings[current.end(1):]


def configure_build(source):
    # Only the disposable snapshot gets the release number.
    config = source / "Config/Version.xcconfig"
    build, settings = next_build(config.read_text())
    config.write_text(settings)
    return build


def marketing_version(app, build):
    version = None
    for bundle in (app, app / "Contents/PlugIns/MFlowShare.appex"):
        info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
        marketing = info["CFBundleShortVersionString"]
        if not re.fullmatch(VERSION, marketing) or (version and version != marketing):
            sys.exit(f"Unexpected marketing version {marketing!r} in {bundle.name}")
        if info["CFBundleVersion"] != str(build):
            sys.exit(f"Expected build {build} in {bundle.name}")
        version = marketing
    return version


def release_notes(commit, tag):
    history = changelog.published()
    base = changelog.baseline(history, commit)
    body = changelog.body(base, tag, changelog.notes(base, commit))
    return body, [(tag, body), *history]


def preview():
    build, settings = next_build(output("git", "show", "HEAD:Config/Version.xcconfig"))
    if output("git", "status", "--porcelain", "--", "changelog.d", "Config/Version.xcconfig"):
        print("Previewing HEAD. Uncommitted changelog and version changes are excluded.", file=sys.stderr)
    version = re.search(rf"(?m)^MARKETING_VERSION\s*=\s*({VERSION})", settings)[1]
    print(release_notes("HEAD", f"v{version}+{build}")[0])


def sparkle_key(public_key):
    # 1Password authorizes a terminal session. Give this read a fresh controlling
    # terminal, keeping the secret on a separate pipe away from the terminal.
    env = {k: v for k, v in os.environ.items() if not k.startswith("OP_") or k == "OP_ACCOUNT"}
    env["OP_BIOMETRIC_UNLOCK_ENABLED"] = "true"
    master, slave = os.openpty()
    try:
        secret = output("op", "read", "--cache=false", "op://Private/MFlow Sparkle/password",
                        env=env, stdin=slave, start_new_session=True,
                        preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
    finally:
        os.close(slave)
        os.close(master)
    seed = base64.b64decode(secret, validate=True)
    if len(seed) != 32:
        sys.exit("Invalid MFlow Sparkle seed in 1Password.")
    # Derive the public key independently before signing anything.
    derived = run("swift", "-e", """
        import Foundation
        import CryptoKit
        let seed = FileHandle.standardInput.readDataToEndOfFile()
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        print(key.publicKey.rawRepresentation.base64EncodedString())
    """, input=seed, stdout=subprocess.PIPE).stdout.decode().strip()
    if derived != public_key:
        sys.exit("The Sparkle key in 1Password does not match the public key in MFlow.")
    return secret + "\n"


def sign_update(tools, info, asset, tag, history):
    secret = sparkle_key(info["SUPublicEDKey"])
    signer = [tools / "sign_update", "--ed-key-file", "-"]

    def invoke(*args):
        return output(*signer, *args, input=secret)

    signature = invoke("-p", asset)
    invoke("--verify", asset, signature)
    feed = asset.parent / "appcast.xml"
    feed.write_bytes(changelog.appcast(tag, asset, signature, history, info["LSMinimumSystemVersion"]))
    invoke(feed)
    invoke("--verify", feed)
    return feed


def publish(work):
    if output("git", "status", "--porcelain"):
        sys.exit("Commit or stash pending changes before publishing.")
    commit = output("git", "rev-parse", "HEAD")
    repo = output("gh", "repo", "view", output("git", "remote", "get-url", "origin"),
                  "--json", "nameWithOwner", "--jq", ".nameWithOwner")
    if repo.lower() != changelog.REPO:
        sys.exit("The release repo must match MFlow’s update feed.")
    source = work / "source"
    source.mkdir()
    snapshot = work / "source.tar"
    run("git", "archive", "--output", snapshot, commit)
    run("tar", "-xf", snapshot, "-C", source)
    build = configure_build(source)
    run("just", "test", cwd=source)
    run("just", "release", cwd=source)
    app = source / "DerivedData/Build/Products/Release/MFlow.app"
    version = marketing_version(app, build)
    tag = f"v{version}+{build}"
    ref = f"refs/tags/{tag}"
    print(f"Preparing {tag} from {commit}", flush=True)
    body, history = release_notes(commit, tag)
    notes = work / "notes.md"
    notes.write_text(body + "\n")
    print(body, flush=True)
    sign(source, app)
    asset = work / f"MFlow-{tag}.dmg"
    build_dmg(source, app, asset)
    notarize(asset)
    run("xcrun", "stapler", "staple", asset)
    verify_dmg(asset)

    # Preserve the verified asset if the tag push or release upload fails.
    destination = Path("DerivedData/Releases") / asset.name
    destination.parent.mkdir(parents=True, exist_ok=True)
    run("ditto", asset, destination)
    print(f"Verified release saved to {destination}", flush=True)

    tools = source / "DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    feed = sign_update(tools, info, asset, tag, history)
    for path in (feed, notes):
        run("ditto", path, destination.parent / f"{tag}-{path.name}")

    # Never move an existing tag. Publish only the exact commit we built.
    if any(number >= build for number in release_builds()):
        sys.exit("Another release took this build number. Run just publish-release again.")
    run("git", "tag", tag, commit)
    run("git", "push", "origin", f"{ref}:{ref}")
    run("gh", "release", "create", tag, asset, feed, "--repo", repo, "--verify-tag",
        "--title", f"MFlow {version} ({build})", "--notes-file", notes, "--latest")


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["--preview"]:
            preview()
            sys.exit(0)
        if sys.argv[1:]:
            sys.exit("Expected --preview or no arguments.")
        with tempfile.TemporaryDirectory(prefix="mflow-release-") as directory:
            publish(Path(directory))
    except subprocess.CalledProcessError as error:
        sys.exit(f"Release stopped. {error}")
