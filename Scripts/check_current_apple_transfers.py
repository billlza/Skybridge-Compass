"""Verify this candidate's cold P2P and both invitation directions on physical Mac and iPad."""

import argparse
import json
from pathlib import Path

from check_apple_upgrade_interop import TRANSFER_FILES, read_captures, unique_object, validate_current_transfers
from ios_physical_release_acceptance import validate_archive_binding
from macos_release_candidate_identity import CandidateIdentityError, load_manifest


def check(directory, candidate):
    captures = read_captures(directory, (*TRANSFER_FILES, "release-acceptance.json"))
    acceptance = json.loads(captures["release-acceptance.json"], object_pairs_hook=unique_object)
    binding = validate_archive_binding(acceptance["iosReleaseArchive"])
    validate_current_transfers(captures, current_mac=candidate["product"]["cdHash"],
                               current_ipad=binding["releaseTestingIpaSha256"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence-dir", required=True, type=Path)
    parser.add_argument("--candidate", required=True, type=Path)
    args = parser.parse_args()
    try:
        check(args.evidence_dir, load_manifest(args.candidate))
    except (CandidateIdentityError, KeyError, OSError, TypeError, ValueError) as error:
        parser.exit(1, f"Current Mac/iPad transfers failed: {error}\n")
    print("Verified six physical Mac/iPad transfers against the signed release products")
