import Foundation
import Observation
import OnDeviceKit
import UIKit
import os

/// Il motore che compila sul dispositivo, accanto a quello che usa i runner di GitHub.
@MainActor
@Observable
final class OnDeviceEngine {
    static let shared = OnDeviceEngine()

    let sdk: SDKManager
    private(set) var builds: [UUID: LocalBuildModel] = [:]
    /// Una compilazione interrotta dalla chiusura dell'app, da segnalare una volta.
    var interrupted: BuildMarker?

    /// Falso nelle build fatte senza ToolchainKit e su una copia dell'app incompleta.
    let isAvailable: Bool
    let host = HostEnvironment.current

    nonisolated static let folders = BuildFolders(root: AppPaths.caches.appendingPathComponent("OnDevice", isDirectory: true))
    nonisolated static let lock = EngineLock()
    nonisolated static var output: URL { AppPaths.ensure(AppPaths.documents.appendingPathComponent("IPA", isDirectory: true)) }

    @ObservationIgnored private let layout: ToolchainLayout

    private init() {
        let main = Bundle.main
        let resources = main.resourceURL ?? main.bundleURL
        let locator = SDKLocator(sdkRoot: SDKLocator.defaultRoot(), bundleResources: resources)
        let frameworks = main.privateFrameworksURL ?? main.bundleURL.appendingPathComponent("Frameworks")
        PythonRuntime.use(library: frameworks.appendingPathComponent("libodkpython.dylib"), standard: resources.appendingPathComponent("python.zip"),
                          support: AppPaths.caches.appendingPathComponent("Python", isDirectory: true))
        // Assente se il compilatore di Rust non era pronto quando è stata creata l'app: allora le librerie in Rust si preparano su GitHub.
        RustRuntime.use(standard: resources.appendingPathComponent("rust.tar.gz"), rustc: frameworks.appendingPathComponent("libodkrustc.dylib"), cargo: frameworks.appendingPathComponent("libodkcargo.dylib"),
                        certificates: resources.appendingPathComponent("certificati.pem"), support: AppPaths.caches.appendingPathComponent("Rust", isDirectory: true))
        layout = ToolchainLayout(resources: resources, frameworks: frameworks,
                                 sdks: locator, runtimeCache: AppPaths.caches)
        sdk = SDKManager(locator: locator, resources: resources)
        isAvailable = ToolchainBridge.toolchain != nil && layout.missingParts().isEmpty
        interrupted = BuildMarker.takeInterrupted(Self.folders)
        guard isAvailable, let toolchain = ToolchainBridge.toolchain else { return }
        let builder = ProjectBuilder(toolchain: toolchain, layout: layout, folders: Self.folders, source: GitHubPackageSource(token: nil), compilerID: Self.compilerID) { _ in }
        // Se non riesce non è un problema: li crea la prima compilazione.
        sdk.afterInstall = {
            guard OnDeviceEngine.lock.acquire() else { return }
            defer { OnDeviceEngine.lock.release() }
            try? builder.prepareSystemModules()
        }
    }

    private static var compilerID: String {
        let main = Bundle.main
        return ToolchainInfo.compilerID(stamps: ToolchainInfo.stamps(info: main.infoDictionary ?? [:], executable: main.executableURL, resources: main.resourceURL, frameworks: main.privateFrameworksURL))
    }

    var isBuilding: Bool { builds.values.contains { $0.isRunning } }

    func model(for project: Project) -> LocalBuildModel {
        if let model = builds[project.id] { return model }
        let model = LocalBuildModel()
        builds[project.id] = model
        return model
    }

    /// - prepared: falso per leggere il progetto com'è, senza i file creati su GitHub.
    nonisolated static func loader(for project: Project, prepared: Bool = true) -> ProjectLoader {
        ProjectLoader(root: project.repoURL, prepared: prepared ? project.prepared : nil) { OnDeviceKit.Node(try YAMLLoader.load($0)) }
    }

    func start(_ project: Project, source: AppProject.Source?, target: String, configuration: String) {
        let model = model(for: project)
        guard !model.isRunning, let toolchain = ToolchainBridge.toolchain else { return }
        // Il compilatore usa stato globale del processo: una compilazione alla volta.
        let waits = sdk.activity == .preparing
        guard waits || Self.lock.acquire() else {
            model.fail("È già in corso un'altra compilazione o un'operazione sull'SDK.")
            return
        }
        model.begin()
        let layout = layout, folders = Self.folders
        let compilerID = Self.compilerID
        if waits { model.add("Aspetto che siano pronti i moduli di sistema…", .info) }
        let packages = GitHubPackageSource(token: Keychain.get(GitHubAPI.tokenAccount))
        let projectID = project.id.uuidString, binaries = project.binaries, prepared = project.prepared
        let previousIdle = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        let background = BackgroundTime(name: "Compilazione")

        model.task = Task.detached(priority: .userInitiated) { [weak model] in
            let builder = ProjectBuilder(toolchain: toolchain, layout: layout, folders: folders, source: packages,
                                         compilerID: compilerID) { event in
                DispatchQueue.main.async { MainActor.assumeIsolated { model?.receive(event) } }
            }
            let result: Result<BuildOutput, Error>
            var holds = !waits
            defer { if holds { OnDeviceEngine.lock.release() } }
            do {
                while !holds {
                    try await Task.sleep(for: .milliseconds(300))
                    holds = OnDeviceEngine.lock.acquire()
                }
                let loaded = try OnDeviceEngine.loader(for: project).load(source, configuration: configuration)
                if let free = OnDeviceEngine.availableMemory(), let need = loaded.apps.first(where: { $0.name == target })?.estimatedMemory(configuration: configuration), free >> 20 < need {
                    let text = "Servono circa \(need) MB di memoria e iOS ne concede \(free >> 20): potrebbe chiudere l'app. Chiudi le altre app\(configuration == "Debug" ? "" : " o prova Debug, che ne usa un po' meno")."
                    DispatchQueue.main.async { MainActor.assumeIsolated { model?.add(text, .warning) } }
                }
                result = .success(try await builder.build(BuildRequest(project: loaded, target: target, configuration: configuration, workID: projectID,
                                                                       output: OnDeviceEngine.output, binaries: binaries, prepared: prepared)))
            } catch { result = .failure(error) }
            // Passa dalla stessa coda degli eventi, così l'esito arriva dopo l'ultima riga di log.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    model?.finish(result)
                    UIApplication.shared.isIdleTimerDisabled = previousIdle
                    background.end()
                }
            }
        }
    }

    func forget(_ project: UUID) {
        guard builds[project]?.isRunning != true else { return }
        builds[project] = nil
    }

    /// Cancella pacchetti e moduli compilati. L'SDK resta: si rimuove dalla sua schermata.
    func clearCaches() -> Int64 {
        guard Self.lock.acquire() else { return 0 }
        defer { Self.lock.release() }
        let size = AppPaths.size(of: Self.folders.root)
        try? FileManager.default.removeItem(at: Self.folders.root)
        return size
    }

    nonisolated private static func availableMemory() -> Int? {
        #if targetEnvironment(simulator)
        nil
        #else
        let free = os_proc_available_memory()
        return free > 0 ? free : nil
        #endif
    }
}

/// Esclude a vicenda le compilazioni e le modifiche all'SDK.
final class EngineLock: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false

    var isHeld: Bool { lock.withLock { held } }
    func acquire() -> Bool { lock.withLock { if held { return false }; held = true; return true } }
    func release() { lock.withLock { held = false } }

    var gate: ToolchainGate {
        ToolchainGate(isBusy: { self.isHeld }, runExclusive: { body in
            guard self.acquire() else { return false }
            defer { self.release() }
            body()
            return true
        })
    }
}

/// Tempo extra in background: basta per finire una compilazione breve o consegnare un IPA.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        // Riferimento forte: se nessuno chiama `end()` prima della scadenza, iOS chiuderebbe l'app.
        id = UIApplication.shared.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { self.end() } }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// Stato e log di una compilazione, per l'interfaccia.
@MainActor
@Observable
final class LocalBuildModel {
    enum State: Equatable { case idle, running, succeeded(BuildOutput), failed(String), cancelled }

    private(set) var state = State.idle
    private(set) var stage = BuildStage.prepare
    private(set) var log: [LogLine] = []
    private(set) var diagnostics: [OnDeviceKit.Diagnostic] = []
    private(set) var startedAt: Date?
    private(set) var finishedAt: Date?
    @ObservationIgnored fileprivate var task: Task<Void, Never>?
    private static let maxLines = 5_000

    var isRunning: Bool { state == .running }
    private(set) var isCancelling = false

    fileprivate func begin() {
        state = .running
        stage = .prepare
        log = []
        diagnostics = []
        startedAt = Date()
        finishedAt = nil
        isCancelling = false
    }

    /// Il compilatore non si può interrompere a metà di un modulo: ci si ferma appena finisce quello in corso.
    func cancel() {
        guard isRunning else { return }
        isCancelling = true
        task?.cancel()
    }

    fileprivate func fail(_ message: String) { state = .failed(message) }

    fileprivate func receive(_ event: BuildEvent) {
        switch event {
        case .stage(let next):
            stage = next
            add(next.title, .section)
        case .log(let text): text.split(whereSeparator: \.isNewline).forEach { add(String($0), $0.contains(": error:") ? .error : .output) }
        case .warning(let text): add(text, .warning)
        case .diagnostics(let list): diagnostics += list
        }
    }

    fileprivate func add(_ text: String, _ kind: LogLine.Kind) {
        guard log.count < Self.maxLines else { return }
        log.append(LogLine(id: log.count, text: text, kind: kind, date: Date()))
    }

    fileprivate func finish(_ result: Result<BuildOutput, Error>) {
        finishedAt = Date()
        task = nil
        switch result {
        case .success(let output):
            state = .succeeded(output)
            add("Creato \(output.ipa.lastPathComponent)", .notice)
        case .failure(is CancellationError):
            state = .cancelled
            add("Annullata.", .info)
        case .failure(let error):
            let message = OnDeviceError.describe(error)
            state = .failed(message)
            add(message, .error)
        }
    }
}

extension OnDeviceKit.Node {
    init(_ value: JSONValue) {
        switch value {
        case .null: self = .null
        case .bool(let v): self = .bool(v)
        case .number(let v): self = .number(v)
        case .string(let v): self = .string(v)
        case .array(let v): self = .array(v.map(Self.init))
        case .object(let v): self = .dictionary(Dictionary(v.pairs.map { ($0.key, Self($0.value)) }, uniquingKeysWith: { _, last in last }))
        }
    }
}
