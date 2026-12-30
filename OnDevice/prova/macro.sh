git apply "$(dirname "$0")/zone.patch"
R="$RUNNER_TEMP/rust"; mkdir -p "$R/s"; B=https://static.rust-lang.org/dist/2026-12-24; V=1.101.0
for f in rustc-$V-aarch64-apple-darwin rust-std-$V-aarch64-apple-ios; do (cd "$R/s" && curl -sSfL "$B/$f.tar.xz" | tar xJ && "$f/install.sh" --prefix="$R/rust" --disable-ldconfig > /dev/null) & done; wait
echo 'pub extern "C" fn somma(a: i32, b: i32) -> i32 { a + b }' > "$R/s/a.rs"; echo "$R/s/a.rs" > "$R/prove"
for c in hashbrown-0.14.5; do curl -sSfL "https://static.crates.io/crates/${c%-*}/$c.crate" | tar xz -C "$R/s"; echo "$R/s/$c/src/lib.rs" >> "$R/prove"; done
export PROVA_RUST="$R"
perl -0pi -e 's/print\("ONDEVICE rust: (.*)"\)\n/try? ("rust: $1\\n").write(to: root.appendingPathComponent("esito-\\(name)-\\(level)"), atomically: true, encoding: .utf8)\n/' Packages/OnDeviceKit/Tests/OnDeviceKitTests/Engine/ProgramRunnerTests.swift; grep -n 'esito-' Packages/OnDeviceKit/Tests/OnDeviceKitTests/Engine/ProgramRunnerTests.swift
swift build --build-tests --package-path Packages/OnDeviceKit 2>&1 | grep error: 
swift test --skip-build --package-path Packages/OnDeviceKit --filter rustCompiler > "$R/log" 2>&1 & prova=$!
for n in 1 2 3 4 5 6 7 8; do sleep 50; kill -0 $prova 2>/dev/null || break; p=$(pgrep -f "swiftpm-testing-helper|xctest" | tail -1); echo "== $((n*50)) s"; ps -o rss=,time=,command= -p $p | cut -c1-90; cat "$R"/esito-* 2>/dev/null; if [ $n = 1 ] || [ $n = 4 ]; then sample $p 2 -mayDie 2>/dev/null | sed -n "/Call graph/,/Total number/p" | cut -c1-170 | head -90; fi; done
cat "$R"/esito-*; tail -40 "$R/log"; pkill -f swiftpm-testing; exit 0
