#!/usr/bin/env python3
"""Compare an open, signed SkyBridge Mac app with the running iStat Menus process family."""
import argparse
import json
import platform
import statistics
import subprocess
import time
from pathlib import Path


def cpu_seconds(value):
    days, separator, value = value.rpartition("-")
    seconds = 0.0
    for component in value.split(":"):
        seconds = seconds * 60 + float(component)
    return seconds + (int(days) * 86400 if separator else 0)


def snapshot(app_pid, sampler_pid):
    table = subprocess.check_output(["/bin/ps", "-aSxww", "-o", "pid=,ppid=,time=,rss=,comm="], text=True)
    rows = {}
    for line in table.splitlines():
        parts = line.split(None, 4)
        if len(parts) != 5:
            continue
        pid, parent, cpu, rss, command = parts
        rows[int(pid)] = (int(parent), cpu_seconds(cpu), int(rss), command)
    if app_pid not in rows or not rows[app_pid][3].endswith("/SkyBridgeCompassApp"):
        raise ValueError("The selected SkyBridge app exited or its PID was reused")
    groups = {"skybridge": {app_pid}, "istat": set()}
    if sampler_pid:
        if sampler_pid not in rows or Path(rows[sampler_pid][3]).name != "sensor-sampling":
            raise ValueError("The optional instrumented sampler exited")
        groups["instrumentedSampler"] = {sampler_pid}
    for pid, (_, _, _, command) in rows.items():
        if "iStat Menus.app/Contents/" in command or "iStat Menus Menubar.app/" in command or "iStat Menus Helper.app/" in command or command.endswith("/com.bjango.istatmenus.daemon"):
            groups["istat"].add(pid)
        if command.endswith("/com.skybridge.PowerMetricsHelper"):
            groups["skybridge"].add(pid)
    if not any(rows[p][3].endswith("/com.bjango.istatmenus.daemon") for p in groups["istat"]):
        raise ValueError("The iStat Menus daemon must be running")
    for group, roots in groups.items():
        previous = -1
        while previous != len(roots):
            previous = len(roots)
            roots.update(p for p, (parent, _, _, _) in rows.items() if parent in roots)
    result = {}
    for group, members in groups.items():
        roots = {}
        for pid in members:
            ancestor = pid
            while rows[ancestor][0] in members:
                ancestor = rows[ancestor][0]
            roots[pid] = ancestor
        result[group] = {pid: (rows[pid][1], rows[pid][2], Path(rows[pid][3]).name, roots[pid]) for pid in members}
    return result


def family_times(members):
    # macOS ps -S includes reaped child CPU in its parent. Summing outstanding
    # descendants under each launchd root accounts for short-lived tools even
    # when their entire lifetime falls between two samples.
    totals = {}
    for cpu, _, _, root in members.values():
        totals[root] = totals.get(root, 0.0) + cpu
    return totals


def measure(app_pid, sampler_pid, seconds):
    before = snapshot(app_pid, sampler_pid)
    groups = list(before)
    consumed = {g: 0.0 for g in groups}
    memory = {g: [] for g in groups}
    names = {g: set() for g in groups}
    churn = {g: 0 for g in groups}
    istat_roots = {pid for pid, (_, _, name, _) in before["istat"].items()
                   if name in ("com.bjango.istatmenus.daemon", "iStat Menus Menubar")}
    if len(istat_roots) != 2: raise ValueError("Both iStat Menus daemon and menubar are required")
    start = time.monotonic()
    for tick in range(1, seconds + 1):
        time.sleep(max(0, start + tick - time.monotonic()))
        current = snapshot(app_pid, sampler_pid)
        if not istat_roots.issubset(current["istat"]): raise ValueError("An iStat Menus root process restarted")
        for g in groups:
            churn[g] += len(current[g].keys() ^ before[g].keys())
            memory[g].append(sum(rss for _, rss, _, _ in current[g].values()) / 1024)
            names[g].update(name for _, _, name, _ in current[g].values())
            old, latest = family_times(before[g]), family_times(current[g])
            if g == "skybridge" and old.keys() - latest.keys():
                raise ValueError("An independent SkyBridge root exited before it could be measured")
            for root, cpu in latest.items():
                if root in old:
                    consumed[g] += cpu - old[root]
                elif g == "skybridge":
                    consumed[g] += cpu
        before = current
    duration = time.monotonic() - start
    return {g: {"oneCoreCPUPercent": 100 * consumed[g] / duration, "medianRSSMiB": statistics.median(memory[g]),
                "cpuSeconds": consumed[g], "observedSeconds": duration, "membershipChanges": churn[g],
                "processes": sorted(names[g])} for g in groups}


def signed_app(app_pid):
    import ctypes
    library = ctypes.CDLL("/usr/lib/libproc.dylib")
    buffer = ctypes.create_string_buffer(4096)
    if library.proc_pidpath(app_pid, buffer, len(buffer)) <= 0:
        raise ValueError("Cannot identify the running application")
    binary = Path(buffer.value.decode())
    app = next((p for p in binary.parents if p.suffix == ".app"), None)
    if binary.name != "SkyBridgeCompassApp" or app is None:
        raise ValueError("Expected the signed SkyBridge application")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True, capture_output=True)
    signing = subprocess.run(["/usr/bin/codesign", "-dvvv", str(app)], check=True, capture_output=True, text=True).stderr
    hashes = [line.removeprefix("CDHash=") for line in signing.splitlines() if line.startswith("CDHash=")]
    if len(hashes) != 1: raise ValueError("The running application did not report a unique signing hash")
    return hashes[0]


def compare_pairs(pairs):
    if len(pairs) < 3:
        raise ValueError("Use at least three running/paused pairs")
    differences = []
    product = system = None
    for on_path, off_path in pairs:
        on, off = (json.loads(path.read_text()) for path in (on_path, off_path))
        if product is None:
            product, system = on["signature"], on["system"]
        if any(r["signature"] != product or r["system"] != system for r in (on, off)):
            raise ValueError("The observations must use the same Mac build and signed application")
        if on["phase"] != "active" or off["phase"] != "paused" or on["appPID"] != off["appPID"]:
            raise ValueError("Expected running and paused observations in the same app process")
        if not all(r["stableMainProcessFamilies"] and len(r["windows"]) == 1 for r in (on, off)):
            raise ValueError("Process membership changed or a phase contains multiple windows")
        if any(abs(r["windows"][0]["skybridge"]["observedSeconds"] - on["seconds"]) > 1 for r in (on, off)):
            raise ValueError("Window durations differ")
        delta = {}
        for metric in ("oneCoreCPUPercent", "medianRSSMiB"):
            active = on["medians"]["skybridge"][metric]
            paused = off["medians"]["skybridge"][metric]
            competitor = min(r["medians"]["istat"][metric] for r in (on, off))
            delta[metric] = {"active": active, "paused": paused, "signedDifference": active-paused,
                             "iStatComparison": competitor, "lower": max(0, active-paused) < competitor}
        differences.append(delta)
    return {"signature": product, "system": system, "pairs": differences,
            "monitorLowerInEveryPair": all(v["lower"] for d in differences for v in d.values())}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app-pid", type=int)
    parser.add_argument("--phase", choices=["active", "paused"])
    parser.add_argument("--pair", nargs=2, type=Path, action="append", metavar=("ACTIVE", "PAUSED"))
    parser.add_argument("--sampler-pid", type=int)
    parser.add_argument("--seconds", type=int, default=30)
    parser.add_argument("--windows", type=int, default=3)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if platform.system() != "Darwin" or args.seconds < 10 or args.windows < 1 or args.out.exists():
        parser.error("Use macOS, a fresh output file and windows of at least ten seconds")
    if args.pair:
        if args.app_pid or args.phase or args.sampler_pid: parser.error("Use --pair separately from recording")
        report = compare_pairs(args.pair)
        with args.out.open("x") as f:
            json.dump(report, f, indent=2)
        print(json.dumps(report), flush=True)
        return 0 if report["monitorLowerInEveryPair"] else 1
    if not args.app_pid or not args.phase: parser.error("Recording requires --app-pid and --phase")
    signature = signed_app(args.app_pid)
    samples = [measure(args.app_pid, args.sampler_pid, args.seconds) for _ in range(args.windows)]
    medians = {g: {key: statistics.median(window[g][key] for window in samples)
                   for key in ("oneCoreCPUPercent", "medianRSSMiB")} for g in samples[0]}
    lower = all(all(w["skybridge"][m] < w["istat"][m] for m in medians["istat"]) for w in samples)
    stable = True  # measure() verifies persistent roots; ps -S accounts for completed children.
    report = {"system": platform.mac_ver()[0], "signature": signature, "phase": args.phase, "appPID": args.app_pid, "seconds": args.seconds, "windows": samples, "medians": medians,
              "wholeAppLowerInEveryWindow": lower, "stableMainProcessFamilies": stable,
              "cpuMeasurement": "Per-root live plus reaped child CPU (macOS ps -S)",
              "memoryMeasurement": "Sum of resident set sizes (includes shared mappings in each process)"}
    with args.out.open("x") as f:
        json.dump(report, f, indent=2)
    print(json.dumps(medians), flush=True)
    return 0 if stable else 1


if __name__ == "__main__":
    raise SystemExit(main())
