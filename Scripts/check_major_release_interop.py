#!/usr/bin/env python3
"""Check signed candidate interoperability for the selected product release."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

from validate_product_release_evidence_log import AUTHENTICATED_SESSION_SUITES, PQC_SUITES
import check_apple_upgrade_interop as apple_interop

FILES = ("mac-android-interop-macos.json", "mac-android-interop-android.json")
VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
TAG = re.compile(rf"macos-v({VERSION})-build-([1-9][0-9]*)")
SHA = re.compile(r"[0-9a-f]{64}")
REF = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}")
# The first public beta in this distribution line has no supported predecessor.
FIRST_BETA = "0.1.0-beta.1"
BETA_VERSION = FIRST_BETA.split("-", 1)[0]


def require(condition, message):
    if not condition:
        raise ValueError(message)


def version(value):
    require(isinstance(value, str) and re.fullmatch(VERSION, value), "invalid marketing version")
    return tuple(map(int, value.split(".")))


def image(obj, platform, *, current_only=False):
    require(isinstance(obj, dict) and set(obj) == {"version", "build", "image"}, "invalid installed image")
    if current_only:
        versions = (BETA_VERSION, FIRST_BETA) if platform == "android" else (BETA_VERSION,)
        require(obj["version"] in versions, "installed image is from another release line")
    else:
        version(obj["version"])
    require(isinstance(obj["build"], str) and re.fullmatch(r"[1-9][0-9]*", obj["build"]), "invalid build")
    length = 40 if platform == "macos" else 64
    require(isinstance(obj["image"], str) and re.fullmatch(rf"[0-9a-f]{{{length}}}", obj["image"]), "invalid image identity")


def content(record, size, digest):
    count = record[size]
    checksum = record[digest]
    require(type(count) is int and count > 0 and isinstance(checksum, str) and SHA.fullmatch(checksum),
            "missing file length or SHA-256")
    return count, checksum


def endpoint(raw, platform, *, current_only=False):
    require(len(raw) <= 1024 * 1024, "interop capture exceeds size limit")
    doc = json.loads(raw, object_pairs_hook=apple_interop.unique_object)
    fields = {"schemaVersion", "platform", "candidate", "runs", "firstPairing" if current_only else "previous"}
    require(isinstance(doc, dict) and set(doc) == fields,
            "invalid interop capture fields")
    require(type(doc["schemaVersion"]) is int and doc["schemaVersion"] == (2 if current_only else 1) and doc["platform"] == platform,
            "wrong capture platform or schema")
    new = doc["candidate"]
    image(new, platform, current_only=current_only)
    if not current_only:
        old = doc["previous"]
        image(old, platform)
        if platform != "android" or old != new:
            require(version(old["version"]) < version(new["version"]) and old["image"] != new["image"],
                    "mixed-version testing requires distinct, ordered product versions and signed images")
    counts = (6,) if current_only else (4, 6)
    require(isinstance(doc["runs"], list) and len(doc["runs"]) in counts, "invalid physical session count")
    suites = AUTHENTICATED_SESSION_SUITES if current_only else PQC_SUITES
    by_transfer = {}
    for row in doc["runs"]:
        fields = {"transfer", "transport", "localImage", "peerImage", "localIdentity", "peerIdentity",
                  "suite", "direction", "bytes", "sha256"}
        require(isinstance(row, dict) and row.get("direction") in ("send", "receive"), "invalid transfer direction")
        if row["direction"] == "send":
            fields |= {"ackBytes", "ackSha256"}
        if current_only:
            fields |= {"issuer", "connectionAttempts", "pairingPrompts"}
            if row["direction"] == "send":
                fields.add("sendAttempts")
        require(set(row) == fields, "invalid endpoint evidence fields")
        if current_only:
            require(row["localImage"] == new["image"] and
                    ((row["transport"] == "p2p" and row["issuer"] == "none") or
                     (row["transport"] == "webrtc" and row["issuer"] in ("macos", "android"))),
                    "wrong current image, route or invitation issuer")
            for field, expected in (("connectionAttempts", 1), ("pairingPrompts", 0), ("sendAttempts", 1)):
                if field in fields:
                    require(type(row[field]) is int and row[field] == expected,
                            "current pairing or transfer required another attempt")
        ref = row["transfer"]
        require(isinstance(ref, str) and REF.fullmatch(ref) and ref not in by_transfer, "invalid or reused transfer reference")
        require(row["transport"] in ("p2p", "webrtc") and row["suite"] in suites, "missing authenticated PQC route")
        require(all(isinstance(row[k], str) and SHA.fullmatch(row[k]) for k in ("localIdentity", "peerIdentity"))
                and row["localIdentity"] != row["peerIdentity"], "invalid authenticated peer identities")
        observed = content(row, "bytes", "sha256")
        if row["direction"] == "send":
            require(content(row, "ackBytes", "ackSha256") == observed, "sender did not verify a matching remote receipt")
        by_transfer[ref] = row
    return doc, by_transfer


def validate_pair(files, candidate, *, current_only=False):
    mac, mac_runs = endpoint(files[FILES[0]], "macos", current_only=current_only)
    android, android_runs = endpoint(files[FILES[1]], "android", current_only=current_only)
    product = candidate["product"]
    require(mac["candidate"] == {"version": product["version"], "build": product["build"], "image": product["cdHash"]},
            "tested Mac does not match the signed release candidate")
    require(mac_runs.keys() == android_runs.keys(), "endpoints did not observe the same six transfers")
    if current_only:
        endpoints = ("macos", "android")
        expected = {(route, issuer, sender) for sender in endpoints
                    for route, issuer in (("p2p", "none"), ("webrtc", "macos"), ("webrtc", "android"))}
        for local, peer in ((mac, android), (android, mac)):
            apple_interop.validate_first_pairing(local["firstPairing"], local["candidate"]["image"],
                peer["candidate"]["image"], local["runs"][0], endpoints)
        require(mac["firstPairing"]["rejectingEndpoint"] == android["firstPairing"]["rejectingEndpoint"],
                "endpoints disagree about the pairing rejection")
    else:
        expected = {(route, mac[m]["image"], android[a]["image"]) for route in ("p2p", "webrtc")
                    for m, a in (("candidate", "candidate"), ("candidate", "previous"), ("previous", "candidate"))}
    observed = set()
    identities = set()
    for ref, left in mac_runs.items():
        right = android_runs[ref]
        require(left["localImage"] == right["peerImage"] and left["peerImage"] == right["localImage"]
                and left["localIdentity"] == right["peerIdentity"] and left["peerIdentity"] == right["localIdentity"],
                "reported builds or authenticated identities disagree")
        require(left["transport"] == right["transport"] and left["suite"] == right["suite"]
                and left["direction"] != right["direction"]
                and content(left, "bytes", "sha256") == content(right, "bytes", "sha256"),
                "receiver readback and sender receipt do not describe the same delivery")
        if current_only:
            require(left["issuer"] == right["issuer"], "endpoints disagree about the invitation issuer")
            identities.add((left["localIdentity"], right["localIdentity"]))
            observed.add((left["transport"], left["issuer"], "macos" if left["direction"] == "send" else "android"))
        else:
            observed.add((left["transport"], left["localImage"], right["localImage"]))
    if current_only:
        require(len(identities) == 1, "the original pair of devices changed")
    require(observed == expected and len(mac_runs) == len(expected), "missing same-version or mixed-version P2P / WebRTC coverage")
    return mac.get("previous")


def published_baseline(lines):
    releases = []
    for line in lines:
        tag, _, digest = line.strip().partition("\t")
        match = TAG.fullmatch(tag)
        if match:
            releases.append((*match.groups(), digest))
    require(releases, "published macOS baseline unavailable; cannot classify a release")
    return max(releases, key=lambda item: (version(item[0]), int(item[1])))


def check(directory, candidate, published_tags, *, require_matrix=False):
    current_version = version(candidate["product"]["version"])
    previous_version, previous_build, _ = published_baseline(published_tags)
    stable_version = version(previous_version)
    require(current_version >= stable_version,
            "candidate distribution version is older than the published stable version; "
            "installed Macs would not receive this update")
    if current_version == stable_version:
        build = candidate["product"]["build"]
        require(isinstance(build, str) and re.fullmatch(r"[1-9][0-9]*", build), "invalid candidate build")
        require(int(build) >= int(previous_build), "candidate is older than the published stable build")
    major = require_matrix or current_version[0] > stable_version[0]
    paths = [directory / name for name in FILES]
    if not major and not any(path.exists() for path in paths):
        return False
    require(all(path.is_file() and not path.is_symlink() and path.stat().st_size <= 1024 * 1024 for path in paths),
            "both protected physical interop captures are required")
    previous = validate_pair({p.name: p.read_bytes() for p in paths}, candidate)
    require((previous["version"], previous["build"]) == (previous_version, previous_build),
            "mixed-version results do not use the current published Mac baseline")
    return True


def validate_first_beta(files, candidate):
    """Check paired physical evidence against the new line's signed candidate and IPA."""
    from ios_physical_release_acceptance import validate_archive_binding

    require(candidate["product"]["version"] == BETA_VERSION, "first beta requires a signed 0.1.0 Mac")
    manifest = json.loads(files["release-acceptance.json"], object_pairs_hook=apple_interop.unique_object)
    binding = validate_archive_binding(manifest["iosReleaseArchive"])
    require(binding["releaseVersion"] == BETA_VERSION, "first beta requires a signed 0.1.0 iOS archive")
    validate_pair(files, candidate, current_only=True)
    apple_interop.validate(files, current_mac=candidate["product"]["cdHash"], previous_mac=None,
                           current_ipad=binding["releaseTestingIpaSha256"])


def check_first_beta(directory, candidate, inventory, android_signers):
    names = (*FILES, *apple_interop.FILES, "release-acceptance.json")
    captures = {}
    for name in names:
        path = directory / name
        require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 1024 * 1024,
                f"missing or invalid beta evidence: {name}")
        captures[name] = path.read_bytes()
    validate_first_beta(captures, candidate)
    require(inventory is not None, "the approved candidate APK and signer are required for beta qualification")
    verify_android_packages(directory, inventory, android_signers, current_only=True)


def verify_android_packages(directory, inventory, trusted_signers, *, current_only=False):
    """Bind the Android side to the approved distribution inputs on the protected runner."""
    valid_signers = {value.strip().lower() for value in trusted_signers.split(",")}
    require(valid_signers and all(SHA.fullmatch(x) for x in valid_signers), "trusted Android release signers are required")
    capture = json.loads((directory / FILES[1]).read_bytes())
    for role in (("candidate",) if current_only else ("candidate", "previous")):
        apk = inventory / (role + ".apk")
        require(apk.is_file() and not apk.is_symlink(), f"missing approved {role} distribution APK")
        signatures = subprocess.check_output(["apksigner", "verify", "--print-certs", apk], text=True)
        actual = re.findall(r"^(?:Signer #\d+|V[0-9.]+ Signer:) certificate SHA-256 digest: ([0-9a-f]{64})$", signatures, re.M)
        require(actual and set(actual) <= valid_signers, "unexpected Android distribution signer")
        metadata = subprocess.check_output(["aapt", "dump", "badging", apk], text=True)
        package = re.search(r"^package: name='com\.skybridge\.compass' versionCode='([0-9]+)' versionName='([^']+)'", metadata, re.M)
        require(package is not None, "unexpected Android application ID or release metadata")
        with apk.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        require(capture[role] == {"version": package[2], "build": package[1], "image": digest},
                f"installed Android {role} differs from the approved APK")


def verify_published_mac(directory, inventory, release_digest, current_product):
    dmg = inventory / "previous-macos.dmg"
    require(re.fullmatch(r"sha256:[0-9a-f]{64}", release_digest), "published Mac DMG has no immutable digest")
    require(dmg.is_file() and not dmg.is_symlink(), "missing previous published Mac DMG")
    with dmg.open("rb") as stream:
        require("sha256:" + hashlib.file_digest(stream, "sha256").hexdigest() == release_digest,
                "previous Mac DMG differs from the published release asset")
    expected = json.loads((directory / FILES[0]).read_bytes())["previous"]
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", tmp, dmg], check=True,
                       stdout=subprocess.DEVNULL)
        try:
            apps = list(Path(tmp).glob("*.app"))
            require(len(apps) == 1 and not apps[0].is_symlink(), "previous DMG must contain one signed app")
            app = apps[0]
            subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
            details = subprocess.check_output(["codesign", "-dvvv", app], stderr=subprocess.STDOUT, text=True)
            signature = dict(line.split("=", 1) for line in details.splitlines() if "=" in line)
            with (app / "Contents/Info.plist").open("rb") as stream:
                info = plistlib.load(stream)
            require(info.get("CFBundleIdentifier") == current_product["bundleIdentifier"]
                    and signature.get("TeamIdentifier") == current_product["teamIdentifier"],
                    "wrong Mac product or distribution team")
            require(expected == {"version": info.get("CFBundleShortVersionString"), "build": info.get("CFBundleVersion"),
                                 "image": signature.get("CDHash")}, "tested previous Mac differs from the published image")
        finally:
            subprocess.run(["hdiutil", "detach", tmp], check=True, stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence-dir", required=True, type=Path)
    parser.add_argument("--candidate", required=True, type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--published-tags", type=Path)
    mode.add_argument("--qualification-release", choices=[FIRST_BETA],
                      help="qualify the first beta using signed same-release products")
    parser.add_argument("--require-matrix", action="store_true", help="designated major milestone even within one major version")
    parser.add_argument("--product-inventory", type=Path, help="protected directory of signed products required by the selected release")
    parser.add_argument("--android-signers", default="", help="comma-separated approved SHA-256 certificate digests")
    args = parser.parse_args()
    try:
        candidate = json.loads(args.candidate.read_bytes())
        if args.qualification_release == FIRST_BETA:
            check_first_beta(args.evidence_dir, candidate, args.product_inventory, args.android_signers)
            print(f"Signed same-release physical interoperability verified for {FIRST_BETA}")
            sys.exit(0)
        published = args.published_tags.read_text().splitlines()
        checked = check(args.evidence_dir, candidate, published, require_matrix=args.require_matrix)
        require_apple = (args.require_matrix or version(candidate["product"]["version"])[0] > version(published_baseline(published)[0])[0]
                         or any((args.evidence_dir / name).exists() for name in apple_interop.FILES))
        if require_apple:
            from ios_physical_release_acceptance import validate_archive_binding
            from ios_release_archive_identity import load_identity, validate_release_testing_ipa
            manifest = json.loads((args.evidence_dir / "release-acceptance.json").read_bytes())
            binding = validate_archive_binding(manifest["iosReleaseArchive"])
            mac_capture = json.loads((args.evidence_dir / FILES[0]).read_bytes())
            previous_ipad = apple_interop.validate(apple_interop.read_captures(args.evidence_dir),
                current_mac=candidate["product"]["cdHash"], previous_mac=mac_capture["previous"]["image"],
                current_ipad=binding["releaseTestingIpaSha256"])
            if args.product_inventory is not None:
                identity = load_identity(args.product_inventory / "previous-ipad-archive-identity.json")
                validate_release_testing_ipa(identity, args.product_inventory / "previous-ipad.ipa")
                require(identity["releaseTestingIpaSha256"] == previous_ipad, "previous iPad differs from approved signed IPA")
        if checked and args.product_inventory is not None:
            verify_android_packages(args.evidence_dir, args.product_inventory, args.android_signers)
            verify_published_mac(args.evidence_dir, args.product_inventory, published_baseline(published)[2], candidate["product"])
    except (ValueError, TypeError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Major-release interop gate failed: {exc}")
    print("Physical mixed-version matrix verified" if checked else "Same major as previously published")
