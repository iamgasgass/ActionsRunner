#if arch(arm64) && (os(macOS) || os(Linux))
import Foundation
import OnDeviceRun
import Testing
@testable import OnDeviceKit

/// Ciò che resta nel registro quando l'app si chiude per un errore. Ogni prova chiude un processo a parte.
@Suite struct CrashLogTests {
    private static func log(_ name: String) -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("odk-\(name).txt") }
    private static func inAThread(_ body: @escaping @Sendable () -> Void) {
        let thread = Thread { odrun_guard_thread(); body() }
        thread.stackSize = 1 << 20
        thread.start()
        sleep(20)
    }
    @inline(never) @_optimize(none) static func fall(_ n: Int) -> Int { withUnsafeTemporaryAllocation(of: Int.self, capacity: 512) { $0[0] = n; return fall($0[0] + 1) + $0[0] } }

    @Test func aStackOverflowIsRecorded() async throws {
        await #expect(processExitsWith: .failure) {
            _ = odrun_report_to(CrashLogTests.log("pila").path)
            CrashLogTests.inAThread { _ = CrashLogTests.fall(0) }
        }
        let text = try String(contentsOf: Self.log("pila"), encoding: .utf8)
        #expect(text.contains(ODRUN_CRASHED) && text.contains("\npc "), "\(text)")
    }

    @Test func aBadAddressIsRecorded() async throws {
        await #expect(processExitsWith: .failure) {
            _ = odrun_report_to(CrashLogTests.log("indirizzo").path)
            CrashLogTests.inAThread { UnsafeMutablePointer<Int>(bitPattern: 8)!.pointee = 1 }
        }
        let text = try String(contentsOf: Self.log("indirizzo"), encoding: .utf8)
        #expect(text.contains(ODRUN_CRASHED) && text.contains("0x8,"), "\(text)")
    }
}
#endif
