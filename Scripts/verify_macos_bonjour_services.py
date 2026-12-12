#!/usr/bin/env python3
"""Check the service declarations used by the signed app and its main executable."""

import argparse
from pathlib import Path
import plistlib
import subprocess
import sys


SERVICES = {"_skybridge._tcp", "_skybridge-xfer._tcp", "_skybridge-rd._tcp"}


def declared(data):
    services = plistlib.loads(data).get("NSBonjourServices")
    if not isinstance(services, list) or not all(isinstance(s, str) for s in services):
        raise ValueError("missing or malformed NSBonjourServices")
    result = set(services)
    if not SERVICES <= result:
        raise ValueError("missing SkyBridge DNS-SD declarations: " + ", ".join(sorted(SERVICES - result)))
    return result


def verify(plist, executable):
    outer = declared(plist.read_bytes())
    archs = subprocess.check_output(["xcrun", "lipo", "-archs", executable], text=True).split()
    if not archs:
        raise ValueError("main executable has no architecture")
    for arch in archs:
        embedded = subprocess.check_output(["xcrun", "otool", "-arch", arch, "-X", "-P", executable])
        if declared(embedded) != outer:
            raise ValueError(f"{arch} embedded DNS-SD declarations differ from the application Info.plist")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("plist", type=Path)
    parser.add_argument("executable", type=Path)
    args = parser.parse_args()
    try:
        verify(args.plist, args.executable)
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
