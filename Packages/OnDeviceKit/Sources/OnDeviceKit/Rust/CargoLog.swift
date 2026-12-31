import Foundation

/// Segue ciò che scrive cargo. Quando un build script non riesce, cargo ne stampa tutta l'uscita: migliaia di righe in cui il motivo è una sola.
final class CargoLog: @unchecked Sendable {
    private enum Section { case none, output, messages }
    private let lock = NSLock()
    private var section = Section.none, hidden = 0, wantsNext = false
    private var _reasons: [String] = [], _crate: (name: String, version: String?)?, _isStandardDamaged = false, _code: Int?, isScript = false

    /// Il pacchetto che non si è compilato.
    var crate: (name: String, version: String?)? { lock.withLock { _crate } }
    /// La libreria standard non si legge.
    var isStandardDamaged: Bool { lock.withLock { _isStandardDamaged } }
    /// Perché non è riuscito, in poche righe.
    var reason: String? {
        lock.withLock {
            // `cc` ripete alla fine il comando intero: conta solo se non c'è altro.
            let own = _reasons.filter { !$0.contains("error occurred in cc-rs") }, list = own.isEmpty ? _reasons : own
            if !list.isEmpty { return list.prefix(3).joined(separator: "\n") }
            return _code.map { (isScript ? "il build script " : "il compilatore ") + ($0 == 134 ? "si è fermato all'improvviso" : "è finito con l'errore \($0)") + " senza dire perché" }
        }
    }

    /// Che cosa mostrare di una riga.
    func take(_ line: String) -> [BuildEvent] {
        lock.withLock {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return [] }
            if text == "--- stdout" || text == "--- stderr" {
                let events = leave()
                section = text == "--- stdout" ? .output : .messages
                return events + [.detail(line)]
            }
            var events: [BuildEvent] = []
            if section != .none, !line.hasPrefix(" ") { events = leave() }
            if _crate == nil { _crate = Self.crate(in: text) }
            if ["can't find crate for `", "found invalid metadata files for crate `"].contains(where: { mark in ["std", "core", "alloc"].contains { text.contains("\(mark)\($0)`") } }) { _isStandardDamaged = true }

            if text.contains("failed to run custom build command") { isScript = true }
            if text.hasPrefix("process didn't exit successfully: "), let mark = text.range(of: "(exit status: ", options: .backwards) { _code = Int(text[mark.upperBound...].prefix { $0.isNumber }) }

            var message = text
            for prefix in ["cargo:warning=", "cargo::warning=", "cargo::error=", "cargo:error="] where text.hasPrefix(prefix) { message = String(text.dropFirst(prefix.count)) }
            let isError = LogText.isError(message) || text.hasPrefix("cargo::error=")
            if wantsNext { wantsNext = false; add(message) } else if isError, !Self.repeats(message) { add(message) }
            // Il testo di un `panic!` sta nella riga dopo.
            if message.contains("panicked at "), message.hasSuffix(":") { wantsNext = true }
            if section == .output, !isError { hidden += 1; return events + [.detail(line)] }
            // Gli avvisi dei build script altrui: chi compila non può farci niente.
            if section == .none, !isError, Self.isFromPackage(text) { return events + [.detail(line)] }
            return events + [.log(section == .none ? line : message)]
        }
    }

    private func add(_ text: String) {
        let text = LogText.short(text)
        if !_reasons.contains(text), _reasons.count < 20 { _reasons.append(text) }
    }

    private func leave() -> [BuildEvent] {
        defer { section = .none; hidden = 0 }
        return hidden > 0 ? [.log("(altre \(hidden) righe del build script: sono nel log condiviso)")] : []
    }

    /// `warning: aws-lc-sys@0.43.0: Building with: CC`
    private static func isFromPackage(_ text: String) -> Bool {
        guard text.hasPrefix("warning: "), let name = text.dropFirst(9).split(separator: " ", maxSplits: 1).first, name.hasSuffix(":") else { return false }
        let parts = name.dropLast().split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].first?.isNumber == true
    }

    /// Cargo le aggiunge a un errore già spiegato.
    private static func repeats(_ text: String) -> Bool { ["error: could not compile ", "error: failed to run custom build command", "error: build failed"].contains(where: text.hasPrefix) }

    /// Da "failed to run custom build command for `aws-lc-sys v0.43.0`" o "could not compile `serde` (lib)".
    static func crate(in text: String) -> (name: String, version: String?)? {
        for mark in ["failed to run custom build command for `", "could not compile `"] {
            guard let start = text.range(of: mark)?.upperBound, let end = text[start...].firstIndex(of: "`") else { continue }
            let words = text[start..<end].split(separator: " ").map(String.init)
            func isPlain(_ word: String, _ extra: String) -> Bool { !word.isEmpty && !word.hasPrefix(".") && word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) } }
            guard let name = words.first, isPlain(name, "-_") else { continue }
            let version = words.count > 1 && words[1].hasPrefix("v") ? String(words[1].dropFirst()) : nil
            return (name, version.flatMap { isPlain($0, ".-+") ? $0 : nil })
        }
        return nil
    }
}
