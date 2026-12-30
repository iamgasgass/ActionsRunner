bash "$(dirname "$0")/ecc.sh"
set -o pipefail
swift test --package-path Packages/OnDeviceKit --filter "${PROVE:-MacroHostTests|ProgramRunnerTests|OnDeviceRunTests}" 2>&1 | grep -vE "^\[[0-9]+/" | tail -400
esito=$?
R="$RUNNER_TEMP/rust"; mkdir -p "$R/s"; B=https://static.rust-lang.org/dist/2026-12-24; V=1.101.0
for f in rustc-$V-aarch64-apple-darwin rust-std-$V-aarch64-apple-ios; do (cd "$R/s" && curl -sSfL "$B/$f.tar.xz" | tar xJ && "$f/install.sh" --prefix="$R/rust" --disable-ldconfig > /dev/null) & done; wait
echo 'pub extern "C" fn somma(a: i32, b: i32) -> i32 { a + b }' > "$R/s/a.rs"; echo "$R/s/a.rs" > "$R/prove"
for c in hashbrown-0.14.5 regex-syntax-0.8.5; do curl -sSfL "https://static.crates.io/crates/${c%-*}/$c.crate" | tar xz -C "$R/s"; echo "$R/s/$c/src/lib.rs" >> "$R/prove"; done
export PROVA_RUST="$R"
(while sleep 60; do ps -Ao rss,etime,comm | grep -i xctest\|swiftpm-testing | head -2; done) & vigile=$!
perl -e 'alarm 420; exec @ARGV' swift test --skip-build --package-path Packages/OnDeviceKit --filter rustCompiler 2>&1 | grep -vE "^\[[0-9]+/" | tail -100; kill $vigile; exit $esito
