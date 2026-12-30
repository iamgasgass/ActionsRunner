#!/usr/bin/env bash
# Fase di build di Xcode: mette nell'app ciò che OnDevice/prepare.sh ha preparato.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
APP="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
FRAMEWORKS="${TARGET_BUILD_DIR:?}/${FRAMEWORKS_FOLDER_PATH:?}"
SLICE=ios; [ "${PLATFORM_NAME:-}" != iphonesimulator ] || SLICE=iossim
PLUGINS="$HERE/build/Plugins/$SLICE"
[ -f "$PLUGINS/libSwiftInProcPluginServer.dylib" ] || { echo "error: esegui prima OnDevice/prepare.sh $SLICE" >&2; exit 1; }

[ -f "$HERE/build/Python/$SLICE/libodkpython.dylib" ] || { echo "error: esegui prima OnDevice/prepare.sh $SLICE" >&2; exit 1; }

mkdir -p "$APP/ResourceDir" "$APP/MacroModules" "$APP/SDKIndex" "$FRAMEWORKS"
rsync -a --delete "$HERE/build/ResourceDir/" "$APP/ResourceDir/"
# Nel simulatore servono entrambi i runtime (si compila anche per il dispositivo); sul telefono solo il suo.
[ "$SLICE" = iossim ] || rm -rf "$APP/ResourceDir"/*.iossim.a.lzfse "$APP/ResourceDir/iphonesimulator"
rsync -a --delete "$HERE/build/MacroModules/$SLICE/" "$APP/MacroModules/"
rsync -a --delete "$HERE/SDKIndex/" "$APP/SDKIndex/"
rsync -a "$PLUGINS/" "$FRAMEWORKS/"
cp "$HERE/build/Python/$SLICE/libodkpython.dylib" "$FRAMEWORKS/"
cp "$HERE/build/Python/python.zip" "$APP/python.zip"
# Il compilatore di Rust c'è solo se è già stato creato: vedi OnDevice/rust.
RUST="$HERE/build/Rust/$SLICE"
rm -f "$FRAMEWORKS"/libodkrustc.dylib "$FRAMEWORKS"/libodkcargo.dylib "$APP/rust.tar.gz" "$APP/certificati.pem"
if [ -f "$RUST/libodkrustc.dylib" ] && [ -f "$RUST/libodkcargo.dylib" ]; then
  cp "$RUST"/*.dylib "$FRAMEWORKS/"
  cp "$RUST/rust.tar.gz" "$RUST/certificati.pem" "$APP/"
fi
if [ "${CODE_SIGNING_ALLOWED:-YES}" != NO ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  codesign -f -s "$EXPANDED_CODE_SIGN_IDENTITY" "$FRAMEWORKS"/*.dylib
fi
