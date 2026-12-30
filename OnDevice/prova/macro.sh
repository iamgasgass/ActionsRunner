set -x
XC=$(xcode-select -p); HOST="$XC/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host"; IOS="$XC/Platforms/iPhoneOS.platform/Developer/usr/lib/swift/host"; MAC="$XC/Platforms/MacOSX.platform/Developer/usr/lib/swift/host"
swiftc --version
for d in "$HOST" "$IOS" "$MAC"; do ls -la "$d"; done
find "$XC" -name "SwiftSyntax*.swiftmodule" -o -name "SwiftSyntax*.swiftinterface" -o -name "SwiftCompilerPlugin*" | head -20
find "$HOST" -name "*.swiftinterface" | head -40
for f in SwiftSyntax SwiftSyntaxMacros SwiftLibraryPluginProvider; do echo "== $f"; nm -gU "$HOST/lib$f.dylib" | wc -l; nm -gU "$HOST/lib$f.dylib" | grep -c 'Tj$'; nm -u "$HOST/lib$f.dylib" | grep -iE 'dlsym|dlopen|typeBy|ByMangled' | xcrun swift-demangle; otool -L "$HOST/lib$f.dylib"; done
nm -gU "$HOST/libSwiftSyntaxMacros.dylib" | head -5
strings "$HOST/libSwiftSyntax.dylib" | grep -iE 'swift-syntax|swiftlang' | head
head -5 "$HOST"/SwiftSyntaxMacros.swiftmodule/*.swiftinterface
