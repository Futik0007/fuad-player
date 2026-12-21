#!/usr/bin/env python3
"""Writes apps.json: an AltStore source with the build CI just made, so AltStore's
My Apps shows "Update" for Fuad Player like for apps from any other source.
Usage: altstore_source.py <App.app> <FuadPlayer.ipa> <out.json>"""
import datetime, glob, os, plistlib, sys

app, ipa, out = sys.argv[1:4]
repo = os.environ.get("GITHUB_REPOSITORY", "Futik0007/fuad-player")

def plist(path):
    with open(path, "rb") as f:
        return plistlib.load(f)

info = plist(os.path.join(app, "Info.plist"))
bundles = [app] + sorted(glob.glob(os.path.join(app, "PlugIns", "*.appex")))

# Entitlements exactly as the IPA was signed (project.yml writes these files).
entitlements = set()
for path in glob.glob("Config/*.entitlements"):
    entitlements |= set(plist(path).keys())
entitlements -= {"application-identifier", "com.apple.developer.team-identifier"}

privacy = {}
for b in bundles:
    for k, v in plist(os.path.join(b, "Info.plist")).items():
        if k.endswith("UsageDescription"):
            privacy.setdefault(k, v)

version = info["CFBundleShortVersionString"]
build = str(info["CFBundleVersion"])
now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat()
icon = f"https://raw.githubusercontent.com/{repo}/main/Sources/Assets.xcassets/AppIcon.appiconset/icon-1024.png"

source = {
    "name": "Fuad",
    "identifier": "com.futik0007.source",
    "subtitle": "Fuad Player",
    "iconURL": icon,
    "tintColor": "#3D7A86",
    "apps": [{
        "name": "Fuad Player",
        "bundleIdentifier": info["CFBundleIdentifier"],
        "developerName": "Fuad",
        "subtitle": "Video player with AirPlay, subtitles and Slovo",
        "localizedDescription": "Fuad's own video player (KSPlayer + FFmpeg), with the Slovo vocabulary tab and widget.",
        "iconURL": icon,
        "tintColor": "#3D7A86",
        "category": "photo-video",
        "versions": [{
            "version": version,
            "buildVersion": build,
            "date": now,
            "localizedDescription": f"Build {build} ({os.environ.get('GITHUB_SHA', '')[:7]})",
            "downloadURL": f"https://github.com/{repo}/releases/download/latest/FuadPlayer.ipa",
            "size": os.path.getsize(ipa),
            "minOSVersion": info.get("MinimumOSVersion", "26.0"),
        }],
        "appPermissions": {"entitlements": sorted(entitlements), "privacy": privacy},
    }],
    "news": [],
}
with open(out, "w") as f:
    import json
    json.dump(source, f, indent=2, ensure_ascii=False)
print(open(out).read())
