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
            linkerCanRunAgain: { otc_link_can_run_again() != 0 }
        )
        #else
        nil
        #endif
    }
}
