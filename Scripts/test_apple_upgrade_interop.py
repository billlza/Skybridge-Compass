import copy
import json
import tempfile
from pathlib import Path
import unittest
import uuid

import check_apple_upgrade_interop as gate


def evidence(same_ipad=False):
    mac = {"schemaVersion": 1, "platform": "macos", "current": "a" * 40, "previous": "b" * 40, "runs": []}
    ipad = {"schemaVersion": 1, "platform": "ipados", "current": "c" * 64,
            "previous": ("c" if same_ipad else "d") * 64, "runs": []}
    images = {(mac["current"], ipad["current"]), (mac["previous"], ipad["current"]), (mac["current"], ipad["previous"])}
    for left, right in sorted(images):
        for route, issuer in (("p2p", "none"), ("webrtc", "macos"), ("webrtc", "ipados")):
            for sender in gate.PLATFORMS:
                ref = str(uuid.uuid4())
                for local, a, b, device, peer in [(mac, left, right, "1", "2"), (ipad, right, left, "2", "1")]:
                    row = {"transfer": ref, "transport": route, "issuer": issuer, "localImage": a,
                           "peerImage": b, "localIdentity": device * 64, "peerIdentity": peer * 64,
                           "suite": "Q-Periapt-ABI2-PolicyBound", "connectionAttempts": 1,
                           "pairingPrompts": 0, "bytes": 42, "sha256": "3" * 64}
                    if local["platform"] == sender:
                        row.update(direction="send", verifiedReceipt=True, sendAttempts=1, sourceBytes=42, sourceSha256="3" * 64)
                    else:
                        row.update(direction="receive", readbackBytes=42, readbackSha256="3" * 64)
                    local["runs"].append(row)
    for local in (mac, ipad):
        mac_endpoint = local is mac
        images = (mac["current"], ipad["previous"]) if mac_endpoint else (ipad["previous"], mac["current"])
        runs = [r for r in local["runs"] if (r["localImage"], r["peerImage"]) == images and r["issuer"] == "macos"]
        forward, reverse = sorted(runs, key=lambda r: (r["direction"] == "receive") == mac_endpoint)
        for row in runs:
            size = 6 * 65536 + 1
            row["bytes"] = size
            row["sourceBytes" if row["direction"] == "send" else "readbackBytes"] = size
        local["physicalChecks"] = {
            "firstPairing": {"localImage": images[0], "peerImage": images[1],
                             "localIdentity": forward["localIdentity"], "peerIdentity": forward["peerIdentity"],
                             "sixDigitsCompared": True, "rejectingEndpoint": "ipados",
                             "trustBeforeReject": "e" * 64, "trustAfterReject": "e" * 64,
                             "rememberedBeforeReject": False, "rememberedAfterReject": False,
                             "sessionAdmittedAfterReject": False, "rememberedAfterMutualMatch": True},
            "largeReturn": {"forward": forward["transfer"], "firstReturn": reverse["transfer"],
                            "sessionRef": "f" * 64, "firstReturnAfterForwardReceipt": True},
        }
    return mac, ipad


def current_evidence():
    mac, ipad = evidence(same_ipad=True)
    for local, peer in ((mac, ipad), (ipad, mac)):
        local["schemaVersion"] = 2
        del local["previous"]
        local["runs"] = [r for r in local["runs"] if (r["localImage"], r["peerImage"]) ==
                         (local["current"], peer["current"])]
    return mac, ipad


def validate(pair, previous_mac="b" * 40):
    files = {name: json.dumps(doc).encode() for name, doc in zip(gate.FILES, pair)}
    return gate.validate(files, current_mac="a" * 40, previous_mac=previous_mac, current_ipad="c" * 64)


class AppleInteroperabilityTests(unittest.TestCase):
    def test_current_apple_transfer_checkpoint_binds_the_products_and_first_p2p_send(self):
        from check_current_apple_transfers import check as check_transfers
        from ios_physical_release_acceptance import IDENTITY_PURPOSE

        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        self.candidate = {"product": {"cdHash": "a" * 40}}

        def write_pair():
            docs = dict(zip(gate.FILES, current_evidence()))
            archive = {
                "schemaVersion": 1, "identityPurpose": IDENTITY_PURPOSE, "archiveTreeSha256": "4" * 64,
                "releaseTestingIpaSha256": "c" * 64, "sourceInputDigest": "5" * 64,
                "debugSymbolsVerified": True, "releaseVersion": "1.0.2", "releaseBuild": "32",
                "appExecutableUUIDs": [{"architecture": "arm64", "uuid": str(uuid.UUID(int=9))}],
                "widgetExecutableUUIDs": [{"architecture": "arm64", "uuid": str(uuid.UUID(int=10))}],
            }
            docs["release-acceptance.json"] = {"iosReleaseArchive": archive}
            for src, dst in zip(gate.FILES, gate.TRANSFER_FILES):
                endpoint = docs[src]
                del endpoint["physicalChecks"]
                p2p = [row for row in endpoint["runs"] if row["transport"] == "p2p"]
                p2p.sort(key=lambda row: row["direction"] != ("send" if endpoint["platform"] == "ipados" else "receive"))
                endpoint["runs"] = p2p + [row for row in endpoint["runs"] if row["transport"] != "p2p"]
                (self.base / dst).write_text(json.dumps(endpoint))
            (self.base / "release-acceptance.json").write_text(json.dumps(docs["release-acceptance.json"]))

        write_pair()
        check_transfers(self.base, self.candidate)
        for failure in ("other_mac", "other_ipa", "missing_endpoint", "missing_return", "reordered_p2p",
                        "different_readback", "unverified_receipt", "retry"):
            with self.subTest(failure=failure):
                candidate = copy.deepcopy(self.candidate)
                write_pair()
                path = self.base / gate.TRANSFER_FILES[1]
                doc = json.loads(path.read_bytes())
                if failure == "other_mac":
                    candidate["product"]["cdHash"] = "e" * 40
                elif failure == "other_ipa":
                    acceptance = self.base / "release-acceptance.json"
                    binding = json.loads(acceptance.read_bytes())
                    binding["iosReleaseArchive"]["releaseTestingIpaSha256"] = "e" * 64
                    acceptance.write_text(json.dumps(binding))
                elif failure == "missing_endpoint":
                    path.unlink()
                elif failure == "missing_return":
                    doc["runs"].pop()
                elif failure == "reordered_p2p":
                    doc["runs"][0], doc["runs"][1] = doc["runs"][1], doc["runs"][0]
                elif failure == "different_readback":
                    doc["runs"][1]["readbackSha256"] = "e" * 64
                elif failure == "unverified_receipt":
                    doc["runs"][0]["verifiedReceipt"] = False
                else:
                    doc["runs"][0]["sendAttempts"] = 2
                if path.exists():
                    path.write_text(json.dumps(doc))
                with self.assertRaises(ValueError):
                    check_transfers(self.base, candidate)

    def test_first_beta_requires_only_the_six_signed_current_transfers(self):
        pair = current_evidence()
        self.assertEqual([len(doc["runs"]) for doc in pair], [6, 6])
        self.assertIsNone(validate(pair, previous_mac=None))
        for legacy in (evidence(), evidence(same_ipad=True)):
            with self.assertRaisesRegex(ValueError, "capture header"):
                validate(legacy, previous_mac=None)
        with self.assertRaisesRegex(ValueError, "capture header"):
            validate(pair)

    def test_current_mode_preserves_pairing_and_first_return_checks(self):
        for mutation in ("missing_direction", "changed_device", "unverified_receipt", "retry",
                         "prompt", "changed_trust", "undersized_first_return", "invalid_suite"):
            with self.subTest(mutation=mutation):
                pair = current_evidence()
                left, right = pair
                if mutation == "missing_direction":
                    for doc in pair:
                        doc["runs"].pop()
                elif mutation == "changed_device":
                    left["runs"][1]["peerIdentity"] = right["runs"][1]["localIdentity"] = "9" * 64
                elif mutation == "unverified_receipt":
                    next(r for r in right["runs"] if r["direction"] == "send")["verifiedReceipt"] = False
                elif mutation == "retry":
                    next(r for r in right["runs"] if r["direction"] == "send")["sendAttempts"] = 2
                elif mutation == "prompt":
                    left["runs"][0]["pairingPrompts"] = 1
                elif mutation == "changed_trust":
                    right["physicalChecks"]["firstPairing"]["rememberedAfterReject"] = True
                elif mutation == "undersized_first_return":
                    for doc in pair:
                        ref = doc["physicalChecks"]["largeReturn"]["firstReturn"]
                        row = next(r for r in doc["runs"] if r["transfer"] == ref)
                        row["bytes"] = row["sourceBytes" if row["direction"] == "send" else "readbackBytes"] = 393216
                elif mutation == "invalid_suite":
                    for doc in pair:
                        doc["runs"][0]["suite"] = "ML-KEM-768"
                with self.assertRaises(ValueError):
                    validate(pair, previous_mac=None)

    def test_unchanged_trust_and_first_multichunk_return_are_required(self):
        for section, key, value in (("firstPairing", "trustAfterReject", "a" * 64),
                                    ("firstPairing", "rememberedAfterReject", True),
                                    ("firstPairing", "sessionAdmittedAfterReject", True),
                                    ("firstPairing", "rememberedAfterMutualMatch", False),
                                    ("largeReturn", "firstReturnAfterForwardReceipt", False),
                                    ("largeReturn", "sessionRef", "e" * 64)):
            pair = evidence()
            pair[1]["physicalChecks"][section][key] = value
            with self.subTest(field=key), self.assertRaises(ValueError):
                validate(pair)
        pair = evidence()
        reverse = pair[0]["physicalChecks"]["largeReturn"]["firstReturn"]
        for doc in pair:
            row = next(r for r in doc["runs"] if r["transfer"] == reverse)
            row["bytes"] = row["sourceBytes" if row["direction"] == "send" else "readbackBytes"] = 327680
        with self.assertRaisesRegex(ValueError, "multi-chunk"):
            validate(pair)

    def test_both_upgrade_orders_and_unchanged_ipad(self):
        for same, count in ((False, 18), (True, 12)):
            pair = evidence(same)
            self.assertEqual(len(pair[0]["runs"]), count)
            self.assertEqual(validate(pair), pair[1]["previous"])

    def test_wrong_image_identity_bytes_suite_issuer_or_retries_fail(self):
        base = evidence()
        for key, value in [("localImage", "4" * 40), ("peerIdentity", "4" * 64), ("sha256", "4" * 64),
                           ("verifiedReceipt", False), ("readbackBytes", 0), ("sourceBytes", True),
                           ("issuer", "ipad"), ("suite", "Q-Periapt-ContextBound"),
                           ("connectionAttempts", 2), ("sendAttempts", 2), ("pairingPrompts", 1)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                pair = copy.deepcopy(base)
                row = next(x for x in pair[0]["runs"] if key in x)
                row[key] = value
                validate(pair)

    def test_missing_and_replayed_transfers_fail_even_with_matching_counts(self):
        for replace in (True, False):
            pair = evidence()
            for side in pair:
                side["runs"].pop()
                if replace:
                    side["runs"].append(side["runs"][0])
            with self.assertRaises(ValueError):
                validate(pair)

    def test_both_sealed_captures_required(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.assertRaises(ValueError, gate.read_captures, root)
            for f, d in zip(gate.FILES, evidence()):
                (root / f).write_bytes(json.dumps(d).encode())
            self.assertEqual(set(gate.read_captures(root)), set(gate.FILES))


if __name__ == "__main__":
    unittest.main()
