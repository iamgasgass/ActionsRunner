import Foundation

/// Il clang incluso nell'app non ha l'assemblatore a sé: con un file `.S` finisce senza errori e non crea niente. Il testo, già passato dal
/// preprocessore, si traduce allora dentro a un file C.
///
/// C'è una differenza da nascondere: in un file C ogni simbolo comincia un blocco che il linker può spostare o togliere, quindi un salto condizionato
/// da un simbolo all'altro è un errore, e chi "cade" nella funzione che segue potrebbe non trovarla. Perciò le etichette diventano locali, i loro nomi
/// restano come sinonimi, e nell'oggetto si toglie il segno che permette di dividerlo.
enum Assembly {
    /// Un file C con `text` come assembly a livello di file.
    static func wrap(_ text: String) -> String {
        let lines = (keepsTogether(text) ? joined(text) : text).split(separator: "\n", omittingEmptySubsequences: true).map { line -> String in
            var out = "\""
            for scalar in line.unicodeScalars {
                switch scalar {
                case "\"", "\\": out += "\\"; out.unicodeScalars.append(scalar)
                case "\t": out += "\\t"
                case "\r": continue
                default: out.unicodeScalars.append(scalar)
                }
            }
            return out + "\\n\""
        }
        return "__asm__(\n\(lines.isEmpty ? "\"\"" : lines.joined(separator: "\n"))\n);\n"
    }

    /// Falso se chi ha scritto il file dice che si può dividere, o se passa da una sezione all'altra in modi che qui non si seguono.
    static func keepsTogether(_ text: String) -> Bool {
        ![".subsections_via_symbols", ".pushsection", ".popsection", ".previous"].contains { text.contains($0) }
    }

    /// Toglie dall'oggetto il permesso di dividerlo ai simboli (`MH_SUBSECTIONS_VIA_SYMBOLS`).
    static func join(_ object: URL) throws {
        let file = try FileHandle(forUpdating: object)
        defer { try? file.close() }
        guard let head = try file.read(upToCount: 28), head.count == 28, head.starts(with: [0xCF, 0xFA, 0xED, 0xFE]), head[25] & 0x20 != 0 else { return }
        try file.seek(toOffset: 25)
        try file.write(contentsOf: Data([head[25] & ~0x20]))
    }

    /// Le opzioni del comando di partenza che contano ancora: quale processore. Gli header si sono già letti.
    static func processor(_ flags: [String]) -> [String] { flags.filter { flag in ["-march=", "-mcpu=", "-mtune="].contains { flag.hasPrefix($0) } } }

    // MARK: Etichette

    private static let prefix = "Lodk$"
    /// Riguardano il simbolo, non il punto in cui sta: vogliono il nome vero.
    private static let attributes: Set<String> = [".globl", ".global", ".private_extern", ".weak_definition", ".weak_def_can_be_hidden", ".weak_reference", ".no_dead_strip", ".reference", ".desc",
                                                  ".extern", ".type", ".size", ".hidden", ".lazy_reference", ".symbol_resolver", ".indirect_symbol"]

    /// Un pezzo di una riga: un nome, oppure altro testo da lasciare com'è.
    private static func pieces(_ line: Substring) -> [(text: Substring, isName: Bool)] {
        func starts(_ c: UInt8) -> Bool { c >= 65 && c <= 90 || c >= 97 && c <= 122 || c == 95 || c == 46 || c == 36 }
        func continues(_ c: UInt8) -> Bool { starts(c) || c >= 48 && c <= 57 }
        let bytes = line.utf8
        var result: [(Substring, Bool)] = [], at = bytes.startIndex, plain = at
        func flush(_ end: String.Index) { if plain < end { result.append((line[plain..<end], false)) } }
        while at < bytes.endIndex {
            let c = bytes[at], next = bytes.index(after: at)
            if c == UInt8(ascii: "\"") {
                at = next
                while at < bytes.endIndex, bytes[at] != UInt8(ascii: "\"") { at = bytes.index(bytes[at] == UInt8(ascii: "\\") ? bytes.index(after: at) : at, offsetBy: 1, limitedBy: bytes.endIndex) ?? bytes.endIndex }
                if at < bytes.endIndex { at = bytes.index(after: at) }
            } else if c == UInt8(ascii: ";") || c == UInt8(ascii: "/") && next < bytes.endIndex && bytes[next] == UInt8(ascii: "/") {
                break
            } else if c == UInt8(ascii: "\\") {
                // Il parametro di una macro.
                at = next
                while at < bytes.endIndex, continues(bytes[at]) { at = bytes.index(after: at) }
            } else if continues(c) {
                let start = at
                while at < bytes.endIndex, continues(bytes[at]) { at = bytes.index(after: at) }
                // Attaccato a un parametro (`_\\nome`, `nome\\@`) non è un nome intero.
                let isPart = at < bytes.endIndex && bytes[at] == UInt8(ascii: "\\")
                if starts(c), !isPart { flush(start); result.append((line[start..<at], true)); plain = at }
            } else { at = next }
        }
        flush(line.endIndex)
        return result
    }

    /// Le istruzioni di una riga: su Apple le separa `%%`.
    private static func statements(_ line: Substring) -> [Substring] { line.contains("%%") ? line.split(separator: "%%", omittingEmptySubsequences: false) : [line] }

    private static func isSection(_ name: Substring) -> Bool {
        [".text", ".section", ".data", ".bss", ".static_data", ".tdata"].contains(String(name)) || [".const", ".cstring", ".literal", ".mod_", ".objc_"].contains { name.hasPrefix($0) }
    }

    /// Lo stesso programma con una sola etichetta visibile per sezione, la prima. Le altre diventano locali e i loro nomi si definiscono in fondo.
    static func joined(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map { statements($0).map(pieces) }
        /// Le parti di un'istruzione che contano, senza spazi.
        func words(_ statement: [(text: Substring, isName: Bool)]) -> [Substring] {
            statement.compactMap { piece in
                if piece.isName { return piece.text }
                let text = piece.text.drop { $0 == " " || $0 == "\t" }
                return text.isEmpty ? nil : text
            }
        }
        var section: Substring = ".text", bases = Set<Substring>(), names: [Substring] = [], known = Set<Substring>(), repeated = Set<Substring>(), isMacro = false
        for line in lines {
            for statement in line {
                let words = words(statement)
                guard let first = words.first else { continue }
                if first == ".macro" || first == ".rept" || first == ".irp" || first == ".irpc" { isMacro = true } else if first == ".endm" || first == ".endmacro" || first == ".endr" { isMacro = false }
                if isSection(first) {
                    section = Substring(words.joined(separator: " "))
                    if section.hasPrefix(".section __TEXT , __text") || section.hasPrefix(".section __TEXT ,__text") { section = ".text" }
                    continue
                }
                // Una riga può definire più etichette, o una seguita da un'istruzione.
                var rest = statement[...]
                while true {
                    while let piece = rest.first, !piece.isName, piece.text.allSatisfy({ $0 == " " || $0 == "\t" }) { rest = rest.dropFirst() }
                    guard rest.count > 1, let label = rest.first, label.isName else { break }
                    let after = rest[rest.index(after: rest.startIndex)].text
                    let trimmed = after.drop { $0 == " " || $0 == "\t" }
                    guard trimmed.hasPrefix(":") else { break }
                    if isMacro { repeated.insert(label.text) } else if !label.text.hasPrefix("L"), known.insert(label.text).inserted {
                        if bases.insert(section).inserted { repeated.insert(label.text) } else { names.append(label.text) }
                    }
                    guard trimmed.dropFirst().allSatisfy({ $0 == " " || $0 == "\t" }) else { break }
                    rest = rest.dropFirst(2)
                }
            }
        }
        let renamed = Set(names).subtracting(repeated)
        guard !renamed.isEmpty else { return text }
        var output = ""
        output.reserveCapacity(text.utf8.count * 9 / 8)
        for line in lines {
            for (index, statement) in line.enumerated() {
                if index > 0 { output += "%%" }
                let first = words(statement).first, keeps = first.map { attributes.contains(String($0)) } ?? false
                for piece in statement {
                    if piece.isName, !keeps, renamed.contains(piece.text) { output += prefix }
                    output += piece.text
                }
            }
            output += "\n"
        }
        for name in names where renamed.contains(name) { output += "\(name) = \(prefix)\(name)\n" }
        return output
    }
}
