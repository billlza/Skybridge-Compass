#!/usr/bin/env python3
"""Verify the macOS SDK recorded by the linker in every slice of the app."""

import argparse
from pathlib import Path
import re
import subprocess
import sys


def version(value):
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", value):
        raise ValueError(f"invalid SDK version {value!r}")
    parts = [int(n) for n in value.split(".")]
    return tuple(parts + [0] * (3 - len(parts)))


def check(load_commands, expected):
    blocks = re.split(r"(?m)^Load command \d+\s*$", load_commands)
    builds = [b for b in blocks if re.search(r"(?m)^\s*cmd LC_BUILD_VERSION\s*$", b)]
    if len(builds) != 1:
        raise ValueError("expected exactly one build-version command per slice")
    entries = re.findall(r"(?m)^\s*(platform|minos|sdk)\s+(\S+)\s*$", builds[0])
    fields = dict(entries)
    if len(entries) != 3 or set(fields) != {"platform", "minos", "sdk"}:
        raise ValueError("missing or duplicate platform, minimum system or linked SDK")
    if fields.get("platform") != "MACOS":
        raise ValueError("main executable is not linked for macOS")
    if version(fields["minos"]) != version("14.0"):
        raise ValueError(f"Mach-O deployment floor {fields['minos']} differs from macOS 14.0")
    actual = fields.get("sdk", "")
    if version(actual) != version(expected):
        raise ValueError(f"Mach-O SDK {actual} differs from the packaging SDK {expected}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("sdk")
    args = parser.parse_args()
    architectures = subprocess.check_output(["xcrun", "lipo", "-archs", args.executable], text=True).split()
    if not architectures or len(architectures) != len(set(architectures)):
        raise ValueError("invalid architecture inventory")
    for arch in architectures:
        commands = subprocess.check_output(["xcrun", "vtool", "-arch", arch, "-show-build", args.executable], text=True)
        check(commands, args.sdk)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
