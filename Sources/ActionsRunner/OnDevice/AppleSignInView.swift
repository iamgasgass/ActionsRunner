// SPDX-License-Identifier: AGPL-3.0-or-later
// Derivato da Appwright (Blackpaw Studio), AppleSignInSheet.swift. Modificato: testi in italiano, vedi NOTICE.

import OnDeviceKit
import SwiftUI
import WebKit

/// Accesso ad Apple in una pagina web che non salva nulla. Si apre la pagina di download di Apple: dopo l'accesso, Apple
/// imposta il cookie della sessione di download e fa partire il file, che qui viene fermato. L'app legge solo quel cookie
/// (`ADCDownloadAuth`) e lo tiene in memoria; Apple ID e password restano nella pagina di Apple.
struct AppleSignInView: View {
    let url: URL
    let onSignedIn: (AppleDownloadCookie) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isLoading = true
    @State private var host = ""

    var body: some View {
        NavigationStack {
            AppleSignInWebView(url: url, isLoading: $isLoading, host: $host, onSignedIn: onSignedIn)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(host.isEmpty ? "Accedi ad Apple" : host)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Annulla") { dismiss() } }
                    if isLoading { ToolbarItem(placement: .topBarTrailing) { ProgressView() } }
                }
        }
    }
}

private struct AppleSignInWebView: UIViewRepresentable {
    static let cookieName = "ADCDownloadAuth"
    static let downloadHost = "download.developer.apple.com"

    let url: URL
    @Binding var isLoading: Bool
    @Binding var host: String
    let onSignedIn: (AppleDownloadCookie) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        configuration.websiteDataStore.httpCookieStore.add(context.coordinator)
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.websiteDataStore.httpCookieStore.remove(coordinator)
        view.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
        private let parent: AppleSignInWebView
        private var isDone = false

        init(parent: AppleSignInWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard navigationResponse.response.url?.host == AppleSignInWebView.downloadHost else { return .allow }
            await harvest(from: webView.configuration.websiteDataStore.httpCookieStore)
            return .cancel
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { parent.isLoading = true }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { parent.host = webView.url?.host ?? "" }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { parent.isLoading = false }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { parent.isLoading = false }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { parent.isLoading = false }

        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            Task { @MainActor in await harvest(from: cookieStore) }
        }

        @MainActor private func harvest(from store: WKHTTPCookieStore) async {
            guard !isDone else { return }
            let cookies = await store.allCookies()
            guard !isDone, let match = cookies.first(where: { $0.name == AppleSignInWebView.cookieName && AppleDownloadCookie.isAppleDomain($0.domain) }),
                  let cookie = AppleDownloadCookie(name: match.name, value: match.value) else { return }
            isDone = true
            parent.onSignedIn(cookie)
        }
    }
}
