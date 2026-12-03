#!/usr/bin/env python3
"""Reject direct Apple system-name writes in first-party source before running it."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys


# Accept shell argument boundaries and literal argv arrays, including multiline ones.
ARG = r"""[\s"'(),\[\]\\]+"""
IMPLICIT_INSTANCE = r'\s*\(\s*(?:type\s*:|name\s*:\s*(?:nil|"\s*")\s*[,)])'
SHORT_SERVICE = re.compile(r"\.service\s*=\s*\.init" + IMPLICIT_INSTANCE)
RULES = (
    ("implicit Bonjour service name", re.compile(
        r"\bNWListener\s*\.\s*Service(?:\s*\.\s*init)?" + IMPLICIT_INSTANCE
    )),
    ("implicit DNS-SD service name", re.compile(
        r'\bDNSServiceRegister\s*\(\s*(?:[^,;()]+,\s*){3}(?:NULL|nil|nullptr|0|"\s*")\s*,'
    )),
    ("CoreDevice physical rename", re.compile(
        rf"""\bdevicectl\b(?:\\\r?\n|[^\n;&|])*?\bdevice{ARG}rename\b|["']device["']\s*,\s*["']rename["']"""
    )),
    ("Mac configuration name write", re.compile(
        rf"\bscutil{ARG}--set\b|--set{ARG}(?:ComputerName|LocalHostName|HostName)\b"
    )),
    ("systemsetup name write", re.compile(r"(?<![\w-])-set(?:computername|localsubnetname)\b", re.I)),
    ("native name setter", re.compile(r"\b(?:SCPreferencesSet(?:Computer|LocalHost)Name|sethostname)\s*\(")),
    ("Lockdown DeviceName write", re.compile(
        r"""\b(?:lockdownd_set_value|AMDeviceSetValue|\w+\.(?:set|remove)_value)\s*\([^;)]*?["']DeviceName["']"""
    )),
    ("Lockdown name command", re.compile(rf"\blockdown{ARG}(?:set|remove)\b[^\n;&|]*?\bDeviceName\b")),
)
OPTIONAL_NAME = re.compile(rf"""\b(?:idevicename|lockdown{ARG}device-name)(?=[\s"'\],);|<>]|$)""")
HOST_COMMAND = re.compile(
    r"""(?:^[ \t]*|[;&|][ \t]*|\$\([ \t]*|\b(?:sudo|exec|command|run:)[ \t]+)(?:/(?:usr/)?s?bin/)?hostname(?=[ \t]|$)""", re.M
)
HOST_ARGV = re.compile(
    r"""\bsubprocess\.(?:run|call|Popen|check_call|check_output)\(\s*\[\s*["'](?:/bin/)?hostname["']"""
)
SHELL_SUFFIXES = {".sh", ".bash", ".zsh", ".command", ".yml", ".yaml"}
SOURCE_SUFFIXES = {
    ".sh", ".bash", ".zsh", ".command", ".py", ".swift", ".m", ".mm", ".c", ".h", ".cc", ".cpp",
    ".hpp", ".rs", ".js", ".mjs", ".ts", ".rb", ".yml", ".yaml", ".pbxproj", ".xcscheme",
}
MARKERS = (b"rename", b"--set", b"setcomputer", b"setlocalsubnet", b"hostname", b"scpreferencesset",
           b"lockdown", b"amdeviceset", b".set_value", b".remove_value", b"idevice", b"nwlistener", b".service", b"dnsserviceregister")


def takes_new_name(tail: str, *, hostname: bool) -> bool:
    # A new name is a positional argument. Do not count selectors, shell redirects
    # or arguments to the enclosing subprocess call as a name.
    tail = re.split(r"""[\]);|&]|(?:\b\d+)?[<>]|[ \t]+#|(?<![,\\])\r?\n""", tail, maxsplit=1)[0]
    words = iter(re.findall(r"""[^\s"'\[\](),;|&<>\\]+""", tail))
    if hostname:
        first = next((word for word in words if not word.startswith("-")), None)
        return first not in (None, "=")  # An embedded Python variable assignment.
    for word in words:
        if word in ("-u", "--udid"):
            next(words, None)
        elif word == "--rsd":
            next(words, None)
            next(words, None)
        elif not word.startswith("-"):
            return True
    return False


def violations(source: str, path: Path):
    for reason, pattern in RULES:
        for match in pattern.finditer(source):
            yield match.start(), reason
    if path.suffix.lower() == ".swift" and ("NWListener" in source or "import Network" in source):
        for match in SHORT_SERVICE.finditer(source):
            yield match.start(), "implicit Bonjour service name"
    positional = [(OPTIONAL_NAME, False), (HOST_ARGV, True)]
    first_line = source.partition("\n")[0]
    if (path.suffix.lower() in SHELL_SUFFIXES or path.name == "Makefile" or
            re.match(r"^#!.*[/ ](?:ba|z)?sh\b", first_line)):
        positional.append((HOST_COMMAND, True))
    for pattern, hostname in positional:
        for match in pattern.finditer(source):
            if takes_new_name(source[match.end():], hostname=hostname):
                yield match.start(), "positional system-name write"


def source_paths(root: Path):
    if (root / ".git").exists():
        inventory = subprocess.check_output(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=root
        )
        yield from (Path(os.fsdecode(raw)) for raw in sorted(set(inventory.split(b"\0")) - {b""}))
        return

    # Local smoke scripts also run from exported source trees without Git metadata.
    generated = {".git", ".build", ".swiftpm", ".swiftpm-cache", ".venv", "node_modules", "DerivedData",
                 "SourcePackages", "Artifacts", "External", "dist", "build", "target", "__pycache__"}
    def raise_walk_error(error):
        raise error
    for directory, children, files in os.walk(root, onerror=raise_walk_error):
        relative = Path(directory).relative_to(root)
        children[:] = [name for name in children if name not in generated and
                       (relative / name).parts not in (("Sources", "Vendor"), ("rust", "vendor"))]
        yield from (relative / name for name in files)


def check_files(root: Path, paths, *, explicit=False) -> None:
    findings = []
    for relative in paths:
        if relative.parts[:2] in (("Sources", "Vendor"), ("rust", "vendor")):
            continue
        path = root / relative
        named_source = explicit or relative.suffix.lower() in SOURCE_SUFFIXES or relative.name in ("Fastfile", "Makefile")
        if not named_source and (relative.suffix or not os.access(path, os.X_OK)):
            continue
        if path.is_dir():  # Git can track a symlink to a directory or a submodule.
            continue
        if not explicit and not path.exists() and not path.is_symlink():  # A deleted tracked file.
            continue
        if not path.resolve().is_relative_to(root):
            raise ValueError(f"{relative}: source link points outside the inspected checkout")
        with path.open("rb") as handle:
            if not named_source and handle.read(2) != b"#!":
                continue
            handle.seek(0)
            data = handle.read()
        lower = data.lower()
        if not any(marker in lower for marker in MARKERS):
            continue
        text = data.decode("utf-8")
        for offset, reason in violations(text, relative):
            start = text.rfind("\n", 0, offset) + 1
            if text[start:offset].lstrip(" \t").startswith(("# ", "//", "/*", "* ")):
                continue
            line = text.count("\n", 0, offset) + 1
            findings.append(f"{relative}:{line}: {reason}")
    if findings:
        raise ValueError("Apple system names are read-only in product, development and test code.\n"
                         + "\n".join(findings))


def check_source(root: Path) -> None:
    root = root.resolve(strict=True)
    check_files(root, source_paths(root))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--root", type=Path, default=Path.cwd())
    mode.add_argument("--file", type=Path, help="check one ad hoc script, including outside the Git inventory")
    args = parser.parse_args()
    try:
        if args.file:
            script = args.file.resolve(strict=True)
            if not script.is_file():
                raise ValueError("Expected a script file")
            check_files(script.parent, [Path(script.name)], explicit=True)
        else:
            check_source(args.root)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
