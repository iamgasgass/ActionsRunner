set -x
T="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift"; SDK=$(xcrun --sdk iphoneos --show-sdk-path)
for p in iphoneos iphonesimulator macosx; do ls -la "$T/$p" | grep -i cxx; ls "$T/$p/Cxx.swiftmodule" "$T/$p/CxxStdlib.swiftmodule"; done
find "$SDK/usr/lib/swift" -iname '*cxx*' | head; find "$SDK/usr/include/c++" -name '*.modulemap' | head -3
cat "$T/iphoneos/libcxxshim.modulemap"; head -3 "$T"/iphoneos/Cxx.swiftmodule/arm64-apple-ios.swiftinterface | cut -c1-600
W="$RUNNER_TEMP/cxx"; mkdir -p "$W/R/iphoneos" "$W/M" "$W/H" "$W/c"; cp -R "$T/shims" "$W/R/"; for f in Cxx.swiftmodule CxxStdlib.swiftmodule libcxxshim.h libcxxshim.modulemap libcxxstdlibshim.h; do cp -R "$T/iphoneos/$f" "$W/R/iphoneos/"; done
mkdir -p "$W/R/c++"; cp -RL "$SDK/usr/include/c++/v1" "$W/R/c++/v1" 2>/dev/null || cp -RL "$T/../../include/c++/v1" "$W/R/c++/v1"; cp -R "$(xcrun clang -print-resource-dir)" "$W/R/clang"
printf 'module Motore { header "motore.hpp" requires cplusplus export * }\n' > "$W/H/module.modulemap"
printf '#pragma once\n#include <string>\n#include <vector>\nstruct Motore { std::vector<int> numeri{3,1,2}; std::string nome() const { return "ciao"; } int somma() const { int t = 0; for (int n : numeri) t += n; return t; } };\n' > "$W/H/motore.hpp"
printf 'import Motore\nimport CxxStdlib\npublic func prova() -> String { let m = Motore(); var n = 0; for x in m.numeri { n += Int(x) }; return String(m.nome()) + "\\(m.somma() + CInt(n)) \\(m.numeri.sorted())" }\n' > "$W/a.swift"
F=$(xcrun -f swift-frontend)
for extra in "" "-Xcc -nostdinc++ -Xcc -isystem -Xcc $W/R/c++/v1"; do for opt in "-Xcc -std=c++20" ""; do "$F" -c "$W/a.swift" -o "$W/a.o" -parse-as-library -O -module-name A -target arm64-apple-ios17.0 -sdk "$SDK" -resource-dir "$W/R" -module-cache-path "$W/c" -I "$W/H" -cxx-interoperability-mode=default $extra $opt 2>&1 | tail -15; ls -la "$W/a.o"; nm -u "$W/a.o" | grep -i cxx | head; rm -f "$W/a.o"; done; done
