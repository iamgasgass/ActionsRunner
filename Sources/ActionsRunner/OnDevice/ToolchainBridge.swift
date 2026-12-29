import Foundation
import OnDeviceKit
#if canImport(ToolchainKit)
import ToolchainKit
#endif

/// Collega ToolchainKit (compilatore Swift e linker, in-process) al pacchetto OnDeviceKit.
/// L'app si compila anche senza: in quel caso resta disponibile il solo motore GitHub.
enum ToolchainBridge {
    static var toolchain: Toolchain? {
        #if canImport(ToolchainKit)
        Toolchain(
            frontend: { arguments, log in
                Toolchain.withCArguments(arguments) { count, argv in log.withCString { otc_frontend(count, argv, $0) } }
            },
            link: { arguments, log in
                Toolchain.withCArguments(arguments) { count, argv in log.withCString { otc_link(count, argv, $0) } }
            },
            clang: { commands, logs, threads in
                // La memoria degli argomenti deve restare valida per tutta la chiamata: la libera solo la fine della funzione.
                var strings: [UnsafeMutablePointer<CChar>] = [], lists: [UnsafeMutablePointer<UnsafePointer<CChar>?>] = []
                defer { strings.forEach { free($0) }; lists.forEach { $0.deallocate() } }
                func copy(_ text: String) -> UnsafePointer<CChar> {
                    let pointer = strdup(text)!
                    strings.append(pointer)
                    return UnsafePointer(pointer)
                }
                var jobs = zip(commands, logs).map { arguments, log -> odc_clang_job in
                    let list = UnsafeMutablePointer<UnsafePointer<CChar>?>.allocate(capacity: arguments.count + 1)
                    for (index, argument) in arguments.enumerated() { list[index] = copy(argument) }
                    list[arguments.count] = nil
                    lists.append(list)
                    return odc_clang_job(argc: Int32(arguments.count), argv: UnsafePointer(list), logPath: copy(log), result: 0)
                }
                odc_clang(&jobs, Int32(jobs.count), Int32(threads))
                return jobs.map(\.result)
            },
            linkerCanRunAgain: { otc_link_can_run_again() != 0 }
        )
        #else
        nil
        #endif
    }
}
