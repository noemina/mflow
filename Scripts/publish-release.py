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


def sign(source, app):
    contents = app / "Contents"
    if any(contents.rglob("*.xctest")):
        sys.exit("Refusing to distribute an app containing test bundles.")

    def sign_target(target, entitlements=None):
        args = ["codesign", "--force", "--timestamp", "--options", "runtime",
                "--sign", "Developer ID Application: Paul Gessinger (ZHKJ4NHK6F)"]
        if entitlements:
            args.extend(["--entitlements", source / entitlements])
        run(*args, target)

    for framework in contents.rglob("*.framework"):
        sign_target(framework)
    sign_target(contents / "Helpers/mflow", "CLI/CLI.entitlements")
    sign_target(contents / "PlugIns/MFlowShare.appex", "Share/Share.entitlements")
    sign_target(app, "Mac/MFlow.entitlements")
    run("codesign", "--verify", "--deep", "--strict", app)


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
    run("just", "test", cwd=source)
    run("just", "release", cwd=source)
    app = source / "DerivedData/Build/Products/Release/MFlow.app"
    version = plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", version):
        sys.exit(f"Unexpected marketing version {version!r}")
    tag = f"v{version}"
    ref = f"refs/tags/{tag}"
    if output("git", "tag", "--list", tag) or output("git", "ls-remote", "--refs", "origin", ref):
        sys.exit(f"{tag} already exists. Bump MARKETING_VERSION before releasing.")
    print(f"Preparing {tag} from {commit}", flush=True)
    sign(source, app)
    submission = work / "MFlow.zip"
    run("ditto", "-c", "-k", "--keepParent", app, submission)
    notarize(submission)
    run("xcrun", "stapler", "staple", app)
    asset = work / f"MFlow-{tag}.zip"
    run("ditto", "-c", "-k", "--keepParent", app, asset)
    extracted = work / "verified"
    run("ditto", "-x", "-k", asset, extracted)
    verified = extracted / "MFlow.app"
    run("codesign", "--verify", "--deep", "--strict", verified)
    run("xcrun", "stapler", "validate", verified)
    run("syspolicy_check", "distribution", verified)

    # Preserve the verified asset if the tag push or release upload fails.
    destination = Path("DerivedData/Releases") / asset.name
    destination.parent.mkdir(parents=True, exist_ok=True)
    run("ditto", asset, destination)
    print(f"Verified release saved to {destination}", flush=True)

    # Never move an existing tag. Publish only the exact commit we built.
    run("git", "tag", tag, commit)
    run("git", "push", "origin", f"{ref}:{ref}")
    run("gh", "release", "create", tag, asset, "--repo", repo, "--verify-tag",
        "--title", f"MFlow {tag}", "--generate-notes")


if __name__ == "__main__":
    try:
        with tempfile.TemporaryDirectory(prefix="mflow-release-") as directory:
            publish(Path(directory))
    except subprocess.CalledProcessError as error:
        sys.exit(f"Release stopped. {error}")
