#!/usr/bin/env bash
# Prepara per l'app ciò che hanno creato build.sh e build-cargo.sh.
#
# uso: pack.sh <cartella con rustc/ e cargo/> <cartella di uscita> [ios|iossim|macos]
set -euo pipefail
FROM=$1 OUT=$(mkdir -p "$2" && cd "$2" && pwd) KIND=${3:-ios} TARGET=aarch64-apple-ios
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cp "$FROM"/rustc/rust/lib/librustc_driver-*.dylib "$OUT/libodkrustc.dylib"
cp "$FROM/cargo/libcargo.dylib" "$OUT/libodkcargo.dylib"
chmod u+w "$OUT"/*.dylib
for name in rustc cargo; do
  file="$OUT/libodk$name.dylib"
  # Nel simulatore gira lo stesso codice: cambia solo il sistema dichiarato.
  if [ "$KIND" = iossim ]; then xcrun vtool -set-build-version iossim 17.0 27.2 -replace -output "$file" "$file"; fi
  # Per provarli sul Mac: vedi RustPhoneTests.
  if [ "$KIND" = macos ]; then
    xcrun vtool -set-build-version macos 14.0 27.2 -replace -output "$file" "$file"
    # cargo collega UIKit solo per scrivere la versione di iOS in `cargo version --verbose`.
    install_name_tool -change /System/Library/Frameworks/{UIKit.framework/UIKit,AppKit.framework/AppKit} "$file"
  fi
  install_name_tool -id "@rpath/libodk$name.dylib" "$file"
  codesign -f -s - "$file"
  # Tutto ciò che non è del sistema dovrebbe viaggiare nell'app: non deve esserci.
  if otool -L "$file" | tail -n +2 | grep -vE '^[[:space:]]+(/usr/lib/|/System/Library/|@rpath/libodk)'; then echo "error: $name usa librerie che nell'app non ci sono" >&2; exit 1; fi
done
# La libreria standard, nella cartella dove il compilatore la cerca.
libraries="rust/lib/rustlib/$TARGET/lib"
mkdir -p "$WORK/$libraries"
# I tipi stanno in un file (.rmeta) e il codice in un altro (.rlib).
cp "$FROM/rustc/$libraries"/*.rlib "$FROM/rustc/$libraries"/*.rmeta "$WORK/$libraries/"
for name in std core alloc proc_macro; do ls "$WORK/$libraries"/lib$name-*.{rlib,rmeta} > /dev/null; done
COPYFILE_DISABLE=1 tar -C "$WORK" --format ustar -czf "$OUT/rust.tar.gz" rust
security find-certificate -a -p /System/Library/Keychains/SystemRootCertificates.keychain > "$OUT/certificati.pem"
grep -q 'BEGIN CERTIFICATE' "$OUT/certificati.pem"
ls -la "$OUT"
