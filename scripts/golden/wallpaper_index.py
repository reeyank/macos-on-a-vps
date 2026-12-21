#!/usr/bin/env python3
"""Emit a macOS Sonoma-and-later wallpaper store Index.plist (binary) whose desktop choice is one
static image file, so WallpaperAgent never starts the animated Aerials extension (its
VTDecoderXPCService cost 180% CPU on the TCG guest, speed-wall). The document copies the shape
WallpaperAgent itself writes for the system default (linked Desktop+Idle content, "$null"
EncodedOptionValues/Shuffle, LastSet/LastUse dates) and only swaps the choice.
usage: wallpaper_index.py IMAGE_PATH > Index.plist"""
import datetime, plistlib, sys
img = sys.argv[1].rstrip('/')
url = 'file://' + img.replace('%', '%25').replace(' ', '%20')
cfg = plistlib.dumps({'type': 'imageFile', 'url': {'relative': url}}, fmt=plistlib.FMT_BINARY)
choice = {'Provider': 'com.apple.wallpaper.choice.image', 'Files': [{'relative': url}], 'Configuration': cfg}
now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
section = {'Type': 'linked', 'Linked': {'Content': {'Choices': [choice], 'EncodedOptionValues': '$null', 'Shuffle': '$null'},
                                        'LastSet': now, 'LastUse': now}}
doc = {'AllSpacesAndDisplays': section, 'SystemDefault': section, 'Spaces': {}, 'Displays': {}}
sys.stdout.buffer.write(plistlib.dumps(doc, fmt=plistlib.FMT_BINARY))
