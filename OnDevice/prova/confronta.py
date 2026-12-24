"""Temporaneo: i file dell'app compilata sul dispositivo contro quelli dell'app di Xcode."""
import os, plistlib, sys, zipfile
reference, ipa = sys.argv[1:3]
theirs = {os.path.relpath(os.path.join(p, f), reference) for p, _, fs in os.walk(reference) for f in fs}
with zipfile.ZipFile(ipa) as z:
    names = [n for n in z.namelist() if not n.endswith("/")]
    root = "/".join(names[0].split("/")[:2]) + "/"
    ours = {n[len(root):]: z.getinfo(n).file_size for n in names}
    info = plistlib.loads(z.read(root + "Info.plist"))
with open(os.path.join(reference, "Info.plist"), "rb") as f:
    original = plistlib.load(f)
print("ONDEVICE file di Xcode:", len(theirs), "file nostri:", len(ours))
print("ONDEVICE eseguibile:", ours[info["CFBundleExecutable"]] >> 20, "MB, totale", sum(ours.values()) >> 20, "MB, IPA", os.path.getsize(ipa) >> 20, "MB")
print("ONDEVICE solo nostri:", sorted(set(ours) - theirs))
print("ONDEVICE chiavi diverse:", {k: (original.get(k), info.get(k)) for k in set(original) | set(info) if original.get(k) != info.get(k)})
missing = sorted(theirs - set(ours))
print("ONDEVICE mancano:", missing)
sys.exit(1 if missing or set(original) - set(info) else 0)
