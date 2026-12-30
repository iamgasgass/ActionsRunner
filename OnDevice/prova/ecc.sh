cd "$(dirname "$0")"; W="$RUNNER_TEMP/ecc"; mkdir -p "$W"; R=../../Packages/OnDeviceKit/Sources/OnDeviceRun; SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun clang -arch arm64 -mmacosx-version-min=14.0 -isysroot "$SDK" -g -O2 -I$R/include $R/*.c guida.c -lc++ -o "$W/guida" 2>&1 | grep -E "error|undefined"
xcrun clang++ -arch arm64 -std=c++17 -O2 -mmacosx-version-min=14.0 -isysroot "$SDK" ecc.cpp -o "$W/ecc"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos14.0 async.swift -o "$W/async"
otool -l "$W/guida" | grep -A3 "eh_frame\|unwind_info" | head; xcrun dwarfdump --eh-frame "$W/guida" 2>/dev/null | grep -c val_expression
for a in "" x; do timeout 60 lldb -b -o "process handle SIGSEGV SIGBUS SIGILL SIGTRAP -p true -s false -n false" -o "settings set platform.plugin.darwin.ignored-exceptions EXC_BAD_ACCESS|EXC_BAD_INSTRUCTION" -o run -o "bt 30" -o "register read" -o "disassemble -c 12" -- "$W/guida" "$W/ecc" $a 2>&1 | tail -90; done
VOLTE=60 "$W/guida" "$W/async" 2>&1 | sort | uniq -c | sort -rn | head -80
