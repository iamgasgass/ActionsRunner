# Riassume un rapporto di crash di macOS (.ips): il motivo e le funzioni del thread caduto. Uso: crash.py <file>
import json, sys

with open(sys.argv[1], encoding="utf-8", errors="replace") as file:
    file.readline()  # La prima riga è un'intestazione a parte.
    report = json.loads(file.read())
print("Crash:", report.get("exception"), report.get("termination"))
for name, lines in (report.get("asi") or {}).items():
    print(" ", name, *lines)
images = report.get("usedImages", [])
for thread in report.get("threads", []):
    if thread.get("triggered"):
        for frame in thread.get("frames", [])[:45]:
            index = frame.get("imageIndex", -1)
            image = images[index].get("name", "?") if 0 <= index < len(images) else "?"
            where = f"  {frame['sourceFile']}:{frame.get('sourceLine')}" if "sourceFile" in frame else ""
            print(f"  {image}  {frame.get('symbol', hex(frame.get('imageOffset', 0)))}{where}")
