import Foundation

/// Pixel pronti per un catalogo: BGRA a 8 bit, oppure RGBA a 16 bit in virgola mobile per i colori oltre sRGB. La trasparenza è già moltiplicata.
struct CarBitmap {
    let width: Int, height: Int
    let isWide: Bool
    /// Le righe sono allineate a 32 byte, come le vuole CoreUI.
    let bytesPerRow: Int
    var pixels: Data

    var bytesPerPixel: Int { isWide ? 8 : 4 }

    init(width: Int, height: Int, isWide: Bool = false) {
        self.width = width
        self.height = height
        self.isWide = isWide
        bytesPerRow = (width * (isWide ? 8 : 4) + 31) & ~31
        pixels = Data(count: bytesPerRow * height)
    }

    var isOpaque: Bool {
        pixels.withUnsafeBytes { bytes in
            (0..<height).allSatisfy { row in
                let start = row * bytesPerRow
                if isWide { return (0..<width).allSatisfy { UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: start + $0 * 8 + 6, as: UInt16.self)) >= 0x3C00 } }
                return (0..<width).allSatisfy { bytes[start + $0 * 4 + 3] == 255 }
            }
        }
    }

    /// Copia un rettangolo di un'altra immagine. Le coordinate partono in alto a sinistra.
    mutating func copy(_ source: CarBitmap, x: Int, y: Int, width: Int, height: Int, toX: Int, toY: Int) {
        let size = bytesPerPixel, target = bytesPerRow, origin = source.bytesPerRow
        precondition(source.isWide == isWide && x + width <= source.width && y + height <= source.height && toX + width <= self.width && toY + height <= self.height)
        guard width > 0 else { return }
        pixels.withUnsafeMutableBytes { out in
            source.pixels.withUnsafeBytes { bytes in
                for row in 0..<height {
                    out.baseAddress!.advanced(by: (toY + row) * target + toX * size).copyMemory(from: bytes.baseAddress!.advanced(by: (y + row) * origin + x * size), byteCount: width * size)
                }
            }
        }
    }

    /// `MLEC`: i pixel divisi in tre gruppi di righe, ognuno compresso per conto suo.
    func body() -> Data {
        let rows = max(32, height / 3)
        var chunks: [(rows: Int, data: Data)] = [], start = 0
        while start < height {
            let count = min(rows, height - start), slice = pixels.subdata(in: start * bytesPerRow..<(start + count) * bytesPerRow)
            chunks.append((count, LZFSE.compress(slice) ?? LZFSE.stored(slice)))
            start += count
        }
        var out = Data("MLEC".utf8) + CarRendition.words([isOpaque ? 3 : 1, 4, chunks.count])
        for chunk in chunks { out += Data("KCBC".utf8) + CarRendition.words([0, 0, chunk.rows, chunk.data.count]) + chunk.data }
        return out
    }
}

/// Le misure di un'immagine: come si allarga e quali bordi non contano.
struct CarGeometry {
    /// Parti in ordine dall'alto a sinistra; l'origine di ognuna è in basso a sinistra.
    var slices: [(x: Int, y: Int, width: Int, height: Int)]
    var layout = CarRendition.Layout.onePart
    var insets = AssetCatalog.Image.Insets()
    let width: Int, height: Int

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        slices = [(0, 0, width, height)]
    }

    /// Colonne e righe dell'originale che restano: del centro si tiene solo la parte che si ripete.
    init(width: Int, height: Int, slicing: AssetCatalog.Image.Slicing?, factor: Double = 1) {
        self.init(width: width, height: height)
        guard let slicing, let plan = Self.plan(slicing, width: width, height: height, factor: factor) else { return }
        self.init(width: plan.columns.reduce(0) { $0 + $1.count }, height: plan.rows.reduce(0) { $0 + $1.count })
        layout = plan.layout
        slices = []
        var top = self.height
        for row in plan.rows {
            top -= row.count
            var x = 0
            for column in plan.columns { slices.append((x, top, column.count, row.count)); x += column.count }
        }
    }

    static func plan(_ slicing: AssetCatalog.Image.Slicing, width: Int, height: Int, factor: Double) -> (columns: [Range<Int>], rows: [Range<Int>], layout: UInt16)? {
        func parts(_ first: Double, _ last: Double, _ center: Double, _ length: Int) -> [Range<Int>]? {
            let start = Int((first * factor).rounded()), end = length - Int((last * factor).rounded())
            guard start >= 0, end > start, end <= length else { return nil }
            let size = min(end - start, max(1, Int((center * factor).rounded())))
            return [0..<start, start..<start + size, end..<length]
        }
        let isTile = slicing.centerMode != "stretch", insets = slicing.insets
        switch slicing.mode {
        case "3-part-horizontal":
            guard let columns = parts(insets.left, insets.right, slicing.centerWidth, width) else { return nil }
            return (columns, [0..<height], isTile ? CarRendition.Layout.threeHorizontalTile : CarRendition.Layout.threeHorizontalStretch)
        case "3-part-vertical":
            guard let rows = parts(insets.top, insets.bottom, slicing.centerHeight, height) else { return nil }
            return ([0..<width], rows, isTile ? CarRendition.Layout.threeVerticalTile : CarRendition.Layout.threeVerticalStretch)
        case "9-part":
            guard let columns = parts(insets.left, insets.right, slicing.centerWidth, width), let rows = parts(insets.top, insets.bottom, slicing.centerHeight, height) else { return nil }
            return (columns, rows, isTile ? CarRendition.Layout.nineTile : CarRendition.Layout.nineStretch)
        default: return nil
        }
    }

    /// L'immagine senza la parte del centro che non serve.
    static func apply(_ slicing: AssetCatalog.Image.Slicing?, to bitmap: CarBitmap, factor: Double = 1) -> CarBitmap {
        guard let slicing, let plan = plan(slicing, width: bitmap.width, height: bitmap.height, factor: factor) else { return bitmap }
        var out = CarBitmap(width: plan.columns.reduce(0) { $0 + $1.count }, height: plan.rows.reduce(0) { $0 + $1.count }, isWide: bitmap.isWide), y = 0
        for row in plan.rows {
            var x = 0
            for column in plan.columns {
                out.copy(bitmap, x: column.lowerBound, y: row.lowerBound, width: column.count, height: row.count, toX: x, toY: y)
                x += column.count
            }
            y += row.count
        }
        return out
    }

    var metadata: [(type: UInt32, value: Data)] {
        let inner = (width: width - Int(insets.left + insets.right), height: height - Int(insets.top + insets.bottom))
        return [(1001, CarRendition.words([slices.count] + slices.flatMap { [$0.x, $0.y, $0.width, $0.height] })),
                (1003, CarRendition.words([1, Int(insets.left), Int(insets.top), Int(insets.right), Int(insets.bottom), inner.width, inner.height]))]
    }
}

extension CarRendition {
    init(bitmap: CarBitmap, geometry: CarGeometry? = nil, name: String, scale: Int, flags: Flags = []) {
        let geometry = geometry ?? CarGeometry(width: bitmap.width, height: bitmap.height)
        self.init(name: name, layout: geometry.layout, flags: flags, width: bitmap.width, height: bitmap.height, scale: scale,
                  format: bitmap.isWide ? "RGBW" : "ARGB", colorSpace: bitmap.isWide ? 4 : 1)
        metadata = geometry.metadata + [Self.composition(opacity: 1), Self.orientation(), (1007, Self.words([bitmap.bytesPerRow]))]
        body = bitmap.body()
    }
}
