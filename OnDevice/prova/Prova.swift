import Foundation
import OnDeviceKit

/// Temporaneo: l'app compilata dal motore prova a compilare a sua volta.
enum Prova {
    static func avvia() {
        guard let sdks = ProcessInfo.processInfo.environment["PROVA_SDKS"] else { return }
        let motore = OnDeviceEngine.shared.isAvailable
        Task.detached {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("prova-\(UUID().uuidString)")
            var esito = "motore: \(motore)\n"
            do {
                let repo = work.appendingPathComponent("repo/App")
                try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
                try "import SwiftUI\n@Observable final class M { var n = 0 }\n@main struct A: App { @State private var m = M(); var body: some Scene { WindowGroup { Text(\"\\(m.n)\") } } }"
                    .write(to: repo.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
                try "name: Figlia\ntargets:\n  Figlia:\n    type: application\n    platform: iOS\n    sources: [App]\n    settings: {PRODUCT_BUNDLE_IDENTIFIER: it.prova.figlia}"
                    .write(to: work.appendingPathComponent("repo/project.yml"), atomically: true, encoding: .utf8)
                let main = Bundle.main
                let layout = ToolchainLayout(resources: main.resourceURL!, frameworks: main.privateFrameworksURL!,
                                             sdks: SDKLocator(sdkRoot: work.appendingPathComponent("nessuno"), bundleResources: URL(fileURLWithPath: sdks)), runtimeCache: work)
                let project = try ProjectLoader(root: work.appendingPathComponent("repo")) { OnDeviceKit.Node(try YAMLLoader.load($0)) }.load(configuration: "Debug")
                for platform in [BuildPlatform.simulator, .device] {
                    let builder = ProjectBuilder(toolchain: ToolchainBridge.toolchain!, layout: layout, folders: BuildFolders(root: work.appendingPathComponent("cache")),
                                                 source: GitHubPackageSource(token: nil), compilerID: "prova") { if case .diagnostics(let list) = $0 { print(list) } }
                    let output = try await builder.build(BuildRequest(project: project, target: "Figlia", configuration: "Debug", platform: platform, workID: "\(platform)", output: work.appendingPathComponent("out")))
                    esito += "\(platform): \(output.bundleIdentifier) \((try FileManager.default.attributesOfItem(atPath: output.ipa.path)[.size] as? Int) ?? 0) byte\n"
                }
                esito += "TUTTO OK"
            } catch { esito += "ERRORE \(OnDeviceError.describe(error)) \(error)" }
            try? esito.write(to: URL.documentsDirectory.appending(path: "esito.txt"), atomically: true, encoding: .utf8)
        }
    }
}
