#!/usr/bin/env bash
# Compila cargo come libreria da caricare nell'app.
#
# uso: build-cargo.sh <sorgenti di rustc> <file di uscita> [sistema]
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SOURCE=$(cd "$1/src/tools/cargo" && pwd) OUT=$(mkdir -p "$(dirname "$2")" && cd "$(dirname "$2")" && pwd)/$(basename "$2") TARGET=${3:-aarch64-apple-ios}
cd "$SOURCE"
program=src/bin/cargo
cp "$HERE/host.rs" $program/
grep -q odk_cargo $program/main.rs || cat "$HERE/cargo.rs" >> $program/main.rs
# Gli argomenti li dà l'app: quelli del processo sono i suoi.
sed -i.bak 's/cli(gctx)\.try_get_matches()/cli(gctx).try_get_matches_from(crate::host::arguments())/' $program/cli.rs
grep -q 'crate::host::arguments' $program/cli.rs
# Un pacchetto in più con gli stessi sorgenti e le stesse dipendenze del programma: Cargo.toml di cargo resta com'è.
mkdir -p crates/odk-cargo
# Le pagine del manuale, che cerca accanto a Cargo.toml.
ln -sfn ../../etc crates/odk-cargo/etc
ln -sfn ../../doc crates/odk-cargo/doc
{
  cat << EOF
[package]
name = "odk-cargo"
version = "0.0.0"
edition = "2024"
publish = false
[lib]
name = "cargo_app"
path = "../../$program/main.rs"
crate-type = ["cdylib"]
[dependencies]
cargo = { path = "../..", features = ["vendored-openssl", "vendored-libgit2"] }
EOF
  # iOS ha libcurl ma non la offre alle app.
  awk '/^\[/ { on = $0 == "[dependencies]"; next } on && NF { if ($1 ~ /^curl(\.|$)/) print "curl = { workspace = true, features = [\"http2\", \"static-curl\"] }"; else print }' Cargo.toml
  printf '[target."cfg(unix)".dependencies]\nlibc.workspace = true\n'
} > crates/odk-cargo/Cargo.toml
grep -q static-curl crates/odk-cargo/Cargo.toml
export RUST_HOST_TARGET=$TARGET IPHONEOS_DEPLOYMENT_TARGET=17.0 CARGO_PROFILE_RELEASE_DEBUG=0 CARGO_PROFILE_RELEASE_STRIP=symbols CARGO_PROFILE_RELEASE_OPT_LEVEL=s
# Su Linux le funzioni dell'eseguibile vincerebbero su quelle della libreria.
case $TARGET in *linux*) export RUSTFLAGS="-C link-arg=-Wl,-Bsymbolic" ;; esac
cargo build --release -p odk-cargo --target "$TARGET"
for kind in dylib so; do if [ -f "target/$TARGET/release/libcargo_app.$kind" ]; then cp "target/$TARGET/release/libcargo_app.$kind" "$OUT"; fi; done
ls -la "$OUT"
case $TARGET in *apple*)
  nm -gU "$OUT" | grep -E ' _odk_(cargo|set_hooks)$'
  if nm -u "$OUT" | grep -E '^ *_(posix_spawnp?|fork|waitpid|wait4|_NSGetArgv|dlopen|exit|abort|writev?)$'; then echo "::error::usa ancora le funzioni del sistema"; exit 1; fi
esac
