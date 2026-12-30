#!/usr/bin/env python3
"""Raccoglie dall'SDK di Xcode gli header che l'SDK scaricato sul telefono non contiene.

uso: sdk-headers.py <iPhoneOS.sdk> <uscita>

L'elenco dei file da scaricare (SDKIndex/) non comprende i collegamenti simbolici, come `pthread.h`, né alcuni header di sistema, come
`resolv.h`. I primi diventano un file che include quello vero, così il compilatore ne vede uno solo; gli altri si copiano.
"""
import json
import os
import sys
from pathlib import Path


def main() -> None:
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    include, out = Path(sys.argv[1]).resolve() / "usr/include", Path(sys.argv[2])
    # Un header serve se manca anche in uno solo degli SDK che si possono scaricare.
    known = None
    for index in sorted((Path(__file__).resolve().parent / "SDKIndex").glob("iphoneos-*.json")):
        paths = {e["path"].removeprefix("usr/include/") for e in json.loads(index.read_text())["entries"] if e["path"].startswith("usr/include/")}
        known = paths if known is None else known & paths
    if not known:
        sys.exit("errore: manca l'elenco dei file dell'SDK")
    links, copies = [], []
    for folder, folders, files in os.walk(include, followlinks=True):
        # La libreria di C++ ha già la sua cartella.
        if Path(folder) == include and "c++" in folders:
            folders.remove("c++")
        for name in sorted(files):
            file = Path(folder) / name
            path, real = str(file.relative_to(include)), file.resolve()
            # Le mappe dei moduli restano quelle dell'SDK: due che dichiarano lo stesso modulo sarebbero un errore.
            if path in known or not name.endswith((".h", ".hpp", ".inc", ".def")) or not real.is_file():
                continue
            target = str(real.relative_to(include)) if real.is_relative_to(include) else ""
            place = out / path
            place.parent.mkdir(parents=True, exist_ok=True)
            if target in known and target != path:
                place.write_text(f"#include <{target}>\n")
                links.append(path)
            else:
                place.write_bytes(real.read_bytes())
                copies.append(path)
    if "pthread.h" not in known and "pthread.h" not in links + copies:
        sys.exit(f"errore: pthread.h manca in {include}")
    print(f"header aggiunti all'SDK: {len(links)} collegamenti ({' '.join(links)}), {len(copies)} copie ({' '.join(copies)})")


if __name__ == "__main__":
    main()
