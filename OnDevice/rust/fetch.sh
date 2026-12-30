#!/usr/bin/env bash
# Scarica e controlla i sorgenti di Rust, se non ci sono già.
#
# uso: fetch.sh <cartella di lavoro>
set -euo pipefail
WORK=$(mkdir -p "$1" && cd "$1" && pwd) VERSION=1.101.0 SHA=cbf1722005834f9a35d2154c8030a20a948da03c5299d6aa33dbca82ea43a04a
[ ! -f "$WORK/rustc-$VERSION-src/x.py" ] || exit 0
curl -fsSL --retry 3 -o "$WORK/src.tar.xz" "https://static.rust-lang.org/dist/2026-12-24/rustc-$VERSION-src.tar.xz"
echo "$SHA  $WORK/src.tar.xz" | shasum -a 256 -c - > /dev/null
tar -xJf "$WORK/src.tar.xz" -C "$WORK"
rm "$WORK/src.tar.xz"
