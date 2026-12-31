#!/usr/bin/env bash
# Prepara il motore di compilazione sul dispositivo, prima di `xcodegen generate`:
#   1. scarica e verifica (sha256) ToolchainKit e gli header di clang elencati in deps.json;
#   2. aggiunge a ToolchainKit l'API con cui si usa anche il suo clang (clang/ClangShim.cpp);
#   3. compila l'interprete Python per gli script dei progetti (python/build.sh);
#   4. ricava dal TUO Xcode le parti di Apple che non si possono ridistribuire nel repository
#      (plugin delle macro, compiler runtime, header della libreria standard di C++ e frasi di Siri).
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
    curl -fsSL --retry 10 --retry-delay 15 --retry-all-errors -o "$file.part" "$(field baseURL)$name" || die "download non riuscito: $name"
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
  [ "$asset" != clang-headers ] || continue
  sdk=iphoneos target=arm64-apple-ios17.0
  [ "$asset" = ios ] || { sdk=iphonesimulator; target+=-simulator; }
  # Le stesse opzioni con cui è compilata LLVM: senza RTTI le classi derivate non cercano informazioni che la libreria non ha.
  xcrun --sdk "$sdk" clang++ -target "$target" -std=c++17 -fno-rtti -fno-exceptions -fvisibility=hidden -Os -Wall -Werror \
    -c "$HERE/clang/ClangShim.cpp" -o "$WORK/$asset/ClangShim.o"
  xcrun ar -r "$WORK/$asset/lib/libToolchainKit.a" "$WORK/$asset/ClangShim.o"
  xcrun ranlib -no_warning_for_no_symbols "$WORK/$asset/lib/libToolchainKit.a"
  cp "$HERE/clang/ClangShim.h" "$WORK/$asset/headers/"
  cat > "$WORK/$asset/headers/module.modulemap" << 'EOF'
module ToolchainKit {
  header "ToolchainShim.h"
  header "ClangShim.h"
  export *
}
EOF
  args+=(-library "$WORK/$asset/lib/libToolchainKit.a" -headers "$WORK/$asset/headers")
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
cxx="$(xcrun --sdk iphoneos --show-sdk-path)/usr/include/c++/v1"
[ -f "$cxx/vector" ] || cxx="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/include/c++/v1"
[ -f "$cxx/vector" ] || die "manca la libreria standard di C++ in Xcode"
mkdir -p "$WORK/ResourceDir/c++"
cp -RL "$cxx" "$WORK/ResourceDir/c++/v1"
python3 -I "$HERE/sdk-headers.py" "$(xcrun --sdk iphoneos --show-sdk-path)" "$WORK/ResourceDir/sdk-headers"
# Le chiavi con cui Xcode firma ogni Info.plist, e le frasi comuni a tutte le scorciatoie di Siri.
python3 -I - "$WORK/ResourceDir/xcode.json" "BuildMachineOSBuild=$(sw_vers -buildVersion)" "DTCompiler=com.apple.compilers.llvm.clang.1_0" \
  "DTXcode=$(/usr/libexec/PlistBuddy -c 'Print :DTXcode' "$(xcode-select -p)/../Info.plist")" "DTXcodeBuild=$have" \
  "DTPlatformBuild=$(xcrun --sdk iphoneos --show-sdk-build-version)" "DTSDKBuild=$(xcrun --sdk iphoneos --show-sdk-build-version)" "sdk=$(xcrun --sdk iphoneos --show-sdk-version)" << 'EOF'
import json, sys
json.dump(dict(item.split("=", 1) for item in sys.argv[2:]), open(sys.argv[1], "w"), indent=2, sort_keys=True)
EOF
phrases="$(xcode-select -p)/../Frameworks/SiriSSUKitModel.framework/Versions/A/Resources"
for kind in prefix standardAppShortcutNegatives; do
  [ -f "$phrases/$kind/en.yaml" ] || die "mancano le frasi di Siri in Xcode"
  mkdir -p "$WORK/ResourceDir/siri"
  cp -R "$phrases/$kind" "$WORK/ResourceDir/siri/$kind"
done
for slice in "${SLICES[@]}"; do
  lib="libclang_rt.$slice.a"
  [ -f "$runtime/$lib" ] || die "manca $runtime/$lib"
  lipo -thin arm64 "$runtime/$lib" -output "$WORK/$lib"
  compression_tool -encode -a lzfse -i "$WORK/$lib" -o "$WORK/ResourceDir/$lib.lzfse"
  # Ciò con cui Swift usa le librerie di C++: moduli e header dove li cerca il compilatore, gli archivi per il linker.
  platform=iphoneos; [ "$slice" = ios ] || platform=iphonesimulator
  from="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/$platform"
  mkdir -p "$WORK/ResourceDir/$platform"
  for module in Cxx CxxStdlib; do
    mkdir "$WORK/ResourceDir/$platform/$module.swiftmodule"
    cp "$from/$module.swiftmodule"/arm64-apple-ios*.swiftinterface "$WORK/ResourceDir/$platform/$module.swiftmodule/" || die "manca $module in Xcode"
    lipo -thin arm64 "$from/libswift$module.a" -output "$WORK/libswift$module.a"
    compression_tool -encode -a lzfse -i "$WORK/libswift$module.a" -o "$WORK/ResourceDir/libswift$module.$slice.a.lzfse"
  done
  cp "$from"/libcxxshim.h "$from"/libcxxshim.modulemap "$from"/libcxxstdlibshim.h "$WORK/ResourceDir/$platform/"
done
rm -rf "$OUT/ResourceDir"
mv "$WORK/ResourceDir" "$OUT/"

for slice in "${SLICES[@]}"; do "$HERE/retag-plugins.sh" "$slice"; done
rm -rf "$OUT/Python"
ONDEVICE_CACHE="$CACHE" "$HERE/python/build.sh" "$OUT/Python" "${SLICES[@]}"
# ONDEVICE_RUST: la cartella con ciò che creano OnDevice/rust/build.sh e build-cargo.sh.
rm -rf "$OUT/Rust"
if [ -n "${ONDEVICE_RUST:-}" ] && [ -d "$ONDEVICE_RUST/rustc/rust" ] && [ -f "$ONDEVICE_RUST/cargo/libcargo.dylib" ]; then
  for slice in "${SLICES[@]}"; do "$HERE/rust/pack.sh" "$ONDEVICE_RUST" "$OUT/Rust/$slice" "$slice"; done
else echo "Senza il compilatore di Rust: le librerie in Rust si prepareranno su GitHub"; fi
echo "Motore sul dispositivo pronto in $OUT (${SLICES[*]})"
