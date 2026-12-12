#!/usr/bin/env python3
"""Run the Apple feature baseline or compare the candidate with a passing baseline."""

from __future__ import annotations

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid
import xml.etree.ElementTree as ET

from check_apple_device_names import read_system_names, verify_names
from check_apple_name_writes import check_source as check_apple_name_writes
from source_input_digest import compute_digest


INPUTS = (
    "Package.swift", "Package.resolved", "Sources", "Tests", "Packages", "Scripts",
    "SkyBridge Compass iOS", "SkyBridgeWidgets.xcodeproj", "XcodeSupport", "Config",
    "VendorProvenance", "project.yml", ".github", "rust", "Server", "supabase", "AGENTS.md", "Tools/AppleDeviceOperator",
)
XCTEST = re.compile(r"^Test Case '([^']+)' (passed|failed|skipped) \(")
MANDATORY = ("mac-xctest", "mac-swift-testing", "ios")
CHECKS = ("mac-tests", "ios-tests", "protocol-parity", "interop-contract", "apple-interop-contract")


class GateError(ValueError):
    pass


def require(ok, reason):
    if not ok:
        raise GateError(reason)


def output(args, root):
    return subprocess.check_output(args, cwd=root, text=True).strip()


def record(cases, name, result):
    require(isinstance(name, str) and name and name not in cases, f"missing or repeated case identifier {name!r}")
    require(result in ("passed", "failed", "skipped"), f"unknown result for {name}")
    cases[name] = result


def mac_cases(log, swift_report):
    xctest = {}
    for line in log.splitlines():
        match = XCTEST.match(line)
        if match:
            record(xctest, *match.groups())
    totals = re.findall(r"^Test Suite 'All tests' (?:passed|failed) at .*\n\s*Executed (\d+) tests?\b", log, re.M)
    require(xctest and sum(map(int, totals)) == len(xctest), "incomplete XCTest suite totals")
    swift = {}
    for suite in ET.parse(swift_report).getroot().iter("testsuite"):
        entries = suite.findall("testcase")
        require(int(suite.attrib["tests"]) == len(entries), "incomplete Swift Testing suite")
        for entry in entries:
            status = "passed"
            if entry.find("skipped") is not None:
                status = "skipped"
            if entry.find("failure") is not None or entry.find("error") is not None:
                status = "failed"
            record(swift, entry.attrib["classname"] + "/" + entry.attrib["name"], status)
    require(swift, "no Swift Testing cases executed")
    return {"mac-xctest": xctest, "mac-swift-testing": swift}


def ios_cases(tree):
    cases = {}
    pending = list(tree["testNodes"])
    while pending:
        node = pending.pop()
        if node.get("nodeType") == "Test Case":
            record(cases, node.get("nodeIdentifierURL"), node["result"].lower())
        else:
            pending.extend(node.get("children", []))
    require(cases, "no iOS test cases in the result bundle")
    return cases


def compare(base, candidate):
    for name in MANDATORY:
        before, after = base["cases"][name], candidate["cases"][name]
        require(before and after, f"empty suite {name}")
        disappeared = sorted(before.keys() - after.keys())
        regressions = sorted(k for k, v in before.items() if v == "passed" and k in after and after[k] != "passed")
        require(not disappeared, f"{name} removed {len(disappeared)} cases including {disappeared[:4]}")
        require(not regressions, f"{name} lost {len(regressions)} passing cases including {regressions[:4]}")
    require(base["environment"] == candidate["environment"], "different Xcode, SDK or simulator runtime")


def passing(receipt):
    require(receipt.get("schema") == 1 and receipt.get("complete") is True, "incomplete feature baseline")
    require(set(receipt["commands"]) == set(CHECKS) and all(v == 0 for v in receipt["commands"].values()),
            "a required command failed or is absent")
    require(set(receipt["cases"]) == set(MANDATORY), "a required Apple test suite is absent")
    for suite, cases in receipt["cases"].items():
        require(isinstance(cases, dict) and "passed" in cases.values(), f"no passing cases in {suite}")
        require(all(v in ("passed", "skipped") for v in cases.values()), f"unsuccessful cases in {suite}")
    require(receipt["sourceBefore"] == receipt["sourceAfter"], "source changed during baseline capture")


def source(root):
    # Use Git's file inventory so local build products, ignored secrets and caches
    # (including nested Cargo targets) cannot participate in the source receipt.
    listing = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard",
                                       "--", *INPUTS], cwd=root)
    paths = sorted({Path(os.fsdecode(s)) for s in listing.split(b"\0") if s})
    files = [p for p in paths if (root / p).is_file() or (root / p).is_symlink()]
    # Binary dependencies are signed build inputs even when a local checkout
    # hydrates them into Git-ignored paths.
    vendor = Path("Sources/Vendor")
    return compute_digest(root, files + ([vendor] if (root / vendor).is_dir() else []))[0]


def simulator_runtime(simulator, root):
    device_map = json.loads(output(["xcrun", "simctl", "list", "devices", "-j"], root))["devices"]
    matches = [(rt, d["deviceTypeIdentifier"]) for rt, devices in device_map.items()
               for d in devices if d.get("isAvailable") and
               (d.get("udid") == simulator if simulator else ".iPhone-" in d["deviceTypeIdentifier"])]
    require(matches and (not simulator or len(matches) == 1), "selected simulator is absent or unavailable")
    return list(max(matches, key=lambda item: (tuple(map(int, re.findall(r"\d+", item[0]))), item[1])))


@contextmanager
def fresh_simulator(profile, root):
    runtime, model = profile
    owned = output(["xcrun", "simctl", "create", f"SkyBridge-Feature-{uuid.uuid4().hex[:8]}", model, runtime], root)
    uuid.UUID(owned)
    try:
        booted = output(["bash", "-c",
                         'source Scripts/ios_simulator_helpers.sh && skybridge_pick_bootable_ios_simulator_id "$1"',
                         "feature-simulator", owned], root)
        require(booted == owned, "test runner booted a different simulator")
        yield owned
    finally:
        subprocess.run(["xcrun", "simctl", "delete", owned], cwd=root, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase", choices=("before", "after"))
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--simulator", help="use this available simulator's model and runtime for an isolated test host")
    args = parser.parse_args()
    require((args.phase == "after") == bool(args.baseline), "after requires the before evidence directory")
    root, out = args.root.resolve(), args.out.resolve()
    require(root == Path(output(["git", "rev-parse", "--show-toplevel"], root)), "root must be a Git checkout")
    check_apple_name_writes(root)
    out.mkdir(parents=True, exist_ok=False)
    before_path = args.baseline.resolve() / "result.json" if args.baseline else None
    base = None
    if before_path:
        base = json.loads(before_path.read_bytes())
        require(base.get("phase") == "before", "baseline was not a before run")
        passing(base)
        require(base.get("passed") is True and not base.get("errors"), "baseline did not pass")
        require(subprocess.run(["git", "merge-base", "--is-ancestor", base["revision"], "HEAD"], cwd=root).returncode == 0,
                "baseline is not from an ancestor of the candidate")
    simulator_profile = simulator_runtime(args.simulator, root)
    data = {"schema": 1, "phase": args.phase, "revision": output(["git", "rev-parse", "HEAD"], root),
            "sourceBefore": source(root), "environment": {"xcode": output(["xcodebuild", "-version"], root),
            "sdk": output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-build-version"], root),
            "simulator": simulator_profile}, "commands": {}, "cases": {}, "errors": [], "complete": False}
    if before_path:
        data["baselineSHA256"] = hashlib.sha256(before_path.read_bytes()).hexdigest()
    initial_names = read_system_names()

    def run(name, command, *, environment=None):
        print(f"Running {name}", flush=True)
        with (out / (name + ".log")).open("xb") as log:
            data["commands"][name] = subprocess.run(command, cwd=root, env=environment,
                                                    stdout=log, stderr=subprocess.STDOUT).returncode
        try:
            verify_names(initial_names, read_system_names())
        except (OSError, ValueError) as error:
            data["errors"].append(f"{name}: {error}")
    # Probe the active SDK once through the same production compile gate as the signed app.
    mac = ["swift", "test", "--no-parallel", "-j", "5", "-Xswiftc", "-warnings-as-errors",
           "--xunit-output", str(out / "swift.xml")]
    if os.environ.get("SKYBRIDGE_FEATURE_SWIFT_SCRATCH"):
        mac += ["--scratch-path", os.environ["SKYBRIDGE_FEATURE_SWIFT_SCRATCH"]]
    run("mac-tests", ["bash", "-c", 'set -e; source Scripts/apple_pqc_sdk_probe.sh; skybridge_configure_optional_apple_pqc_sdk_compile_gate macosx; exec "$@"', "mac-tests", *mac],
        environment={**os.environ, "SKYBRIDGE_KEYCHAIN_IN_MEMORY": "1"})
    # Check the actual executable built by swift test, independently of release
    # packaging flags. The comparison baseline may predate this build fix.
    if args.phase == "after" and data["commands"]["mac-tests"] == 0:
        locate = ["swift", "build", "-c", "debug", "--show-bin-path"]
        if os.environ.get("SKYBRIDGE_FEATURE_SWIFT_SCRATCH"):
            locate += ["--scratch-path", os.environ["SKYBRIDGE_FEATURE_SWIFT_SCRATCH"]]
        executable = Path(output(locate, root)) / "SkyBridgeCompassApp"
        sdk = output(["xcrun", "--sdk", "macosx", "--show-sdk-version"], root)
        with (out / "mac-debug-sdk.log").open("xb") as log:
            inspection = subprocess.run(
                [sys.executable, str(Path(__file__).with_name("verify_macos_linked_sdk.py").resolve()), executable, sdk],
                cwd=root, stdout=log, stderr=subprocess.STDOUT,
            )
        if inspection.returncode:
            data["errors"].append("macOS debug executable failed SDK verification (mac-debug-sdk.log)")
        else:
            data["macDebugSDK"] = sdk
    # The application target sets warnings-as-errors in its project. A command-line
    # override also reaches SwiftPM vendor targets configured to suppress warnings.
    ios = ["xcodebuild", "-project", "SkyBridge Compass iOS/SkyBridgeCompass-iOS.xcodeproj",
           "-scheme", "SkyBridgeCompassiOSTests", "-skipPackageUpdates",
           "-parallel-testing-enabled", "NO", "-jobs", "5", "-resultBundlePath", str(out / "ios.xcresult")]
    for env, option in (("SKYBRIDGE_FEATURE_IOS_DERIVED", "-derivedDataPath"),
                        ("SKYBRIDGE_FEATURE_PACKAGE_CACHE", "-clonedSourcePackagesDirPath")):
        if os.environ.get(env):
            ios += [option, os.environ[env]]
    with fresh_simulator(simulator_profile, root) as owned:
        run("ios-tests", ios + ["-destination", f"platform=iOS Simulator,id={owned}", "test"])
    run("protocol-parity", [sys.executable, "Scripts/check_protocol_parity.py"])
    checks = Path(__file__).resolve().parent
    run("interop-contract", [sys.executable, str(checks / "test_major_release_interop.py")])
    run("apple-interop-contract", [sys.executable, str(checks / "test_apple_upgrade_interop.py")])
    try:
        data["cases"].update(mac_cases((out / "mac-tests.log").read_text(), out / "swift-swift-testing.xml"))
    except (OSError, KeyError, ValueError, ET.ParseError) as error:
        data["errors"].append(str(error))
    try:
        tree = json.loads(output(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", str(out / "ios.xcresult")], root))
        data["cases"]["ios"] = ios_cases(tree)
    except (KeyError, ValueError, subprocess.CalledProcessError) as error:
        data["errors"].append(str(error))
    data["sourceAfter"] = source(root)
    data["complete"] = not data["errors"]
    try:
        passing(data)
        if base:
            compare(base, data)
    except (KeyError, GateError) as error:
        data["errors"].append(str(error))
    data["passed"] = not data["errors"]
    (out / "result.json").write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
    for issue in data["errors"]:
        print(issue, file=sys.stderr)
    return 0 if data["passed"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (GateError, OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
