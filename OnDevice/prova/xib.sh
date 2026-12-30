#!/bin/bash
# Compila gli esempi con ibtool e stampa il risultato nel log, per imparare il formato. Temporaneo.
W=$(mktemp -d); python3 -I "$(dirname "$0")/campioni.py" "$W/in"; mkdir -p "$W/out"
O="--errors --warnings --output-format human-readable-text --minimum-deployment-target 17.0 --target-device iphone --target-device ipad --module App --auto-activate-custom-fonts"
one() { f=$1; n=$(basename "$f"); b=${n%.*}
  if [ "${n##*.}" = xib ]; then ibtool $O --compile "$W/out/$b.nib" "$f"; else ibtool $O --compilation-directory "$W/c/$b" "$f" && ibtool $O --link "$W/out/$b" "$W/c/$b/$b.storyboardc"; fi > "$W/log-$b" 2>&1
  echo "PROVA $n $? $(grep -iE 'error|warning' "$W/log-$b" | grep -v '^/\*' | head -4 | sed "s|$W||g" | tr '\n' ' ' | cut -c1-500)"; }
find "$W/in" -type f | sort > "$W/lista"
while read -r f; do one "$f" & while [ "$(jobs -r | wc -l)" -ge 4 ]; do sleep 0.2; done; done < "$W/lista"; wait
cp -R "$W/in" "$W/out/"
tar -C "$W" -cf - out | xz -9e | base64 -b 400 | sed 's/^/DATI /'
