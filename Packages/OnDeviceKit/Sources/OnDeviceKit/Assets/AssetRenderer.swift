import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// Trasforma le immagini dei cataloghi in file PNG da mettere alla radice dell'app.
struct AssetRenderer {
    struct Output {
        var files: [(path: String, url: URL)] = []
        var warnings: [String] = []
        /// Le chiavi di `Info.plist` per l'icona.
        var iconInfo: [String: Any] = [:]
    }

    let directory: URL
    private static let vectorScales = [2, 3]
    private static let maxPixels = 8192

    /// Il suffisso dei file con la variante per l'aspetto scuro.
    static let darkSuffix = "-ARDark"

    /// - icon: l'icona principale. - alternates: quelle che l'app può scegliere mentre è in uso.
    func render(_ catalogs: [AssetCatalog], icon: URL? = nil, alternates: [String: URL] = [:]) throws -> Output {
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var output = Output()
        var seen = Set<String>()
        for image in catalogs.flatMap(\.images) where seen.insert(image.name).inserted {
            do { output.files += try render(image) } catch { output.warnings.append("Immagine \(image.name): \(OnDeviceError.describe(error))") }
        }
        var phone: [String: Any] = [:], pad: [String: Any] = [:]
        if let icon {
            do {
                (phone["CFBundlePrimaryIcon"], pad["CFBundlePrimaryIcon"]) = try renderIcon(icon, name: "AppIcon", into: &output)
            } catch { output.warnings.append("Icona dell'app: \(OnDeviceError.describe(error))") }
        }
        var others: (phone: [String: Any], pad: [String: Any]) = ([:], [:])
        for (name, url) in alternates.sorted(by: { $0.key < $1.key }) {
            do {
                guard AssetName.isPlainName(name) else { throw OnDeviceError("nome non valido.") }
                (others.phone[name], others.pad[name]) = try renderIcon(url, name: "Alternate-\(name)", into: &output)
            } catch { output.warnings.append("Icona \(name): \(OnDeviceError.describe(error))") }
        }
        if !others.phone.isEmpty { phone["CFBundleAlternateIcons"] = others.phone; pad["CFBundleAlternateIcons"] = others.pad }
        if !phone.isEmpty { output.iconInfo = ["CFBundleIcons": phone, "CFBundleIcons~ipad": pad] }
        return output
    }

    private func render(_ image: AssetCatalog.Image) throws -> [(path: String, url: URL)] {
        let parts = image.name.split(separator: "/").map(String.init)
        guard parts.count <= 8, parts.allSatisfy(AssetName.isPlainName) else { throw OnDeviceError("nome non valido.") }
        var files: [(path: String, url: URL)] = []
        for variant in image.variants {
            let device = variant.idiom == "universal" ? "" : "~\(variant.idiom)"
            func destination(_ scale: Int) throws -> (path: String, url: URL) {
                let path = image.name + (variant.isDark ? Self.darkSuffix : "") + (scale > 1 ? "@\(scale)x" : "") + device + ".png"
                let url = directory.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                return (path, url)
            }
            switch variant.file.pathExtension.lowercased() {
            case "pdf", "svg":
                for scale in variant.scale.map({ [$0] }) ?? Self.vectorScales {
                    let target = try destination(scale)
                    try vector(variant.file, scale: scale, to: target.url)
                    files.append(target)
                }
            case "png":
                let target = try destination(variant.scale ?? 1)
                try FileManager.default.copyItem(at: variant.file, to: target.url)
                files.append(target)
            default:
                // `UIImage(named:)` senza estensione trova solo i PNG.
                let target = try destination(variant.scale ?? 1)
                try transcode(variant.file, to: target.url)
                files.append(target)
            }
        }
        return files
    }

    /// I file di un'icona e le voci di `Info.plist` per iPhone e iPad.
    private func renderIcon(_ source: URL, name: String, into output: inout Output) throws -> (phone: Any, pad: Any) {
        for (suffix, side) in [("60x60@2x", 120), ("60x60@3x", 180), ("76x76@2x~ipad", 152), ("83.5x83.5@2x~ipad", 167)] {
            let file = "\(name)\(suffix).png", url = directory.appendingPathComponent(file)
            try resize(source, side: side, to: url)
            output.files.append((file, url))
        }
        func entry(_ sizes: [String]) -> [String: Any] { ["CFBundleIconFiles": sizes.map { name + $0 }, "UIPrerenderedIcon": false] }
        return (entry(["60x60"]), entry(["60x60", "76x76", "83.5x83.5"]))
    }

    #if canImport(ImageIO)
    private func load(_ url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OnDeviceError("\(url.lastPathComponent) non è un'immagine leggibile.")
        }
        return image
    }

    private func write(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { throw OnDeviceError("PNG non creato.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw OnDeviceError("PNG non creato.") }
    }

    private func transcode(_ source: URL, to url: URL) throws {
        // La miniatura "a grandezza piena" applica l'orientamento EXIF, che il PNG perderebbe.
        guard let file = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(file, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                       kCGImageSourceThumbnailMaxPixelSize: Self.maxPixels] as CFDictionary) else {
            throw OnDeviceError("\(source.lastPathComponent) non è un'immagine leggibile.")
        }
        try write(image, to: url)
    }

    private func draw(width: Int, height: Int, opaque: Bool, to url: URL, _ body: (CGContext) -> Void) throws {
        guard (1...Self.maxPixels).contains(width), (1...Self.maxPixels).contains(height) else { throw OnDeviceError("dimensioni non valide.") }
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: alpha.rawValue) else { throw OnDeviceError("memoria insufficiente.") }
        context.interpolationQuality = .high
        body(context)
        guard let image = context.makeImage() else { throw OnDeviceError("memoria insufficiente.") }
        try write(image, to: url)
    }

    /// Le icone non possono avere trasparenza.
    private func resize(_ source: URL, side: Int, to url: URL) throws {
        let image = try load(source)
        try draw(width: side, height: side, opaque: true, to: url) { $0.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side)) }
    }

    private func vector(_ source: URL, scale: Int, to url: URL) throws {
        if source.pathExtension.lowercased() == "svg" { return try SVG.render(source, scale: scale) { try draw(width: $0, height: $1, opaque: false, to: url, $2) } }
        guard let page = CGPDFDocument(source as CFURL)?.page(at: 1) else { throw OnDeviceError("\(source.lastPathComponent) non è un PDF leggibile.") }
        let box = page.getBoxRect(.cropBox), factor = CGFloat(scale)
        try draw(width: Self.pixels(box.width * factor), height: Self.pixels(box.height * factor), opaque: false, to: url) { context in
            context.scaleBy(x: factor, y: factor)
            context.translateBy(x: -box.minX, y: -box.minY)
            context.drawPDFPage(page)
        }
    }

    static func pixels(_ value: CGFloat) -> Int { value.isFinite && value > 0 && value < CGFloat(maxPixels) ? Int(value.rounded(.up)) : 0 }

    /// iOS disegna gli SVG con CoreSVG, che è privato: lo si cerca a runtime e, se manca, l'immagine viene saltata con un avviso.
    private enum SVG {
        private typealias Create = @convention(c) (CFData, CFDictionary?) -> Unmanaged<AnyObject>?
        private typealias Size = @convention(c) (AnyObject) -> CGSize
        private typealias Draw = @convention(c) (CGContext, AnyObject) -> Void

        static func render(_ source: URL, scale: Int, _ canvas: (Int, Int, (CGContext) -> Void) throws -> Void) throws {
            let library = dlopen("/System/Library/PrivateFrameworks/CoreSVG.framework/CoreSVG", RTLD_LAZY)
            guard let library, let create = dlsym(library, "CGSVGDocumentCreateFromData"), let size = dlsym(library, "CGSVGDocumentGetCanvasSize"),
                  let draw = dlsym(library, "CGContextDrawSVGDocument") else { throw OnDeviceError("gli SVG non sono supportati su questa versione di iOS.") }
            let data = try Data(contentsOf: source)
            // CoreSVG restituisce un oggetto CF posseduto dal chiamante.
            guard let document = unsafeBitCast(create, to: Create.self)(data as CFData, nil)?.takeRetainedValue() else {
                throw OnDeviceError("\(source.lastPathComponent) non è un SVG leggibile.")
            }
            let canvasSize = unsafeBitCast(size, to: Size.self)(document), factor = CGFloat(scale)
            let height = pixels(canvasSize.height * factor)
            try canvas(pixels(canvasSize.width * factor), height) { context in
                // L'origine di un SVG è in alto a sinistra.
                context.translateBy(x: 0, y: CGFloat(height))
                context.scaleBy(x: factor, y: -factor)
                unsafeBitCast(draw, to: Draw.self)(context, document)
            }
        }
    }
    #else
    private func transcode(_ source: URL, to url: URL) throws { throw OnDeviceError("conversione non disponibile.") }
    private func resize(_ source: URL, side: Int, to url: URL) throws { throw OnDeviceError("conversione non disponibile.") }
    private func vector(_ source: URL, scale: Int, to url: URL) throws { throw OnDeviceError("conversione non disponibile.") }
    #endif
}
