import Foundation
import Observation
import OnDeviceKit
import UIKit

/// Consegna l'IPA a LiveContainer nel modo adatto a dove gira ActionsRunner.
@MainActor
@Observable
final class LiveContainerInstaller {
    private(set) var message: String?
    private(set) var isError = false
    /// Istruzioni da confermare prima di uscire dall'app.
    var paste: (address: String, returnTo: URL)?

    @ObservationIgnored private var server: IPAServer?
    @ObservationIgnored private var background: BackgroundTime?
    private static let serverLifetime: Duration = .seconds(180)

    func install(_ ipa: URL, scheme: String = HostEnvironment.defaultScheme) {
        message = nil
        isError = false
        switch LiveContainerHandoff.plan(ipa: ipa, host: HostEnvironment.current, scheme: scheme) {
        case .open(let url): open(url)
        case .paste(let address, let returnTo): paste = (address, returnTo)
        case .serve(let scheme): Task { await serve(ipa, scheme: scheme) }
        }
    }

    func copyAndReturn() {
        guard let paste else { return }
        UIPasteboard.general.string = paste.address
        self.paste = nil
        open(paste.returnTo)
    }

    func launch(_ bundleIdentifier: String) { open(LiveContainerHandoff.launchURL(scheme: scheme, bundleIdentifier: bundleIdentifier)) }

    private var scheme: String {
        switch HostEnvironment.current {
        case .standalone: HostEnvironment.defaultScheme
        case .liveContainer(let scheme), .liveContainerMultitask(let scheme): scheme
        }
    }

    private func open(_ url: URL) {
        UIApplication.shared.open(url) { [weak self] opened in
            MainActor.assumeIsolated {
                guard !opened else { return }
                self?.stopServing()
                self?.show("LiveContainer non risponde: controlla che sia installato, oppure condividi l'IPA.", error: true)
            }
        }
    }

    private func serve(_ ipa: URL, scheme: String) async {
        stopServing()
        do {
            let server = try IPAServer(file: ipa)
            self.server = server
            // LiveContainer scarica mentre ActionsRunner è in background.
            background = BackgroundTime(name: "Consegna a LiveContainer")
            let port = try await server.start()
            show("In attesa che LiveContainer scarichi l'IPA…", error: false)
            open(LiveContainerHandoff.installURL(scheme: scheme, port: port, fileName: ipa.lastPathComponent))
            Task { [weak self] in
                try? await Task.sleep(for: Self.serverLifetime)
                if self?.server === server { self?.stopServing(); self?.message = nil }
            }
        } catch {
            stopServing()
            show("Impossibile consegnare l'IPA: \(error.localizedDescription)", error: true)
        }
    }

    private func stopServing() {
        server?.stop()
        server = nil
        background?.end()
        background = nil
    }

    private func show(_ text: String, error: Bool) { message = text; isError = error }
}
