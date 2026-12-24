#!/usr/bin/env bash
# Prepara il motore di compilazione sul dispositivo, prima di `xcodegen generate`:
#   1. scarica e verifica (sha256) ToolchainKit e gli header di clang elencati in deps.json;
#   2. ricava dal TUO Xcode le parti di Apple che non si possono ridistribuire nel repository
#      (plugin delle macro e compiler runtime).
# Il risultato finisce in OnDevice/build/, ignorata da git.
#
# uso: OnDevice/prepare.sh [ios] [iossim]     (predefinito: ios)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT="$HERE/build"
CACHE="${ONDEVICE_CACHE:-$OUT/cache}"
SLICES=("$@"); [ ${#SLICES[@]} -gt 0 ] || SLICES=(ios)

die() { echo "error: $*" >&2; exit 1; }
for tool in curl zstd python3 xcodebuild; do
  command -v "$tool" > /dev/null || die "manca '$tool' (brew install $tool)"
done
for slice in "${SLICES[@]}"; do [[ $slice == ios || $slice == iossim ]] || die "architettura sconosciuta: $slice"; done

field() { python3 -I -c 'import json,sys
v = json.load(open(sys.argv[1]))
for key in sys.argv[2:]: v = v[key]
print(v)' "$HERE/deps.json" "$@"; }

want=$(field xcodeBuild)
have=$(xcodebuild -version | awk '/Build version/{print $3}')
# Plugin e runtime devono venire dallo stesso Swift di ToolchainKit: con un altro Xcode le macro fallirebbero sul telefono.
[ "$have" = "$want" ] || die "serve Xcode $(field xcodeVersion) ($want); quello selezionato è $have (usa DEVELOPER_DIR o xcode-select)"

fetch() {  # fetch <asset>: scarica in cache, verifica, stampa il percorso
  local name sha file
  name=$(field assets "$1" name); sha=$(field assets "$1" sha256); file="$CACHE/$name"
  if [ ! -f "$file" ] || [ "$(shasum -a 256 "$file" | cut -d' ' -f1)" != "$sha" ]; then
    echo "scarico $name" >&2
    curl -fsSL --retry 3 --retry-all-errors -o "$file.part" "$(field baseURL)$name" || die "download non riuscito: $name"
    [ "$(shasum -a 256 "$file.part" | cut -d' ' -f1)" = "$sha" ] || { rm -f "$file.part"; die "$name non corrisponde allo sha256 atteso"; }
    mv "$file.part" "$file"
  fi
  echo "$file"
}

mkdir -p "$CACHE" "$OUT"
WORK=$(mktemp -d "$OUT/.tmp.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

args=()
for asset in "${SLICES[@]}" clang-headers; do
  file=$(fetch "$asset") || exit 1
  mkdir "$WORK/$asset"
  zstd -dqc "$file" | tar -xf - -C "$WORK/$asset"
  [ "$asset" = clang-headers ] || args+=(-library "$WORK/$asset/lib/libToolchainKit.a" -headers "$WORK/$asset/headers")
done
xcodebuild -create-xcframework "${args[@]}" -output "$WORK/ToolchainKit.xcframework" > /dev/null
rm -rf "$OUT/ToolchainKit.xcframework"
mv "$WORK/ToolchainKit.xcframework" "$OUT/"

# Cartella -resource-dir: header di clang e compiler runtime. Gli archivi `ar` viaggiano compressi, perché chi rifirma
# l'IPA (LiveContainer, SideStore, ...) scambierebbe un .a per un Mach-O.
headers=$(ls -d "$WORK"/clang-headers/lib/clang/*/include | head -1)
runtime="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/clang/$(basename "$(dirname "$headers")")/lib/darwin"
mkdir -p "$WORK/ResourceDir/clang"
cp -R "$headers" "$WORK/ResourceDir/clang/include"
for slice in "${SLICES[@]}"; do
  lib="libclang_rt.$slice.a"
  [ -f "$runtime/$lib" ] || die "manca $runtime/$lib"
  lipo -thin arm64 "$runtime/$lib" -output "$WORK/$lib"
  compression_tool -encode -a lzfse -i "$WORK/$lib" -o "$WORK/ResourceDir/$lib.lzfse"
done
rm -rf "$OUT/ResourceDir"
mv "$WORK/ResourceDir" "$OUT/"

for slice in "${SLICES[@]}"; do "$HERE/retag-plugins.sh" "$slice"; done
echo "Motore sul dispositivo pronto in $OUT (${SLICES[*]})"
