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
for n in ruotata grande; do sips -s format jpeg sorgente.png --out "foto.xcassets/$n.imageset/a.jpg" > /dev/null; done
python3 -I "$here/ruota.py" foto.xcassets/ruotata.imageset/a.jpg; sips -Z 2000 foto.xcassets/grande.imageset/a.jpg > /dev/null
for g in dati simboli foto taglio_s9 taglio_t9 taglio_s3o taglio_t3o taglio_s3v taglio_t3v taglio_senza; do esegui $g 17.0 $g.xcassets; done
for g in Fusioni Riempimenti Sistema SistemaChiaro Automatico SenzaFondo Gruppi Aspetti; do esegui $g 26.0 $g.icon --app-icon $g; done
# Le frasi con cui Xcode addestra Siri a riconoscere le azioni.
echo "== frasi"; dev="$(xcode-select -p)"; mkdir -p "$out/frasi"
tool="$(find "$dev" -name appintentsnltrainingprocessor -type f 2> /dev/null | head -1)"
otool -L "$tool" | head -40; strings - "$tool" | grep -iE "ssu|yaml|negativ|resources" | head -60
for base in "$dev" /System/Library/PrivateFrameworks /Library/Developer; do find "$base" \( -iname "*ssu*" -o -iname "*AppShortcut*egativ*" -o -iname "*NLTraining*" \) 2> /dev/null | head -40; done
grep -rl "standardAppShortcutNegatives" "$dev/Toolchains" "$dev/../SharedFrameworks" 2> /dev/null | head -20 | while read -r f; do echo "contiene: $f"; [ "$(stat -f %z "$f")" -gt 3000000 ] || cp "$f" "$out/frasi/"; done
echo; python3 -I "$here/togli.py" "$out/car"; (cd "$out" && tar cf - frasi in/foto.xcassets car) | xz -9e > "$out/tutto.xz"; ls -l "$out/tutto.xz"
echo "INIZIO-RIFERIMENTO"; base64 -b 2000 -i "$out/tutto.xz" | sed 's/^/R:/'; echo "FINE-RIFERIMENTO"
