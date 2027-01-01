"""
Append a tip (nightly) item to Adeck's Sparkle appcast.

Expects in the current directory:
    - sign_update.txt — output from Sparkle's sign_update for the ZIP
    - appcast.xml — existing appcast (or seed)

Environment:
    - ADECK_BUILD — CFBundleVersion / sparkle:version
    - ADECK_COMMIT — short commit hash
    - ADECK_COMMIT_LONG — full commit hash

Writes appcast_new.xml.
"""

import os
import xml.etree.ElementTree as ET
from datetime import datetime, timezone

now = datetime.now(timezone.utc)
build = os.environ["ADECK_BUILD"]
commit = os.environ["ADECK_COMMIT"]
commit_long = os.environ["ADECK_COMMIT_LONG"]
release_repository = os.environ.get(
    "ADECK_RELEASE_REPOSITORY",
    "tbruceyu/adeck",
)
release_repo = f"https://github.com/{release_repository}"
download_base = f"{release_repo}/releases/download/nightly"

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
    version = item.find("sparkle:version", namespaces)
    if version is not None and version.text == build:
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
ET.SubElement(item, "title").text = f"Build {build}"
ET.SubElement(item, "pubDate").text = now.strftime(pubdate_format)
ET.SubElement(item, f"{{{namespaces['sparkle']}}}version").text = build
ET.SubElement(item, f"{{{namespaces['sparkle']}}}shortVersionString").text = (
    f"{commit} ({now.strftime('%Y-%m-%d')})"
)
ET.SubElement(item, f"{{{namespaces['sparkle']}}}minimumSystemVersion").text = "14.0.0"
ET.SubElement(item, f"{{{namespaces['sparkle']}}}fullReleaseNotesLink").text = (
    f"{release_repo}/releases/tag/nightly"
)
ET.SubElement(item, "description").text = f"""
<p>
Nightly build <code>{commit}</code> from {now.strftime('%Y-%m-%d')}.
</p>
<p>
Tip builds are generated from <code>main</code>.
<a href="{release_repo}/releases/tag/nightly">View this release on GitHub</a>.
</p>
"""
enclosure = ET.SubElement(item, "enclosure")
enclosure.set("url", f"{download_base}/Adeck-nightly.zip")
enclosure.set("type", "application/octet-stream")
for key, value in attrs.items():
    enclosure.set(key, value)

et.write("appcast_new.xml", xml_declaration=True, encoding="utf-8")
