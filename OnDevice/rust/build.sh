#!/usr/bin/env bash
# Compila rustc, il compilatore di Rust, perché giri su iOS: il motore lo usa dentro all'app, come quello di Swift.
#
# uso: build.sh <cartella di lavoro> <cartella di uscita>
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mkdir -p "$1" && cd "$1" && pwd) OUT=$(mkdir -p "$2" && cd "$2" && pwd)
VERSION=1.101.0 SHA=cbf1722005834f9a35d2154c8030a20a948da03c5299d6aa33dbca82ea43a04a
SOURCE="$WORK/rustc-$VERSION-src" IOS=aarch64-apple-ios

if [ ! -f "$SOURCE/x.py" ]; then
  curl -fsSL --retry 3 -o "$WORK/src.tar.xz" "https://static.rust-lang.org/dist/2026-12-24/rustc-$VERSION-src.tar.xz"
  echo "$SHA  $WORK/src.tar.xz" | shasum -a 256 -c - > /dev/null
  tar -xJf "$WORK/src.tar.xz" -C "$WORK"
  rm "$WORK/src.tar.xz"
fi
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
sysroot="build/$IOS/stage2"
ls -la "$sysroot" "$sysroot/lib" "$sysroot/lib/rustlib"/*/lib
rm -rf "$OUT/rust"
cp -RL "$sysroot" "$OUT/rust"
du -sh "$OUT/rust"
driver=$(ls "$OUT"/rust/lib/librustc_driver-*.dylib)
nm -gU "$driver" | grep -E ' _odk_(rustc|set_hooks)$'
# Se il linker avesse preferito quelle del sistema, il compilatore non potrebbe avviare niente.
if nm -u "$driver" | grep -E '^ *_(posix_spawnp?|fork|waitpid|wait4|_NSGetArgv|dlopen|exit|abort|writev?)$'; then echo "::error::usa ancora le funzioni del sistema"; exit 1; fi
