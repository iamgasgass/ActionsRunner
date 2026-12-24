import Foundation

/// Tipi di file ammessi tra le risorse dei pacchetti Swift (quelli dentro `.lproj` sono sempre ammessi).
enum AssetKind {
    private static let extensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "webp", "svg", "json", "txt", "csv", "tsv", "md", "xml", "plist", "yaml", "yml", "html",
        "css", "js", "strings", "stringsdict", "xcstrings", "mp3", "m4a", "wav", "caf", "aiff", "mp4", "mov", "ttf", "otf", "ttc",
        "pdf", "bin", "dat", "db", "sqlite", "bundle", "xcprivacy", "der", "cer", "pem", "usdz", "reality",
    ]

    static func isAllowed(fileName: String) -> Bool { extensions.contains(AssetName.fileExtension(of: fileName)) }
}

enum AssetName {
    static func fileExtension(of name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return name[name.index(after: dot)...].lowercased()
    }

    /// Un singolo componente di percorso che si può creare senza rischi in un bundle.
    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255
            && !name.unicodeScalars.contains { $0 == "/" || $0.value < 0x20 || $0.value == 0x7F }
    }
}

enum AssetPath {
    static let maxDepth = 24
    /// `SC_Info` e `embedded.mobileprovision` riguardano la firma: non devono mai arrivare dal progetto.
    private static let reserved: Set<String> = ["info.plist", "_codesignature", "frameworks", "plugins", "pkginfo", "sc_info",
                                                "embedded.mobileprovision", "lcappinfo.plist"]

    static func isReservedTopLevel(_ name: String, executableName: String?) -> Bool {
        reserved.contains(name.lowercased()) || executableName.map { $0.caseInsensitiveCompare(name) == .orderedSame } == true
    }
}
