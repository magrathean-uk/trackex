#!/usr/bin/env bash
# App Store readiness of the source tree (item 12F, batch B8). Static and light: no build, no network.
#
#   scripts/check-appstore-readiness.sh                      check the tree
#   scripts/check-appstore-readiness.sh --listing            check only that the listing text is for this version
#   scripts/check-appstore-readiness.sh --archive <path> [--candidate <full-sha> <build>] [--report <file>]
#                                                            also check a built .xcarchive and write its privacy
#                                                            report (every PrivacyInfo.xcprivacy it holds, as
#                                                            Xcode's Organizer report lists them)
#
# Checks, per target read from project.yml (iPhone app, Watch app, Watch widget):
#   - Info.plist: version keys bound to Config/Version.xcconfig, purpose strings present for every protected API
#     the target's code uses and none empty or placeholder, ITSAppUsesNonExemptEncryption = false, background
#     modes, the watch's companion id and the widget's extension point.
#   - PrivacyInfo.xcprivacy: present, no tracking; the iPhone app declares exactly the data it sends to Magrathean's
#     own servers (Product Interaction, Crash Data, Performance Data, Other Diagnostic Data: not linked, not used
#     for tracking) and the Watch app and widget declare none; and required-reason API categories and reasons exactly matching what the target's code calls.
#   - Entitlements: nothing Debug-only (get-task-allow, development push or iCloud environments), HealthKit only
#     with its purpose string.
#   - Version: MARKETING_VERSION is x.y.z and at least 1.0.0; CURRENT_PROJECT_VERSION is an integer. --listing also
#     fails on a missing or malformed MARKETING_VERSION, and reads no target or Swift file.
#   - docs/appstore: the privacy answer and the metadata field lengths and URLs (docs/legal/app-store-urls.md).
#   - The listing: metadata.md holds a What's New text for MARKETING_VERSION. Its version is what says that the whole
#     file was compared with App Store Connect, which only the owner can open. So an older or missing one is no fault of
#     the tree: the plain check names it as a GAP and passes, --listing exits 77 (the gate lists that as not run), and
#     --candidate, the check before a submission, fails on it.
#   - The store pictures: screens changed since the commit a picture was taken from (receipts.json) are named as a GAP,
#     and so is a file elsewhere in the repository that a Swift link among the screens leads to.
#     Never a failure: a change to a screen's code often leaves the picture as it was, and only a person can tell.
# Exit 1 on any failure, listing each.
set -euo pipefail
ROOT="${TRACKEX_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
exec python3 -I - "$ROOT" "$@" <<'PY'
import hashlib
import os
import plistlib
import json
import re
import subprocess
import sys

root = sys.argv[1]
args = sys.argv[2:]
archive = report = candidate = None
listing_only = args == ["--listing"]
if listing_only:
    args = []
while args:
    flag = args.pop(0)
    if flag == "--archive" and args:
        archive = args.pop(0)
    elif flag == "--candidate" and len(args) >= 2 and candidate is None:
        candidate = (args.pop(0), args.pop(0))
    elif flag == "--report" and args:
        report = args.pop(0)
    else:
        print(f"usage: check-appstore-readiness.sh [--listing | --archive <xcarchive> [--candidate <full-sha> <build>] [--report <file>]] (bad: {flag})", file=sys.stderr)
        sys.exit(2)

if (report is not None or candidate is not None) and not archive:
    sys.exit("--candidate and --report require --archive")
if candidate and (not re.fullmatch("[0-9a-f]{40}", candidate[0]) or not re.fullmatch("[1-9][0-9]*", candidate[1])):
    sys.exit("--candidate needs a full lowercase Git SHA and a positive build number")

failures = []


def fail(msg):
    failures.append(msg)


def rel(path):
    return os.path.relpath(path, root)


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def load_plist(path):
    try:
        with open(path, "rb") as f:
            return plistlib.load(f)
    except FileNotFoundError:
        fail(f"{rel(path)}: missing")
    except Exception as e:  # malformed plist
        fail(f"{rel(path)}: does not parse ({e})")
    return None


# The version and the listing come first: --listing ends here, before any target or Swift file is read.
# ---- version ----
version_path = os.path.join(root, "Config/Version.xcconfig")
version_cfg = read(version_path) if os.path.isfile(version_path) else ""
mv = re.search(r"(?m)^MARKETING_VERSION = (\S+)$", version_cfg)
pv = re.search(r"(?m)^CURRENT_PROJECT_VERSION = (\S+)$", version_cfg)
if not mv or not re.fullmatch(r"\d+\.\d+\.\d+", mv.group(1)):
    fail("Config/Version.xcconfig: MARKETING_VERSION must be x.y.z")
elif tuple(int(x) for x in mv.group(1).split(".")) < (1, 0, 0):
    fail(f"Config/Version.xcconfig: MARKETING_VERSION {mv.group(1)} is below 1.0.0")
if not pv or not pv.group(1).isdigit():
    fail("Config/Version.xcconfig: CURRENT_PROJECT_VERSION must be an integer")

# ---- docs/appstore ----
appstore = os.path.join(root, "docs/appstore")
answers_path = os.path.join(appstore, "privacy-answers.md")
if not os.path.isfile(answers_path) or "Data Not Linked to You" not in read(answers_path):
    fail("docs/appstore/privacy-answers.md: must state Data Not Linked to You, as the manifests do")
privacy = os.path.join(root, "PRIVACY.md")
if os.path.isfile(privacy) and "Data Not Linked to You" not in read(privacy):
    fail("PRIVACY.md: must state Data Not Linked to You, as the manifests and App Privacy answers do")
if not os.path.isfile(os.path.join(appstore, "review-notes.md")):
    fail("docs/appstore/review-notes.md: missing")

gap = None
LIMITS = {"Name": 30, "Subtitle": 30, "Promotional text": 170, "Description": 4000, "Keywords": 100,
          "Support URL": None, "Privacy Policy URL": None, "Marketing URL": None, "Copyright": None,
          "Primary category": None, "Secondary category": None, "Age rating": None}
WHATS_NEW_LIMIT = 4000
meta_path = os.path.join(appstore, "metadata.md")
if not os.path.isfile(meta_path):
    fail("docs/appstore/metadata.md: missing")
else:
    sections = {}
    listing_version = None
    for chunk in re.split(r"(?m)^## ", read(meta_path))[1:]:
        head, _, body = chunk.partition("\n")
        body = re.sub(r"(?s)<!--.*?-->", "", body).strip()
        # A fenced block is the exact field value when present.
        fence = re.search(r"(?s)```(?:text)?\n(.*?)\n```", body)
        sections[head.strip()] = fence.group(1).strip() if fence else body
        if head.strip() == "What's New":
            # Only a fenced block is the text here, because the version line stands outside it.
            sections["What's New"] = fence.group(1).strip() if fence else ""
            listing_version = (re.search(r"(?m)^Version: (\d+\.\d+\.\d+)$", body) or [None, None])[1]
    for field, limit in LIMITS.items():
        value = sections.get(field)
        if not value:
            fail(f"docs/appstore/metadata.md: section '## {field}' missing or empty")
        elif limit and len(value) > limit:
            fail(f"docs/appstore/metadata.md: {field} is {len(value)} characters, over {limit}")
    if sections.get("Name") and sections["Name"].split(":")[0].strip() != "Trackex":
        fail("docs/appstore/metadata.md: Name must start with Trackex")
    whats_new = sections.get("What's New", "")
    if len(whats_new) > WHATS_NEW_LIMIT:
        fail(f"docs/appstore/metadata.md: What's New is {len(whats_new)} characters, over {WHATS_NEW_LIMIT}")
    if mv and (not whats_new or listing_version != mv.group(1)):
        gap = (f"docs/appstore/metadata.md: What's New is for {listing_version or 'no version'}, not {mv.group(1)}, so the "
               "listing text is not confirmed against App Store Connect")
    keywords = sections.get("Keywords", "")
    if ", " in keywords:
        fail("docs/appstore/metadata.md: Keywords are comma-separated without spaces (spaces count against 100)")
    urls = read(os.path.join(root, "docs/legal/app-store-urls.md"))
    for field in ("Support URL", "Privacy Policy URL", "Marketing URL"):
        want = re.search(rf"(?m)^\| {field} \| (\S+) \|", urls)
        if not want:
            fail(f"docs/legal/app-store-urls.md: no {field} row")
        elif sections.get(field) != want.group(1):
            fail(f"docs/appstore/metadata.md: {field} must be {want.group(1)} (docs/legal/app-store-urls.md)")
    for path in (answers_path, os.path.join(appstore, "review-notes.md"), meta_path):
        if os.path.isfile(path) and re.search(r"\b\d{1,3}\.\d{4,}\s*,\s*-?\d{1,3}\.\d{4,}\b", read(path)):
            fail(f"{rel(path)}: holds what looks like coordinates")

if listing_only:
    listing_failures = [m for m in failures if m.startswith(("docs/appstore/metadata.md", "Config/Version.xcconfig: MARKETING_VERSION"))]
    for msg in listing_failures:
        print(f"FAIL: {msg}", file=sys.stderr)
    if gap:
        print(f"GAP: {gap}", file=sys.stderr)
    if not gap and not listing_failures:
        print(f"App Store listing: text for {mv.group(1)}")
    sys.exit(1 if listing_failures else 77 if gap else 0)

# ---- project.yml: targets, their source paths, package products and plist/entitlement paths ----
project = read(os.path.join(root, "project.yml"))
targets_text = project.split("\ntargets:\n", 1)[1].split("\nschemes:\n", 1)[0]
blocks = re.split(r"(?m)^  (\w+):\n", targets_text)[1:]
targets = {}
for name, body in zip(blocks[0::2], blocks[1::2]):
    kind = re.search(r"(?m)^    type: (\S+)", body).group(1)
    if kind not in ("application", "app-extension"):
        continue
    setting = lambda key: (re.search(rf"(?m)^\s+{key}: (\S+)", body) or [None, None])[1]
    sources = re.findall(r"(?m)^      - path: (\S+)", body)
    sources = [s for s in sources if s not in ("LICENSE", "NOTICE")]
    products = re.search(r"products: \[([^\]]*)\]", body)
    products = [p.strip() for p in products.group(1).split(",")] if products else []
    if body.count("CODE_SIGN_ENTITLEMENTS") > 1:
        fail(f"project.yml: {name} sets entitlements more than once (no Debug-only entitlements file)")
    targets[name] = {
        "bundle": setting("PRODUCT_BUNDLE_IDENTIFIER"),
        "plist": setting("INFOPLIST_FILE"),
        "entitlements": setting("CODE_SIGN_ENTITLEMENTS"),
        "sources": sources,
        "products": products,
        "type": kind,
        "platform": re.search(r"(?m)^    platform: (\S+)", body).group(1),
    }
expected = {"Trackex", "TrackexWatch", "TrackexWatchWidget"}
if set(targets) != expected:
    fail(f"project.yml: expected app targets {sorted(expected)}, found {sorted(targets)}")


# What the iPhone app sends to Magrathean's own servers (anonymous usage counts to Umami, crash reports and
# MetricKit diagnostics to GlitchTip, error-type counts), as (data type, purpose). The Watch app and widget send nothing.
COLLECTED_DATA = {
    ("NSPrivacyCollectedDataTypeProductInteraction", "NSPrivacyCollectedDataTypePurposeAnalytics"),
    ("NSPrivacyCollectedDataTypeCrashData", "NSPrivacyCollectedDataTypePurposeAppFunctionality"),
    ("NSPrivacyCollectedDataTypePerformanceData", "NSPrivacyCollectedDataTypePurposeAppFunctionality"),
    ("NSPrivacyCollectedDataTypeOtherDiagnosticData", "NSPrivacyCollectedDataTypePurposeAppFunctionality"),
}


def swift_files(target):
    paths = [os.path.join(root, s) for s in target["sources"]]
    # Every package product links TrackexCore; the products are the Sources/<name> directories.
    for product in set(target["products"]) | ({"TrackexCore"} if target["products"] else set()):
        paths.append(os.path.join(root, "Sources", product))
    files = []
    for p in paths:
        if p.endswith(".swift"):
            files.append(p)
        for dirpath, _, names in os.walk(p):
            files += [os.path.join(dirpath, n) for n in names if n.endswith(".swift")]
    return sorted(set(files))


def code_of(target):
    """The target's Swift code with comments removed, so doc comments naming an API do not count as a use."""
    out = []
    for f in swift_files(target):
        text = read(f)
        text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
        text = "\n".join(line.split("//", 1)[0] if "\"" not in line else re.sub(r"^\s*//.*", "", line)
                         for line in text.splitlines())
        out.append(text)
    return "\n".join(out)


# ---- protected APIs and the purpose strings they need ----
PURPOSE = [
    (r"\bCLLocationManager\b|\bCLLocationUpdate\b|\bCLMonitor\b", "NSLocationWhenInUseUsageDescription"),
    (r"requestAlwaysAuthorization|\bCLServiceSession\b.*always", "NSLocationAlwaysAndWhenInUseUsageDescription"),
    (r"\bHKHealthStore\b", "NSHealthShareUsageDescription"),
    (r"requestAuthorization\(toShare:\s*\[[^\]]", "NSHealthUpdateUsageDescription"),
    (r"\bAVCaptureDevice\b|\bAVCaptureSession\b|\bDataScannerViewController\b", "NSCameraUsageDescription"),
    (r"\bCMMotionActivityManager\b|\bCMPedometer\b|\bCMAltimeter\b|\bCMSensorRecorder\b", "NSMotionUsageDescription"),
    (r"\bNWBrowser\b|\bNetServiceBrowser\b|\bNWListener\b", "NSLocalNetworkUsageDescription"),
    (r"\bPHPhotoLibrary\b|\bPHPickerViewController\b.*requestAuthorization", "NSPhotoLibraryUsageDescription"),
    (r"\bCNContactStore\b", "NSContactsUsageDescription"),
    (r"\bAVAudioSession\b.*record|\bAVAudioRecorder\b", "NSMicrophoneUsageDescription"),
    (r"\bCBCentralManager\b|\bCBPeripheralManager\b", "NSBluetoothAlwaysUsageDescription"),
    (r"\bEKEventStore\b", "NSCalendarsFullAccessUsageDescription"),
]
BACKGROUND_LOCATION = r"allowsBackgroundLocationUpdates\s*=\s*true|\bCLBackgroundActivitySession\b"

# ---- required-reason APIs (Apple's list) and the reasons this project may declare ----
REASON_APIS = {
    "NSPrivacyAccessedAPICategoryUserDefaults": r"\bUserDefaults\b",
    "NSPrivacyAccessedAPICategorySystemBootTime": r"\bsystemUptime\b|\bmach_absolute_time\b|kern\.boottime",
    "NSPrivacyAccessedAPICategoryFileTimestamp":
        r"\.creationDate\b|\.modificationDate\b|creationDateKey|contentModificationDateKey|ModificationDateKey"
        r"|attributesOfItem|\bgetattrlist\b|\b[fl]?stat\(",
    "NSPrivacyAccessedAPICategoryDiskSpace":
        r"volume(Available|Total)Capacity|\bsystemFreeSize\b|\bsystemSize\b|\bstatv?fs\(",
    "NSPrivacyAccessedAPICategoryActiveKeyboards": r"\bactiveInputModes\b",
}


def expected_reasons(category, code):
    if category == "NSPrivacyAccessedAPICategoryUserDefaults":
        reasons = set()
        # Defaults of the app itself (CA92.1); an App Group suite shared with the watch app or widget (1C8F.1).
        if re.search(r"UserDefaults\.standard|UserDefaults\s*=\s*\.standard|UserDefaults\(\)", code):
            reasons.add("CA92.1")
        if re.search(r"UserDefaults\(suiteName:", code):
            reasons.add("1C8F.1")
        return reasons or {"CA92.1"}
    if category == "NSPrivacyAccessedAPICategorySystemBootTime":
        return {"35F9.1"}  # elapsed time between in-app events: restart and relaunch detection
    return None  # any reason, but the category must be declared


def placeholder(text):
    return (not text.strip() or len(text.strip()) < 20 or not text.strip().endswith(".")
            or re.search(r"TODO|TBD|placeholder|lorem|\$\(", text, re.I))


ios_bundle = targets.get("Trackex", {}).get("bundle")
def declared_reasons(manifest):
    return {entry.get("NSPrivacyAccessedAPIType"): set(entry.get("NSPrivacyAccessedAPITypeReasons", []))
            for entry in manifest.get("NSPrivacyAccessedAPITypes", [])}


# App Store Connect checks the container app's Info.plist for every purpose string an embedded
# target needs (ITMS-90683 named NSMotionUsageDescription, used only by the Watch app).
_ios_info = load_plist(os.path.join(root, targets.get("Trackex", {}).get("plist") or "missing")) or {}
for _name, _t in sorted(targets.items()):
    if _name == "Trackex" or not _t.get("plist"):
        continue
    for _key in (load_plist(os.path.join(root, _t["plist"])) or {}):
        if _key.endswith("UsageDescription") and _key not in _ios_info:
            fail(f"{_t['plist']}: {_key} is not also in the iPhone app's Info.plist (ITMS-90683)")


manifests = {}
for name, t in sorted(targets.items()):
    code = code_of(t)
    directory = os.path.dirname(t["plist"] or "")
    plist_path = os.path.join(root, t["plist"] or "missing")
    info = load_plist(plist_path) or {}
    where = rel(plist_path)

    for key, value in (("CFBundleShortVersionString", "$(MARKETING_VERSION)"),
                       ("CFBundleVersion", "$(CURRENT_PROJECT_VERSION)"),
                       ("TrackexCommit", "$(TRACKEX_COMMIT)"),
                       ("CFBundleIdentifier", "$(PRODUCT_BUNDLE_IDENTIFIER)")):
        if info.get(key) != value:
            fail(f"{where}: {key} must be {value}")
    if info.get("CFBundleDisplayName") != "Trackex":
        fail(f"{where}: CFBundleDisplayName must be Trackex")

    for key, text in info.items():
        if key.endswith("UsageDescription") and (not isinstance(text, str) or placeholder(text)):
            fail(f"{where}: {key} is empty, a placeholder or not a full sentence")
    for pattern, key in PURPOSE:
        if re.search(pattern, code) and key not in info:
            fail(f"{where}: the code uses an API that needs {key}")
    if "NSBonjourServices" in info and "NSLocalNetworkUsageDescription" not in info:
        fail(f"{where}: NSBonjourServices needs NSLocalNetworkUsageDescription")
    if re.search(BACKGROUND_LOCATION, code) and "location" not in info.get("UIBackgroundModes", []):
        fail(f"{where}: background location updates need UIBackgroundModes location")
    if "location" in info.get("UIBackgroundModes", []) and "NSLocationAlwaysAndWhenInUseUsageDescription" not in info:
        fail(f"{where}: UIBackgroundModes location needs NSLocationAlwaysAndWhenInUseUsageDescription")

    if name == "Trackex":
        if info.get("ITSAppUsesNonExemptEncryption") is not False:
            fail(f"{where}: ITSAppUsesNonExemptEncryption must be false (HTTPS only; docs/legal/app-store-urls.md)")
        if "NSLocalNetworkUsageDescription" not in info:
            fail(f"{where}: NSLocalNetworkUsageDescription is needed to reach a hub on the local network")
    if name == "TrackexWatch":
        if info.get("WKApplication") is not True:
            fail(f"{where}: WKApplication must be true")
        if info.get("WKCompanionAppBundleIdentifier") != ios_bundle:
            fail(f"{where}: WKCompanionAppBundleIdentifier must be {ios_bundle}")
    if name == "TrackexWatchWidget":
        if info.get("NSExtension", {}).get("NSExtensionPointIdentifier") != "com.apple.widgetkit-extension":
            fail(f"{where}: NSExtension.NSExtensionPointIdentifier must be com.apple.widgetkit-extension")

    # Entitlements: release-safe only.
    ent_path = os.path.join(root, t["entitlements"] or "missing")
    ent = load_plist(ent_path) or {}
    for key, bad in (("get-task-allow", None), ("com.apple.security.get-task-allow", None),
                     ("aps-environment", "development"),
                     ("com.apple.developer.icloud-container-environment", "Development")):
        if key in ent and (bad is None or ent[key] == bad or (isinstance(ent[key], list) and bad in ent[key])):
            fail(f"{rel(ent_path)}: Debug-only entitlement {key}")
    if ent.get("com.apple.developer.healthkit") and "NSHealthShareUsageDescription" not in info:
        fail(f"{rel(ent_path)}: HealthKit entitlement without NSHealthShareUsageDescription")
    if ent.get("com.apple.developer.healthkit") and "NSHealthUpdateUsageDescription" not in info:
        fail(f"{rel(ent_path)}: HealthKit entitlement without NSHealthUpdateUsageDescription (App Store Connect rejects the upload, ITMS-90683)")
    if re.search(r"\bHKHealthStore\b", code) and not ent.get("com.apple.developer.healthkit"):
        fail(f"{rel(ent_path)}: the code uses HealthKit without the HealthKit entitlement")

    # Privacy manifest, beside the Info.plist so XcodeGen copies it into the bundle's resources.
    man_path = os.path.join(root, directory, "PrivacyInfo.xcprivacy")
    man = load_plist(man_path)
    if man is None:
        continue
    manifests[name] = man
    mw = rel(man_path)
    if directory not in t["sources"]:
        fail(f"{mw}: {directory} is not a source path of {name} in project.yml, so the manifest is not copied")
    if man.get("NSPrivacyTracking") is not False:
        fail(f"{mw}: NSPrivacyTracking must be false")
    if man.get("NSPrivacyTrackingDomains", []) != []:
        fail(f"{mw}: NSPrivacyTrackingDomains must be empty")
    declared_data = set()
    for entry in man.get("NSPrivacyCollectedDataTypes", []):
        if entry.get("NSPrivacyCollectedDataTypeLinked") is not False or entry.get("NSPrivacyCollectedDataTypeTracking") is not False:
            fail(f"{mw}: {entry.get('NSPrivacyCollectedDataType', '?')} must be not linked to the user and not used for tracking")
        for purpose in entry.get("NSPrivacyCollectedDataTypePurposes", []):
            declared_data.add((entry.get("NSPrivacyCollectedDataType"), purpose))
    wanted_data = COLLECTED_DATA if name == "Trackex" else set()
    if declared_data != wanted_data:
        fail(f"{mw}: NSPrivacyCollectedDataTypes declares {sorted(declared_data)}, expected {sorted(wanted_data)}"
             + ("" if name == "Trackex" else " (this target sends nothing)"))
    declared = declared_reasons(man)
    for category, pattern in REASON_APIS.items():
        used = re.search(pattern, code) is not None
        if used and category not in declared:
            fail(f"{mw}: the code uses {category} but the manifest does not declare it")
        elif not used and category in declared:
            fail(f"{mw}: declares {category} but the code does not use it")
        elif used:
            want = expected_reasons(category, code)
            if not declared[category]:
                fail(f"{mw}: {category} has no reason")
            elif want is not None and declared[category] != want:
                fail(f"{mw}: {category} reasons {sorted(declared[category])}, expected {sorted(want)}")
    for category in declared:
        if category not in REASON_APIS:
            fail(f"{mw}: unknown API category {category}")

if gap and candidate:
    fail(gap)
elif gap:
    print(f"GAP: {gap}", file=sys.stderr)

# ---- the store pictures against the screens as they are now ----
SCREENS = {"iphone": ["App/iOS", "Sources/TrackexUI"], "watch": ["App/Watch"]}


def git_out(*arguments):
    """What Git prints, or None when it fails."""
    result = subprocess.run(["git", "-C", root, *arguments], capture_output=True, text=True)
    return result.stdout if result.returncode == 0 else None


def linked_sources(folders):
    """The files outside `folders` that Swift links in them lead to. Git compares a link by its path alone, so a change
    to the file behind it does not show in the folder of the link."""
    found = set()

    def unread(what):
        print(f"GAP: docs/appstore/screenshots: {what} cannot be read here, so a change to the file behind it is not named",
              file=sys.stderr)

    listing = git_out("ls-tree", "-r", "-z", "HEAD", "--", *folders)
    if listing is None:
        unread(f"the links in {', '.join(folders)}")
    entries = (listing or "").split("\0")
    links = [e.split("\t", 1)[1] for e in entries if e.startswith("120000 ") and e.endswith(".swift")]
    while links:
        link = links.pop()
        path = git_out("cat-file", "blob", f"HEAD:{link}")
        if path is None:  # A partial clone may not hold it.
            unread(f"the link {link}")
            continue
        target = os.path.normpath(os.path.join(os.path.dirname(link), path))
        entry = "" if target.startswith(("/", "..")) else git_out("ls-tree", "-z", "HEAD", "--", target)
        if entry is None:
            unread(f"the target of the link {link}")
            continue
        if target not in found and entry.startswith(("100", "120000 ")):
            found.add(target)
            if entry.startswith("120000 "):
                links.append(target)
    return sorted(found)


receipts_path = os.path.join(appstore, "screenshots/receipts.json")
if os.path.isfile(receipts_path):
    captures = {}
    watched = {kind: folders + linked_sources(folders) for kind, folders in SCREENS.items()}
    for shot in json.loads(read(receipts_path))["screenshots"]:
        captures.setdefault((shot["kind"], shot["commit"]), []).append(shot["scene"])
    for (kind, commit), scenes in sorted(captures.items()):
        # "+changes" marks a capture from uncommitted work; the commit under it is the nearest one on record.
        diff = subprocess.run(["git", "-C", root, "diff", "--name-only", commit.removesuffix("+changes"), "HEAD", "--",
                               *watched[kind]], capture_output=True, text=True)
        changed = [f for f in diff.stdout.splitlines() if f.endswith(".swift")]
        what = f"docs/appstore/screenshots: {len(scenes)} {kind} picture(s) taken from {commit}"
        if diff.returncode != 0:
            print(f"GAP: {what}, a commit this repository does not hold: compare them with the app by eye", file=sys.stderr)
        elif changed:
            print(f"GAP: {what}, and {len(changed)} file(s) of the screens changed since: {', '.join(changed)}", file=sys.stderr)

# ---- optional: the built archive and its privacy report ----
if archive:
    apps = os.path.join(archive, "Products/Applications")
    found = []
    for dirpath, dirnames, names in os.walk(apps):
        if "PrivacyInfo.xcprivacy" in names:
            found.append(os.path.join(dirpath, "PrivacyInfo.xcprivacy"))
    bundles = sorted({os.path.relpath(os.path.dirname(p), apps) for p in found})
    product_bundles = {
        "Trackex.app": "Trackex",
        "Trackex.app/Watch/TrackexWatch.app": "TrackexWatch",
        "Trackex.app/Watch/TrackexWatch.app/PlugIns/TrackexWatchWidget.appex": "TrackexWatchWidget",
    }
    for need in product_bundles:
        if need not in bundles:
            fail(f"archive: {need} has no PrivacyInfo.xcprivacy")
    app_info = load_plist(os.path.join(apps, "Trackex.app/Info.plist")) or {}
    if mv and app_info.get("CFBundleShortVersionString") != mv.group(1):
        fail(f"archive: Trackex.app version {app_info.get('CFBundleShortVersionString')}, expected {mv.group(1)}")
    if app_info.get("ITSAppUsesNonExemptEncryption") is not False:
        fail("archive: Trackex.app Info.plist lacks ITSAppUsesNonExemptEncryption = false")
    lines = ["# Privacy report", "", f"Archive: `{os.path.basename(archive.rstrip('/'))}`, "
             f"version {app_info.get('CFBundleShortVersionString')} ({app_info.get('CFBundleVersion')}).", "",
             "| Bundle | Tracking | Collected data types | Required-reason APIs |", "|---|---|---|---|"]
    if candidate:
        commit, build = candidate
        receipts = [f"Candidate commit `{commit}`, build {build}.", "",
                      "| Product | Executable SHA-256 |", "|---|---|"]
        for bundle, name in product_bundles.items():
            directory = os.path.join(apps, bundle)
            info = load_plist(os.path.join(directory, "Info.plist")) or {}
            expected = {"CFBundleIdentifier": targets[name]["bundle"], "CFBundleVersion": build,
                        "CFBundleShortVersionString": mv.group(1) if mv else None, "TrackexCommit": commit}
            for key, value in expected.items():
                if info.get(key) != value:
                    fail(f"archive: {bundle} {key} does not match the candidate")
            executable = info.get("CFBundleExecutable")
            if not isinstance(executable, str) or not executable or os.path.basename(executable) != executable:
                fail(f"archive: {bundle} missing executable name")
                continue
            path = os.path.join(directory, executable)
            if not os.path.isfile(path) or not os.access(path, os.X_OK) or not os.path.getsize(path):
                fail(f"archive: {bundle} missing or empty executable")
                continue
            digest = hashlib.sha256()
            with open(path, "rb") as binary:
                for chunk in iter(lambda: binary.read(1024 * 1024), b""):
                    digest.update(chunk)
            receipts.append(f"| {name} | {digest.hexdigest()} |")
        lines[2:2] = receipts + [""]
    for path in sorted(found):
        man = load_plist(path) or {}
        bundle = os.path.relpath(os.path.dirname(path), apps)
        target = product_bundles.get(bundle)
        if target in manifests and declared_reasons(man) != declared_reasons(manifests[target]):
            fail(f"archive: {bundle} required-reason API declarations differ from the source manifest")
        apis = "; ".join(
            f"{e.get('NSPrivacyAccessedAPIType', '?').replace('NSPrivacyAccessedAPICategory', '')} "
            f"({', '.join(e.get('NSPrivacyAccessedAPITypeReasons', []))})"
            for e in man.get("NSPrivacyAccessedAPITypes", [])) or "none"
        collected = ", ".join(c.get("NSPrivacyCollectedDataType", "?") for c in man.get("NSPrivacyCollectedDataTypes", []))
        lines.append(f"| {bundle} | "
                     f"{'yes' if man.get('NSPrivacyTracking') else 'no'} | {collected or 'none'} | {apis} |")
        if man.get("NSPrivacyTracking"):
            fail(f"archive: {os.path.relpath(path, apps)} declares tracking")
        if target in manifests and man.get("NSPrivacyCollectedDataTypes") != manifests[target].get("NSPrivacyCollectedDataTypes"):
            fail(f"archive: {bundle} collected data types differ from the source manifest")
    text = "\n".join(lines) + "\n"
    print(text)
    if report and not failures:
        with open(report, "w", encoding="utf-8") as f:
            f.write(text)

if failures:
    for msg in failures:
        print(f"FAIL: {msg}", file=sys.stderr)
    print(f"App Store readiness: {len(failures)} problem(s)", file=sys.stderr)
    sys.exit(1)
print(f"App Store readiness: ok ({', '.join(sorted(manifests))}; version {mv.group(1) if mv else '?'})")
PY
