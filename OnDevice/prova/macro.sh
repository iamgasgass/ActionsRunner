# Prove veloci dell'esecutore sul Mac, senza aspettare tutta la build.
# Eccezioni di C++.
set -o pipefail
R="$RUNNER_TEMP/rust"; mkdir -p "$R/s"; B=https://static.rust-lang.org/dist/2026-12-24; V=1.101.0
for f in rustc-$V-aarch64-apple-darwin rust-std-$V-aarch64-apple-ios; do (cd "$R/s" && curl -sSfL "$B/$f.tar.xz" | tar xJ && "$f/install.sh" --prefix="$R/rust" --disable-ldconfig > /dev/null) & done; wait
echo 'pub extern "C" fn somma(a: i32, b: i32) -> i32 { a + b }' > "$R/s/a.rs"; echo "$R/s/a.rs" > "$R/prove"
for c in hashbrown-0.14.5 regex-syntax-0.8.5; do curl -sSfL "https://static.crates.io/crates/${c%-*}/$c.crate" | tar xz -C "$R/s"; echo "$R/s/$c/src/lib.rs" >> "$R/prove"; done
while read -r n; do for o in 0 3; do echo "nativo $n $o"; time "$R/rust/bin/rustc" --crate-type rlib --crate-name prova --edition 2021 --target aarch64-apple-ios -C opt-level=$o --cap-lints allow --cfg 'feature="std"' "$n" -o "$R/s/x.rlib"; done; done < "$R/prove"
export PROVA_RUST="$R"
swift test --package-path Packages/OnDeviceKit --filter "${PROVE:-MacroHostTests|ProgramRunnerTests|OnDeviceRunTests}" 2>&1 | grep -vE "^\[[0-9]+/" | tail -400
