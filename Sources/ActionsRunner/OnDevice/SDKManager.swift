import Foundation
import Observation
import OnDeviceKit

/// Scarica, importa e rimuove l'SDK di iOS usato dal compilatore.
@MainActor
@Observable
final class SDKManager {
    enum Activity: Equatable { case none, downloading, importing, preparing }

    nonisolated static let sdkName = "iphoneos"

    private(set) var activity = Activity.none
    private(set) var completed = 0
    private(set) var total = 0
    private(set) var problem: SDKProblem?
    /// Versione installata, letta dal disco.
    private(set) var installedVersion: String?
    private(set) var installedBytes = 0

    /// Lavoro da fare una volta sola quando l'SDK è installato.
    @ObservationIgnored var afterInstall: (@Sendable () -> Void)?
    @ObservationIgnored private let locator: SDKLocator
    @ObservationIgnored private let resources: URL
    @ObservationIgnored private var installer: SDKInstaller?
    @ObservationIgnored private var background: BackgroundTime?

    init(locator: SDKLocator, resources: URL) {
        self.locator = locator
        self.resources = resources
        refresh()
    }

    var isInstalled: Bool { installedVersion != nil }
    var pin: SDKCatalog.Pin { SDKCatalog.iphoneos[0] }
    var supportedVersions: String { SDKCatalog.iphoneos.map(\.sdkVersion).joined(separator: " o ") }

    func refresh() {
        installedVersion = nil
        installedBytes = 0
        if case let .installed(_, _, bytes) = locator.status(for: Self.sdkName) {
            installedVersion = locator.sdkVersion(for: Self.sdkName)
            installedBytes = bytes
        }
    }

    /// Pagina di Apple che chiede l'accesso prima di consegnare il file da cui si estrae l'SDK.
    func signInURL() async -> URL? {
        let loader = loader(pin)
        return await Task.detached { try? await loader.load().xip.url }.value
    }

    /// Il cookie di sessione resta in memoria per la durata del download.
    func download(cookie: AppleDownloadCookie) {
        let installer = makeInstaller(pin, session: MemorySession(cookie: cookie))
        run(.downloading, installer: installer) {
            do {
                try await installer.start()
                return nil
            } catch let error as SDKDownloadError { return .download(error) } catch { return .download(.writeFailed) }
        }
    }

    func pause() {
        guard activity == .downloading, let installer else { return }
        Task { await installer.pause() }
    }

    /// Prova le versioni supportate: lo zip non dice quale contiene, ma i suoi file corrispondono a una sola.
    func importZip(_ url: URL) {
        guard activity == .none else { return }
        let pins = SDKCatalog.iphoneos
        let installers = pins.map { ($0, makeInstaller($0, session: NoSession())) }
        run(.importing, installer: installers[0].1) { [weak self] in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var first: SDKProblem?
            for (pin, installer) in installers {
                await self?.follow(installer)
                do {
                    _ = try await installer.importSlice(from: url)
                    return nil
                } catch let error as SDKImportError {
                    first = first ?? .importing(error, version: pin.sdkVersion)
                    switch error {
                    case .checksumMismatch, .missingFile: continue
                    default: return first
                    }
                } catch { return .importing(.writeFailed, version: pin.sdkVersion) }
            }
            return first
        }
    }

    func delete() {
        guard activity == .none else { return }
        problem = nil
        let installers = SDKCatalog.iphoneos.map { makeInstaller($0, session: NoSession()) }
        Task {
            for installer in installers {
                do { try await installer.delete() } catch SDKDeleteError.buildInProgress {
                    problem = SDKProblem(title: "Compilazione in corso", message: "Riprova quando sarà finita.", action: .none)
                } catch {
                    problem = SDKProblem(title: "Impossibile rimuovere l'SDK", message: error.localizedDescription, action: .none)
                }
            }
            refresh()
        }
    }

    // MARK: Interni

    private func loader(_ pin: SDKCatalog.Pin) -> SDKIndexLoader {
        SDKIndexLoader(bundled: FileIndexSource(url: resources.appendingPathComponent("SDKIndex/\(pin.resourceName).json")), remote: nil, pin: pin)
    }

    private func makeInstaller(_ pin: SDKCatalog.Pin, session: any AppleSessionProvider) -> SDKInstaller {
        SDKInstaller.live(loader: loader(pin), session: session, sdkRoot: locator.sdkRoot, toolchain: OnDeviceEngine.lock.gate)
    }

    private func run(_ kind: Activity, installer: SDKInstaller, _ work: @escaping @Sendable () async -> SDKProblem?) {
        guard activity == .none else { return }
        activity = kind
        problem = nil
        completed = 0
        total = 0
        background = BackgroundTime(name: "SDK di iOS")
        self.installer = installer
        if kind == .downloading { follow(installer) }
        Task {
            let failure = await Task.detached(priority: .userInitiated, operation: work).value
            problem = failure
            self.installer = nil
            refresh()
            if failure == nil, isInstalled, let afterInstall {
                activity = .preparing
                await Task.detached(priority: .userInitiated, operation: afterInstall).value
            }
            activity = .none
            background?.end()
            background = nil
            refresh()
        }
    }

    private func follow(_ installer: SDKInstaller) {
        Task { [weak self] in
            for await progress in installer.progress {
                self?.completed = progress.completedBytes
                self?.total = progress.totalBytes
            }
        }
    }
}

private struct MemorySession: AppleSessionProvider {
    let cookie: AppleDownloadCookie
    func downloadCookie() async throws -> AppleDownloadCookie { cookie }
}

/// Per importare o cancellare non serve alcuna sessione.
private struct NoSession: AppleSessionProvider {
    func downloadCookie() async throws -> AppleDownloadCookie { throw SDKDownloadError.sessionExpired }
}
