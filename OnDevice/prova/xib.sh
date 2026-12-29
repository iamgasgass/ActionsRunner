#!/bin/bash
# Compila gli esempi con ibtool e stampa il risultato nel log, per imparare il formato. Temporaneo.
W=$(mktemp -d); python3 -I "$(dirname "$0")/campioni.py" "$W/in"; mkdir -p "$W/out"
O="--errors --warnings --output-format human-readable-text --minimum-deployment-target 17.0 --target-device iphone --target-device ipad --module App --auto-activate-custom-fonts"
one() { f=$1; n=$(basename "$f"); b=${n%.*}
  if [ "${n##*.}" = xib ]; then ibtool $O --compile "$W/out/$b.nib" "$f"; else ibtool $O --compilation-directory "$W/c/$b" "$f" && ibtool $O --link "$W/out/$b" "$W/c/$b/$b.storyboardc"; fi > "$W/log-$b" 2>&1
  echo "PROVA $n $? $(grep -i error "$W/log-$b" | grep -v '^/\*' | head -4 | sed "s|$W||g" | tr '\n' ' ' | cut -c1-500)"; }
find "$W/in" -type f | sort > "$W/lista"
while read -r f; do one "$f" & while [ "$(jobs -r | wc -l)" -ge 4 ]; do sleep 0.2; done; done < "$W/lista"; wait
# Modelli di Xcode e piattaforme presenti.
find "$DEVELOPER_DIR" \( -name '*.xib' -o -name '*.storyboard' \) -path '*emplates*' | sed "s|$DEVELOPER_DIR||" | head -60 | sed 's/^/PROVA modello /'
ls "$DEVELOPER_DIR/Platforms" | tr '\n' ' ' | sed 's/^/PROVA piattaforme /'; echo
T=$(find "$DEVELOPER_DIR" \( -name '*.xib' -o -name '*.storyboard' \) -path '*emplates*' | grep -i "ios\|touch\|iphone\|multi" | head -20); mkdir -p "$W/modelli"; echo "$T" | while read -r f; do [ -f "$f" ] && cp "$f" "$W/modelli/$(echo "$f" | md5 | cut -c1-6)-$(basename "$f")"; done
cp -R "$W/in" "$W/modelli" "$W/out/" 2>/dev/null
tar -C "$W" -cf - out | xz -9e | base64 -b 400 | sed 's/^/DATI /'
