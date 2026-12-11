#!/usr/bin/env python3
"""Compare the Mac and selected physical iOS device's system names across a test run."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from devicectl_device_selection import connected_ios_device_name


def name_snapshot(
    mac_name: str, target: str | None = None, device: dict | None = None
) -> dict[str, str]:
    if not mac_name.strip():
        raise ValueError("Missing Mac computer name")
    fields = {"Mac computer name": mac_name}
    if target is not None:
        udid, name = connected_ios_device_name(device, target)
        fields.update({"iOS hardware identity": udid, "iOS device name": name})
    # The comparison token can pass through the shell without exposing the names or UDID.
    return {key: hashlib.sha256(value.encode("utf-8")).hexdigest() for key, value in fields.items()}


def read_system_names(target: str | None = None) -> dict[str, str]:
    try:
        output = subprocess.check_output(["scutil", "--get", "ComputerName"], stderr=subprocess.PIPE, timeout=10)
        mac = output.decode("utf-8").removesuffix("\n")
    except (OSError, UnicodeError, subprocess.SubprocessError) as error:
        raise ValueError("Could not read the Mac computer name") from error
    if target is None:
        return name_snapshot(mac)

    with tempfile.TemporaryDirectory(prefix="skybridge-device-name-") as directory:
        result = Path(directory) / "details.json"
        try:
            subprocess.run(
                ["xcrun", "devicectl", "device", "info", "details", "--device", target,
                 "--timeout", "15", "--json-output", str(result)],
                check=True, capture_output=True, timeout=20,
            )
            details = json.loads(result.read_bytes())
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            raise ValueError("Could not read current iOS device details") from error
    if not isinstance(details, dict) or not isinstance(details.get("result"), dict):
        raise ValueError("CoreDevice returned invalid device details")
    return name_snapshot(mac, target, details["result"])


def verify_names(before: dict[str, str], after: dict[str, str]) -> None:
    if not isinstance(before, dict) or before.keys() != after.keys():
        raise ValueError("Device name check covered different devices")
    changes = [field for field in after if before[field] != after[field]]
    if changes:
        raise ValueError(f"Changed during the run: {', '.join(changes)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", help="physical hardware UDID or CoreDevice identifier")
    parser.add_argument("--compare", help="compare against the snapshot captured at startup")
    args = parser.parse_args()
    try:
        current = read_system_names(args.device)
        if args.compare is None:
            print(json.dumps(current))
        else:
            verify_names(json.loads(args.compare), current)
            print("System device names verified.")
    except (ValueError, OSError) as error:
        sys.exit(f"System device name check failed: {error}")
