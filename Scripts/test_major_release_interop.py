#!/usr/bin/env python3
import copy
import json
import os
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from uuid import UUID

import check_apple_upgrade_interop as apple
from check_major_release_interop import FILES, FIRST_BETA, check, check_first_beta, validate_first_beta
from ios_physical_release_acceptance import IDENTITY_PURPOSE
from stage_real_device_release_evidence import ContractError, _manifest
from test_apple_upgrade_interop import current_evidence


def paired_captures():
    images = [
        {"candidate": {"version": "2.0.1", "build": "24", "image": "a"*40},
         "previous": {"version": "1.2.3", "build": "23", "image": "b"*40}},
        {"candidate": {"version": "3.0.0", "build": "28", "image": "c"*64},
         "previous": {"version": "2.9.1", "build": "26", "image": "d"*64}},
    ]
    docs = [{"schemaVersion": 1, "platform": name, **builds, "runs": []}
            for name, builds in zip(("macos", "android"), images)]
    for protocol in ("p2p", "webrtc"):
        for mac, mobile in (("candidate", "candidate"), ("candidate", "previous"), ("previous", "candidate")):
            reference = str(UUID(int=len(docs[0]["runs"])+1))
            selected = [images[0][mac]["image"], images[1][mobile]["image"]]
            for i, doc in enumerate(docs):
                row = {"transfer": reference, "transport": protocol, "localImage": selected[i], "peerImage": selected[1-i],
                       "localIdentity": str(i)*64, "peerIdentity": str(1-i)*64, "suite": "ML-KEM-768",
                       "direction": ("send", "receive")[i], "bytes": 273, "sha256": "e"*64}
                if i == 0:
                    row.update(ackBytes=273, ackSha256="e"*64)
                doc["runs"].append(row)
    return docs


def first_beta_captures():
    images = ("a" * 40, "d" * 64)
    keys = ("1" * 64, "8" * 64)
    platforms = ("macos", "android")
    docs = []
    for i, platform in enumerate(platforms):
        first = {"localImage": images[i], "peerImage": images[1-i], "localIdentity": keys[i],
                 "peerIdentity": keys[1-i], "sixDigitsCompared": True, "rejectingEndpoint": "android",
                 "trustBeforeReject": "e"*64, "trustAfterReject": "e"*64, "rememberedBeforeReject": False,
                 "rememberedAfterReject": False, "sessionAdmittedAfterReject": False, "rememberedAfterMutualMatch": True}
        candidate = {"version": ("0.1.0", FIRST_BETA)[i], "build": ("24", "28")[i], "image": images[i]}
        docs.append({"schemaVersion": 2, "platform": platform, "candidate": candidate, "firstPairing": first, "runs": []})
    for route, issuer in (("p2p", "none"), ("webrtc", "macos"), ("webrtc", "android")):
        for sender in platforms:
            number = len(docs[0]["runs"]) + 1
            for i, doc in enumerate(docs):
                row = {"transfer": str(UUID(int=number)), "transport": route, "issuer": issuer,
                       "localImage": images[i], "peerImage": images[1-i], "localIdentity": keys[i],
                       "peerIdentity": keys[1-i], "suite": "Q-Periapt-ABI2-PolicyBound", "bytes": number,
                       "sha256": f"{number:064x}", "connectionAttempts": 1, "pairingPrompts": 0}
                if doc["platform"] == sender:
                    row.update(direction="send", ackBytes=number, ackSha256=row["sha256"], sendAttempts=1)
                else:
                    row["direction"] = "receive"
                doc["runs"].append(row)
    binding = {"schemaVersion": 1, "identityPurpose": IDENTITY_PURPOSE, "archiveTreeSha256": "4"*64,
               "releaseTestingIpaSha256": "c"*64, "sourceInputDigest": "5"*64, "debugSymbolsVerified": True,
               "releaseVersion": "0.1.0", "releaseBuild": "29",
               "appExecutableUUIDs": [{"architecture": "arm64", "uuid": str(UUID(int=9))}],
               "widgetExecutableUUIDs": [{"architecture": "arm64", "uuid": str(UUID(int=10))}]}
    captures = dict(zip(FILES, docs))
    captures.update(zip(apple.FILES, current_evidence()))
    captures["release-acceptance.json"] = {"iosReleaseArchive": binding}
    return captures


def encode(docs):
    return {key: json.dumps(doc).encode() for key, doc in docs.items()}


class MajorReleaseInteropTests(unittest.TestCase):
    def test_current_apple_transfer_checkpoint_binds_the_products_and_first_p2p_send(self):
        from check_current_apple_transfers import check as check_transfers

        def write_pair():
            docs = first_beta_captures()
            for src, dst in zip(apple.FILES, apple.TRANSFER_FILES):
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
                path = self.base / apple.TRANSFER_FILES[1]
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

    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.candidate = {"product": {"version": "2.0.1", "build": "24", "cdHash": "a"*40}}
        self.tags = ["macos-v1.2.3-build-23", "skybridge-cli-v0.3.1"]

    def save(self, docs):
        for name, doc in zip(FILES, docs):
            (self.base / name).write_text(json.dumps(doc))

    def qualified(self):
        return check(self.base, self.candidate, self.tags)

    def test_initial_beta_qualifies_current_pairs_and_stages_the_selected_release(self):
        self.candidate["product"]["version"] = "0.1.0"
        docs = first_beta_captures()
        docs["macos-release-candidate.json"] = self.candidate
        files = encode(docs)
        validate_first_beta(files, self.candidate)
        self.assertEqual(json.loads(_manifest("connectivity", files, FIRST_BETA))["qualificationRelease"], FIRST_BETA)
        with self.assertRaises(ContractError):
            _manifest("connectivity", files, "stable")
        for name in (*FILES, *apple.FILES):
            with self.subTest(missing=name), self.assertRaises(ContractError):
                _manifest("connectivity", {k: v for k, v in files.items() if k != name}, FIRST_BETA)
        with self.assertRaises(ContractError):
            _manifest("connectivity", {"macos-release-candidate.json": files["macos-release-candidate.json"]}, FIRST_BETA)

    def test_beta_binds_the_signed_products_and_rejects_old_evidence(self):
        self.candidate["product"]["version"] = "0.1.0"
        for name, path, value in (
            (FILES[0], ("candidate", "version"), "1.0.2"),
            (FILES[1], ("candidate", "image"), "f"*64),
            ("release-acceptance.json", ("iosReleaseArchive", "releaseVersion"), "1.0.2"),
            ("release-acceptance.json", ("iosReleaseArchive", "releaseTestingIpaSha256"), "3"*64),
            (apple.FILES[0], ("schemaVersion",), 1),
        ):
            with self.subTest(capture=name, path=path):
                docs = first_beta_captures()
                obj = docs[name]
                for field in path[:-1]:
                    obj = obj[field]
                obj[path[-1]] = value
                with self.assertRaises(ValueError):
                    validate_first_beta(encode(docs), self.candidate)
        self.candidate["product"]["version"] = "1.0.2"
        with self.assertRaisesRegex(ValueError, "signed 0.1.0 Mac"):
            validate_first_beta(encode(first_beta_captures()), self.candidate)

    def test_beta_android_requires_both_issuers_directions_receipts_and_original_peer(self):
        self.candidate["product"]["version"] = "0.1.0"
        for failure in ("missing_route", "same_issuer", "lost_receipt", "changed_peer", "trust_written",
                        "second_join", "repeated_prompt", "second_send", "raw_kem"):
            with self.subTest(failure=failure):
                docs = first_beta_captures()
                mac, android = (docs[n] for n in FILES)
                last = android["runs"][-1]
                if failure == "missing_route":
                    for doc in (mac, android):
                        doc["runs"].pop()
                elif failure == "same_issuer":
                    for doc in (mac, android):
                        doc["runs"][-1]["issuer"] = "macos"
                elif failure == "lost_receipt":
                    last["ackSha256"] = "0"*64
                elif failure == "changed_peer":
                    last["localIdentity"] = mac["runs"][-1]["peerIdentity"] = "7"*64
                elif failure == "trust_written":
                    android["firstPairing"]["rememberedAfterReject"] = True
                elif failure == "second_join":
                    last["connectionAttempts"] = 2
                elif failure == "repeated_prompt":
                    last["pairingPrompts"] = 1
                elif failure == "second_send":
                    last["sendAttempts"] = 2
                elif failure == "raw_kem":
                    last["suite"] = mac["runs"][-1]["suite"] = "ML-KEM-768"
                with self.assertRaises(ValueError):
                    validate_first_beta(encode(docs), self.candidate)

    def test_beta_requires_the_current_signed_apk_and_never_fetches_retired_tags(self):
        self.candidate["product"]["version"] = "0.1.0"
        candidate_path = self.base / "macos-release-candidate.json"
        candidate_path.write_text(json.dumps(self.candidate))
        entry = Path(__file__).with_name("check_published_major_interop.sh")
        cmd = ["bash", str(entry), str(self.base), str(candidate_path), str(self.base), "--qualification-release"]
        env = {"PATH": os.pathsep.join((str(Path(sys.executable).parent), os.defpath)),
               "PYTHONPATH": os.environ.get("PYTHONPATH", "")}
        missing = subprocess.run([*cmd, FIRST_BETA], text=True, capture_output=True, env=env)
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("missing or invalid beta evidence", missing.stderr)
        invalid = subprocess.run([*cmd, "next-beta"], text=True, capture_output=True, env=env)
        self.assertNotEqual(invalid.returncode, 0)
        self.assertIn("invalid choice", invalid.stderr)
        for name, payload in encode(first_beta_captures()).items():
            (self.base / name).write_bytes(payload)
        with self.assertRaisesRegex(ValueError, "candidate APK and signer"):
            check_first_beta(self.base, self.candidate, None, "f"*64)
        with self.assertRaisesRegex(ValueError, "missing approved candidate distribution APK"):
            check_first_beta(self.base, self.candidate, self.base, "f"*64)

    def test_product_series_reset_cannot_publish_an_older_stable_update(self):
        self.candidate["product"].update(version="0.1.0", build="99999999999999")
        for required in (False, True):
            with self.subTest(require_matrix=required):
                with self.assertRaisesRegex(ValueError, "older than the published stable version"):
                    check(self.base, self.candidate, self.tags, require_matrix=required)

    def test_stable_build_order_for_unchanged_distribution_version(self):
        self.candidate["product"]["version"] = "1.2.3"
        self.candidate["product"]["build"] = "9"
        with self.assertRaisesRegex(ValueError, "older than the published stable build"):
            self.qualified()
        for build in ("23", "100"):
            self.candidate["product"]["build"] = build
            self.assertFalse(self.qualified())

    def test_minor_and_missing_major_evidence(self):
        self.tags.append("macos-v2.0.0-build-21")
        self.assertFalse(self.qualified())
        with self.assertRaisesRegex(ValueError, "required"):
            check(self.base, self.candidate, self.tags, require_matrix=True)
        self.tags.pop()
        with self.assertRaisesRegex(ValueError, "required"):
            self.qualified()
        self.save(paired_captures())
        self.assertTrue(self.qualified())

    def test_wrong_route_bytes_ack_identity_and_candidate_cannot_cross_match(self):
        for endpoint, name, value in [(0, "ackBytes", 272), (1, "bytes", 271), (0, "peerIdentity", "3"*64),
                                      (1, "localImage", "c"*64), (0, "transport", "p2p"),
                                      (1, "transfer", str(UUID(int=2))), (1, "suite", "X25519")]:
            with self.subTest(name=name):
                docs = paired_captures()
                docs[endpoint]["runs"][4][name] = value
                self.save(docs)
                with self.assertRaises(ValueError):
                    self.qualified()
        self.save(paired_captures())
        self.candidate["product"]["cdHash"] = "3"*40
        with self.assertRaisesRegex(ValueError, "signed release candidate"):
            self.qualified()

    def test_unchanged_android_release_still_requires_both_routes_with_both_mac_versions(self):
        docs = paired_captures()
        docs[1]["previous"] = dict(docs[1]["candidate"])
        for doc in docs:
            doc["runs"] = [row for i, row in enumerate(doc["runs"]) if i not in (1, 4)]
        self.save(docs)
        self.assertTrue(self.qualified())
        docs[1]["previous"]["image"] = "d" * 64
        self.save(docs)
        with self.assertRaises(ValueError):
            self.qualified()

    def test_self_comparison_stale_baseline_and_omitted_case(self):
        docs = paired_captures()
        docs[1]["previous"]["version"] = docs[1]["candidate"]["version"]
        self.save(docs)
        with self.assertRaises(ValueError):
            self.qualified()
        docs = paired_captures()
        docs[0]["runs"].pop()
        self.save(docs)
        with self.assertRaises(ValueError):
            self.qualified()
        self.save(paired_captures())
        self.tags.append("macos-v1.3.0-build-25")
        with self.assertRaisesRegex(ValueError, "published Mac baseline"):
            self.qualified()


if __name__ == "__main__":
    unittest.main()
