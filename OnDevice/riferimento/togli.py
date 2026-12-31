"""Azzera i pixel delle immagini grandi, che da soli occuperebbero quasi tutto il log."""
import os, sys
for folder, _, files in os.walk(sys.argv[1]):
    for name in files:
        path = os.path.join(folder, name)
        if name.endswith(".png"): os.remove(path); continue
        if name != "Assets.car" or os.path.getsize(path) < 400_000: continue
        data = bytearray(open(path, "rb").read()); at = data.find(b"KCBC")
        while at >= 0:
            size = int.from_bytes(data[at + 16:at + 20], "little"); data[at + 20:at + 20 + size] = bytes(size); at = data.find(b"KCBC", at + 20 + size)
        open(path, "wb").write(data)
