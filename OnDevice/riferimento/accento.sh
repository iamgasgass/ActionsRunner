#!/usr/bin/env bash
# Compila con Xcode la mini app di accento/, che misura ciò che si vede con l'app aperta: è il paragone per l'app di prova del motore.
# uso: accento.sh <cartella di lavoro>     stampa il percorso dell'app per il simulatore
set -euo pipefail
work="$1"; rm -rf "$work"; cp -R "$(cd "$(dirname "$0")" && pwd)/accento" "$work"
python3 -I - "$work/Assets.xcassets" << 'EOF'
import json, os, struct, sys, zlib
def png(path, color, side=1024):
    part = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    open(path, "wb").write(b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 2, 0, 0, 0)) + part(b"IDAT", zlib.compress((b"\0" + bytes(color) * side) * side)) + part(b"IEND", b""))
for name, color in (("AppIcon", (255, 0, 0)), ("Retro", (0, 255, 0))):
    folder = os.path.join(sys.argv[1], name + ".appiconset")
    os.makedirs(folder)
    png(os.path.join(folder, "icona.png"), color)
    json.dump({"images": [{"idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "icona.png"}]}, open(os.path.join(folder, "Contents.json"), "w"))
EOF
cd "$work"
xcodegen generate --quiet >&2
xcodebuild build -project Accento.xcodeproj -scheme Accento -configuration Debug -sdk iphonesimulator -destination "generic/platform=iOS Simulator" \
  -derivedDataPath dati ARCHS=arm64 CODE_SIGN_IDENTITY=- -quiet >&2
echo "$work/dati/Build/Products/Debug-iphonesimulator/Accento.app"
