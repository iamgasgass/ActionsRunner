#!/usr/bin/env python3
"""Controlla che un IPA si possa firmare e avviare in LiveContainer (e con SideStore, Sideloadly, ...).

uso: check-ipa.py <file.ipa> [<file.ipa> ...]

Ogni file eseguibile deve essere un Mach-O arm64 a 64 bit "thin": i firmatari si bloccano su file fat e archivi `ar`.
LiveContainer inoltre trasforma l'eseguibile in una dylib e gli aggiunge load command: servono LC_MAIN, __PAGEZERO da
4 GB, spazio libero dopo l'header e chained fixups coerenti con i segmenti.
"""
import plistlib
import struct
import sys
import zipfile

MH_MAGIC_64, ARM64 = 0xFEEDFACF, 0x0100000C
LC_SEGMENT_64, LC_BUILD_VERSION = 0x19, 0x32
LC_MAIN, LC_CHAINED = 0x80000028, 0x80000034
DYLIB_COMMANDS = {0xC, 0x80000018, 0x8000001F, 0x80000023}
MIN_HEADER_SPACE = 1024


def check_macho(data: bytes) -> tuple[dict, list[str]]:
    problems, info = [], {"commands": set(), "dylibs": [], "segments": []}
    _, cpu, _, filetype, count, size = struct.unpack_from("<6I", data)
    if cpu != ARM64:
        problems.append(f"CPU {cpu:#x} invece di arm64")
    offset, first_section = 32, len(data)
    for _ in range(count):
        command, length = struct.unpack_from("<2I", data, offset)
        info["commands"].add(command)
        if command == LC_SEGMENT_64:
            name = data[offset + 8:offset + 24].rstrip(b"\0").decode()
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<4Q", data, offset + 24)
            info["segments"].append((name, vmaddr, vmsize, fileoff, filesize))
            for index in range(struct.unpack_from("<I", data, offset + 64)[0]):
                at = offset + 72 + 80 * index
                section_size, section_offset = struct.unpack_from("<QI", data, at + 40)
                if section_size and section_offset:
                    first_section = min(first_section, section_offset)
        elif command in DYLIB_COMMANDS:
            start = offset + struct.unpack_from("<I", data, offset + 8)[0]
            info["dylibs"].append(data[start:data.index(b"\0", start)].decode())
        elif command == LC_CHAINED:
            info["chained"] = struct.unpack_from("<2I", data, offset + 8)
        elif command == LC_BUILD_VERSION:
            info["build"] = struct.unpack_from("<3I", data, offset + 8)
        offset += length
    info["filetype"] = filetype
    info["space"] = first_section - (32 + size)
    return info, problems


def check_guest(info: dict, data: bytes) -> list[str]:
    problems = []
    if info["filetype"] != 2:
        problems.append("non è un eseguibile (MH_EXECUTE)")
    if LC_MAIN not in info["commands"]:
        problems.append("manca LC_MAIN")
    if info["space"] < MIN_HEADER_SPACE:
        problems.append(f"solo {info['space']} byte liberi dopo l'header (minimo {MIN_HEADER_SPACE})")
    names = [s[0] for s in info["segments"]]
    if not names or names[0] != "__PAGEZERO" or info["segments"][0][2] != 1 << 32:
        problems.append("__PAGEZERO mancante o di dimensione inattesa")
    if names[-1:] != ["__LINKEDIT"]:
        problems.append("__LINKEDIT non è l'ultimo segmento")
    if "chained" in info:
        start = info["chained"][0]
        starts = start + struct.unpack_from("<I", data, start + 4)[0]
        if struct.unpack_from("<I", data, starts)[0] != len(names):
            problems.append("i chained fixups non corrispondono al numero di segmenti")
    if info.get("build", (0,))[0] != 2:
        problems.append(f"piattaforma {info.get('build', (0,))[0]} invece di iOS (2)")
    return problems


def check_ipa(path: str) -> bool:
    ok, binaries, main_info = True, 0, None
    with zipfile.ZipFile(path) as archive:
        plists = [n for n in archive.namelist() if n.startswith("Payload/") and n.count("/") == 2 and n.endswith(".app/Info.plist")]
        if len(plists) != 1:
            print(f"{path}: attesa una sola app in Payload/, trovate {len(plists)}")
            return False
        root = plists[0][:-len("Info.plist")]
        executable = root + plistlib.loads(archive.read(plists[0]))["CFBundleExecutable"]
        if executable not in archive.namelist():
            print(f"{path}: manca l'eseguibile {executable}")
            return False
        for item in archive.infolist():
            if item.is_dir():
                continue
            problems = []
            with archive.open(item) as stream:
                head = stream.read(8)
            magic = struct.unpack("<I", head[:4])[0] if len(head) >= 4 else 0
            if head == b"!<arch>\n" or item.filename.endswith((".a", ".o")):
                problems.append("archivio o file oggetto: i firmatari lo rifiutano")
            elif head[:4] in (b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"):
                problems.append("binario fat")
            elif magic == MH_MAGIC_64:
                binaries += 1
                data = archive.read(item)
                info, problems = check_macho(data)
                if item.filename == executable:
                    main_info = info
                    problems += check_guest(info, data)
                    if not (item.external_attr >> 16) & 0o111:
                        problems.append("non ha il permesso di esecuzione")
            for problem in problems:
                ok = False
                print(f"{path}: {item.filename}: {problem}")
    if main_info is None:
        print(f"{path}: l'eseguibile dell'app non è un Mach-O")
        return False
    if ok:
        print(f"{path}: ok ({binaries} binari arm64, {main_info['space']} byte liberi dopo l'header)")
    return ok


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    sys.exit(0 if all([check_ipa(p) for p in sys.argv[1:]]) else 1)
