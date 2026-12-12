#!/usr/bin/env python3
"""Validate the generated stable feed against the exact release asset."""
import base64
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

feed, dmg = map(Path, sys.argv[1:3])
tag = sys.argv[3]
ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
items = ET.parse(feed).findall("./channel/item")
if len(items) != 1:
    raise SystemExit("Expected exactly one stable update")
item = items[0]
enclosure = item.find("enclosure")
if enclosure is None:
    raise SystemExit("Missing DMG enclosure")
expected_url = f"https://github.com/ahang39/MacRemote/releases/download/{tag}/{dmg.name}"
if enclosure.get("url") != expected_url or enclosure.get("length") != str(dmg.stat().st_size):
    raise SystemExit("Appcast DMG URL or length mismatch")
version = item.findtext("sparkle:shortVersionString", namespaces=ns)
build = item.findtext("sparkle:version", namespaces=ns)
if version != tag.removeprefix("v") or not build or not build.isdecimal():
    raise SystemExit("Appcast version mismatch")
signature = enclosure.get("{" + ns["sparkle"] + "}edSignature", "")
if len(base64.b64decode(signature, validate=True)) != 64:
    raise SystemExit("Missing or invalid EdDSA signature")
print(signature)
