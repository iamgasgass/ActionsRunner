"""Aggiunge a un JPEG l'indicazione "ruotato di 90 gradi"."""
import struct, sys
data = open(sys.argv[1], "rb").read(); at = 2; keep = b""
while data[at + 1] in range(0xE0, 0xF0): at += 2 + struct.unpack(">H", data[at + 2:at + 4])[0]
body = b"Exif\0\0MM\0*\0\0\0\x08\0\x01\x01\x12\0\x03\0\0\0\x01\0\x06\0\0\0\0\0\0"
open(sys.argv[1], "wb").write(data[:2] + b"\xFF\xE1" + struct.pack(">H", len(body) + 2) + body + data[at:])
