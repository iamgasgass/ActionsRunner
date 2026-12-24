// Solo per compilare e provare il pacchetto su Linux: sulle piattaforme Apple questo file è vuoto.
#if canImport(Glibc)
import Foundation
import Glibc

enum Darwin {
    static func open(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 { Glibc.open(path, flags, mode) }
    @discardableResult static func close(_ fd: Int32) -> Int32 { Glibc.close(fd) }
    static func read(_ fd: Int32, _ bytes: UnsafeMutableRawPointer?, _ count: Int) -> Int { Glibc.read(fd, bytes, count) }
    static func write(_ fd: Int32, _ bytes: UnsafeRawPointer?, _ count: Int) -> Int { Glibc.write(fd, bytes, count) }
}

let RENAME_SWAP = 2

func renamex_np(_ a: String, _ b: String, _ flags: UInt32) -> Int32 {
    let temp = a + ".swap"
    return rename(a, temp) == 0 && rename(b, a) == 0 && rename(temp, b) == 0 ? 0 : -1
}
#endif
