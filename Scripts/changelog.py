"""Generate release bodies from committed fragments and Sparkle notes from GitHub releases."""

import json
from pathlib import Path
import re
import subprocess
from urllib.parse import quote
import xml.etree.ElementTree as ET

VERSION = r"[0-9]+(?:\.[0-9]+){0,2}"
RELEASE_TAG = re.compile(rf"v{VERSION}\+([0-9]+)")
REPO = "paulgessinger/mflow"
ROOT = f"https://github.com/{REPO}"
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)


def output(*args, **kwargs):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, text=True, **kwargs).stdout.strip()


def published():
    pages = json.loads(output("gh", "api", "--paginate", "--slurp",
                              f"repos/{REPO}/releases?per_page=100"))
    releases = [(r["tag_name"], r["body"] or "") for page in pages for r in page
                if not r["draft"] and not r["prerelease"] and RELEASE_TAG.fullmatch(r["tag_name"])]
    return sorted(releases, key=lambda pair: int(pair[0].split("+")[1]), reverse=True)


def baseline(history, commit):
    for tag, _ in history:
        result = subprocess.run(["git", "merge-base", "--is-ancestor", tag, commit])
        if result.returncode == 0:
            return tag
        if result.returncode != 1:
            raise SystemExit(f"Cannot resolve {tag}. Fetch release tags before continuing.")
    return None


def notes(base, commit):
    if not base:
        base = output("git", "hash-object", "-t", "tree", "--stdin", input="")
    diff = output("git", "diff", "--no-color", "--no-ext-diff", "--unified=0",
                  "--find-renames", base, commit, "--", "changelog.d/*.md")
    bullets = []
    for line in diff.splitlines():
        if line.startswith("+++") or not line.startswith("+") or not line[1:].strip():
            continue
        if not line.startswith("+- ") or not line[3:].strip():
            raise SystemExit(f"Expected one '- ' bullet per line in changelog.d: {line[1:]}")
        bullets.append(line[1:].rstrip())
    return "\n".join(bullets)


def body(base, tag, bullets):
    text = bullets or "No user-facing changes in this build."
    if base:
        text += f"\n\n**Full Changelog:** [{base}…{tag}]({ROOT}/compare/{base}...{tag})"
    return text


def clear_published():
    files = list(Path("changelog.d").glob("*.md"))
    if not files:
        return
    base = baseline(published(), "HEAD")
    if not base:
        return
    # Only remove tracked, unchanged fragments with no local or staged edits.
    for path in files:
        if path.is_symlink() or output("git", "status", "--porcelain", "--", path):
            continue
        if not output("git", "diff", "--name-only", base, "HEAD", "--", path):
            if output("git", "ls-files", "--", path):
                path.unlink()


def appcast(tag, asset, signature, history, minimum):
    from markdown_it import MarkdownIt

    markdown = MarkdownIt("commonmark", {"html": False})
    version, build = tag[1:].split("+")
    html = ['<style>body{color-scheme:light dark}.sparkle-installed-version,'
            '.sparkle-installed-version ~ section{display:none}li{margin-bottom:.4em}</style>']
    for name, text in history:
        marketing, number = name[1:].split("+")
        html.append(f'<section data-sparkle-version="{number}"><h3>MFlow {marketing} ({number})</h3>'
                    + markdown.render(text) + '</section>')
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "MFlow"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"MFlow {version} ({build})"
    for key, value in [("version", build), ("shortVersionString", version), ("minimumSystemVersion", minimum)]:
        ET.SubElement(item, f"{{{SPARKLE}}}{key}").text = value
    ET.SubElement(item, "description").text = "\n".join(html)
    ET.SubElement(item, "enclosure", {
        "url": f"{ROOT}/releases/download/{quote(tag)}/{quote(asset.name)}",
        "length": str(asset.stat().st_size), "type": "application/octet-stream",
        f"{{{SPARKLE}}}edSignature": signature,
    })
    return ET.tostring(rss, encoding="utf-8", xml_declaration=True)
