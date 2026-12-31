import Foundation
#if canImport(Darwin)
import Compression
#endif

enum LZFSE {
    static func compress(_ data: Data) -> Data? {
        #if canImport(Darwin)
        guard !data.isEmpty else { return nil }
        let capacity = data.count + 4096
        var out = Data(count: capacity)
        let size = out.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                compression_encode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, capacity, source.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_LZFSE)
            }
        }
        return size == 0 ? nil : out.prefix(size)
        #else
        return nil
        #endif
    }

    /// Il formato prevede anche blocchi non compressi.
    static func stored(_ data: Data) -> Data {
        var out = Data("bvx-".utf8)
        out.append(little: UInt32(data.count))
        return out + data + Data("bvx$".utf8)
    }
}
