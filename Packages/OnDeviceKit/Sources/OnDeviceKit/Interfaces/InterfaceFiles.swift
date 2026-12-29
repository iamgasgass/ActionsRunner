import Foundation

/// Gli storyboard e gli xib di un modulo, pronti per il bundle.
enum InterfaceFiles {
    static let extensions: Set<String> = ["storyboard", "xib"]

    static func isInterface(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    /// Ciò che impedisce di compilare il file qui; `nil` se va tutto bene.
    static func problem(_ url: URL) -> String? {
        do { _ = try contents(of: url, module: "App", minOS: "17.0"); return nil } catch { return OnDeviceError.describe(error) }
    }

    /// Scrive in `folder` i file da mettere nel bundle. Le lingue restano nella loro cartella.
    static func compile(_ items: [URL], module: String, minOS: String, into folder: URL) throws -> [(path: String, url: URL)] {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        return try items.flatMap { url in
            let files: [(path: String, data: Data)]
            do { files = try contents(of: url, module: module, minOS: minOS) } catch { throw OnDeviceError("\(url.lastPathComponent): \(OnDeviceError.describe(error))") }
            return try files.map { file in
                let target = folder.appendingPathComponent(file.path)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try file.data.write(to: target)
                return (file.path, target)
            }
        }
    }

    private static func contents(of url: URL, module: String, minOS: String) throws -> [(path: String, data: Data)] {
        let language = url.deletingLastPathComponent().lastPathComponent, name = url.deletingPathExtension().lastPathComponent
        // Solo i testi della lingua di base si traducono con i file `.strings`.
        let compiler = try InterfaceCompiler(try Data(contentsOf: url), module: module, isLocalized: language == "Base.lproj", minOS: minOS), prefix = language.hasSuffix(".lproj") ? language + "/" : ""
        guard url.pathExtension.lowercased() == "storyboard" else { return [("\(prefix)\(name).nib", try compiler.xib())] }
        return try compiler.storyboard().map { ("\(prefix)\(name).storyboardc/\($0.name)", $0.data) }
    }
}
