"""Verify every architecture against the 0.2.0 release manifest's ABI export set."""

import hashlib
import re
import subprocess
import sys
from pathlib import Path

# SHA-256 of the sorted, newline-terminated names in MANIFEST.json's ABI contract.
EXPORTS_SHA256 = "ed5845661ad54fa37b4fc7b143cb833471bcfbd5d08a8b368b808c68b5ed2e39"


def verify_exports(llvm_nm: str, header: Path, library: Path) -> None:
    declarations = set(re.findall(
        r"\b(?:const\s+char\s*\*|u?int(?:32|64)_t|uintptr_t)\s*"
        r"(q_periapt_[A-Za-z0-9_]+)\s*\(", header.read_text(encoding="utf-8")
    ))
    encoded = "".join(f"{name}\n" for name in sorted(declarations)).encode("ascii")
    if len(declarations) != 51 or hashlib.sha256(encoded).hexdigest() != EXPORTS_SHA256:
        raise SystemExit(f"{header} differs from the 0.2.0 ABI declarations")

    architectures = subprocess.check_output(["lipo", "-archs", library], text=True).split()
    if not architectures:
        raise SystemExit(f"{library} has no architectures")
    for arch in architectures:
        symbols = subprocess.check_output(
            [llvm_nm, f"--arch={arch}", "--quiet", "--defined-only", "--extern-only",
             "--just-symbol-name", library], text=True
        )
        exported = set(re.findall(r"^_?(q_periapt_[A-Za-z0-9_]+)$", symbols, re.MULTILINE))
        if exported != declarations:
            raise SystemExit(
                f"{library} ({arch}): missing {sorted(declarations - exported)}, "
                f"unexpected {sorted(exported - declarations)}"
            )


if __name__ == "__main__":
    tool, header_path, library_path = sys.argv[1:]
    verify_exports(tool, Path(header_path), Path(library_path))
