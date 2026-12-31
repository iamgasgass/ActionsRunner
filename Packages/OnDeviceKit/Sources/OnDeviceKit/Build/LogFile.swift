import Foundation

/// Riconosce errori e avvisi nelle righe scritte dai compilatori, da cargo e dagli script.
public enum LogText {
    public static func isError(_ line: String) -> Bool {
        let text = line.drop { $0 == " " || $0 == "\t" }
        if text.hasPrefix("error[") { return true }
        return ["error: ", "fatal error: ", "error occurred", "panicked at "].contains { mark in
            guard let found = text.range(of: mark) else { return false }
            // `error: ` in testa o dopo "file:riga: " e simili, non in mezzo a una frase o a un nome.
            return found.lowerBound == text.startIndex || text[text.index(before: found.lowerBound)] == " "
        }
    }
    public static func isWarning(_ line: String) -> Bool {
        let text = line.drop { $0 == " " || $0 == "\t" }
        return text.hasPrefix("warning: ") || text.contains(": warning: ")
    }

    /// Una riga che sta sullo schermo: dei percorsi lunghi resta il nome del file.
    static func short(_ line: String, limit: Int = 300) -> String {
        let text = line.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "(?<![\\w.])/(?:[^\\s:'\"`,()\\[\\]]+/)+", with: "", options: .regularExpression)
        return text.count > limit ? text.prefix(limit) + "…" : text
    }
}

/// Il log intero di una compilazione, scritto mentre avviene: resta anche se l'app si chiude all'improvviso, ed è ciò che si condivide.
public final class LogFile: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock(), handle: FileHandle
    private var size = 0
    private static let end = "== Fine: "
    /// Oltre, si tengono solo le righe che si vedono anche sullo schermo.
    private static let detailLimit = 16 << 20, limit = 32 << 20
    private static let clock: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX"); format.dateFormat = "HH:mm:ss"
        return format
    }()

    /// Sostituisce il log precedente.
    public init(_ url: URL, header: [String]) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        handle = try FileHandle(forWritingTo: url)
        header.forEach { put($0) }
    }
    deinit { try? handle.close() }

    private func put(_ line: String) {
        let data = Data((line + "\n").utf8)
        // Lo spazio può finire: il log non deve fermare la compilazione.
        if (try? handle.write(contentsOf: data)) != nil { size += data.count }
    }

    public func write(_ text: String, isDetail: Bool = false) {
        lock.withLock {
            guard size < (isDetail ? Self.detailLimit : Self.limit) else { return }
            let time = Self.clock.string(from: Date())
            for line in text.split(whereSeparator: \.isNewline) { put("\(time) \(line)") }
        }
    }

    public func write(_ event: BuildEvent) {
        switch event {
        case .stage(let stage): write("== \(stage.title)")
        case .log(let text): write(text)
        case .detail(let text): write(text, isDetail: true)
        case .warning(let text): write("avviso: \(text)")
        case .diagnostics, .leftovers: break
        }
    }

    /// - outcome: com'è andata.
    public func finish(_ outcome: String) { lock.withLock { put(Self.end + outcome.split(whereSeparator: \.isNewline).joined(separator: " ")) } }

    /// Le ultime righe di un log già scritto, senza l'ora. `isFinished` è falso se l'app si è chiusa prima della fine.
    public static func read(_ url: URL, last count: Int) -> (lines: [String], isFinished: Bool)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 2 << 20 ? size - 2 << 20 : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        var lines = text.split(separator: "\n").map(String.init)
        if size > 2 << 20 { lines.removeFirst() }
        guard !lines.isEmpty else { return nil }
        return (lines.suffix(count).map { line in
            let bytes = Array(line.utf8.prefix(9))
            return bytes.count == 9 && bytes[2] == 58 && bytes[5] == 58 && bytes[8] == 32 ? String(line.dropFirst(9)) : line
        }, lines.last!.hasPrefix(end))
    }

    /// Aggiunge al log di una compilazione interrotta ciò che si è saputo dopo.
    public static func append(_ lines: [String], outcome: String, to url: URL) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((lines + [end + outcome]).joined(separator: "\n").utf8 + [10]))
    }
}

/// Le righe da tenere sullo schermo: l'inizio e la fine, che è la parte che spiega un errore. In mezzo si toglie.
public enum LogWindow {
    static let head = 500, limit = 5_000, step = 500

    /// - marker: la riga che prende il posto di quelle tolte, dato quante sono.
    public static func trim<Line>(_ lines: inout [Line], omitted: inout Int, marker: (Int) -> Line) {
        guard lines.count > limit else { return }
        let start = omitted == 0 ? head : head + 1, count = lines.count - limit + step
        omitted += count
        lines.replaceSubrange((omitted == count ? start : head)..<(start + count), with: [marker(omitted)])
    }
}
