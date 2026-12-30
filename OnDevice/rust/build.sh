#!/usr/bin/env bash
# Compila rustc, il compilatore di Rust, perché giri su iOS: il motore lo usa dentro all'app, come quello di Swift.
#
# uso: build.sh <cartella di lavoro> <cartella di uscita>
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mkdir -p "$1" && cd "$1" && pwd) OUT=$(mkdir -p "$2" && cd "$2" && pwd)
VERSION=1.101.0
SOURCE="$WORK/rustc-$VERSION-src" IOS=aarch64-apple-ios

"$HERE/fetch.sh" "$WORK"
cd "$SOURCE"
# Un punto d'ingresso da chiamare dall'app, e le funzioni che su iOS mancano. Il resto dei sorgenti non cambia.
driver=compiler/rustc_driver/src
cp "$HERE/host.rs" $driver/
grep -q odk_rustc $driver/lib.rs || cat "$HERE/driver.rs" >> $driver/lib.rs
# Solo iPhone: gli altri processori raddoppierebbero le dimensioni.
cat > bootstrap.toml << EOF
change-id = "ignore"
[llvm]
download-ci-llvm = false
targets = "AArch64"
experimental-targets = ""
link-shared = false
[build]
build = "aarch64-apple-darwin"
host = ["$IOS"]
target = ["$IOS"]
docs = false
extended = false
locked-deps = true
vendor = true
[rust]
# Serve rust-objcopy, con cui il compilatore toglie i simboli.
llvm-tools = true
llvm-bitcode-linker = false
lld = false
debuginfo-level = 0
deny-warnings = false
strip = true
EOF
export IPHONEOS_DEPLOYMENT_TARGET=17.0
python3 x.py build --stage 2 compiler library
# Solo ciò che va nell'app: il resto è per il Mac, e contiene collegamenti che tornano ai sorgenti. La libreria standard sta con il
# compilatore che la userebbe dal Mac.
libraries="lib/rustlib/$IOS/lib"
ls -la "build/$IOS/stage2/lib" "build/aarch64-apple-darwin/stage2/$libraries"
rm -rf "$OUT/rust"
mkdir -p "$OUT/rust/$libraries"
cp -L "build/$IOS/stage2/lib"/librustc_driver-*.dylib "$OUT/rust/lib/"
cp -L "build/aarch64-apple-darwin/stage2/$libraries"/*.rlib "build/aarch64-apple-darwin/stage2/$libraries"/*.rmeta "$OUT/rust/$libraries/"
du -sh "$OUT/rust"
driver=$(ls "$OUT"/rust/lib/librustc_driver-*.dylib)
nm -gU "$driver" | grep -E ' _odk_(rustc|set_hooks)$'
# Se il linker avesse preferito quelle del sistema, il compilatore non potrebbe avviare niente.
if nm -u "$driver" | grep -E '^ *_(posix_spawnp?|fork|waitpid|wait4|_NSGetArgv|dlopen|exit|abort|writev?)$'; then echo "::error::usa ancora le funzioni del sistema"; exit 1; fi
