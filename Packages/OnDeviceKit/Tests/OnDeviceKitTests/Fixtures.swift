import Foundation

/// I file di prova si leggono dal disco: il pacchetto non ha un bundle di risorse.
enum Fixtures {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

    static func url(forResource name: String, withExtension ext: String?, subdirectory: String) -> URL? {
        let url = root.appendingPathComponent(subdirectory).appendingPathComponent(ext.map { "\(name).\($0)" } ?? name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

/// Usata dai test ereditati.
let testMinOS = "17.0"
