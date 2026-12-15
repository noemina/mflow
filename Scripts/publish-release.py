"""Publish a verified snapshot of HEAD without changing the working tree."""

import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def output(*args):
    return run(*args, stdout=subprocess.PIPE, text=True).stdout.strip()


IDENTITY = "Developer ID Application: Paul Gessinger (ZHKJ4NHK6F)"


def sign(source, app):
    contents = app / "Contents"
    if any(contents.rglob("*.xctest")):
        sys.exit("Refusing to distribute an app containing test bundles.")

    def sign_target(target, entitlements=None):
        args = ["codesign", "--force", "--timestamp", "--options", "runtime",
                "--sign", IDENTITY]
        if entitlements:
            args.extend(["--entitlements", source / entitlements])
        run(*args, target)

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


VERSION = r"[0-9]+(?:\.[0-9]+){0,2}"
RELEASE_TAG = re.compile(rf"v{VERSION}\+([0-9]+)")


def release_builds():
    local = output("git", "tag", "--list", "v*+*").splitlines()
    remote = output("git", "ls-remote", "--refs", "--tags", "origin", "v*+*")
    tags = local + [line.split("refs/tags/", 1)[1] for line in remote.splitlines()]
    return [int(match[1]) for tag in tags if (match := RELEASE_TAG.fullmatch(tag))]


def configure_build(source):
    # Only the disposable snapshot gets the release number.
    config = source / "Config/Version.xcconfig"
    settings = config.read_text()
    current = re.search(r"(?m)^CURRENT_PROJECT_VERSION[ \t]*=[ \t]*([0-9]+)[ \t]*$", settings)
    if not current:
        sys.exit("Expected a numeric CURRENT_PROJECT_VERSION in Config/Version.xcconfig.")
    build = max([int(current[1]), *release_builds()]) + 1
    config.write_text(settings[:current.start(1)] + str(build) + settings[current.end(1):])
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


def publish(work):
    if output("git", "status", "--porcelain"):
        sys.exit("Commit or stash pending changes before publishing.")
    commit = output("git", "rev-parse", "HEAD")
    repo = output("gh", "repo", "view", output("git", "remote", "get-url", "origin"),
                  "--json", "nameWithOwner", "--jq", ".nameWithOwner")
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

    # Never move an existing tag. Publish only the exact commit we built.
    if any(number >= build for number in release_builds()):
        sys.exit("Another release took this build number. Run just publish-release again.")
    run("git", "tag", tag, commit)
    run("git", "push", "origin", f"{ref}:{ref}")
    run("gh", "release", "create", tag, asset, "--repo", repo, "--verify-tag",
        "--title", f"MFlow {version} ({build})", "--generate-notes")


if __name__ == "__main__":
    try:
        with tempfile.TemporaryDirectory(prefix="mflow-release-") as directory:
            publish(Path(directory))
    except subprocess.CalledProcessError as error:
        sys.exit(f"Release stopped. {error}")
