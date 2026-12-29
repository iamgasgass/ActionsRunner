#!/bin/bash
# Compila gli esempi con ibtool e stampa il risultato nel log, per imparare il formato. Temporaneo.
W=$(mktemp -d); python3 -I "$(dirname "$0")/campioni.py" "$W/in"; mkdir -p "$W/out"
O="--errors --warnings --output-format human-readable-text --minimum-deployment-target 17.0 --target-device iphone --target-device ipad --module App --auto-activate-custom-fonts"
one() { f=$1; n=$(basename "$f"); b=${n%.*}
  if [ "${n##*.}" = xib ]; then ibtool $O --compile "$W/out/$b.nib" "$f"; else ibtool $O --compilation-directory "$W/c/$b" "$f" && ibtool $O --link "$W/out/$b" "$W/c/$b/$b.storyboardc"; fi > "$W/log-$b" 2>&1
  echo "PROVA $n $? $(grep -i error "$W/log-$b" | grep -v '^/\*' | head -4 | sed "s|$W||g" | tr '\n' ' ' | cut -c1-500)"; }
find "$W/in" -type f | sort > "$W/lista"
while read -r f; do one "$f" & while [ "$(jobs -r | wc -l)" -ge 4 ]; do sleep 0.2; done; done < "$W/lista"; wait
# Gli storyboard dei modelli di Xcode, con i segnaposto riempiti, e altri sistemi minimi.
mkdir -p "$W/in/modelli"; find "$DEVELOPER_DIR/Platforms/iPhoneOS.platform" \( -name '*.storyboard' -o -name '*.xib' \) -path '*emplates*' | sort > "$W/tutti"
while read -r f; do h=$(echo "$f" | md5 | cut -c1-6); sed -E 's/___[A-Za-z_]+(:[a-zA-Z]+)?___/Nome/g' "$f" > "$W/in/modelli/m$h.${f##*.}"; echo "PROVA modello m$h ${f#*Templates/}"; done < "$W/tutti"
for f in "$W"/in/modelli/*; do one "$f" & while [ "$(jobs -r | wc -l)" -ge 4 ]; do sleep 0.2; done; done; wait
P="$W"; for m in 15.0 26.0; do O="${O/target 17.0/target $m}"; O="${O/target 15.0/target $m}"; W="$P/altri/$m"; mkdir -p "$W/out"; for f in Viste Vincoli Regole Etichette Pulsanti Immagini Campi Barre Controlli Tabelle Testi; do one "$P/in/$f.xib"; done; for f in Passaggi Schede TabelleSB; do one "$P/in/$f.storyboard"; done; mkdir -p "$P/out/$m"; cp -R "$W/out/" "$P/out/$m/"; done; W="$P"
cp -R "$W/in" "$W/out/"
tar -C "$W" -cf - out | xz -9e | base64 -b 400 | sed 's/^/DATI /'
