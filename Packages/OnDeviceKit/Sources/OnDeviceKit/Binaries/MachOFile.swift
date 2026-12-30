import Foundation

/// Lettura essenziale di Mach-O, archivi `ar` e file universali: tipo, architettura e simboli.
struct MachOFile {
    struct Symbols: Equatable {
        var undefined: Set<String> = []
        var defined: Set<String> = []
    }

    private static let machO: UInt32 = 0xFEED_FACF, arm64: UInt32 = 0x0100_000C
    private static let dynamicLibrary: UInt32 = 6
    private let data: Data
    /// La parte arm64 del file.
    private let slice: Range<Int>?

    init(_ url: URL) throws {
        // Mappato: le librerie statiche possono pesare centinaia di MB.
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count >= 8 else { throw OnDeviceError("\(url.lastPathComponent) non è leggibile.") }
        self.init(data: data)
    }

    /// - data: gli indici devono partire da zero.
    init(data: Data) {
        self.data = data
        slice = data.count >= 8 ? Self.arm64Slice(data) : nil
    }

    var hasArm64: Bool { slice != nil }
    var isDynamic: Bool { slice.map { u32($0.lowerBound) == Self.machO && u32($0.lowerBound + 12) == Self.dynamicLibrary } ?? false }

    func arm64Data() throws -> Data {
        guard let slice else { throw OnDeviceError("codice arm64 assente.") }
        return data.subdata(in: slice)
    }

    /// I simboli esterni richiesti e definiti da tutto il contenuto.
    func symbols() -> Symbols {
        var result = Symbols()
        guard let slice else { return result }
        if Self.isArchive(data, at: slice.lowerBound) {
            for member in Self.members(data, slice) { read(member, into: &result) }
        } else { read(slice, into: &result) }
        result.undefined.subtract(result.defined)
        return result
    }

    /// Il sistema per cui è compilato, se lo dichiara: `ios`, `ios-simulator`, `macos` oppure un numero.
    var system: String? {
        guard let slice else { return nil }
        for range in Self.isArchive(data, at: slice.lowerBound) ? Self.members(data, slice) : [slice] {
            guard range.count >= 32, u32(range.lowerBound) == Self.machO else { continue }
            var command = range.lowerBound + 32
            for _ in 0..<min(u32(range.lowerBound + 16), 10_000) {
                let size = Int(u32(command + 4))
                guard size >= 8, command + size <= range.upperBound else { break }
                switch u32(command) {
                case 0x25: return "ios"  // LC_VERSION_MIN_IPHONEOS
                case 0x24: return "macos"
                case 0x32:  // LC_BUILD_VERSION
                    let platform = u32(command + 8)
                    return [1: "macos", 2: "ios", 7: "ios-simulator"][platform] ?? "\(platform)"
                default: command += size
                }
            }
        }
        return nil
    }

    // MARK: Contenitori

    private static func isArchive(_ data: Data, at offset: Int) -> Bool { offset + 8 <= data.count && data[offset..<offset + 8].elementsEqual("!<arch>\n".utf8) }

    private static func arm64Slice(_ data: Data) -> Range<Int>? {
        func big(_ offset: Int) -> UInt32 { data[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        let magic = big(0)
        guard magic == 0xCAFE_BABE || magic == 0xCAFE_BABF else { return holdsArm64(data, 0..<data.count) ? 0..<data.count : nil }
        let is64 = magic == 0xCAFE_BABF, size = is64 ? 32 : 20
        for index in 0..<min(Int(big(4)), 32) {
            let entry = 8 + index * size
            guard entry + size <= data.count else { return nil }
            // Il sottotipo distingue arm64 da arm64e, che non è utilizzabile.
            guard big(entry) == arm64, big(entry + 4) & 0xFF_FFFF != 2 else { continue }
            let offset = is64 ? Int(big(entry + 8)) << 32 | Int(big(entry + 12)) : Int(big(entry + 8))
            let length = is64 ? Int(big(entry + 16)) << 32 | Int(big(entry + 20)) : Int(big(entry + 12))
            guard offset >= 0, length >= 8, offset <= data.count - length else { return nil }
            return offset..<offset + length
        }
        return nil
    }

    private static func holdsArm64(_ data: Data, _ range: Range<Int>) -> Bool {
        func isArm64(_ range: Range<Int>) -> Bool { range.count >= 32 && little(data, range.lowerBound) == machO && little(data, range.lowerBound + 4) == arm64 }
        guard isArchive(data, at: range.lowerBound) else { return isArm64(range) }
        // Il primo oggetto basta: un archivio non universale contiene una sola architettura.
        return members(data, range).contains(where: isArm64)
    }

    private static func little(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        return UInt32(data[offset]) | UInt32(data[offset + 1]) << 8 | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
    }

    private func u32(_ offset: Int) -> UInt32 { Self.little(data, offset) }

    /// Il contenuto di ogni elemento di un archivio, senza il nome lungo in stile BSD che può precederlo.
    private static func members(_ data: Data, _ range: Range<Int>) -> [Range<Int>] {
        var found: [Range<Int>] = [], offset = range.lowerBound + 8
        func text(_ start: Int, _ count: Int) -> String { String(decoding: data[start..<start + count], as: UTF8.self).trimmingCharacters(in: .whitespaces) }
        while offset + 60 <= range.upperBound {
            guard let size = Int(text(offset + 48, 10)), size >= 0, offset + 60 + size <= range.upperBound else { break }
            let name = text(offset, 16), start = offset + 60
            let skip = name.hasPrefix("#1/") ? Int(name.dropFirst(3)) ?? 0 : 0
            if skip >= 0, skip < size { found.append(start + skip..<start + size) }
            offset = start + size + size % 2
        }
        return found
    }

    // MARK: Simboli

    private func read(_ range: Range<Int>, into result: inout Symbols) {
        let base = range.lowerBound
        guard range.count >= 32, u32(base) == Self.machO, u32(base + 4) == Self.arm64 else { return }
        var command = base + 32
        for _ in 0..<min(u32(base + 16), 10_000) {
            let size = Int(u32(command + 4))
            guard size >= 8, command + size <= range.upperBound else { return }
            if u32(command) == 2 {  // LC_SYMTAB
                let table = base + Int(u32(command + 8)), count = Int(u32(command + 12))
                let strings = base + Int(u32(command + 16)), end = strings + Int(u32(command + 20))
                guard end <= range.upperBound, table + count * 16 <= range.upperBound else { return }
                for index in 0..<count {
                    let entry = table + index * 16, type = data[entry + 4]
                    // Solo simboli esterni, non di debug.
                    guard type & 0xE0 == 0, type & 0x01 != 0 else { continue }
                    let start = strings + Int(u32(entry))
                    guard start < end, let stop = data[start..<end].firstIndex(of: 0), stop > start else { continue }
                    let name = String(decoding: data[start..<stop], as: UTF8.self)
                    // `N_UNDF` con valore diverso da zero è un simbolo comune, quindi una definizione.
                    let isUndefined = type & 0x0E == 0 && data[(entry + 8)..<(entry + 16)].allSatisfy { $0 == 0 }
                    if isUndefined { result.undefined.insert(name) } else { result.defined.insert(name) }
                }
                return
            }
            command += size
        }
    }
}
