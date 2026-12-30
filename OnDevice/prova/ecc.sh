cd "$(dirname "$0")"; W="$RUNNER_TEMP/ecc"; mkdir -p "$W"; R=../../Packages/OnDeviceKit/Sources/OnDeviceRun; SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" -g -O2 -DODRUN_DEBUG -I$R/include $R/*.c guida.c -lc++ -framework CoreFoundation -o "$W/guida" 2>&1 | grep -E "error|undefined"
xcrun clang++ -arch arm64 -std=c++17 -O2 -mmacosx-version-min=14.0 -isysroot "$SDK" ecc.cpp -o "$W/ecc" 2>/dev/null
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos14.0 async.swift -o "$W/async"
limit() { perl -e 'alarm shift; exec @ARGV' "$@"; }
for a in "" x; do limit 20 "$W/guida" "$W/ecc" $a; echo "uscita $?"; done
cat > "$W/l" <<'L'
process handle SIGSEGV SIGBUS SIGILL SIGTRAP -p true -s false -n false
settings set platform.plugin.darwin.ignored-exceptions EXC_BAD_ACCESS|EXC_BAD_INSTRUCTION
breakpoint set -n abort
run
bt 30
register read
L
limit 60 lldb -b -s "$W/l" -- "$W/guida" "$W/ecc" x 2>&1 | tail -90
VOLTE=60 limit 60 "$W/guida" "$W/async" > "$W/o" 2>&1; echo "uscita $?"; sed 's/giro [0-9]*/giro/' "$W/o" | sort | uniq -c | sort -rn | head -40; head -20 "$W/o"
