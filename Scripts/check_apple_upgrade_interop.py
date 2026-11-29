"""Validate the independent Mac and iPad receipts for the supported release combinations."""

import json
import re

from validate_product_release_evidence_log import AUTHENTICATED_SESSION_SUITES, PQC_SUITES


FILES = ("mac-ipad-interop-macos.json", "mac-ipad-interop-ipados.json")
TRANSFER_FILES = ("mac-ipad-transfers-macos.json", "mac-ipad-transfers-ipados.json")
PLATFORMS = ("macos", "ipados")
UUID = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}")
DIGEST = re.compile(r"[a-f0-9]{64}")
CDHASH = re.compile(r"[a-f0-9]{40}")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def unique_object(items):
    result = dict(items)
    require(len(result) == len(items), "duplicate fields in Apple evidence")
    return result


def endpoint(data, platform, *, current_only=False):
    doc = json.loads(data, object_pairs_hook=unique_object)
    roles = ("current",) if current_only else ("current", "previous")
    require(isinstance(doc, dict) and set(doc) == {"schemaVersion", "platform", "runs", *roles} and
            type(doc["schemaVersion"]) is int and doc["schemaVersion"] == (2 if current_only else 1) and
            doc["platform"] == platform, "invalid Apple capture header")
    pattern = CDHASH if platform == "macos" else DIGEST
    require(all(isinstance(doc[role], str) and pattern.fullmatch(doc[role]) for role in roles),
            "invalid signed Apple image")
    require(isinstance(doc["runs"], list) and 0 < len(doc["runs"]) <= 18, "invalid Apple transfer count")
    suites = AUTHENTICATED_SESSION_SUITES if current_only else PQC_SUITES
    runs = {}
    for row in doc["runs"]:
        require(isinstance(row, dict), "invalid Apple transfer record")
        sending = row.get("direction") == "send"
        fields = {"transfer", "localImage", "peerImage", "localIdentity", "peerIdentity", "direction",
                  "transport", "issuer", "suite", "connectionAttempts", "pairingPrompts", "bytes", "sha256"}
        fields |= {"verifiedReceipt", "sendAttempts", "sourceBytes", "sourceSha256"} if sending else {"readbackBytes", "readbackSha256"}
        require(set(row) == fields and row["direction"] in ("send", "receive"), "invalid Apple transfer fields")
        ref = row["transfer"]
        require(isinstance(ref, str) and UUID.fullmatch(ref) and ref not in runs, "duplicate or invalid Apple transfer ID")
        require(any(row["localImage"] == doc[role] for role in roles) and row["localIdentity"] != row["peerIdentity"] and
                all(isinstance(row[k], str) and DIGEST.fullmatch(row[k]) for k in ("localIdentity", "peerIdentity", "sha256")),
                "unbound Apple peer, payload or image")
        require(row["suite"] in suites and type(row["connectionAttempts"]) is int and row["connectionAttempts"] == 1 and
                type(row["pairingPrompts"]) is int and row["pairingPrompts"] == 0, "PQC cold reconnect failed or needed user approval")
        require((row["transport"] == "p2p" and row["issuer"] == "none") or
                (row["transport"] == "webrtc" and row["issuer"] in PLATFORMS), "wrong Apple route or invitation issuer")
        size_field, hash_field = ("sourceBytes", "sourceSha256") if sending else ("readbackBytes", "readbackSha256")
        require(type(row["bytes"]) is int and row["bytes"] > 0 and type(row[size_field]) is int and row[size_field] == row["bytes"]
                and row[hash_field] == row["sha256"], "Apple source, receipt or physical readback disagrees")
        if sending:
            require(row["verifiedReceipt"] is True and type(row["sendAttempts"]) is int and row["sendAttempts"] == 1,
                    "unconfirmed or repeated Apple send")
        runs[ref] = row
    return doc, runs


def validate_matrix(files, *, current_mac, previous_mac, current_ipad, require_ipad_p2p_first=False):
    mac, mac_runs = endpoint(files[FILES[0]], "macos", current_only=previous_mac is None)
    pad, pad_runs = endpoint(files[FILES[1]], "ipados", current_only=previous_mac is None)
    require((mac["current"], mac.get("previous"), pad["current"]) == (current_mac, previous_mac, current_ipad),
            "Apple evidence belongs to other signed products")
    require(mac_runs.keys() == pad_runs.keys(), "Apple endpoint transfers do not match")
    required_pairs = {(current_mac, current_ipad)}
    if previous_mac is not None:
        require(current_mac != previous_mac, "public Mac baseline and candidate are the same image")
        required_pairs.update(((current_mac, pad["previous"]), (previous_mac, current_ipad)))
    expected = {(a, b, route, issuer, sender) for a, b in required_pairs for sender in PLATFORMS
                for route, issuer in (("p2p", "none"), ("webrtc", "macos"), ("webrtc", "ipados"))}
    observed = set()
    peers = set()
    for ref, left in mac_runs.items():
        right = pad_runs[ref]
        require(left["localImage"] == right["peerImage"] and left["peerImage"] == right["localImage"] and
                left["localIdentity"] == right["peerIdentity"] and left["peerIdentity"] == right["localIdentity"],
                "Apple cross-version transmission changed device or signed image")
        require(left["direction"] != right["direction"] and
                all(left[k] == right[k] for k in ("transport", "issuer", "suite", "bytes", "sha256")),
                "Apple file readback disagrees with authenticated sender receipt")
        peers.add((left["localIdentity"], right["localIdentity"]))
        observed.add((left["localImage"], right["localImage"], left["transport"], left["issuer"],
                      "macos" if left["direction"] == "send" else "ipados"))
    require(len(peers) == 1 and observed == expected and len(mac_runs) == len(expected),
            "missing distinct Apple upgrade orders, issuers, directions or original peer")
    if require_ipad_p2p_first:
        mac_first = next(row for row in mac_runs.values() if row["transport"] == "p2p")
        ipad_first = next(row for row in pad_runs.values() if row["transport"] == "p2p")
        require(ipad_first["direction"] == "send" and mac_first["transfer"] == ipad_first["transfer"],
                "both endpoints must observe the iPad sending the first cold P2P transfer")
    return pad.get("previous")


def validate_first_pairing(first, local, peer, transfer, platforms):
    require(isinstance(first, dict) and set(first) == {
        "localImage", "peerImage", "localIdentity", "peerIdentity", "sixDigitsCompared",
        "rejectingEndpoint", "trustBeforeReject", "trustAfterReject", "rememberedBeforeReject",
        "rememberedAfterReject", "sessionAdmittedAfterReject", "rememberedAfterMutualMatch"
    }, "invalid first-pairing evidence")
    require(first["localImage"] == local and first["peerImage"] == peer and
            all(first[k] == transfer[k] for k in ("localIdentity", "peerIdentity")),
            "first pairing belongs to different devices or images")
    require(first["sixDigitsCompared"] is True and first["rejectingEndpoint"] in platforms and
            first["rememberedBeforeReject"] is False and first["rememberedAfterReject"] is False and
            first["sessionAdmittedAfterReject"] is False and first["rememberedAfterMutualMatch"] is True and
            isinstance(first["trustBeforeReject"], str) and DIGEST.fullmatch(first["trustBeforeReject"]) and
            first["trustBeforeReject"] == first["trustAfterReject"],
            "rejection changed trust or both endpoints did not remember after matching")


def validate(files, *, current_mac, previous_mac, current_ipad):
    # The small-file matrix also runs independently during diagnosis. Promotion
    # additionally requires the original rejection and sustained return on both endpoints.
    docs = [json.loads(files[name], object_pairs_hook=unique_object) for name in FILES]
    checks = []
    for doc in docs:
        require(isinstance(doc, dict) and isinstance(doc.get("physicalChecks"), dict),
                "missing endpoint evidence for first pairing and the large iPad return")
        checks.append(doc.pop("physicalChecks"))
    matrix = {name: json.dumps(doc) for name, doc in zip(FILES, docs)}
    previous_ipad = validate_matrix(matrix, current_mac=current_mac, previous_mac=previous_mac,
                                    current_ipad=current_ipad)
    issued = []
    for platform, doc, check in zip(PLATFORMS, docs, checks):
        require(set(check) == {"firstPairing", "largeReturn"}, "invalid physical check inventory")
        first = check["firstPairing"]
        rows = {r["transfer"]: r for r in doc["runs"]}
        tested_ipad = current_ipad if previous_mac is None else previous_ipad
        local, peer = (current_mac, tested_ipad) if platform == "macos" else (tested_ipad, current_mac)
        validate_first_pairing(first, local, peer, doc["runs"][0], PLATFORMS)
        episode = check["largeReturn"]
        require(isinstance(episode, dict) and set(episode) == {"forward", "firstReturn", "sessionRef", "firstReturnAfterForwardReceipt"} and
                isinstance(episode["sessionRef"], str) and DIGEST.fullmatch(episode["sessionRef"]) and
                episode["firstReturnAfterForwardReceipt"] is True,
                "missing original session or first-return ordering")
        for key, sender in (("forward", "macos"), ("firstReturn", "ipados")):
            direction = "send" if sender == platform else "receive"
            ref = episode[key]
            require(isinstance(ref, str) and UUID.fullmatch(ref), "invalid large-return transfer identifier")
            row = rows.get(ref)
            require(row is not None and row["localImage"] == local and row["peerImage"] == peer and
                    row["transport"] == "webrtc" and row["issuer"] == "macos" and
                    row["direction"] == direction and row["bytes"] >= 6 * 65536 + 1,
                    "Mac-issued WebRTC needs a multi-chunk file and its first iPad return on the same signed pair")
        issued.append((first["rejectingEndpoint"], episode["forward"], episode["firstReturn"], episode["sessionRef"]))
    require(issued[0] == issued[1], "endpoints observed different pairing or first-return episodes")
    return previous_ipad


def validate_current_transfers(files, *, current_mac, current_ipad):
    """Check the six current-product transfers independently of other physical episodes."""
    captures = {name: files[transfer_name] for name, transfer_name in zip(FILES, TRANSFER_FILES)}
    validate_matrix(captures, current_mac=current_mac, previous_mac=None, current_ipad=current_ipad,
                    require_ipad_p2p_first=True)


def read_captures(directory, names=FILES):
    captures = {}
    for name in names:
        path = directory / name
        require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 1024 * 1024,
                "both protected Apple interoperability captures are required")
        captures[name] = path.read_bytes()
    return captures


if __name__ == "__main__":
    import argparse
    from pathlib import Path

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence-dir", required=True, type=Path)
    parser.add_argument("--current-mac", required=True, help="independently verified candidate CDHash")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--current-only", action="store_true", help="check the first beta's current signed pair")
    mode.add_argument("--previous-mac", help="approved baseline CDHash")
    parser.add_argument("--current-ipad", required=True, help="SHA-256 of the installed candidate IPA")
    parser.add_argument("--previous-ipad", help="SHA-256 of the approved previous IPA")
    args = parser.parse_args()
    if bool(args.previous_mac) != bool(args.previous_ipad):
        parser.error("--previous-mac and --previous-ipad must be supplied together")
    try:
        previous = validate(read_captures(args.evidence_dir), current_mac=args.current_mac,
                            previous_mac=args.previous_mac, current_ipad=args.current_ipad)
        require(previous == args.previous_ipad, "previous iPad differs from the specified signed IPA")
    except (KeyError, OSError, TypeError, ValueError) as error:
        parser.exit(1, f"{error}\n")
    print("Verified physical Mac/iPad P2P and WebRTC transfers for the selected products")
