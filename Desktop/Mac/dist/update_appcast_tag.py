"""
Append a stable tagged item to Adeck's Sparkle appcast.

Expects in the current directory:
    - sign_update.txt — output from Sparkle's sign_update for the ZIP
    - appcast.xml — existing appcast (or seed)

Environment:
    - ADECK_VERSION — marketing version (X.Y.Z)
    - ADECK_BUILD — CFBundleVersion / sparkle:version
    - ADECK_COMMIT — short commit hash
    - ADECK_COMMIT_LONG — full commit hash
    - ADECK_RELEASE_NOTES_HTML — optional HTML fragment rendered inside the
      Sparkle update dialog before the GitHub link
    - ADECK_RELEASE_NOTES_HTML_FILE — optional path to an HTML fragment file
      (used when ADECK_RELEASE_NOTES_HTML is unset)

Writes appcast_new.xml.
"""

import os
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from pathlib import Path

now = datetime.now(timezone.utc)
version = os.environ["ADECK_VERSION"]
build = os.environ["ADECK_BUILD"]
commit = os.environ["ADECK_COMMIT"]
commit_long = os.environ["ADECK_COMMIT_LONG"]
release_repository = os.environ.get(
    "ADECK_RELEASE_REPOSITORY",
    "tbruceyu/adeck",
)
release_repo = f"https://github.com/{release_repository}"
tag = f"v{version}"
download_base = f"{release_repo}/releases/download/{tag}"

release_notes_html = os.environ.get("ADECK_RELEASE_NOTES_HTML", "").strip()
if not release_notes_html:
    notes_file = os.environ.get("ADECK_RELEASE_NOTES_HTML_FILE", "").strip()
    if notes_file:
        release_notes_html = Path(notes_file).read_text(encoding="utf-8").strip()

with open("sign_update.txt", "r") as f:
    attrs = {}
    for pair in f.read().split(" "):
        if not pair.strip():
            continue
        key, value = pair.split("=", 1)
        value = value.strip()
        if value and value[0] == '"':
            value = value[1:-1]
        attrs[key] = value

namespaces = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
for prefix, uri in namespaces.items():
    ET.register_namespace(prefix, uri)

et = ET.parse("appcast.xml")
channel = et.find("channel")
if channel is None:
    raise SystemExit("appcast.xml: missing <channel>")
channel_link = channel.find("link")
if channel_link is None:
    channel_link = ET.SubElement(channel, "link")
channel_link.text = release_repo

for item in list(channel.findall("item")):
    sparkle_version = item.find("sparkle:version", namespaces)
    if sparkle_version is not None and sparkle_version.text == build:
        channel.remove(item)
    elif item.find("pubDate") is None:
        channel.remove(item)

prune_amount = 15
pubdate_format = "%a, %d %b %Y %H:%M:%S %z"
items = channel.findall("item")
items.sort(key=lambda item: datetime.strptime(item.find("pubDate").text, pubdate_format))
if len(items) > prune_amount:
    for item in items[:-prune_amount]:
        channel.remove(item)

item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = f"Adeck v{version}"
ET.SubElement(item, "pubDate").text = now.strftime(pubdate_format)
ET.SubElement(item, f"{{{namespaces['sparkle']}}}version").text = build
ET.SubElement(item, f"{{{namespaces['sparkle']}}}shortVersionString").text = version
ET.SubElement(item, f"{{{namespaces['sparkle']}}}minimumSystemVersion").text = "14.0.0"
ET.SubElement(item, f"{{{namespaces['sparkle']}}}fullReleaseNotesLink").text = (
    f"{release_repo}/releases/tag/{tag}"
)
notes_block = f"\n{release_notes_html}\n" if release_notes_html else "\n"
ET.SubElement(item, "description").text = f"""
<h1>Adeck v{version}</h1>
<p>
Build <code>{build}</code> from {now.strftime('%Y-%m-%d')}.
</p>{notes_block}<p>
<a href="{release_repo}/releases/tag/{tag}">Full release notes on GitHub</a>
</p>
"""
enclosure = ET.SubElement(item, "enclosure")
enclosure.set("url", f"{download_base}/Adeck.zip")
enclosure.set("type", "application/octet-stream")
for key, value in attrs.items():
    enclosure.set(key, value)

et.write("appcast_new.xml", xml_declaration=True, encoding="utf-8")
