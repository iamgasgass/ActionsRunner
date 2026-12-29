import Foundation

/// Una "header map": con un solo file di indice clang trova `#import "X.h"` ovunque sia l'header nel progetto, come fa Xcode.
/// Il formato è quello di `clang/Lex/HeaderMapTypes.h`.
enum HeaderMap {
    /// - entries: nome da includere (`X.h` o `Modulo/X.h`) e percorso del file. Vale la prima voce di ogni nome, senza distinguere le maiuscole.
    static func data(_ entries: [(name: String, path: String)]) -> Data {
        var strings = Data([0]), offsets: [String: UInt32] = [:]
        func intern(_ text: String) -> UInt32 {
            if let known = offsets[text] { return known }
            let offset = UInt32(strings.count)
            strings.append(contentsOf: text.utf8)
            strings.append(0)
            offsets[text] = offset
            return offset
        }
        var seen = Set<String>()
        let unique = entries.filter { seen.insert($0.name.lowercased()).inserted }
        // Potenza di due con almeno un quarto dei posti liberi: una ricerca senza esito termina al primo posto vuoto.
        var count = 8
        while count * 3 < unique.count * 4 + 4 { count *= 2 }
        var buckets = [(UInt32, UInt32, UInt32)](repeating: (0, 0, 0), count: count)
        var longest = 0
        for entry in unique {
            var index = Int(hash(entry.name)) & (count - 1)
            while buckets[index].0 != 0 { index = (index + 1) & (count - 1) }
            let split = entry.path.range(of: "/", options: .backwards)?.upperBound ?? entry.path.startIndex
            buckets[index] = (intern(entry.name), intern(String(entry.path[..<split])), intern(String(entry.path[split...])))
            longest = max(longest, entry.path.utf8.count)
        }
        var out = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) } }
        put(UInt32(0x686D_6170))  // 'hmap'
        put(UInt16(1))
        put(UInt16(0))
        put(UInt32(24 + count * 12))
        put(UInt32(unique.count))
        put(UInt32(count))
        put(UInt32(longest))
        for bucket in buckets { put(bucket.0); put(bucket.1); put(bucket.2) }
        return out + strings
    }

    private static func hash(_ name: String) -> UInt32 {
        name.utf8.reduce(0) { $0 &+ UInt32((65...90).contains($1) ? $1 + 32 : $1) &* 13 }
    }
}
