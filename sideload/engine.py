#!/usr/bin/python3
"""Fuad Sign engine: keeps sideloaded iPhone apps signed with Xcode's own account (no AltServer).

  engine.py cycle             refresh what is due (new version, or 3 days or less left)
  engine.py refresh [id ...]  refresh now, all or the given apps
  engine.py add-repo owner/name | add-ipa file.ipa | remove id
  engine.py test              unsigned dry run for CI: download, re-sign ad hoc, verify

Never asks for or stores a password and never revokes a certificate: Xcode does the signing in.
Apps can belong to different Apple IDs: an app that AltStore installed keeps the team in its bundle id, so it can be
replaced in place. Both accounts have to be signed in to Xcode.
State for the menu bar app: ~/Library/Application Support/Fuad Sign/state.json
"""
import datetime as dt
import fcntl
import glob
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

TEAM = os.environ.get("TEAM", "4PY5QY799Y")
HOME = os.environ.get("FUADSIGN_HOME") or os.path.expanduser("~/Library/Application Support/Fuad Sign")
CONFIG, STATE, LOG, CACHE = (os.path.join(HOME, x) for x in ("config.json", "state.json", "log.txt", "cache"))
DUE_DAYS = 3
CHECK_EVERY = 6 * 3600   # GitHub release check
RETRY_AFTER = 6 * 3600   # after Apple or signing said no
DEFAULT_APPS = [
    {"id": "itorrent", "name": "iTorrent", "repo": "XITRIX/iTorrent", "bundle": "com.futik0007.itorrent", "extensions": False},
    # Installed by AltStore first: its bundle id carries the team as a suffix. Keeping it keeps the app's data.
    {"id": "fuadplayer", "name": "Fuad Player", "repo": "Futik0007/fuad-player", "bundle": "com.futik0007.fuadplayer", "extensions": True, "altstore": True},
]


class Stop(Exception):
    """A problem to show to the user. kind: signin, device, slots, other"""

    def __init__(self, message, kind="other"):
        super().__init__(message)
        self.kind = kind


# ---------- files ----------
def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=1)
    os.replace(tmp, path)


def log(*parts):
    line = time.strftime("%Y-%m-%d %H:%M:%S ") + " ".join(str(p) for p in parts)
    print(line, flush=True)
    try:
        if os.path.exists(LOG) and os.path.getsize(LOG) > 400_000:
            with open(LOG) as f:
                keep = f.readlines()[-1500:]
            with open(LOG, "w") as f:
                f.writelines(keep)
        with open(LOG, "a") as f:
            f.write(line + "\n")
    except OSError:
        pass


def apps():
    cfg = load(CONFIG, None)
    if not cfg:
        cfg = {"apps": DEFAULT_APPS}
        save(CONFIG, cfg)
    return cfg["apps"]


def status(phase, message, **extra):
    s = load(STATE, {"apps": {}})
    s.update(phase=phase, message=message, updated=time.time(), **extra)
    save(STATE, s)


def note(app_id, **values):
    s = load(STATE, {"apps": {}})
    s.setdefault("apps", {}).setdefault(app_id, {}).update(values)
    save(STATE, s)


def seen(app_id):
    return load(STATE, {}).get("apps", {}).get(app_id, {})


# ---------- commands ----------
def run(*cmd, check=True, timeout=900, cwd=None):
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", timeout=timeout, cwd=cwd)
    if check and r.returncode:
        raise Stop(f"{os.path.basename(cmd[0])} failed: {r.stdout.strip()[-400:]}")
    return r


def use_xcode():
    r = run("xcode-select", "-p", check=False)
    if "Xcode" in r.stdout:
        return
    if not os.path.isdir("/Applications/Xcode.app"):
        raise Stop("Xcode is not installed.")
    os.environ["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"


def fetch(url, api=False):
    req = urllib.request.Request(url, headers={"User-Agent": "FuadSign"})
    if api and os.environ.get("GH_TOKEN"):
        req.add_header("Authorization", "Bearer " + os.environ["GH_TOKEN"])
    return urllib.request.urlopen(req, timeout=60)


# ---------- releases ----------
def latest(app):
    """→ {key, label, url, digest}: key changes whenever there is a new file."""
    if app.get("file"):
        return {"key": "file", "label": "", "url": None, "digest": None}
    with fetch(f"https://api.github.com/repos/{app['repo']}/releases/latest", api=True) as f:
        rel = json.load(f)
    files = [a for a in rel["assets"] if a["name"].lower().endswith(".ipa")]
    files.sort(key=lambda a: "tv" in a["name"].lower())
    if not files:
        raise Stop(f"{app['repo']} has no .ipa in its latest release.")
    a = files[0]
    return {"key": a.get("digest") or f"{rel['tag_name']}-{a['id']}", "label": rel["tag_name"], "url": a["browser_download_url"], "digest": a.get("digest")}


def download(app, rel):
    if app.get("file"):
        return app["file"]
    os.makedirs(CACHE, exist_ok=True)
    name = f"{app['id']}-{hashlib.sha1(rel['key'].encode()).hexdigest()[:12]}.ipa"
    path = os.path.join(CACHE, name)
    if not os.path.exists(path):
        h = hashlib.sha256()
        with fetch(rel["url"]) as f, open(path + ".part", "wb") as out:
            while chunk := f.read(1 << 20):
                h.update(chunk)
                out.write(chunk)
        if rel["digest"] and rel["digest"] != "sha256:" + h.hexdigest():
            os.remove(path + ".part")
            raise Stop("The download is damaged. It will be tried again.")
        os.replace(path + ".part", path)
    for old in glob.glob(os.path.join(CACHE, app["id"] + "-*.ipa")):
        if old != path:
            os.remove(old)
    return path


# ---------- iPhone ----------
def device():
    """→ (identifier, udid, name) of the reachable iPhone, by cable or Wi-Fi; None when it is away."""
    with tempfile.NamedTemporaryFile(suffix=".json") as f:
        run("xcrun", "devicectl", "list", "devices", "--json-output", f.name, check=False, timeout=90)
        found = load(f.name, {}).get("result", {}).get("devices", [])
    phones = [d for d in found if d.get("hardwareProperties", {}).get("deviceType") == "iPhone"]

    def rank(d):
        c = d.get("connectionProperties", {})
        return (c.get("tunnelState") == "connected", c.get("transportType") == "wired", c.get("transportType") is not None)

    phones.sort(key=rank, reverse=True)
    if not phones or not rank(phones[0])[2] or phones[0]["connectionProperties"].get("tunnelState") == "unavailable":
        return None
    d = phones[0]
    return d["identifier"], d["hardwareProperties"].get("udid", ""), d.get("deviceProperties", {}).get("name", "iPhone")


def installed(dev):
    """Developer apps on the phone: bundle id → version."""
    with tempfile.NamedTemporaryFile(suffix=".json") as f:
        r = run("xcrun", "devicectl", "device", "info", "apps", "--device", dev, "--json-output", f.name, check=False, timeout=120)
        data = load(f.name, {}).get("result", {}).get("apps")
    if data is None:
        raise Stop("Could not read the iPhone's app list. Unlock it and try again. " + tail(r.stdout), "device")
    return {a.get("bundleIdentifier", ""): a.get("version") or a.get("bundleVersion") or "" for a in data}


def tail(text, n=160):
    lines = [l.strip() for l in text.splitlines() if re.search(r"error|reason|unable|fail", l, re.I)]
    return " ".join(lines[:2])[:n]


# ---------- signing ----------
def certificate(team):
    """SHA-1 of a valid certificate of the team in the keychain, or None."""
    ids = re.findall(r"\)\s+([0-9A-F]{40})\s+\"(?:Apple Development|iPhone Developer)", run("security", "find-identity", "-v", "-p", "codesigning").stdout)
    pem = run("security", "find-certificate", "-a", "-Z", "-p").stdout
    for m in re.finditer(r"SHA-1 hash: ([0-9A-F]{40}).*?(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)", pem, re.S):
        if m.group(1) in ids:
            subject = subprocess.run(["openssl", "x509", "-noout", "-subject"], input=m.group(2), capture_output=True, text=True).stdout
            if team in subject:
                return m.group(1)
    return None


def read_profile(path):
    with open(path, "rb") as f:
        raw = f.read()
    a, b = raw.find(b"<?xml"), raw.find(b"</plist>")
    return plistlib.loads(raw[a:b + 8]) if a >= 0 and b > 0 else {}


def cached_profiles(bundle, team):
    out = []
    for folder in ("~/Library/Developer/Xcode/UserData/Provisioning Profiles", "~/Library/MobileDevice/Provisioning Profiles"):
        for p in glob.glob(os.path.join(os.path.expanduser(folder), "*.mobileprovision")):
            try:
                if read_profile(p).get("Entitlements", {}).get("application-identifier") == f"{team}.{bundle}":
                    out.append(p)
            except Exception:
                pass
    return out


PBX = """// !$*UTF8*$!
{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {
A00000000000000000000001 = {isa = PBXBuildFile; fileRef = A00000000000000000000002;};
A00000000000000000000002 = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = Stub.swift; sourceTree = "<group>";};
A00000000000000000000003 = {isa = PBXFileReference; explicitFileType = wrapper.application; path = Stub.app; sourceTree = BUILT_PRODUCTS_DIR;};
A00000000000000000000004 = {isa = PBXGroup; children = (A00000000000000000000002, A00000000000000000000005); sourceTree = "<group>";};
A00000000000000000000005 = {isa = PBXGroup; children = (A00000000000000000000003); name = Products; sourceTree = "<group>";};
A00000000000000000000006 = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (A00000000000000000000001); runOnlyForDeploymentPostprocessing = 0;};
A00000000000000000000007 = {isa = PBXNativeTarget; buildConfigurationList = A00000000000000000000009; buildPhases = (A00000000000000000000006); buildRules = (); dependencies = (); name = Stub; productName = Stub; productReference = A00000000000000000000003; productType = "com.apple.product-type.application";};
A00000000000000000000008 = {isa = XCBuildConfiguration; name = Release; buildSettings = {PRODUCT_NAME = Stub; SDKROOT = iphoneos; GENERATE_INFOPLIST_FILE = YES; SWIFT_VERSION = 5.0; IPHONEOS_DEPLOYMENT_TARGET = 16.0; TARGETED_DEVICE_FAMILY = "1,2"; CODE_SIGN_STYLE = Automatic; CODE_SIGN_ENTITLEMENTS = Stub.entitlements; MARKETING_VERSION = 1.0; CURRENT_PROJECT_VERSION = 1;};};
A00000000000000000000009 = {isa = XCConfigurationList; buildConfigurations = (A00000000000000000000008); defaultConfigurationName = Release;};
A0000000000000000000000A = {isa = XCBuildConfiguration; name = Release; buildSettings = {};};
A0000000000000000000000B = {isa = XCConfigurationList; buildConfigurations = (A0000000000000000000000A); defaultConfigurationName = Release;};
A0000000000000000000000C = {isa = PBXProject; attributes = {LastUpgradeCheck = 2600;}; buildConfigurationList = A0000000000000000000000B; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base); mainGroup = A00000000000000000000004; productRefGroup = A00000000000000000000005; projectDirPath = ""; projectRoot = ""; targets = (A00000000000000000000007);};
}; rootObject = A0000000000000000000000C; }
"""
SCHEME = """<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2600" version="1.7"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A00000000000000000000007" BuildableName="Stub.app" BlueprintName="Stub" ReferencedContainer="container:Stub.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction><LaunchAction buildConfiguration="Release"/></Scheme>
"""


def explain(text, second=False):
    if second and re.search(r"No Account for Team|No Accounts|no account", text, re.I):
        return Stop("Add the Apple ID that AltStore uses to Xcode too: Xcode → Settings → Accounts → +.", "signin")
    if re.search(r"Unable to log in|login details|No Account|session has expired|No accounts", text, re.I):
        return Stop("Xcode needs you to sign in again: Xcode → Settings → Accounts.", "signin")
    if re.search(r"maximum App ID limit|maximum number of App IDs", text, re.I):
        return Stop("Apple's limit of 10 new App IDs in 7 days is reached. It frees up by itself.", "slots")
    errors = []
    for line in text.splitlines():
        if "error:" in line:
            e = line.split("error:", 1)[1].strip()
            if e not in errors:
                errors.append(e)
    return Stop("Xcode: " + (" ".join(errors)[:400] or text.strip()[-300:]))


def make_profile(work, bundle, groups, udid, team, test=False):
    """Builds an empty app with this bundle id so that Xcode fetches a fresh 7-day profile.
    `groups` are the App Groups we would like; what counts is what Apple has on file for this App ID (AltStore put its own
    names there, and the installed app keeps its data under them).
    → (profile path, entitlements dict, certificate sha1, expiry)"""
    d = os.path.join(work, "stub-" + bundle)
    proj = os.path.join(d, "Stub.xcodeproj")
    os.makedirs(os.path.join(proj, "xcshareddata/xcschemes"))
    for path, text in ((proj + "/project.pbxproj", PBX), (proj + "/xcshareddata/xcschemes/Stub.xcscheme", SCHEME),
                       (d + "/Stub.swift", 'import SwiftUI\n@main struct StubApp: App { var body: some Scene { WindowGroup { Text("") } } }\n')):
        with open(path, "w") as f:
            f.write(text)
    GROUPS = "com.apple.security.application-groups"

    def build(*opts, want=()):
        with open(d + "/Stub.entitlements", "wb") as f:
            plistlib.dump({GROUPS: list(want)} if want else {}, f)
        shutil.rmtree(d + "/dd", ignore_errors=True)
        return run("xcodebuild", "-project", proj, "-scheme", "Stub", "-configuration", "Release", "-derivedDataPath", d + "/dd",
                   f"PRODUCT_BUNDLE_IDENTIFIER={bundle}", *opts, "build", check=False)

    stub = d + "/dd/Build/Products/Release-iphoneos/Stub.app"
    if test:
        r = build("-destination", "generic/platform=iOS", "CODE_SIGNING_ALLOWED=NO")
        if r.returncode or not os.path.isdir(stub):
            raise explain(r.stdout)
        return None, {"get-task-allow": True, **({GROUPS: groups} if groups else {})}, "-", time.time() + 7 * 86400

    # Xcode reuses a cached profile until it runs out; put ours aside so that it asks Apple for a new one.
    aside = os.path.join(d, "aside")
    os.makedirs(aside)
    moved = [(p, os.path.join(aside, f"{i}.mobileprovision")) for i, p in enumerate(cached_profiles(bundle, team))]
    for src, dst in moved:
        shutil.move(src, dst)
    sign = ("-allowProvisioningUpdates", f"DEVELOPMENT_TEAM={team}")
    prof = stub + "/embedded.mobileprovision"

    def fetch_profile(want):
        # The plain way also works with a locked phone on Wi-Fi; naming the phone registers it with the account.
        r = build("-destination", "generic/platform=iOS", *sign, want=want)
        ok = r.returncode == 0 and os.path.exists(prof) and udid in read_profile(prof).get("ProvisionedDevices", [])
        if not ok and explain(r.stdout, team != TEAM).kind == "other":
            log(bundle, "plain build:", str(explain(r.stdout))[:300] if r.returncode else "iPhone not in the profile")
            r = build("-destination", f"id={udid}", "-destination-timeout", "90", "-allowProvisioningDeviceRegistration", *sign, want=want)
            ok = r.returncode == 0 and os.path.exists(prof)
        return ok, r

    ok, r = fetch_profile(())
    if ok and groups:
        have = read_profile(prof).get("Entitlements", {})
        on_file = have.get(GROUPS) or []
        log(bundle, "App Groups on file:", on_file, "wanted:", groups)
        if on_file and have.get("application-identifier") == f"{team}.{bundle}":
            groups = groups if set(groups) <= set(on_file) else on_file
        else:  # not set up yet: let Xcode register the group
            for p in cached_profiles(bundle, team):
                os.remove(p)
            ok, r = fetch_profile(groups)
            if not ok and "application-groups" in r.stdout:
                time.sleep(20)  # Apple sometimes needs a moment after a group is created
                ok, r = fetch_profile(groups)
            if not ok and "application-groups" in r.stdout:
                got = read_profile(p[0]).get("Entitlements", {}).get(GROUPS) if (p := cached_profiles(bundle, team)) else None
                log(r.stdout[-3000:])
                raise Stop(f"App Group problem. Apple has {on_file} then {got}, wanted {groups}, for …{bundle[-24:]}")
    if not ok:
        for src, dst in moved:
            if not os.path.exists(src):
                shutil.move(dst, src)
        log(r.stdout[-3000:])
        raise explain(r.stdout, team != TEAM)
    run("codesign", "-d", "--entitlements", d + "/ent.plist", "--xml", stub)
    with open(d + "/ent.plist", "rb") as f:
        ent = plistlib.load(f)
    if groups:
        ent[GROUPS] = list(groups)
    run("codesign", "-d", "--extract-certificates=" + d + "/cert", stub)
    with open(d + "/cert0", "rb") as f:
        sha = hashlib.sha1(f.read()).hexdigest().upper()
    expiry = read_profile(prof)["ExpirationDate"].replace(tzinfo=dt.timezone.utc).timestamp()
    return prof, ent, sha, expiry


def entitlement_groups(path):
    r = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", path], capture_output=True)
    a = r.stdout.find(b"<?xml")
    try:
        return plistlib.loads(r.stdout[a:]).get("com.apple.security.application-groups", []) if a >= 0 else []
    except Exception:
        return []


def edit_plist(path, change):
    with open(path, "rb") as f:
        p = plistlib.load(f)
    change(p)
    with open(path, "wb") as f:
        plistlib.dump(p, f, fmt=plistlib.FMT_BINARY)


def sign_code(sha, path, ent=None):
    run("codesign", "-f", "-s", sha, "--timestamp=none", *(["--generate-entitlement-der", "--entitlements", ent] if ent else []), path)


def sign_nested(sha, root):
    """Frameworks and libraries, innermost first. Extensions are signed on their own."""
    found = []
    for base, dirs, files in os.walk(root):
        if ".appex" in os.path.relpath(base, root):
            continue
        found += [os.path.join(base, d) for d in dirs if d.endswith(".framework")]
        found += [os.path.join(base, f) for f in files if f.endswith(".dylib") and not os.path.islink(os.path.join(base, f))]
    for p in sorted(found, key=lambda x: -x.count("/")):
        sign_code(sha, p)


def prepare(app, ipa, bundle, udid, work, team, test=False):
    """Unpacks the ipa and signs it as `bundle`. → (path of the .app, version, expiry)"""
    run("ditto", "-xk", ipa, work + "/ipa")
    path = glob.glob(work + "/ipa/Payload/*.app")
    if not path:
        raise Stop("There is no app inside the .ipa file.")
    path = path[0]
    with open(path + "/Info.plist", "rb") as f:
        info = plistlib.load(f)
    original = info["CFBundleIdentifier"]
    exts = glob.glob(path + "/PlugIns/*.appex") if app.get("extensions") else []
    # Read the groups before anything is signed again. AltStore appends the team to them; do the same, so data stays.
    groups = {x: [g + "." + team for g in entitlement_groups(x)] if app.get("altstore") else [] for x in [path, *exts]}
    for junk in ("_CodeSignature", "SC_Info", "Watch", "embedded.mobileprovision", "Extensions", *([] if exts else ["PlugIns"])):
        p = os.path.join(path, junk)
        shutil.rmtree(p, ignore_errors=True) if os.path.isdir(p) else os.path.exists(p) and os.remove(p)

    key = "com.apple.security.application-groups"
    parts, expiry = [], float("inf")
    for x in [*exts, path]:
        with open(x + "/Info.plist", "rb") as f:
            old = plistlib.load(f)["CFBundleIdentifier"]
        new = bundle if x == path else old.replace(original, bundle, 1)
        if x != path and not new.startswith(bundle + "."):
            raise Stop(f"Unexpected extension id {old}.")
        prof, ent, sha, until = make_profile(work, new, groups[x], udid, team, test)
        parts.append((x, new, prof, ent, sha))
        expiry = min(expiry, until)
    # The app and its widget must share the same container.
    lists = [p[3][key] for p in parts if p[3].get(key)]
    shared = [g for g in lists[0] if all(g in l for l in lists)] if lists else []
    if lists and not shared:
        raise Stop("The app and its widget have different App Groups at Apple: " + "; ".join(", ".join(l) for l in lists))
    for x, new, prof, ent, sha in parts:
        if ent.get(key):
            ent[key] = shared

        def change(p, new=new, has=bool(ent.get(key))):
            p["CFBundleIdentifier"] = new
            if has:
                p["ALTAppGroups"] = shared
        edit_plist(x + "/Info.plist", change)
        shutil.rmtree(x + "/_CodeSignature", ignore_errors=True)
        if prof:
            shutil.copy(prof, x + "/embedded.mobileprovision")
        entfile = os.path.join(work, "ent-" + new + ".plist")
        with open(entfile, "wb") as f:
            plistlib.dump(ent, f)
        sign_nested(sha, x)
        sign_code(sha, x, entfile)
    r = run("codesign", "--verify", "--deep", "--strict", path, check=False)
    if r.returncode:
        raise Stop("The signature check failed: " + r.stdout.strip()[-300:])
    return path, info.get("CFBundleShortVersionString", ""), expiry


def target(app, on_phone):
    """→ (bundle id, team). An app that AltStore installed is replaced in place, with the same Apple ID, so its data stays."""
    base = app["bundle"]
    if not app.get("altstore"):
        return base, TEAM
    teams = [m.group(1) for b in on_phone if (m := re.fullmatch(re.escape(base) + r"\.([A-Z0-9]{10})", b))]
    team = TEAM if TEAM in teams or not teams else teams[0]
    return f"{base}.{team}", team


def refresh(app, rel, dev, on_phone):
    ident, udid, _ = dev
    status("working", f"Downloading {app['name']}…")
    ipa = download(app, rel)
    bundle, team = target(app, on_phone)
    log(app["name"], "on the iPhone:", [b for b in on_phone if b.startswith(app["bundle"])] or "none", "→", bundle)
    if team == TEAM and not certificate(team):
        raise Stop("No valid Apple Development certificate on this Mac. Sign in again: Xcode → Settings → Accounts.", "signin")
    work = tempfile.mkdtemp(prefix="fuadsign.")
    try:
        status("working", f"Signing {app['name']}…")
        path, version, expiry = prepare(app, ipa, bundle, udid, work, team)
        status("working", f"Installing {app['name']}…")
        r = run("xcrun", "devicectl", "device", "install", "app", "--device", ident, path, check=False)
        if r.returncode:
            log(r.stdout[-3000:])
            if re.search(r"maximum number", r.stdout, re.I):
                raise Stop("The iPhone already has 3 sideloaded apps, the limit of a free Apple ID.", "slots")
            if re.search(r"locked|passcode|not connected|timed out|disconnected|tunnel", r.stdout, re.I):
                raise Stop("The iPhone was locked or out of reach. It will be tried again.", "device")
            raise Stop("Install failed: " + (tail(r.stdout, 300) or r.stdout.strip()[-200:]))
    finally:
        shutil.rmtree(work, ignore_errors=True)
    note(app["id"], name=app["name"], version=version, expires=expiry, installed_at=time.time(), key=rel["key"], error=None, error_at=None, update=None)
    log(app["name"], version, "installed as", bundle, "until", time.strftime("%Y-%m-%d %H:%M", time.localtime(expiry)))


# ---------- cycle ----------
def cycle(force=()):
    use_xcode()
    now = time.time()
    todo = []
    for app in apps():
        s = seen(app["id"])
        forced = "all" in force or app["id"] in force
        rel = s.get("release")
        if forced or not rel or now - s.get("checked_at", 0) > CHECK_EVERY:
            try:
                rel = latest(app)
                note(app["id"], name=app["name"], release=rel, checked_at=now)
            except Exception as e:  # offline or GitHub busy: go on with what is known
                log(app["name"], "release check:", e)
                if not rel:
                    note(app["id"], name=app["name"], error="Could not check for the latest version.", error_at=now)
                    continue
        left = (s.get("expires", 0) - now) / 86400
        due = forced or left <= DUE_DAYS or s.get("key") != rel["key"]
        waiting = not forced and s.get("error_kind") not in (None, "device") and now - (s.get("error_at") or 0) < (3000 if s.get("error_kind") == "signin" else RETRY_AFTER)
        if due and not waiting:
            todo.append((app, rel))
    if not todo:
        status("idle", "")
        return
    dev = device()
    if not dev:
        status("waiting", "Waiting for the iPhone (same Wi-Fi or cable)", device=None)
        return
    status("working", "Reading the iPhone…", device=dev[2])
    try:
        on_phone = installed(dev[0])
    except Stop as e:
        log(e)
        status(e.kind if e.kind in ("signin", "device") else "error", str(e))
        for app, _ in todo:
            note(app["id"], error=str(e), error_kind=e.kind, error_at=now)
        return
    last = None
    for app, rel in todo:
        try:
            refresh(app, rel, dev, on_phone)
            note(app["id"], error_kind=None)
        except Exception as e:
            kind = getattr(e, "kind", "other")
            if not last or last[0] != "signin":
                last = (kind, str(e))
            log(app["name"], "error:", e)
            note(app["id"], error=str(e), error_kind=kind, error_at=time.time())
    if last:
        status({"signin": "signin", "device": "waiting"}.get(last[0], "error"), last[1])
    else:
        status("idle", "")


def slug(text):
    return re.sub(r"[^a-z0-9]", "", text.lower()) or "app"


def add(app):
    cfg = load(CONFIG, {"apps": DEFAULT_APPS})
    if any(a["id"] == app["id"] for a in cfg["apps"]):
        raise Stop(f"{app['name']} is already in the list.")
    cfg["apps"].append(app)
    save(CONFIG, cfg)


def test():
    use_xcode()
    for app in DEFAULT_APPS:
        rel = latest(app)
        ipa = download(app, rel)
        bundle, team = target(app, {"com.futik0007.fuadplayer.ABCDE12345": "1", "com.futik0007.fuadplayer.ABCDE12345.slovowidget": "1"})
        assert team == ("ABCDE12345" if app.get("altstore") else TEAM)
        work = tempfile.mkdtemp(prefix="fuadsign.")
        path, version, _ = prepare(app, ipa, bundle, "UDID", work, team, test=True)
        print(app["name"], rel["label"], version, os.path.getsize(ipa) >> 20, "MB")
        for x in [path, *glob.glob(path + "/PlugIns/*.appex")]:
            with open(x + "/Info.plist", "rb") as f:
                p = plistlib.load(f)
            print("  ", os.path.basename(x), p["CFBundleIdentifier"], p.get("ALTAppGroups"), entitlement_groups(x))
            assert p["CFBundleIdentifier"].startswith(bundle)
            assert (p.get("ALTAppGroups") or []) == entitlement_groups(x)
        shutil.rmtree(work)
    assert target(DEFAULT_APPS[1], {}) == (f"com.futik0007.fuadplayer.{TEAM}", TEAM)
    assert "AltStore" in str(explain("error: No Account for Team 'ABCDE12345'.", True))
    assert explain("x: error: Unable to log in with account 'a'.").kind == "signin"
    print("TEST OK")


def main():
    os.makedirs(HOME, exist_ok=True)
    cmd, args = (sys.argv[1] if len(sys.argv) > 1 else "cycle"), sys.argv[2:]
    if cmd == "test":
        return test()
    if cmd == "add-repo":
        repo = re.sub(r"^https?://github\.com/", "", args[0].strip()).strip("/")
        repo = "/".join(repo.split("/")[:2])
        name = repo.split("/")[-1]
        app = {"id": slug(name), "name": name, "repo": repo, "bundle": "com.futik0007." + slug(name), "extensions": False}
        latest(app)
        return add(app)
    if cmd == "add-ipa":
        name = os.path.splitext(os.path.basename(args[0]))[0]
        os.makedirs(HOME + "/files", exist_ok=True)
        dst = f"{HOME}/files/{slug(name)}.ipa"
        shutil.copy(args[0], dst)
        return add({"id": slug(name), "name": name, "file": dst, "bundle": "com.futik0007." + slug(name), "extensions": False})
    if cmd == "remove":
        cfg = load(CONFIG, {"apps": DEFAULT_APPS})
        cfg["apps"] = [a for a in cfg["apps"] if a["id"] != args[0]]
        save(CONFIG, cfg)
        s = load(STATE, {"apps": {}})
        s.get("apps", {}).pop(args[0], None)
        return save(STATE, s)
    with open(HOME + "/lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return log("already running")
        apps()
        try:
            cycle(args or ["all"] if cmd == "refresh" else ())
        except Exception as e:
            log("error:", e)
            status("error", str(e))


if __name__ == "__main__":
    try:
        main()
    except Stop as e:
        print(e, file=sys.stderr)
        sys.exit(1)
