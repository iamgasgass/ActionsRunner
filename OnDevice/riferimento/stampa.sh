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
for g in base vettori colori dati atlante simboli; do esegui $g 17.0 $g.xcassets; done
esegui base14 14.0 base.xcassets; esegui base26 26.0 base.xcassets
for g in iconaUnica iconaScura; do
  esegui $g 17.0 $g.xcassets --app-icon AppIcon --alternate-app-icon Altra --accent-color Accento
  esegui ${g}Tutte 17.0 $g.xcassets --app-icon AppIcon --include-all-app-icons --accent-color Accento
done
esegui iconaVecchia 15.0 iconaUnica.xcassets --app-icon AppIcon
esegui composta 17.0 Composta.icon --app-icon Composta; esegui composta26 26.0 Composta.icon --app-icon Composta
# Le frasi con cui Xcode addestra Siri a riconoscere le azioni.
echo "== frasi"; dev="$(xcode-select -p)"
find "$dev" -name "*standardAppShortcutNegatives*" -not -path "*/Platforms/*Simulator*" 2> /dev/null | head; find "$dev" -name "appintents*" -perm +111 -type f 2> /dev/null | head
folder="$(find "$dev" -type d -name standardAppShortcutNegatives 2> /dev/null | head -1)"; [ -z "$folder" ] || cp -R "$(dirname "$folder")" "$out/frasi"
tool="$(find "$dev" -name "appintentsnltrainingprocessor" -type f 2> /dev/null | head -1)"; [ -z "$tool" ] || "$tool" --help 2>&1 | head -60
echo; (cd "$out" && mkdir -p frasi && tar cf - frasi in/sorgente.png in/base.xcassets/da_* car) | xz -9e > "$out/tutto.xz"; ls -l "$out/tutto.xz"
echo "INIZIO-RIFERIMENTO"; base64 -b 2000 -i "$out/tutto.xz" | sed 's/^/R:/'; echo "FINE-RIFERIMENTO"
