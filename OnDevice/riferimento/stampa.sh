#!/bin/bash
# Compila i cataloghi con actool e ne scrive il risultato nel log.
set -u
here="$(cd "$(dirname "$0")" && pwd)"; out="$1"; mkdir -p "$out/in" "$out/car"
python3 -I "$here/cataloghi.py" "$out/in"
cd "$out/in"
for t in jpg:jpeg heic:heic; do sips -s format "${t#*:}" sorgente.png --out "base.xcassets/da_${t%:*}.imageset/a.${t%:*}" > /dev/null; done
p3="/System/Library/ColorSync/Profiles/Display P3.icc"
sips -m "$p3" sorgente.png --out base.xcassets/da_p3png.imageset/a.p3.png > /dev/null
sips -s format png --embedProfile "$p3" sorgente.png --out base.xcassets/da_p3ampiapng.imageset/a.p3ampia.png > /dev/null
xcrun actool --version | plutil -convert json -o - - ; sw_vers
esegui() { # nome minimo argomenti…
  local name="$1" min="$2"; shift 2; mkdir -p "$out/car/$name"
  xcrun actool --compile "$out/car/$name" --platform iphoneos --minimum-deployment-target "$min" --target-device iphone --target-device ipad --development-region en \
    --output-format human-readable-text --notices --warnings --output-partial-info-plist "$out/car/$name/parziale.plist" "$@" 2>&1 | cut -c1-400
  if [ -f "$out/car/$name/Assets.car" ]; then xcrun assetutil --info "$out/car/$name/Assets.car" > "$out/car/$name/info.json"; fi
}
esegui simboli 17.0 simboli.xcassets
for g in Fusioni Fusioni2 Fusioni3 Gruppi Gruppi2; do esegui $g 26.0 $g.icon --app-icon $g; done
echo "== frasi"; dev="$(xcode-select -p)"; mkdir -p "$out/frasi"
find "$dev/.." -name "SiriSSUKit*" -maxdepth 4 | while read -r f; do find "$f" -type f | head -60; done
for f in "$dev"/usr/bin/ssu-cli*; do echo "$f"; ls -lR "$f" | head; "$f" --help 2>&1 | head -30; done
find "$dev/.." -maxdepth 5 -name "*.bundle" | grep -i "ssu\|siri\|intents" | head
bin="$(find "$dev/.." -path "*SiriSSUKit*" -name SiriSSUKit -type f | head -1)"; strings - "$bin" | grep -iE "yaml|negativ|hey|bundle|ssu:" | head -80
echo; python3 -I "$here/togli.py" "$out/car"; (cd "$out" && tar cf - frasi car) | xz -9e > "$out/tutto.xz"; ls -l "$out/tutto.xz"
echo "INIZIO-RIFERIMENTO"; base64 -b 2000 -i "$out/tutto.xz" | sed 's/^/R:/'; echo "FINE-RIFERIMENTO"
