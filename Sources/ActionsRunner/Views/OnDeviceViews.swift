import OnDeviceKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Compilazione

/// "Compila sul dispositivo": scelta del target, avanzamento, errori e consegna dell'IPA.
struct LocalBuildView: View {
    let project: Project
    @State private var engine = OnDeviceEngine.shared
    @State private var installer = LiveContainerInstaller()
    @State private var sources: [AppProject.Source] = []
    @State private var source: AppProject.Source?
    @State private var loaded: AppProject?
    @State private var target = ""
    @State private var loadError: String?
    @State private var isLoading = true
    @State private var showLog = false
    /// Ciò che manca all'app, trovato da `PreparationCard`.
    @State private var gaps: [ProjectGap] = []
    @State private var confirmsIncomplete = false
    /// Aumenta a ogni lettura del progetto, per aggiornare ciò che ne dipende.
    @State private var revision = 0
    @AppStorage("ondevice.configuration") private var configuration = "Debug"

    var body: some View {
        let model = engine.model(for: project)
        GlassScreen {
            if !engine.isAvailable {
                GlassEmptyState(symbol: "cpu", title: "Motore non incluso",
                                message: "Questa copia dell'app è stata creata senza il compilatore. Usa i runner di GitHub, oppure installa l'IPA completo dalle release. Per compilare ActionsRunner sull'iPhone con il motore dentro, usa una copia completa e tocca Prepara con GitHub.")
            } else {
                if !engine.sdk.isInstalled {
                    VStack(alignment: .leading, spacing: 14) {
                        GlassSectionHeading(title: "Serve l'SDK di iOS", subtitle: "Si scarica una volta sola da Apple, oppure si importa da un Mac.", symbol: "arrow.down.circle")
                        NavigationLink { SDKSettingsView() } label: { Label("Installa l'SDK", systemImage: "arrow.down.circle") }
                            .buttonStyle(LiquidGlassButtonStyle(prominent: true))
                    }
                    .glassSection()
                }
                options(model)
                if let loaded, !target.isEmpty {
                    PreparationCard(project: project, loaded: loaded, target: target, revision: revision, gaps: $gaps) { Task { await load() } }
                        .disabled(model.isRunning)
                }
                if model.state != .idle { progress(model) }
                if case .succeeded(let output) = model.state { result(output) }
                if !model.diagnostics.isEmpty { problems(model.diagnostics) }
                if !model.log.isEmpty { log(model) }
                Text("ActionsRunner \(AppInfo.version)").font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Compila sul dispositivo")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: configuration) { await load() }
        // Solo provando si scopre che uno script o un'azione qui non si possono creare.
        .onChange(of: model.isRunning) { _, isRunning in if !isRunning { revision += 1 } }
        .onAppear { engine.sdk.refresh() }
        .alert("Installa in LiveContainer", isPresented: Binding(get: { installer.paste != nil }, set: { if !$0 { installer.paste = nil } })) {
            Button("Copia e torna a LiveContainer") { installer.copyAndReturn() }
            Button("Annulla", role: .cancel) {}
        } message: {
            Text("ActionsRunner sta girando dentro LiveContainer, che può mostrare una sola app alla volta. Copio l'indirizzo dell'IPA e riapro LiveContainer: lì tocca +, scegli l'installazione da URL e incolla.")
        }
    }

    @ViewBuilder private func options(_ model: LocalBuildModel) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassSectionHeading(title: project.name, subtitle: loaded.map { "Letto da \($0.sourceDescription)" }, symbol: "hammer")
            if isLoading {
                ProgressView().tint(Color.glassInk).frame(maxWidth: .infinity)
            } else if let loadError {
                GlassErrorText(message: loadError)
            }
            if sources.count > 1 {
                menu("Progetto", selection: Binding(get: { source ?? loaded?.source ?? sources[0] }, set: { source = $0; Task { await load() } }),
                     items: sources.map { ($0, name(of: $0)) })
            }
            if let apps = loaded?.apps, apps.count > 1 {
                menu("App", selection: $target, items: apps.map { ($0.name, $0.name) })
            }
            if let app = loaded?.apps.first(where: { $0.name == target }) {
                GlassDetailRow(title: "Identificativo", value: app.bundleIdentifier ?? "non definito", symbol: "app.badge")
                GlassDetailRow(title: "File Swift", value: "\(app.swiftFileCount)", symbol: "swift")
                if app.nativeFileCount > 0 { GlassDetailRow(title: "File C, C++ e Objective-C", value: "\(app.nativeFileCount)", symbol: "chevron.left.forwardslash.chevron.right") }
            }
            Picker("Configurazione", selection: $configuration) {
                Text("Debug").tag("Debug")
                Text("Release").tag("Release")
            }
            .pickerStyle(.segmented)
            .disabled(model.isRunning)
            Text(configuration == "Debug" ? "Più veloce: ricompila solo i file cambiati." : "Codice ottimizzato: richiede più tempo e memoria.")
                .font(.footnote).foregroundStyle(.secondary)

            if model.isRunning {
                Button(role: .cancel) { model.cancel() } label: {
                    Label(model.isCancelling ? "Finisco il modulo in corso…" : "Annulla", systemImage: "stop.fill")
                }
                .buttonStyle(LiquidGlassButtonStyle())
                .disabled(model.isCancelling)
            } else {
                Button {
                    // Si chiede una volta per ogni parte che manca, non a ogni compilazione.
                    if optionalGaps.isSubset(of: accepted) { start() } else { confirmsIncomplete = true }
                } label: {
                    Label("Compila", systemImage: "hammer.fill")
                }
                .buttonStyle(LiquidGlassButtonStyle(prominent: true))
                .disabled(obstacle != nil || target.isEmpty || isLoading)
                .confirmationDialog("Compilare un'app incompleta?", isPresented: $confirmsIncomplete, titleVisibility: .visible) {
                    Button("Compila comunque") {
                        accepted.formUnion(optionalGaps)
                        start()
                    }
                    Button("Annulla", role: .cancel) {}
                } message: { Text("Mancheranno: \(gaps.filter { !$0.isBlocking }.map(\.message).joined(separator: "; ")). Il resto dell'app funziona.") }
                if !isLoading, loadError == nil, let obstacle { Text(obstacle).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .glassSection()
    }

    private func start() { engine.start(project, source: source ?? loaded?.source, target: target, configuration: configuration) }

    /// Perché adesso non si può compilare.
    private var obstacle: String? {
        if !engine.sdk.isInstalled { return "Per compilare serve l'SDK di iOS: installalo qui sopra." }
        if engine.isBuilding { return "È in corso la compilazione di un altro progetto." }
        return gaps.first(where: \.isBlocking).map { "Per compilare manca ancora qualcosa. \($0.message)." }
    }

    private var optionalGaps: Set<String> { Set(gaps.filter { !$0.isBlocking }.map(\.id)) }
    /// Le parti di cui è già stato accettato di fare a meno in questo progetto.
    private var accepted: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "ondevice.accepted.\(project.id.uuidString)") ?? []) }
        nonmutating set { UserDefaults.standard.set(newValue.sorted(), forKey: "ondevice.accepted.\(project.id.uuidString)") }
    }

    private func menu<Value: Hashable>(_ title: String, selection: Binding<Value>, items: [(Value, String)]) -> some View {
        HStack {
            GlassFieldLabel(title)
            Spacer()
            Picker(title, selection: selection) { ForEach(items, id: \.0) { Text($0.1).tag($0.0) } }
                .tint(Color.glassInk)
        }
    }

    private func name(of source: AppProject.Source) -> String {
        switch source {
        case .xcodeGen(let path), .xcodeProject(let path): path
        case .files: "File sorgenti"
        }
    }

    private func progress(_ model: LocalBuildModel) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                switch model.state {
                case .running: ProgressView().tint(Color.glassInk)
                case .succeeded: StatusIcon(status: .completed, conclusion: .success)
                case .cancelled: StatusIcon(status: .completed, conclusion: .cancelled)
                default: StatusIcon(status: .completed, conclusion: .failure)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title(model)).font(.system(.headline, design: .rounded, weight: .semibold))
                    if let start = model.startedAt {
                        TimelineView(.periodic(from: start, by: 1)) { context in
                            Text(Format.duration((model.finishedAt ?? context.date).timeIntervalSince(start)))
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
            if model.isRunning, let index = BuildStage.allCases.firstIndex(of: model.stage) {
                ProgressView(value: Double(index), total: Double(BuildStage.allCases.count)).tint(Color.glassInk)
                Text("Tieni aperta l'app fino alla fine.").font(.footnote).foregroundStyle(.secondary)
            }
            if case .failed(let message) = model.state { GlassErrorText(message: message) }
        }
        .glassSection()
    }

    private func title(_ model: LocalBuildModel) -> String {
        switch model.state {
        case .idle: ""
        case .running: model.stage.title
        case .succeeded: "Compilazione riuscita"
        case .failed: "Compilazione non riuscita"
        case .cancelled: "Compilazione annullata"
        }
    }

    private func result(_ output: BuildOutput) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassSectionHeading(title: output.displayName, subtitle: "Versione \(output.version)", symbol: "app.badge.checkmark")
            GlassDetailRow(title: "File", value: "\(output.ipa.lastPathComponent) · \(Format.bytes(AppPaths.fileSize(output.ipa)))", symbol: "doc.zipper")
            Button { installer.install(output.ipa) } label: { Label("Installa in LiveContainer", systemImage: "square.stack.3d.down.right") }
                .buttonStyle(LiquidGlassButtonStyle(prominent: true))
            ShareLink(item: output.ipa) { Label("Condividi l'IPA", systemImage: "square.and.arrow.up") }
                .buttonStyle(LiquidGlassButtonStyle())
            if !engine.host.isLiveContainer {
                Button { installer.launch(output.bundleIdentifier) } label: { Label("Avvia in LiveContainer", systemImage: "play.fill") }
                    .buttonStyle(LiquidGlassButtonStyle())
            }
            if let message = installer.message {
                if installer.isError { GlassErrorText(message: message) } else { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            Text("L'IPA non è firmato: LiveContainer, SideStore e simili lo firmano all'installazione. Lo trovi anche nell'app File, nella cartella IPA.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .glassSection()
    }

    private func problems(_ list: [OnDeviceKit.Diagnostic]) -> some View {
        let errors = list.filter { $0.severity == .error }
        let shown = Array((errors.isEmpty ? list : errors).prefix(50))
        return VStack(alignment: .leading, spacing: 12) {
            GlassListHeader(title: errors.isEmpty ? "Avvisi" : "Errori", count: errors.isEmpty ? list.count : errors.count, symbol: "exclamationmark.triangle.fill")
            ForEach(Array(shown.enumerated()), id: \.offset) { _, problem in
                if let url = file(problem.file) {
                    NavigationLink { FileViewer(url: url) } label: { row(problem) }.buttonStyle(.plain)
                } else {
                    row(problem)
                }
            }
        }
    }

    private func row(_ problem: OnDeviceKit.Diagnostic) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(problem.message, systemImage: problem.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(problem.severity == .error ? Color.red : Color.orange)
                .multilineTextAlignment(.leading)
            if let file = problem.file {
                Text("\(file):\(problem.line)").font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
            }
            ForEach(problem.notes, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassInset()
    }

    private func file(_ path: String?) -> URL? {
        guard let path, !path.hasPrefix("/"), !path.contains("..") else { return nil }
        let url = project.repoURL.appendingPathComponent(path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    @ViewBuilder private func log(_ model: LocalBuildModel) -> some View {
        Button { showLog.toggle() } label: {
            Label(showLog ? "Nascondi il log" : "Mostra il log", systemImage: "text.alignleft")
        }
        .buttonStyle(LiquidGlassButtonStyle())
        if showLog {
            let items = LogPanel.items(model.log, expandedGroups: [])
            LazyVStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    LogPanelRow(item: item, isFirst: index == 0, isLast: index == items.count - 1) { _ in }
                }
            }
        }
    }

    private func load() async {
        isLoading = true
        loadError = nil
        let project = project, wanted = source, configuration = configuration
        let result = await Task.detached(priority: .userInitiated) { () -> ([AppProject.Source], Result<AppProject, Error>) in
            let loader = OnDeviceEngine.loader(for: project)
            return (loader.candidates(), Result { try loader.load(wanted, configuration: configuration) })
        }.value
        guard !Task.isCancelled else { return }
        sources = result.0
        switch result.1 {
        case .success(let value):
            loaded = value
            revision += 1
            if !value.apps.contains(where: { $0.name == target }) { target = value.apps.first?.name ?? "" }
            if value.apps.isEmpty { loadError = "Il progetto non contiene un'app per iOS." }
        case .failure(let error):
            loaded = nil
            target = ""
            loadError = OnDeviceError.describe(error)
        }
        isLoading = false
    }
}

// MARK: - SDK

struct SDKSettingsView: View {
    @State private var engine = OnDeviceEngine.shared
    @State private var signIn: SignIn?
    @State private var showImporter = false
    @State private var confirmDelete = false
    @Environment(\.openURL) private var openURL

    private struct SignIn: Identifiable { let url: URL; var id: URL { url } }

    var body: some View {
        let sdk = engine.sdk
        GlassScreen {
            VStack(alignment: .leading, spacing: 14) {
                GlassSectionHeading(title: "SDK di iOS", subtitle: "Le interfacce di sistema con cui si compilano le app. ActionsRunner non può includerle: arrivano da Apple.",
                                    symbol: "square.stack.3d.up")
                if let version = sdk.installedVersion {
                    GlassDetailRow(title: "Installato", value: "iOS \(version) · \(Format.bytes(Int64(sdk.installedBytes)))", symbol: "checkmark.seal")
                } else {
                    GlassDetailRow(title: "Stato", value: "Non installato", symbol: "circle.dashed")
                }
                GlassDetailRow(title: "Compilatore", value: engine.isAvailable ? ToolchainInfo.displayVersion : "non incluso in questa copia", symbol: "swift")

                switch sdk.activity {
                case .none: EmptyView()
                case .preparing:
                    HStack(spacing: 10) {
                        ProgressView().tint(Color.glassInk)
                        Text("Preparo i moduli di sistema: succede una volta sola e può richiedere qualche minuto. Le compilazioni avviate adesso partono appena finito.")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                case .downloading, .importing:
                    ProgressView(value: Double(sdk.completed), total: Double(max(sdk.total, 1))).tint(Color.glassInk)
                    Text("\(sdk.activity == .importing ? "Importazione" : "Download"): \(Format.bytes(Int64(sdk.completed))) di \(Format.bytes(Int64(sdk.total)))")
                        .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                    if sdk.activity == .downloading {
                        Button { sdk.pause() } label: { Label("Metti in pausa", systemImage: "pause.fill") }.buttonStyle(LiquidGlassButtonStyle())
                    }
                }
                if let problem = sdk.problem {
                    GlassErrorText(message: "\(problem.title). \(problem.message)")
                    if case .openAgreement(let url) = problem.action {
                        Button { openURL(url) } label: { Label("Apri il contratto", systemImage: "safari") }.buttonStyle(LiquidGlassButtonStyle())
                    }
                }
            }
            .glassSection()

            if sdk.activity == .none, engine.isAvailable {
                VStack(alignment: .leading, spacing: 14) {
                    GlassSectionHeading(title: "Scarica da Apple", subtitle: "Accedi con il tuo Apple ID nella pagina di Apple: circa 385 MB da scaricare, 163 MB installati. Se si interrompe, riprende da dove era.",
                                        symbol: "arrow.down.circle")
                    Button {
                        Task { if let url = await sdk.signInURL() { signIn = SignIn(url: url) } }
                    } label: { Label(sdk.isInstalled ? "Scarica di nuovo" : "Accedi e scarica", systemImage: "apple.logo") }
                        .buttonStyle(LiquidGlassButtonStyle(prominent: !sdk.isInstalled))
                        .disabled(sdk.installedVersion == sdk.pin.sdkVersion)
                    Text("L'app non vede Apple ID e password: riceve da Apple solo un permesso temporaneo per il download, che resta in memoria.")
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .glassSection()

                VStack(alignment: .leading, spacing: 14) {
                    GlassSectionHeading(title: "Importa dal Mac", subtitle: "Se hai un Mac con Xcode \(sdk.supportedVersions), crea lo zip con OnDevice/make-sdk-zip.py e scegli il file.",
                                        symbol: "doc.zipper")
                    Button { showImporter = true } label: { Label("Scegli lo zip", systemImage: "folder") }.buttonStyle(LiquidGlassButtonStyle())
                }
                .glassSection()
            }

            if sdk.isInstalled, sdk.activity == .none {
                Button(role: .destructive) { confirmDelete = true } label: { Label("Rimuovi l'SDK", systemImage: "trash") }.buttonStyle(LiquidGlassButtonStyle())
            }
        }
        .navigationTitle("Motore sul dispositivo")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { sdk.refresh() }
        .sheet(item: $signIn) { item in
            AppleSignInView(url: item.url) { cookie in
                signIn = nil
                sdk.download(cookie: cookie)
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.zip]) { if case .success(let url) = $0 { sdk.importZip(url) } }
        .confirmationDialog("Rimuovere l'SDK di iOS?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Rimuovi", role: .destructive) { sdk.delete() }
            Button("Annulla", role: .cancel) {}
        } message: { Text("Per compilare di nuovo sul dispositivo andrà riscaricato.") }
    }
}

struct LicensesView: View {
    @State private var text = ""

    var body: some View {
        GlassScreen {
            Text(text).font(.system(.caption2, design: .monospaced)).textSelection(.enabled).glassSection()
        }
        .navigationTitle("Licenze")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            text = ["NOTICE", "LICENSE"].compactMap { Bundle.main.url(forResource: $0, withExtension: nil) }
                .compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n\n")
        }
    }
}
