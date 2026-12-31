"""Crea cataloghi con ogni tipo di elemento, da compilare con actool per confrontarli con i nostri."""
import json, os, struct, sys, zlib

root = sys.argv[1]
def png(w, h, f, mode="rgba", bits=8, icc=None, chunks=b""):
    n = {"rgba": 4, "rgb": 3, "ga": 2, "g": 1}[mode]; kind = {"rgba": 6, "rgb": 2, "ga": 4, "g": 0}[mode]
    raw = b"".join(b"\0" + b"".join(struct.pack(">%d%s" % (n, "B" if bits == 8 else "H"), *f(x, y)) for x in range(w)) for y in range(h))
    def c(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    out = b"\x89PNG\r\n\x1a\n" + c(b"IHDR", struct.pack(">IIBBBBB", w, h, bits, kind, 0, 0, 0))
    out += c(b"iCCP", b"p\0\0" + zlib.compress(icc)) if icc else c(b"sRGB", b"\0")
    return out + c(b"IDAT", zlib.compress(raw)) + c(b"IEND", b"")
def rgba(x, y): return (x * 7 % 256, y * 11 % 256, (x + y) * 5 % 256, 255 if (x + y) % 3 else 100)
def rgb(x, y): return (x * 7 % 256, y * 11 % 256, (x + y) * 5 % 256)
def save(path, data):
    path = os.path.join(root, path); os.makedirs(os.path.dirname(path), exist_ok=True)
    open(path, "wb").write(data if isinstance(data, bytes) else data.encode())
def contents(folder, **v): save(folder + "/Contents.json", json.dumps({**v, "info": {"author": "xcode", "version": 1}}))
def catalog(name): contents(name + ".xcassets"); return name + ".xcassets/"
def imageset(c, name, items, files, **p):
    contents(f"{c}{name}.imageset", images=items, **({"properties": p} if p else {}))
    for k, v in files.items(): save(f"{c}{name}.imageset/{k}", v)
dark = [{"appearance": "luminosity", "value": "dark"}]; light = [{"appearance": "luminosity", "value": "light"}]
high = [{"appearance": "contrast", "value": "high"}]
u = {"idiom": "universal"}
one = {**u, "filename": "a.png"}

c = catalog("base")
imageset(c, "scale", [{**u, "filename": f"a{s}.png", "scale": f"{s}x"} for s in (1, 2, 3)], {f"a{s}.png": png(20 * s, 10 * s, rgba) for s in (1, 2, 3)})
imageset(c, "unica", [one], {"a.png": png(200, 100, rgb, "rgb")})
imageset(c, "scura", [one, {**u, "filename": "b.png", "appearances": dark}, {**u, "filename": "c.png", "appearances": high}, {**u, "filename": "d.png", "appearances": dark + high}, {**u, "filename": "e.png", "appearances": light}],
         {f + ".png": png(130, 70, rgb, "rgb") for f in "abcde"})
imageset(c, "modello", [one], {"a.png": png(100, 100, rgba)}, **{"template-rendering-intent": "template"})
imageset(c, "originale", [one], {"a.png": png(100, 100, rgba)}, **{"template-rendering-intent": "original"})
imageset(c, "grigia", [one], {"a.png": png(100, 100, lambda x, y: (x * 2,), "g")})
imageset(c, "grigiaAlfa", [one], {"a.png": png(100, 100, lambda x, y: (x * 2, y * 2), "ga")})
imageset(c, "verso", [{**one, "language-direction": "left-to-right"}, {**u, "filename": "b.png", "language-direction": "right-to-left"}], {"a.png": png(100, 60, rgba), "b.png": png(100, 60, rgb, "rgb")})
imageset(c, "specchio", [{**one, "language-direction": "left-to-right"}], {"a.png": png(100, 60, rgba)})
imageset(c, "classi", [one, {**u, "filename": "b.png", "width-class": "compact"}, {**u, "filename": "c.png", "height-class": "regular"}, {**u, "filename": "d.png", "width-class": "regular", "height-class": "compact"}], {f + ".png": png(100, 60, rgba) for f in "abcd"})
imageset(c, "dispositivi", [{"idiom": i, "filename": i + ".png", "scale": "2x"} for i in ("iphone", "ipad", "car", "universal")] + [{"idiom": "iphone", "subtype": "retina4", "filename": "r.png", "scale": "2x"}], {i + ".png": png(100, 60, rgba) for i in ("iphone", "ipad", "car", "universal", "r")})
resize = lambda mode, center, caps: {"mode": mode, "center": center, "cap-insets": caps}
imageset(c, "tagliata9", [{**one, "scale": "2x", "resizing": resize("9-part", {"mode": "stretch", "width": 4, "height": 6}, {"top": 10, "left": 20, "bottom": 30, "right": 40})}], {"a.png": png(100, 60, rgba)})
imageset(c, "tagliata3o", [{**one, "scale": "1x", "resizing": resize("3-part-horizontal", {"mode": "tile", "width": 4}, {"left": 20, "right": 40})}], {"a.png": png(100, 60, rgba)})
imageset(c, "tagliata3v", [{**one, "scale": "1x", "resizing": resize("3-part-vertical", {"mode": "fill", "height": 4}, {"top": 20, "bottom": 10})}], {"a.png": png(100, 60, rgba)})
imageset(c, "allineata", [{**one, "scale": "2x", "alignment-insets": {"top": 2, "left": 4, "bottom": 6, "right": 8}}], {"a.png": png(100, 60, rgba)})
imageset(c, "lingue", [one, {**u, "filename": "b.png", "locale": "it"}, {**u, "filename": "c.png", "locale": "fr"}], {f + ".png": png(100, 60, rgba) for f in "abc"}, localizable=True)
imageset(c, "piccola1", [one], {"a.png": png(12, 12, rgba)}); imageset(c, "piccola2", [one], {"a.png": png(16, 10, rgba)})
imageset(c, "compressa", [one], {"a.png": png(100, 60, rgb, "rgb")}, **{"compression-type": "lossy"})
imageset(c, "senzaPerdita", [one], {"a.png": png(100, 60, rgb, "rgb")}, **{"compression-type": "lossless"})
for ext in ("jpg", "heic", "p3.png", "p3ampia.png"):
    imageset(c, "da_" + ext.replace(".", ""), [{**u, "filename": "a." + ext, "scale": "2x"}], {})
save("sorgente.png", png(120, 80, rgb, "rgb"))
contents(c + "Gruppo", properties={"provides-namespace": True})
imageset(c + "Gruppo/", "dentro", [one], {"a.png": png(100, 60, rgba)})

c = catalog("vettori")
svg = '<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"><path d="M2 2h20v10H2z" fill="#ff0000"/><circle cx="12" cy="17" r="4" fill="#0000ff" fill-opacity=".5"/></svg>'
pdf = b"%PDF-1.3\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj\n3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 30 20]/Contents 4 0 R/Resources<<>>>>endobj\n4 0 obj<</Length 24>>stream\n1 0 0 rg 0 0 15 20 re f \nendstream endobj\ntrailer<</Root 1 0 R>>\n%%EOF"
for name, ext, data in (("svg", "svg", svg), ("pdf", "pdf", pdf)):
    imageset(c, name, [{**u, "filename": "a." + ext}], {"a." + ext: data})
    imageset(c, name + "Vettore", [{**u, "filename": "a." + ext}], {"a." + ext: data}, **{"preserves-vector-representation": True})
    imageset(c, name + "Modello", [{**u, "filename": "a." + ext}], {"a." + ext: data}, **{"template-rendering-intent": "template"})
imageset(c, "svgScuro", [{**u, "filename": "a.svg"}, {**u, "filename": "b.svg", "appearances": dark}], {"a.svg": svg, "b.svg": svg.replace("ff0000", "00ff00")})
imageset(c, "svgTaglio", [{**u, "filename": "a.svg", "resizing": resize("9-part", {"mode": "stretch", "width": 4, "height": 6}, {"top": 5, "left": 6, "bottom": 7, "right": 8})}], {"a.svg": svg})

c = catalog("colori")
def colorset(name, *items): contents(f"{c}{name}.colorset", colors=[{**u, **i} for i in items])
def col(space, *v): return {"color": {"color-space": space, "components": dict(zip(("red", "green", "blue", "alpha") if len(v) == 4 else ("white", "alpha"), v))}}
colorset("srgb", col("srgb", "0.200", "0.4", "128", "1.000")); colorset("p3", col("display-p3", "0.2", "0x40", "1.0", "0.5"))
colorset("scuro", col("srgb", "1.0", "0", "0", "1.0"), {**col("srgb", "0", "1.0", "0", "1.0"), "appearances": dark}, {**col("srgb", "0", "0", "1.0", "1.0"), "appearances": high})
colorset("grigio", col("gray-gamma-22", "0.3", "1.0")); colorset("grigioEsteso", col("extended-gray", "1.3", "1.0"))
colorset("esteso", col("extended-srgb", "1.2", "-0.1", "0.5", "1.0")); colorset("lineare", col("extended-linear-srgb", "0.2", "0.3", "0.5", "1.0"))
colorset("sistema", {"color": {"platform": "ios", "reference": "systemBlueColor"}}, {"color": {"platform": "ios", "reference": "systemRedColor"}, "appearances": dark})
colorset("sistemaEtichetta", {"color": {"platform": "universal", "reference": "labelColor"}})
colorset("dispositivi", col("srgb", "1.0", "0", "0", "1.0"), {**col("srgb", "0", "1.0", "0", "1.0"), "idiom": "ipad"}); colorset("vuoto", {})
colorset("gamma", {**col("srgb", "1.0", "0", "0", "1.0"), "display-gamut": "sRGB"}, {**col("display-p3", "1.0", "0", "0", "1.0"), "display-gamut": "display-P3"})
contents(c + "stile.colorset", colors=[{**u, **col("srgb", "1.0", "0", "0", "1.0")}], properties={"localizable": True})

c = catalog("dati")
contents(c + "testo.dataset", data=[{**u, "filename": "a.txt", "universal-type-identifier": "public.plain-text"}]); save(c + "testo.dataset/a.txt", "ciao mondo\n" * 5)
contents(c + "json.dataset", data=[{**u, "filename": "a.json"}, {"idiom": "ipad", "filename": "b.json"}]); save(c + "json.dataset/a.json", "{}"); save(c + "json.dataset/b.json", '{"a": 1}')
contents(c + "binario.dataset", data=[{**u, "filename": "a.bin"}]); save(c + "binario.dataset/a.bin", bytes(range(256)) * 40)

c = catalog("atlante")
contents(c + "Folletti.spriteatlas", properties={"provides-namespace": True})
for i in range(3): imageset(c + "Folletti.spriteatlas/", f"f{i}", [{**u, "filename": f"a{s}.png", "scale": f"{s}x"} for s in (1, 2)], {f"a{s}.png": png((10 + 4 * i) * s, 12 * s, rgba) for s in (1, 2)})
imageset(c + "Folletti.spriteatlas/", "opaco", [one], {"a.png": png(30, 20, rgb, "rgb")})

for i in ("Unica", "Scura"):
    c = catalog("icona" + i)
    items = [{"idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "a.png"}]
    files = {"a.png": png(1024, 1024, lambda x, y: (x // 4, y // 4, 128), "rgb")}
    if i == "Scura":
        items += [{**items[0], "filename": "b.png", "appearances": dark}, {**items[0], "filename": "c.png", "appearances": [{"appearance": "luminosity", "value": "tinted"}]}]
        files["b.png"] = png(1024, 1024, lambda x, y: (x // 4, y // 8, 60, 255 if x > 200 else 0)); files["c.png"] = png(1024, 1024, lambda x, y: (x // 4,) * 3, "rgb")
    for name in ("AppIcon", "Altra"):
        contents(c + name + ".appiconset", images=items)
        for k, v in files.items(): save(f"{c}{name}.appiconset/{k}", v)
    colors = c + "Accento.colorset"; contents(colors, colors=[{**u, **col("srgb", "1.0", "0", "0", "1.0")}])

icon = {"fill": {"automatic-gradient": "extended-srgb:0.0,0.5,1.0,1.0"}, "groups": [
    {"layers": [{"image-name": "forma.svg", "name": "forma", "fill": {"solid": "srgb:1.0,1.0,1.0,1.0"}, "position": {"scale": 1.2, "translation-in-points": [10, -20]}}], "shadow": {"kind": "neutral", "opacity": 0.5}, "translucency": {"enabled": True, "value": 0.5}},
    {"layers": [{"image-name": "foto.png", "name": "foto", "glass": False}], "shadow": {"kind": "layer-color", "opacity": 0.3}, "translucency": {"enabled": False, "value": 0.5}}],
    "supported-platforms": {"squares": "shared", "circles": ["watchOS"]}}
save("Composta.icon/icon.json", json.dumps(icon))
save("Composta.icon/Assets/forma.svg", '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><path d="M300 300h424v424H300z" fill="#fff"/></svg>')
save("Composta.icon/Assets/foto.png", png(1024, 1024, lambda x, y: (x // 4, 80, y // 4, 255 if (x - 512) ** 2 + (y - 512) ** 2 < 90000 else 0)))

c = catalog("simboli")
def symbol(rects):
    guides = "".join(f'<line id="{n}-{s}" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="{y}" y2="{y}"/>' for s, b in (("S", 696), ("M", 1126), ("L", 1556)) for n, y in (("Baseline", b), ("Capline", b - 70.459)))
    margins = "".join(f'<line id="{k}-margin-{w}-S" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" x1="{x}" x2="{x}" y1="600.785" y2="720.121"/>' for w, l, r in (("Ultralight", 515.4, 603.8), ("Regular", 1391.3, 1506.3), ("Black", 2853.4, 2981.9)) for k, x in (("left", l), ("right", r)))
    body = "".join(f'<g id="{w}-S" transform="matrix(1 0 0 1 {x} 696)">{rects(t)}</g>' for w, x, t in (("Black", 2853.4, 12), ("Regular", 1391.3, 8), ("Ultralight", 515.4, 3)))
    return f'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
<svg version="1.1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="3300" height="2200">
<style>.monochrome-0 {{fill:#000000}}
.multicolor-0:tintColor {{fill:#007AFF}}
.multicolor-1:systemRedColor {{fill:#FF3B30}}
.hierarchical-0:primary {{fill:#212121}}
.hierarchical-1:secondary {{fill:#8E8E8E}}</style>
<g id="Notes"><rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/><text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1933)">Template v.5.0</text></g>
<g id="Guides">{guides}{margins}</g><g id="Symbols">{body}</g></svg>'''
square = lambda t: f'<path class="monochrome-0 multicolor-0:tintColor hierarchical-0:primary SFSymbolsPreview000000" d="M10 0L80 0L80 {-t}L10 {-t}Z"/><path class="monochrome-0 multicolor-1:systemRedColor hierarchical-1:secondary SFSymbolsPreview000000" d="M10 -70L80 -70L80 {-70 + t}L10 {-70 + t}Z"/>'
contents(c + "linee.symbolset", symbols=[{**u, "filename": "a.svg"}]); save(c + "linee.symbolset/a.svg", symbol(square))

# I dati ripetitivi, per vedere se actool li comprime.
c = "dati.xcassets/"
contents(c + "ripetuto.dataset", data=[{**u, "filename": "a.txt", "universal-type-identifier": "public.plain-text"}]); save(c + "ripetuto.dataset/a.txt", "abcdefgh" * 4000)

# Altri simboli: con ogni variante disegnata a mano, senza classi di colore, con una sola variante.
c = "simboli.xcassets/"
plain = lambda t: f'<path d="M10 0L80 0L80 {-t}L10 {-t}Z"/>'
curve = lambda t: f'<path class="monochrome-0 multicolor-0:tintColor hierarchical-0:primary" d="M 10.5 -10 C 20 -30, 40.25 -30 {50 + t} -10 S 70 10 80 -10 v {t} h -20 q -5 5 -10 0 t -10 0 l -5 -5 z"/>'
def full(rects):
    text = symbol(rects); at = text.index('<g id="Symbols">'); groups = ""
    for k, size in enumerate("SML"):
        for j, w in enumerate(("Ultralight", "Thin", "Light", "Regular", "Medium", "Semibold", "Bold", "Heavy", "Black")):
            f = (1, 1.25, 1.6)[k]; groups += f'<g id="{w}-{size}" transform="matrix({f} 0 0 {f} {515.4 + 292.25 * j} {696 + 430 * k})">{rects(3 + j)}</g>'
    return text[:at] + '<g id="Symbols">' + groups + "</g></svg>"
for name, text in (("senzaClassi", symbol(plain)), ("curve", symbol(curve)), ("tutte", full(square)), ("vecchio", full(plain).replace("Template v.5.0", "Template v.2.0"))):
    contents(c + name + ".symbolset", symbols=[{**u, "filename": "a.svg"}]); save(c + name + ".symbolset/a.svg", text)
contents(c + "coppia.symbolset", symbols=[{**u, "filename": "a.svg", "language-direction": "left-to-right"}, {**u, "filename": "b.svg", "language-direction": "right-to-left"}])
for f in "ab": save(c + f"coppia.symbolset/{f}.svg", symbol(curve if f == "a" else plain))

# Altre immagini: ritagli da soli in un catalogo, foto ruotata.
caps = {"top": 10, "left": 20, "bottom": 30, "right": 40}
for name, r in (("s9", resize("9-part", {"mode": "stretch", "width": 4, "height": 6}, caps)), ("t9", resize("9-part", {"mode": "tile", "width": 4, "height": 6}, caps)),
                ("s3o", resize("3-part-horizontal", {"mode": "stretch", "width": 4}, {"left": 20, "right": 40})), ("t3o", resize("3-part-horizontal", {"mode": "tile", "width": 4}, {"left": 20, "right": 40})),
                ("s3v", resize("3-part-vertical", {"mode": "stretch", "height": 4}, {"top": 20, "bottom": 10})), ("t3v", resize("3-part-vertical", {"mode": "tile", "height": 4}, {"top": 20, "bottom": 10})),
                ("senza", resize("9-part", {"mode": "stretch"}, caps))):
    d = catalog("taglio_" + name); imageset(d, "x", [{**one, "scale": "2x", "resizing": r}], {"a.png": png(100, 60, rgba)})
d = catalog("foto")
for n in ("ruotata", "grande"): imageset(d, n, [{**u, "filename": "a.jpg", "scale": "2x"}], {})

# Altre icone di Icon Composer.
tri = "extended-srgb:1.0,0.0,0.0,1.0", "display-p3:0.0,1.0,0.0,0.5", "extended-gray:0.5,1.0"
shape = '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><path d="M300 300h424v424H300z" fill="#f00"/></svg>'
photo = png(1024, 1024, lambda x, y: (x // 4, 80, y // 4, 255 if (x - 512) ** 2 + (y - 512) ** 2 < 90000 else 0))
def ico(name, **v):
    save(f"{name}.icon/icon.json", json.dumps({**v, "supported-platforms": {"squares": "shared"}}))
    save(f"{name}.icon/Assets/forma.svg", shape); save(f"{name}.icon/Assets/foto.png", photo)
def lay(file="forma", **v): return {"image-name": file + (".png" if file == "foto" else ".svg"), "name": file, **v}
ap = lambda k, a, b, t=None: {k + "-specializations": [{"value": a}, {"appearance": "dark", "value": b}] + ([{"appearance": "tinted", "value": t}] if t is not None else [])}
modes = ("darken", "multiply", "plus-darker", "lighten", "screen", "plus-lighter", "overlay", "soft-light", "hard-light", "normal")
ico("Fusioni", fill={"solid": tri[1]}, groups=[{"layers": [lay(**{"blend-mode": m, "name": m, "opacity": .5 + i / 100}) for i, m in enumerate(modes)]}, *[{"blend-mode": m, "layers": [lay()]} for m in modes[:3]]])
ico("Fusioni2", fill={"solid": tri[1]}, groups=[{"blend-mode": m, "layers": [lay()]} for m in modes[3:7]]); ico("Fusioni3", fill={"solid": tri[1]}, groups=[{"blend-mode": m, "layers": [lay()]} for m in modes[7:]])
ico("Riempimenti", fill={"linear-gradient": [tri[0], tri[2]], "orientation": {"start": {"x": .1, "y": .2}, "stop": {"x": .8, "y": .9}}}, groups=[{"layers": [lay(fill=f, name=n) for n, f in (("a", "automatic"), ("b", "none"), ("c", {"solid": tri[1]}), ("d", {"automatic-gradient": tri[0]}), ("e", {"linear-gradient": [tri[0], tri[1]], "orientation": {"start": {"x": .5, "y": 0}, "stop": {"x": .5, "y": 1}}}))]}])
for name, fill in (("Sistema", {"fill": "system-dark"}), ("SistemaChiaro", {"fill": "system-light"}), ("Automatico", {"fill": "automatic"}), ("SenzaFondo", {})): ico(name, **fill, groups=[{"layers": [lay("foto")]}])
ico("Gruppi", fill={"solid": tri[0]}, groups=[
    {"name": "uno", "layers": [lay()], "specular": False, "shadow": {"kind": "none", "opacity": 1}, "translucency": {"enabled": False, "value": .2}},
    {"name": "due", "layers": [lay()], "specular": True, "shadow": {"kind": "layer-color", "opacity": .7}, "translucency": {"enabled": True, "value": .3}, "blur-material": .6, "lighting": "individual", "opacity": .9},
    {"layers": [lay(), lay("foto", glass=True)], "lighting": "combined", "position": {"scale": .5, "translation-in-points": [100, 50]}, "shadow": {"kind": "neutral", "opacity": .4}},
    {"hidden": True, "layers": [lay()]}, {"layers": [lay(hidden=True), lay("foto", opacity=.25, position={"scale": 2, "translation-in-points": [-5, 7.5]})]}])
ico("Gruppi2", fill={"solid": tri[0]}, groups=[{"layers": [lay()], "blur-material": None}, {"layers": [lay()], "lighting": "individual"}, {"layers": [lay()], "translucency": {"enabled": True, "value": .3}, "position": {"scale": .5, "translation-in-points": [100, 50]}}, {"layers": [lay("foto", glass=True), lay()], "blur-material": .6, "opacity": .9}])
ico("Aspetti", **ap("fill", {"solid": tri[0]}, {"solid": tri[1]}, {"solid": tri[2]}), groups=[{
    **ap("shadow", {"kind": "neutral", "opacity": .1}, {"kind": "layer-color", "opacity": .2}, {"kind": "none", "opacity": .3}), **ap("specular", True, False), **ap("translucency", {"enabled": True, "value": .1}, {"enabled": False, "value": .2}),
    **ap("opacity", .9, .8, .7), **ap("blend-mode", "normal", "multiply"), **ap("blur-material", .1, .2),
    "layers": [lay(**ap("fill", {"solid": tri[0]}, {"solid": tri[1]}, {"automatic-gradient": tri[2]}), **ap("opacity", .5, .6, .7), **ap("hidden", False, True), **ap("glass", True, False)),
               lay("foto", **ap("image-name", "foto.png", "forma.svg"), **ap("position", {"scale": 1, "translation-in-points": [0, 0]}, {"scale": 2, "translation-in-points": [1, 2]}))]}])
