cd "$(dirname "$0")"; W="$RUNNER_TEMP/ecc"; mkdir -p "$W/s"; R=../../Packages/OnDeviceKit/Sources/OnDeviceRun; SDK=$(xcrun --sdk macosx --show-sdk-path); V=1.101.0
curl -sSfL "https://static.rust-lang.org/dist/2026-12-24/rustc-$V-aarch64-apple-darwin.tar.xz" | tar xJ -C "$W/s"
xcrun clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" -g -O2 -DODRUN_DEBUG -I$R/include $R/*.c guida.c -lc++ -lz -framework CoreFoundation -o "$W/guida" 2>&1 | grep -E "error|undefined"
time INIZIO=1 "$W/guida" "$W"/s/*/rustc/lib/libLLVM.dylib 2>&1 | tail -90
