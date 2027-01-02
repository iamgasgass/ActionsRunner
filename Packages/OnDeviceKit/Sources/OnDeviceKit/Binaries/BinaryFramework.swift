import Foundation

/// Un framework o una libreria già compilata, come la indica il progetto.
struct BinaryReference: Equatable, Sendable {
    let url: URL
    /// Come la chiamano le impostazioni del linker (`motore` per `-lmotore`), quando arriva da lì.
    var linkedAs: String?
    /// Gli altri posti in cui il linker la cercherebbe.
    var alternatives: [URL] = []
    /// Da collegare tutta, anche ciò che nessuno usa.
    var isWhole = false
    /// Solo copiata nell'app: la apre il codice quando serve, o il modulo che la importa.
    var isOnlyEmbedded = false
    var name: String { url.lastPathComponent }
}

/// Un framework binario che il progetto usa ma che non contiene: di solito lo produce uno script.
public struct MissingBinary: Equatable, Sendable, Identifiable {
    /// Per esempio `Motore.xcframework`.
    public let name: String
    /// Lo script del progetto che lo crea, se si trova.
    public let recipe: BinaryRecipe?
    public var id: String { name }
}

/// Una libreria pronta per il compilatore e per il linker.
struct ResolvedBinary: Equatable, Sendable {
    /// Argomenti del compilatore (`-I`, `-F`) con cui trovare il modulo.
    var importFlags: [String] = []
    var linkArguments: [String] = []
    /// Archivio o Mach-O collegato.
    let binary: URL
    /// Da copiare in `Frameworks/` quando il codice è dinamico.
    var embed: URL?

    /// Com'è per il linker una libreria che il progetto si limita a copiare: se manca, l'app parte lo stesso.
    var onlyEmbedded: [String] { embed == nil ? [] : (importFlags.first == "-F" ? importFlags : []) + ["-weak_library", binary.path] }

    /// Cambia quando cambia la libreria, senza leggerla tutta: può pesare centinaia di MB.
    var stamp: String { ([binary.path, ToolchainInfo.fileStamp(binary)] + headerStamps).joined(separator: "|") }
    var headers: URL?
    private var headerStamps: [String] {
        guard let headers else { return [] }
        return FileTree.allFiles(in: headers).map { "\($0.0)=\(ToolchainInfo.fileStamp($0.1))" }
    }

    init(_ url: URL, platform: BuildPlatform) throws {
        let name = url.lastPathComponent
        switch url.pathExtension.lowercased() {
        case "xcframework": try self.init(xcframework: url, platform: platform)
        case "framework": try self.init(framework: url)
        case "a", "dylib": try self.init(library: url, headers: nil)
        default: throw OnDeviceError("\(name): formato non supportato sul dispositivo.")
        }
        guard try MachOFile(binary).hasArm64 else { throw OnDeviceError("\(name) non contiene codice arm64.") }
    }

    private init(xcframework: URL, platform: BuildPlatform) throws {
        let name = xcframework.lastPathComponent
        guard let data = try? Data(contentsOf: xcframework.appendingPathComponent("Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let slices = info["AvailableLibraries"] as? [[String: Any]] else { throw OnDeviceError("\(name) non è un xcframework valido.") }
        let variant = platform == .simulator ? "simulator" : nil
        guard let slice = slices.first(where: {
            $0["SupportedPlatform"] as? String == "ios" && $0["SupportedPlatformVariant"] as? String == variant
                && ($0["SupportedArchitectures"] as? [String] ?? []).contains("arm64")
        }) else { throw OnDeviceError("\(name) non contiene una versione per \(platform == .simulator ? "il simulatore" : "iPhone") (arm64).") }
        func inside(_ parts: [String]) -> URL? {
            let url = parts.reduce(xcframework) { $0.appendingPathComponent($1) }
            return ProjectPaths.isInside(url, root: xcframework) && FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        guard let identifier = slice["LibraryIdentifier"] as? String, let path = slice["LibraryPath"] as? String, let library = inside([identifier, path]) else {
            throw OnDeviceError("\(name) è incompleto: manca la libreria indicata nel suo Info.plist.")
        }
        if library.pathExtension == "framework" {
            try self.init(framework: library)
        } else {
            try self.init(library: library, headers: (slice["HeadersPath"] as? String).flatMap { inside([identifier, $0]) })
        }
    }

    private init(framework: URL) throws {
        let name = framework.deletingPathExtension().lastPathComponent
        binary = framework.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: binary.path) else { throw OnDeviceError("\(framework.lastPathComponent) è incompleto: manca il file \(name).") }
        importFlags = ["-F", framework.deletingLastPathComponent().path]
        headers = framework.appendingPathComponent("Headers")
        // Il percorso completo evita che il linker scelga un framework omonimo del sistema.
        linkArguments = importFlags + [binary.path]
        if try MachOFile(binary).isDynamic { embed = framework }
    }

    private init(library: URL, headers: URL?) throws {
        binary = library
        self.headers = headers
        let folder = library.deletingLastPathComponent()
        importFlags = ((headers.map { [$0] } ?? []) + [folder]).flatMap { ["-I", $0.path] }
        linkArguments = [library.path]
        if try MachOFile(library).isDynamic { embed = library }
    }
}

/// Copia nell'app una libreria dinamica, senza le parti che servono solo a compilare.
enum BinaryEmbedder {
    private static let developmentOnly: Set<String> = ["Headers", "PrivateHeaders", "Modules", "_CodeSignature"]

    static func embed(_ source: URL, into app: URL) throws {
        let fm = FileManager.default, folder = app.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(source.lastPathComponent)
        guard !fm.fileExists(atPath: target.path) else { return }
        guard ProjectPaths.isDirectory(source) else { try copyExecutable(source, to: target); return }
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let binary = source.deletingPathExtension().lastPathComponent
        for (relative, url) in FileTree.files(in: source, root: source) where !developmentOnly.contains(String(relative.prefix { $0 != "/" })) {
            let file = target.appendingPathComponent(relative)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if relative == binary { try copyExecutable(url, to: file) } else { try fm.copyItem(at: url, to: file) }
        }
    }

    private static func copyExecutable(_ source: URL, to target: URL) throws {
        // Solo la parte arm64: chi firma l'app si blocca sui file universali.
        try MachOFile(source).arm64Data().write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
    }
}
