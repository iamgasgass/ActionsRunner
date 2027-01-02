#!/bin/bash
# Compila con actool i cataloghi di cataloghi.py: le prove confrontano il risultato con quello del motore.
# Uso: compila.sh <cartella>, che poi contiene `in` (i sorgenti) e `car/<nome>` (Assets.car e le chiavi di Info.plist).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; out="$1"; mkdir -p "$out/in" "$out/car"
python3 -I "$here/cataloghi.py" "$out/in"
cd "$out/in"
for t in jpg:jpeg heic:heic; do sips -s format "${t#*:}" sorgente.png --out "base.xcassets/da_${t%:*}.imageset/a.${t%:*}" > /dev/null; done
p3="/System/Library/ColorSync/Profiles/Display P3.icc"
sips -m "$p3" sorgente.png --out base.xcassets/da_p3png.imageset/a.p3.png > /dev/null
sips -s format png --embedProfile "$p3" sorgente.png --out base.xcassets/da_p3ampiapng.imageset/a.p3ampia.png > /dev/null
for n in ruotata grande; do sips -s format jpeg sorgente.png --out "foto.xcassets/$n.imageset/a.jpg" > /dev/null; done
python3 -I "$here/ruota.py" foto.xcassets/ruotata.imageset/a.jpg; sips -Z 2000 foto.xcassets/grande.imageset/a.jpg > /dev/null
esegui() { # nome sorgente argomenti…
  local name="$1" source="$2"; shift 2; mkdir -p "$out/car/$name"
  # Ogni tanto actool si blocca da solo su un file valido: si riprova.
  for _ in 1 2 3; do
    xcrun actool --compile "$out/car/$name" --platform iphoneos --minimum-deployment-target 17.0 --target-device iphone --target-device ipad --development-region en \
      --output-format human-readable-text --output-partial-info-plist "$out/car/$name/parziale.plist" "$@" "$source" > "$out/car/$name.log" 2>&1 || true
    [ -f "$out/car/$name/Assets.car" ] && break
  done
  [ -f "$out/car/$name/Assets.car" ] || { echo "actool non ha compilato $name:"; cut -c1-400 "$out/car/$name.log"; return 1; }
}
jobs=()
avvia() { esegui "$@" & jobs+=($!); if [ $(( ${#jobs[@]} % 6 )) = 0 ]; then wait "${jobs[@]: -6}"; fi; }
for g in base vettori colori dati atlante simboli foto taglio_s9 taglio_t9 taglio_s3o taglio_t3o taglio_s3v taglio_t3v taglio_senza; do avvia $g $g.xcassets; done
for g in iconaUnica iconaScura; do
  avvia $g $g.xcassets --app-icon AppIcon --alternate-app-icon Altra --accent-color Accento
  avvia ${g}Tutte $g.xcassets --app-icon AppIcon --include-all-app-icons --accent-color Accento
done
for g in *.icon; do avvia "${g%.icon}" "$g" --app-icon "${g%.icon}"; done
for job in "${jobs[@]}"; do wait "$job"; done
ls "$out/car" | grep -vc "\.log$"
