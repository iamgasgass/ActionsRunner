import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// Legge le immagini dei cataloghi e disegna quelle vettoriali.
enum AssetPixels {
    static let maxPixels = 16384

    struct Info {
        let width: Int, height: Int
        /// L'orientamento EXIF: 1 è diritta.
        let orientation: Int
        let isRGB: Bool
    }

    static func half(_ bits: UInt16) -> Float {
        let sign: Float = bits & 0x8000 == 0 ? 1 : -1, exponent = Int(bits >> 10 & 0x1F), fraction = Float(bits & 0x3FF)
        if exponent == 31 { return sign * .infinity }
        return sign * (exponent == 0 ? fraction * 0x1p-24 : (1 + fraction / 1024) * Float(sign: .plus, exponent: exponent - 15, significand: 1))
    }

    /// Vero se qualche colore non sta in sRGB. Uno scarto minimo viene dagli arrotondamenti.
    static func exceedsSRGB(_ bitmap: CarBitmap) -> Bool {
        guard bitmap.isWide else { return false }
        return bitmap.pixels.withUnsafeBytes { bytes in
            for y in 0..<bitmap.height {
                for x in 0..<bitmap.width {
                    func value(_ index: Int) -> Float { half(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: y * bitmap.bytesPerRow + x * 8 + index * 2, as: UInt16.self))) }
                    let alpha = value(3)
                    for index in 0..<3 { let one = value(index); if one > alpha + 0.012 || one < -0.012 { return true } }
                }
            }
            return false
        }
    }

    #if canImport(ImageIO)
    private static func source(_ url: URL) throws -> CGImageSource {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary), CGImageSourceGetCount(source) > 0 else {
            throw OnDeviceError("\(url.lastPathComponent) non è un'immagine leggibile.")
        }
        return source
    }

    static func info(_ url: URL) throws -> Info {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(try source(url), 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            throw OnDeviceError("\(url.lastPathComponent) non è un'immagine leggibile.")
        }
        return Info(width: width, height: height, orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1, isRGB: properties[kCGImagePropertyColorModel] as? String == kCGImagePropertyColorModelRGB as String)
    }

    /// L'immagine diritta, com'è nel file.
    static func load(_ url: URL) throws -> CGImage {
        let file = try source(url), orientation = try info(url).orientation
        let image = orientation == 1 ? CGImageSourceCreateImageAtIndex(file, 0, nil) : CGImageSourceCreateThumbnailAtIndex(file, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary)
        guard let image else { throw OnDeviceError("\(url.lastPathComponent) non è un'immagine leggibile.") }
        return image
    }

    /// I pixel in sRGB e, se l'immagine ha colori che sRGB non contiene, anche quelli completi.
    static func bitmaps(_ url: URL) throws -> (standard: CarBitmap, wide: CarBitmap?) {
        let image = try load(url), frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let standard = try draw(width: image.width, height: image.height) { $0.setBlendMode(.copy); $0.interpolationQuality = .none; $0.draw(image, in: frame) }
        guard let space = image.colorSpace, space.isWideGamutRGB else { return (standard, nil) }
        let wide = try draw(width: image.width, height: image.height, isWide: true) { $0.setBlendMode(.copy); $0.interpolationQuality = .none; $0.draw(image, in: frame) }
        return (standard, exceedsSRGB(wide) ? wide : nil)
    }

    static func draw(width: Int, height: Int, isWide: Bool = false, _ body: (CGContext) throws -> Void) throws -> CarBitmap {
        guard (1...maxPixels).contains(width), (1...maxPixels).contains(height), width * height <= 1 << 27 else { throw OnDeviceError("le dimensioni dell'immagine non sono valide.") }
        var bitmap = CarBitmap(width: width, height: height, isWide: isWide)
        let row = bitmap.bytesPerRow
        try bitmap.pixels.withUnsafeMutableBytes { bytes in
            let info: UInt32 = isWide ? CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
                : CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: isWide ? 16 : 8, bytesPerRow: row,
                                          space: CGColorSpace(name: isWide ? CGColorSpace.extendedSRGB : CGColorSpace.sRGB)!, bitmapInfo: info) else { throw OnDeviceError("memoria insufficiente per l'immagine.") }
            context.interpolationQuality = .high
            try body(context)
        }
        return bitmap
    }

    /// Un PNG quadrato e opaco, come vogliono le icone dell'app.
    static func writeIcon(_ image: CGImage, side: Int, to url: URL) throws {
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw OnDeviceError("memoria insufficiente per l'icona.") }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let result = context.makeImage(), let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { throw OnDeviceError("PNG non creato.") }
        CGImageDestinationAddImage(destination, result, nil)
        guard CGImageDestinationFinalize(destination) else { throw OnDeviceError("PNG non creato.") }
    }

    static func image(_ bitmap: CarBitmap) -> CGImage? {
        guard !bitmap.isWide, let provider = CGDataProvider(data: bitmap.pixels as CFData) else { return nil }
        return CGImage(width: bitmap.width, height: bitmap.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bitmap.bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    static func vector(_ url: URL, scale: Int) throws -> CarBitmap {
        let drawing = try VectorDrawing(url), factor = CGFloat(scale)
        return try draw(width: pixels(drawing.size.width * factor), height: pixels(drawing.size.height * factor)) { context in
            context.scaleBy(x: factor, y: factor)
            drawing.draw(in: context)
        }
    }

    private static func pixels(_ value: CGFloat) -> Int { value.isFinite && value > 0 && value < CGFloat(maxPixels) ? Int(value.rounded(.up)) : 0 }

    /// Un PDF o un SVG. iOS disegna gli SVG con CoreSVG, che è privato: lo si cerca a runtime e, se manca, l'immagine viene saltata con un avviso.
    struct VectorDrawing {
        private typealias Create = @convention(c) (CFData, CFDictionary?) -> Unmanaged<AnyObject>?
        private typealias Size = @convention(c) (AnyObject) -> CGSize
        private typealias Draw = @convention(c) (CGContext, AnyObject) -> Void

        let size: CGSize
        private let paint: (CGContext) -> Void

        init(_ url: URL) throws {
            if url.pathExtension.lowercased() == "svg" { (size, paint) = try Self.svg(Data(contentsOf: url), name: url.lastPathComponent); return }
            guard let page = CGPDFDocument(url as CFURL)?.page(at: 1) else { throw OnDeviceError("\(url.lastPathComponent) non è un PDF leggibile.") }
            let box = page.getBoxRect(.cropBox)
            size = box.size
            paint = { context in
                context.translateBy(x: -box.minX, y: -box.minY)
                context.drawPDFPage(page)
            }
        }

        private static func svg(_ data: Data, name: String) throws -> (CGSize, (CGContext) -> Void) {
            let library = dlopen("/System/Library/PrivateFrameworks/CoreSVG.framework/CoreSVG", RTLD_LAZY)
            guard let library, let create = dlsym(library, "CGSVGDocumentCreateFromData"), let measure = dlsym(library, "CGSVGDocumentGetCanvasSize"),
                  let draw = dlsym(library, "CGContextDrawSVGDocument") else { throw OnDeviceError("gli SVG non sono supportati su questa versione di iOS.") }
            // CoreSVG restituisce un oggetto CF posseduto dal chiamante.
            guard let document = unsafeBitCast(create, to: Create.self)(data as CFData, nil)?.takeRetainedValue() else { throw OnDeviceError("\(name) non è un SVG leggibile.") }
            let canvas = unsafeBitCast(measure, to: Size.self)(document)
            return (canvas, { context in
                // L'origine di un SVG è in alto a sinistra.
                context.translateBy(x: 0, y: canvas.height)
                context.scaleBy(x: 1, y: -1)
                unsafeBitCast(draw, to: Draw.self)(context, document)
            })
        }

        func draw(in context: CGContext) { paint(context) }
    }
    #else
    // Fuori dalle piattaforme Apple servono solo i test: dei PNG si leggono le misure.
    static func info(_ url: URL) throws -> Info {
        let head = [UInt8](try Data(contentsOf: url).prefix(24))
        guard head.count == 24, head.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { throw OnDeviceError("\(url.lastPathComponent) non è un'immagine leggibile.") }
        func number(_ at: Int) -> Int { head[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        return Info(width: number(16), height: number(20), orientation: 1, isRGB: true)
    }
    static func bitmaps(_ url: URL) throws -> (standard: CarBitmap, wide: CarBitmap?) {
        let info = try info(url)
        return (CarBitmap(width: info.width, height: info.height), nil)
    }
    static func vector(_ url: URL, scale: Int) throws -> CarBitmap { throw OnDeviceError("disegno dei vettori non disponibile.") }
    #endif
}
