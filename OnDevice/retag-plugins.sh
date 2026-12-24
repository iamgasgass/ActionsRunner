#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Derivato da Appwright (Blackpaw Studio), scripts/retag-plugins.sh. Modificato: percorsi, vedi NOTICE.
#
# Copia dal tuo Xcode i plugin delle macro di Apple (SwiftUI, Observation, SwiftData, ...) e le librerie swift-syntax da cui
# dipendono, e li rende caricabili su iOS cambiando solo i load command (vtool, install_name_tool), mai il codice.
#
# uso: retag-plugins.sh ios|iossim      -> OnDevice/build/Plugins/<ios|iossim>/*.dylib
set -euo pipefail
ROOT=$(cd "$(dirname "$0")" && pwd)
KIND=${1:?ios|iossim}
XC=$(xcode-select -p)
PLUGINS="$XC/Platforms/iPhoneOS.platform/Developer/usr/lib/swift/host/plugins"
PLATHOST="$XC/Platforms/iPhoneOS.platform/Developer/usr/lib/swift/host"
HOST="$XC/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host"
MINOS=17.0
SDKVER=27.2
VARIANT_SYM='_$ss042_stdlib_isOSVersionAtLeastOrVariantVersiondE0yBi1_Bw_BwBwBwBwBwtF'
case $KIND in
  ios) PLATFORM=ios; SDKNAME=iphoneos; TRIPLE=arm64-apple-ios$MINOS ;;
  iossim) PLATFORM=iossim; SDKNAME=iphonesimulator; TRIPLE=arm64-apple-ios$MINOS-simulator ;;
  *) echo "uso: $0 ios|iossim" >&2; exit 2 ;;
esac
SDK=$(xcrun --sdk $SDKNAME --show-sdk-path)
OUT="$ROOT/build/Plugins/$KIND"
rm -rf "$OUT"; mkdir -p "$OUT"

# 1. Sources: every plugin, the in-proc server, then the @rpath closure of both.
srcs=("$PLUGINS"/*.dylib "$PLATHOST/libAppIntentSchemas.dylib"
      "$HOST/libSwiftInProcPluginServer.dylib")
for s in "${srcs[@]}"; do cp "$s" "$OUT/"; done
while :; do
  added=0
  for f in "$OUT"/*.dylib; do
    for dep in $(otool -L "$f" | awk 'NR>1 && $1 ~ /^@rpath\//{print $1}'); do
      name=$(basename "$dep")
      [ -f "$OUT/$name" ] && continue
      src=$(ls "$HOST/$name" "$PLATHOST/$name" 2>/dev/null | head -1)
      [ -n "$src" ] || { echo "unresolved $dep (from $(basename "$f"))" >&2; exit 1; }
      cp "$src" "$OUT/"; added=1
    done
  done
  [ $added = 1 ] || break
done
chmod u+w "$OUT"/*.dylib

# 2. Compat shim (re-exports the OS libswiftCore, so there is still one Swift runtime).
xcrun clang -target "$TRIPLE" -isysroot "$SDK" -dynamiclib -O2 \
  -install_name @rpath/libMacroOSCompat.dylib \
  -Wl,-reexport_library,"$SDK/usr/lib/swift/libswiftCore.tbd" \
  -o "$OUT/libMacroOSCompat.dylib" "$ROOT/MacroOSCompat.c"

# 3. Rewrite + re-tag.
for f in "$OUT"/*.dylib; do
  name=$(basename "$f")
  [ "$name" = libMacroOSCompat.dylib ] && continue
  codesign --remove-signature "$f" 2>/dev/null || true
  args=(-id "@rpath/$name")
  while read -r dep; do
    case $dep in
      /System/Library/*Frameworks/*.framework/Versions/*)
        args+=(-change "$dep" "$(sed -E 's|^(.*/([^/]+)\.framework)/Versions/[^/]+/.*$|\1/\2|' <<<"$dep")") ;;
      @rpath/*/../*) args+=(-change "$dep" "@rpath/$(basename "$dep")") ;;
      /Applications/*) ;; # own install name (LC_ID_DYLIB), replaced by -id
    esac
  done < <(otool -L "$f" | awk 'NR>1{print $1}')
  # (capture first: grep -q under pipefail turns the writer's SIGPIPE into "no match")
  fixups=$(dyld_info -fixups "$f")
  if grep -qF "libswiftCore/$VARIANT_SYM" <<<"$fixups"; then
    args+=(-change /usr/lib/swift/libswiftCore.dylib @rpath/libMacroOSCompat.dylib)
    echo "compat: $name"
  fi
  loadcmds=$(otool -l "$f")
  grep -A2 LC_RPATH <<<"$loadcmds" | grep -q 'path @loader_path ' || args+=(-add_rpath @loader_path)
  install_name_tool "${args[@]}" "$f" 2>"$OUT/.int.err" || { cat "$OUT/.int.err" >&2; exit 1; }
  vtool -set-build-version $PLATFORM $MINOS $SDKVER -replace -output "$f.tmp" "$f"
  mv "$f.tmp" "$f"
done

# 4. Sign ad hoc and report.
codesign -f -s - "$OUT"/*.dylib 2>&1 | grep -v 'replacing existing signature' || true
for f in "$OUT"/*.dylib; do
  printf '%-45s %10s  %s\n' "$(basename "$f")" "$(stat -f%z "$f")" \
    "$(vtool -show-build "$f" | awk '/platform|minos/{printf $2" "}')"
done
rm -f "$OUT/.int.err"
du -sh "$OUT"
