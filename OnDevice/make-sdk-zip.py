#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Derivato da Appwright (Blackpaw Studio), scripts/make-sdk-slice.py. Ridotto alla sola creazione dello zip, vedi NOTICE.
"""Crea sul Mac lo zip dell'SDK di iOS da importare in ActionsRunner, in alternativa al download da Apple sul telefono.

uso: make-sdk-zip.py <versione> <uscita.zip> [<iPhoneOS.sdk>]

  <versione>       27.3 o 27.2: deve essere quella dell'Xcode selezionato
  <iPhoneOS.sdk>   se manca, si chiede a xcrun

Copia solo i file elencati in SDKIndex/iphoneos-<versione>.json e ne controlla lo sha256.
"""
import hashlib
import json
import re
import subprocess
import sys
import zipfile
from pathlib import Path

TBD_TARGET_LIST = re.compile(r"\[([^\[\]]*-ios[^\[\]]*)\]")
ZIP_DATE = (1980, 1, 1, 0, 0, 0)


def add_arm64_to_tbd_targets(text: str) -> str:
    """I .tbd di iPhoneOS elencano solo arm64e: lld vuole una voce arm64 e non conosce arm64e.x1."""
    def fix(match: re.Match) -> str:
        targets = [t.strip() for t in match.group(1).split(",") if t.strip()]
        targets = [t for t in targets if not t.startswith("arm64e.x1-")]
        if "arm64e-ios" in targets and "arm64-ios" not in targets:
            targets.insert(0, "arm64-ios")
        return "[ " + ", ".join(targets) + " ]"
    return TBD_TARGET_LIST.sub(fix, text)


def file_bytes(sdk: Path, entry: dict) -> bytes:
    source = sdk / entry["path"]
    if not source.is_file():
        sys.exit(f"errore: {entry['path']} manca in {sdk}")
    data = source.read_bytes()
    if entry.get("transform") == "tbd-arm64":
        data = add_arm64_to_tbd_targets(data.decode()).encode()
    if hashlib.sha256(data).hexdigest() != entry["sha256"]:
        sys.exit(f"errore: {entry['path']} è diverso da quello atteso (Xcode è della versione giusta?)")
    return data


def main() -> None:
    if len(sys.argv) not in (3, 4):
        sys.exit(__doc__)
    index_path = Path(__file__).resolve().parent / "SDKIndex" / f"iphoneos-{sys.argv[1]}.json"
    if not index_path.is_file():
        sys.exit(f"errore: versione {sys.argv[1]} non supportata")
    index = json.loads(index_path.read_text())
    out = Path(sys.argv[2])
    sdk = Path(sys.argv[3] if len(sys.argv) == 4 else subprocess.run(
        ["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True, text=True, check=True).stdout.strip())
    files = sorted((e for e in index["entries"] if e["kind"] == "file"), key=lambda e: e["path"])
    partial = out.with_name(out.name + ".partial")
    try:
        with zipfile.ZipFile(partial, "w", zipfile.ZIP_DEFLATED, allowZip64=False) as archive:
            for entry in files:
                info = zipfile.ZipInfo(entry["path"], ZIP_DATE)
                info.compress_type = zipfile.ZIP_DEFLATED
                info.external_attr = (0o100000 | (entry["mode"] & 0o755)) << 16
                archive.writestr(info, file_bytes(sdk, entry))
        partial.replace(out)
    finally:
        partial.unlink(missing_ok=True)
    print(f"{out}: {len(files)} file, {out.stat().st_size // 1_000_000} MB")


if __name__ == "__main__":
    main()
