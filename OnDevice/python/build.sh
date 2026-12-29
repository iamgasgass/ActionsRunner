#!/usr/bin/env bash
# Compila l'interprete Python che esegue gli script python3 dei progetti: una sola libreria dinamica, con dentro tutti i
# moduli scritti in C, e un archivio con quelli scritti in Python. iOS non permette di avviare un python3 separato.
#
# uso: build.sh <cartella di uscita> <ios|iossim|macos> ...
#      -> <uscita>/<ios|iossim|macos>/libodkpython.dylib e <uscita>/python.zip
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=$(mkdir -p "$1" && cd "$1" && pwd); shift
CACHE="${ONDEVICE_CACHE:-$HERE/../build/cache}"
mkdir -p "$CACHE"
CACHE=$(cd "$CACHE" && pwd)
die() { echo "error: $*" >&2; exit 1; }
field() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["python"][sys.argv[2]])' "$HERE/../deps.json" "$1"; }

# Il risultato dipende solo da questi file, dalla versione di Python e da Xcode.
KEY=$({ cat "$HERE/build.sh" "$HERE/PythonShim.c" "$HERE/PythonShim.h" "$HERE/avvio.py" "$HERE/libreria.py"; field sha256; xcodebuild -version; } | shasum -a 256 | cut -c1-16)
DONE="$CACHE/python-$KEY"
mkdir -p "$DONE"

missing=()
for kind in "$@"; do
  [[ $kind == ios || $kind == iossim || $kind == macos ]] || die "architettura sconosciuta: $kind"
  [ -f "$DONE/$kind/libodkpython.dylib" ] || missing+=("$kind")
done
if [ ${#missing[@]} -gt 0 ] || [ ! -f "$DONE/python.zip" ]; then
  WORK=$(mktemp -d "$DONE/.tmp.XXXXXX")
  trap 'rm -rf "$WORK"' EXIT
  archive="$CACHE/$(basename "$(field url)")"
  if [ ! -f "$archive" ] || [ "$(shasum -a 256 "$archive" | cut -d' ' -f1)" != "$(field sha256)" ]; then
    curl -fsSL --retry 3 --retry-all-errors -o "$archive.part" "$(field url)" || die "download di Python non riuscito"
    [ "$(shasum -a 256 "$archive.part" | cut -d' ' -f1)" = "$(field sha256)" ] || { rm -f "$archive.part"; die "Python non corrisponde allo sha256 atteso"; }
    mv "$archive.part" "$archive"
  fi
  mkdir "$WORK/src"
  tar -xJf "$archive" -C "$WORK/src" --strip-components 1
  SRC="$WORK/src"
  # Moduli che servono librerie esterne, un altro processo o un terminale: sull'iPhone non ci sono.
  for m in _ssl _hashlib _ctypes _ctypes_test _bz2 _lzma _zstd _sqlite3 readline _curses _curses_panel _dbm _gdbm _tkinter _uuid _multiprocessing _posixshmem _remote_debugging _scproxy syslog; do export "py_cv_module_$m=n/a"; done
  export MODULE_BUILDTYPE=static
  # Un ambiente pulito: ciò che si installa con Homebrew è per il Mac e non deve finire nell'app.
  CLEAN=/usr/bin:/bin:/usr/sbin:/sbin
  jobs=$(sysctl -n hw.ncpu)
  common=(--disable-test-modules --without-ensurepip --without-readline)

  run() { local log="$WORK/$1.log"; shift; "$@" > "$log" 2>&1 || { tail -60 "$log" >&2; die "Python non si compila ($(basename "$log"))"; }; }
  shared() {  # shared <tipo> <sdk> <target>
    local kind=$1 sdk=$2 target=$3 dir="$WORK/$1"
    mkdir -p "$DONE/$kind"
    local libraries=()
    while IFS= read -r file; do libraries+=("$file"); done < <(find "$dir/Modules" -name '*.a')
    xcrun --sdk "$sdk" clang -target "$target" -dynamiclib -Os -Wall -fvisibility=hidden -I"$SRC/Include" -I"$dir" \
      "$HERE/PythonShim.c" "$dir/libpython3.14.a" "${libraries[@]}" -lz -framework CoreFoundation -Wl,-dead_strip \
      -exported_symbols_list "$WORK/simboli" -install_name @rpath/libodkpython.dylib -o "$WORK/$kind.dylib"
    xcrun strip -x "$WORK/$kind.dylib"
    codesign -f -s - "$WORK/$kind.dylib"
    mv "$WORK/$kind.dylib" "$DONE/$kind/libodkpython.dylib"
  }
  printf '_odk_python_run\n_odk_python_interrupt\n' > "$WORK/simboli"

  # La versione per il Mac serve sempre: Python si compila solo con un Python uguale.
  mkdir "$WORK/macos"
  (cd "$WORK/macos"; export PATH=$CLEAN CFLAGS=-Os; run macos-configure ../src/configure "${common[@]}"; run macos-make make -j"$jobs" all)
  python="$WORK/macos/python.exe"
  [ -x "$python" ] || die "manca python.exe"
  "$python" -I -B "$HERE/libreria.py" "$SRC/Lib" "$HERE/avvio.py" "$WORK/python.zip"

  for kind in ${missing[@]+"${missing[@]}"}; do
    case $kind in
      macos) shared macos macosx arm64-apple-macos14.0; continue ;;
      ios) host=arm64-apple-ios17.0 sdk=iphoneos ;;
      iossim) host=arm64-apple-ios17.0-simulator sdk=iphonesimulator ;;
    esac
    mkdir "$WORK/$kind"
    (cd "$WORK/$kind"; export PATH="$SRC/Apple/iOS/Resources/bin:$CLEAN" CFLAGS=-Os
      run "$kind-configure" ../src/configure "${common[@]}" --host="$host" --build=arm64-apple-darwin --with-build-python="$python" --enable-framework="$WORK/$kind/framework"
      run "$kind-make" make -j"$jobs" libpython3.14.a)
    shared "$kind" "$sdk" "$host"
  done
  mv "$WORK/python.zip" "$DONE/python.zip"
fi

cp "$DONE/python.zip" "$OUT/"
for kind in "$@"; do
  mkdir -p "$OUT/$kind"
  cp "$DONE/$kind/libodkpython.dylib" "$OUT/$kind/"
  printf 'libodkpython (%s): %s byte\n' "$kind" "$(stat -f%z "$OUT/$kind/libodkpython.dylib")"
done
