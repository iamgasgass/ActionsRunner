import XCTest
import OnDeviceKit
@testable import ActionsRunner

/// Prove con il compilatore vero, in-process, nel simulatore. Usano l'SDK dell'Xcode che esegue i test, passato in CI con
/// `TEST_RUNNER_ONDEVICE_SDKS` (una cartella con `SDK/iphonesimulator` e `SDK/iphoneos`); senza, si saltano.
final class OnDeviceToolchainTests: XCTestCase {
    private func layout() throws -> ToolchainLayout {
        guard let path = ProcessInfo.processInfo.environment["ONDEVICE_SDKS"] else { throw XCTSkip("ONDEVICE_SDKS non impostata") }
        let main = Bundle.main
        return ToolchainLayout(resources: try XCTUnwrap(main.resourceURL), frameworks: try XCTUnwrap(main.privateFrameworksURL),
                               sdks: SDKLocator(sdkRoot: FileManager.default.temporaryDirectory.appendingPathComponent("nessuno"),
                                                bundleResources: URL(fileURLWithPath: path)),
                               runtimeCache: FileManager.default.temporaryDirectory)
    }

    func testCompilerAndLinkerRunInProcess() throws {
        let toolchain = try XCTUnwrap(ToolchainBridge.toolchain, "ToolchainKit non è collegato")
        let layout = try layout()
        XCTAssertEqual(layout.missingParts(), [])
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("toolchain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let source = work.appendingPathComponent("App.swift")
        try """
        import SwiftUI
        @Observable final class Model { var count = 0 }
        @main struct Demo: App {
            @State private var model = Model()
            var body: some Scene { WindowGroup { Button("Tocchi: \\(model.count)") { model.count += 1 } } }
        }
        #Preview { Text("ciao") }
        """.write(to: source, atomically: true, encoding: .utf8)

        for platform in [BuildPlatform.simulator, .device] {
            let env = try layout.environment(platform: platform, sdkVersion: nil, minOS: "17.0", moduleCaches: work, compilerID: "test")
            let object = work.appendingPathComponent("\(platform).o").path, binary = work.appendingPathComponent("\(platform)-Demo").path
            let log = work.appendingPathComponent("\(platform).log").path
            let started = Date()
            let args = try BuildArgs.project(sources: [source], moduleName: "Demo", options: SwiftModuleOptions(), isLibrary: false, env: env,
                                             importPaths: [], clangFlags: [], objectOut: object)
            let compiled = toolchain.runFrontend(args, log: log)
            print("ONDEVICE compile \(platform): rc=\(compiled) in \(Date().timeIntervalSince(started))s")
            XCTAssertEqual(compiled, 0, (try? String(contentsOfFile: log, encoding: .utf8)) ?? "")
            let linked = toolchain.runLink(BuildArgs.link(objects: [object], output: binary, env: env), log: log)
            XCTAssertEqual(linked, 0, (try? String(contentsOfFile: log, encoding: .utf8)) ?? "")
            let magic = try Data(contentsOf: URL(fileURLWithPath: binary)).prefix(4)
            XCTAssertEqual(Array(magic), [0xCF, 0xFA, 0xED, 0xFE])
            print("ONDEVICE log \(platform): \((try? String(contentsOfFile: log, encoding: .utf8)) ?? "")")
        }
    }
}
