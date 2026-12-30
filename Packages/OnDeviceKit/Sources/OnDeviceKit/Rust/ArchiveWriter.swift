import Foundation

/// Scrive librerie statiche (`.a`) nel formato di Apple, con l'elenco dei simboli che il linker pretende.
enum ArchiveWriter {
    struct Member { var name: String, data: Data }

    /// Gli elementi di un archivio, senza l'elenco dei simboli.
    static func read(_ data: Data) throws -> [Member] {
        guard data.starts(with: Data("!<arch>\n".utf8)) else { throw OnDeviceError("non è una libreria statica.") }
        var members: [Member] = [], offset = data.startIndex + 8, names = Data()
        func text(_ start: Int, _ count: Int) -> String { String(decoding: data[start..<start + count], as: UTF8.self).trimmingCharacters(in: .whitespaces) }
        while offset + 60 <= data.endIndex {
            guard let size = Int(text(offset + 48, 10)), size >= 0, offset + 60 + size <= data.endIndex else { throw OnDeviceError("la libreria statica è danneggiata.") }
            var name = text(offset, 16), content = data[offset + 60..<offset + 60 + size]
            offset += 60 + size + size % 2
            if name.hasPrefix("#1/"), let length = Int(name.dropFirst(3)), length <= content.count {
                name = String(decoding: content.prefix(length).prefix { $0 != 0 }, as: UTF8.self)
                content = content.dropFirst(length)
            } else if name == "//" { names = Data(content); continue } else if name.hasPrefix("/"), let at = Int(name.dropFirst()), at < names.count {
                // Nomi lunghi alla maniera di GNU, che rustc usa per alcuni sistemi.
                name = String(decoding: names.dropFirst(at).prefix { $0 != UInt8(ascii: "\n") }, as: UTF8.self)
            }
            if name == "/" || name == "/SYM64/" || name.hasPrefix("__.SYMDEF") { continue }
            if name.count > 1, name.hasSuffix("/") { name.removeLast() }
            members.append(Member(name: name, data: Data(content)))
        }
        return members
    }

    static func data(_ members: [Member]) -> Data {
        /// Il contenuto parte a un multiplo di 8, come vuole il linker, e il nome sta sempre davanti.
        func header(_ name: String, _ size: Int, at offset: Int) -> (Data, padded: Int) {
            var bytes = Data(name.utf8) + [0]
            while (offset + 60 + bytes.count) % 8 != 0 { bytes.append(0) }
            // Date e proprietari a zero: lo stesso codice deve dare lo stesso file.
            func field(_ text: String, _ width: Int) -> String { text.padding(toLength: width, withPad: " ", startingAt: 0) }
            let line = field("#1/\(bytes.count)", 16) + field("0", 12) + field("0", 6) + field("0", 6) + field("100644", 8) + field("\(bytes.count + size)", 10) + "`\n"
            return (Data(line.utf8) + bytes, bytes.count)
        }
        func padding(_ count: Int) -> Data { Data(repeating: UInt8(ascii: "\n"), count: count) }
        let symbols = members.map { MachOFile(data: $0.data).symbols().defined.sorted() }

        var strings = Data(), entries: [(name: Int, member: Int)] = []
        for (index, names) in symbols.enumerated() { for name in names { entries.append((strings.count, index)); strings += Data(name.utf8) + [0] } }
        while strings.count % 8 != 0 { strings.append(0) }
        // Oltre 4 GB servirebbe l'altro formato, ma un telefono non ci arriva.
        let indexSize = 4 + entries.count * 8 + 4 + strings.count, first = header("__.SYMDEF SORTED", indexSize, at: 8)
        var place = 8 + first.0.count + indexSize, places: [Int] = [], body = Data()
        body += padding((8 - place % 8) % 8)
        place += body.count
        for member in members {
            places.append(place)
            let head = header(member.name, member.data.count, at: place).0, rest = (8 - (head.count + member.data.count) % 8) % 8
            // La dimensione comprende il riempimento, così il successivo parte allineato qualunque programma lo legga.
            let full = header(member.name, member.data.count + rest, at: place).0
            body += full
            body += member.data
            body += padding(rest)
            place += full.count + member.data.count + rest
        }
        func number(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(truncatingIfNeeded: value).littleEndian) { Data($0) } }
        // In ordine di nome, come dice l'intestazione; con lo stesso nome vale il primo elemento.
        let sorted = entries.enumerated().map { (offset: $0.offset, entry: $0.element, text: strings[$0.element.name...].prefix { $0 != 0 }) }
            .sorted { $0.text.elementsEqual($1.text) ? $0.offset < $1.offset : $0.text.lexicographicallyPrecedes($1.text) }
        var index = number(entries.count * 8)
        for item in sorted { index += number(item.entry.name) + number(places[item.entry.member]) }
        index += number(strings.count) + strings
        return Data("!<arch>\n".utf8) + first.0 + index + body
    }
}
