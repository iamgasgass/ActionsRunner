#!/bin/bash
# Crea Motore.xcframework, il framework statico in C++ usato dai test del motore sul dispositivo.
# uso: make-test-framework.sh <cartella>
set -euo pipefail
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir "$work/include"
printf 'int motore_somma(int a, int b);\n' > "$work/include/motore.h"
printf 'module Motore {\n  header "motore.h"\n  export *\n}\n' > "$work/include/module.modulemap"
cat > "$work/m.cpp" <<'C'
#include <stdexcept>
#include <string>
// Eccezioni, stringhe e memoria: simboli che vengono solo da libc++ e libc++abi.
extern "C" int motore_somma(int a, int b) {
    try { throw std::runtime_error(std::to_string(a + b)); } catch (const std::exception &e) { return std::stoi(e.what()); }
}
C
args=()
for sdk in iphoneos iphonesimulator; do
  target=arm64-apple-ios17.0; [ $sdk = iphoneos ] || target+=-simulator
  mkdir "$work/$sdk"
  xcrun --sdk $sdk clang++ -std=c++17 -target $target -c "$work/m.cpp" -o "$work/$sdk/m.o"
  xcrun libtool -static -o "$work/$sdk/libmotore.a" "$work/$sdk/m.o"
  args+=(-library "$work/$sdk/libmotore.a" -headers "$work/include")
done
rm -rf "$1/Motore.xcframework"
xcodebuild -create-xcframework "${args[@]}" -output "$1/Motore.xcframework"
