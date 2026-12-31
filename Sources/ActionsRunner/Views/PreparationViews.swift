import OnDeviceKit
import SwiftUI
import UniformTypeIdentifiers

extension Project {
    /// Framework importati a mano, fuori da `repo/` per non finire nei caricamenti su GitHub.
    var binaries: BinaryStore { BinaryStore(folder: folder.appendingPathComponent("frameworks", isDirectory: true)) }
    /// Ciò che è stato preparato su GitHub per le compilazioni sul dispositivo.
    var prepared: PreparedStore { PreparedStore(folder: folder.appendingPathComponent("prepared", isDirectory: true)) }

    /// Il log dell'ultima compilazione sul dispositivo. Il nome è quello con cui si condivide.
    var buildLog: URL {
        let plain = String(name.map { $0 == "/" || $0 == ":" || $0 == "\\" || $0.isNewline ? "-" : $0 }.prefix(60))
        return folder.appendingPathComponent(Self.logFolder, isDirectory: true).appendingPathComponent("Log di \(plain).txt")
    }
    static let logFolder = "log"

    /// L'ultima esecuzione su GitHub già importata, per non ripeterla.
    var importedRun: Int? {
        get { [importedRunURL, binaries.folder.appendingPathComponent(".run")].compactMap { (try? String(contentsOf: $0, encoding: .utf8)).flatMap { Int($0) } }.max() }
        nonmutating set { try? newValue.map(String.init)?.write(to: importedRunURL, atomically: true, encoding: .utf8) }
    }
    private var importedRunURL: URL { folder.appendingPathComponent("prepared.run") }
}

/// Ciò che il dispositivo non può creare da solo: si prepara una volta su GitHub, poi l'app si compila sempre qui ed è completa.
struct PreparationCard: View {
    let project: Project
    let loaded: AppProject
    let target: String
    /// Cambia quando il progetto viene riletto.
    let revision: Int
    /// Ciò che manca all'app: chi compila lo chiede o lo spiega.
    @Binding var gaps: [ProjectGap]
    /// Da chiamare quando i file preparati cambiano: il progetto va riletto.
    let onChange: () -> Void
    @Environment(RunCenter.self) private var runs
    /// I framework che il progetto usa ma non contiene, importati o no.
    @State private var external: [String] = []
    @State private var installed: [(name: String, date: Date)] = []
    @State private var prepared: Date?
    @State private var hasApp = false
    @State private var error: String?
    @State private var isImporting = false
    @State private var imported: String?
    @State private var showImporter = false

    private var run: CloudRunModel? { runs.cloudRuns.first { $0.projectId == project.id && $0.workflowPath == BinaryRecipe.workflowPath } }
    /// La run da cui importare: finita e non ancora usata.
    private var ready: Int? {
        guard let run, run.phase == .finished, run.conclusion == .success, let id = run.runId, id != project.importedRun,
              run.artifacts.contains(where: { $0.name == BinaryRecipe.artifact }) else { return nil }
        return id
    }

    var body: some View {
        // Un contenitore sempre presente, così `task` parte anche quando non c'è nulla da mostrare.
        VStack(spacing: 0) {
            if !gaps.isEmpty || !installed.isEmpty || prepared != nil { card }
        }
        .task(id: "\(revision)\(target)") { await refresh() }
        .task(id: ready) { if let ready { await importRun(ready) } }
        .onAppear { if let run, run.artifacts.isEmpty { runs.refreshCloud(run) } }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.zip, .folder, .package]) { importPicked($0) }
    }

    /// Manca solo ciò che si può creare anche qui.
    private var canRetry: Bool { !gaps.isEmpty && gaps.allSatisfy { $0.kind == .retry } }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassSectionHeading(title: gaps.isEmpty ? "App completa" : canRetry ? "Da riprovare" : "App incompleta",
                                subtitle: gaps.isEmpty ? "Le parti che l'iPhone non può creare sono pronte." : canRetry ? "L'ultima volta qui non è riuscito: tocca Compila per riprovare. In alternativa si può preparare con GitHub."
                                    : "Queste parti qui non si possono creare: serve un Mac.",
                                symbol: gaps.isEmpty ? "checkmark.seal" : "shippingbox")
            ForEach(gaps) { gap in
                GlassDetailRow(title: gap.title, value: (gap.isOutdated ? "Cambiato dopo la preparazione: " : "") + gap.names.prefix(3).joined(separator: ", ") + (gap.names.count > 3 ? "…" : ""),
                               symbol: gap.isBlocking ? "xmark.octagon" : gap.kind == .retry ? "arrow.clockwise" : "exclamationmark.triangle")
            }
            if let prepared {
                item("Preparato su GitHub", prepared) { try project.prepared.remove() }
                if !hasApp { GlassErrorText(message: "Su GitHub Xcode non ha compilato l'app: ho importato solo i file preparati. Controlla l'esecuzione.") }
            }
            ForEach(installed, id: \.name) { framework in item(framework.name, framework.date) { try project.binaries.remove(framework.name) } }
            actions
            if let error { GlassErrorText(message: error) } else if let imported { note(imported) }
            // Ciò che manca dipende dalla copia dell'app: con due copie installate si vede subito quale è aperta.
            note("ActionsRunner \(AppInfo.version)")
        }
        .glassSection()
    }

    private func item(_ title: String, _ date: Date, remove: @escaping () throws -> Void) -> some View {
        HStack {
            GlassDetailRow(title: title, value: date.formatted(date: .abbreviated, time: .shortened), symbol: "checkmark.seal")
            Button(role: .destructive) {
                do { try remove() } catch { self.error = OnDeviceError.describe(error) }
                onChange()
            } label: { Image(systemName: "trash") }.accessibilityLabel("Rimuovi \(title)")
        }
    }

    @ViewBuilder private var actions: some View {
        if let run, !run.isOver {
            NavigationLink { CloudRunView(model: run) } label: { Label(run.phase.label, systemImage: "hourglass") }.buttonStyle(LiquidGlassButtonStyle())
            note("Al termine importo tutto da solo.")
        } else {
            if let run, ready == nil, run.runId == nil || run.runId != project.importedRun, !gaps.isEmpty {
                GlassErrorText(message: "La preparazione su GitHub non è riuscita.")
                NavigationLink { CloudRunView(model: run) } label: { Label("Vedi cosa è successo", systemImage: "text.alignleft") }.buttonStyle(LiquidGlassButtonStyle())
            }
            note(gaps.isEmpty ? "Se cambi ciò da cui dipendono gli script del progetto, prepara di nuovo."
                 : "Un Mac di GitHub esegue una volta i passaggi del progetto e mi passa il risultato. Poi l'app si compila sempre sull'iPhone, con dentro tutto.")
            NavigationLink { PreparationView(project: project, source: loaded.source, target: target) } label: {
                Label(gaps.isEmpty ? "Prepara di nuovo" : "Prepara con GitHub", systemImage: "cloud")
            }
            .buttonStyle(LiquidGlassButtonStyle(prominent: !gaps.isEmpty && !canRetry))
            .disabled(isImporting)
        }
        if !gaps.isEmpty || !external.isEmpty || isImporting {
            Button { showImporter = true } label: { Label(isImporting ? "Importazione…" : "Importa da uno zip", systemImage: "folder") }
                .buttonStyle(LiquidGlassButtonStyle())
                .disabled(isImporting)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func refresh() async {
        let loaded = loaded, target = target, binaries = project.binaries, store = project.prepared
        // Il confronto legge i file del progetto.
        let found = await Task.detached(priority: .userInitiated) {
            (loaded.gaps(for: target, binaries: binaries, prepared: store), loaded.externalBinaries(for: target))
        }.value
        guard !Task.isCancelled else { return }
        (gaps, external) = found
        installed = binaries.installed
        prepared = store.date
        hasApp = store.hasApp
    }

    private func importRun(_ id: Int) async {
        guard let run, let engine = runs.engine(for: run), let artifact = run.artifacts.first(where: { $0.name == BinaryRecipe.artifact }) else { return }
        await importing {
            let zip = try await engine.download(artifact)
            let loaded = loaded, target = target, project = project
            let message = try await Task.detached(priority: .userInitiated) { try Self.install(from: zip, for: loaded.externalBinaries(for: target), into: project) }.value
            project.importedRun = id
            // Può pesare più di 100 MB e non serve più.
            run.artifactFiles[artifact.id] = nil
            try? FileManager.default.removeItem(at: zip)
            return message
        }
    }

    private func importPicked(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url): Task { await importFile(url) }
        case .failure(let error): self.error = OnDeviceError.describe(error)
        }
    }

    private func importFile(_ url: URL) async {
        let loaded = loaded, target = target, project = project
        await importing {
            try await Task.detached(priority: .userInitiated) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return try Self.install(from: url, for: loaded.externalBinaries(for: target), into: project)
            }.value
        }
    }

    /// - work: restituisce che cosa è stato importato.
    private func importing(_ work: () async throws -> String) async {
        isImporting = true
        defer { isImporting = false }
        do {
            imported = try await work()
            error = nil
        } catch { self.error = OnDeviceError.describe(error) }
        onChange()
    }

    /// Una preparazione intera, oppure i framework che servono al progetto.
    /// - names: i framework che il progetto usa e non contiene, compresi quelli già importati.
    nonisolated private static func install(from url: URL, for names: [String], into project: Project) throws -> String {
        let fm = FileManager.default
        // Nella cartella delle cache, sullo stesso volume del progetto: poi basta spostare i file.
        let folder = AppPaths.caches.appendingPathComponent("prepared-\(UUID().uuidString)", isDirectory: true), scratch = folder.appendingPathExtension("zip")
        defer { for url in [folder, scratch] { try? fm.removeItem(at: url) } }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { throw OnDeviceError("Il file scelto non si può leggere. Se è su iCloud, scaricalo prima nell'app File.") }
        if !isDirectory.boolValue { try ZipUtil.unzip(url, to: folder) }
        let chosen = isDirectory.boolValue ? url : folder
        switch try ImportedContent.find(in: chosen, name: isDirectory.boolValue ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent, scratch: scratch, unzip: { try ZipUtil.unzip($0, to: $1) }) {
        case .preparation(let found):
            // Una cartella scelta dall'utente resta dov'è.
            var source = found
            if isDirectory.boolValue, found.standardizedFileURL.path.hasPrefix(url.standardizedFileURL.path) { try fm.copyItem(at: found, to: folder); source = folder }
            try project.prepared.install(from: source)
            return "Preparazione importata."
        case .binaries(let found):
            return "Importato: \(try project.binaries.install(found, for: names).joined(separator: ", "))."
        }
    }
}

private extension CloudRunModel {
    var isOver: Bool { if case .failed = phase { return true }; return phase == .finished }
}

/// Conferma e avvio del workflow di preparazione.
private struct PreparationView: View {
    let project: Project
    let source: AppProject.Source
    let target: String
    @Environment(RunCenter.self) private var runs
    @Environment(\.dismiss) private var dismiss
    @State private var api = GitHubAPI.stored
    @State private var repo = ""
    @State private var error: String?
    @State private var isStarting = false

    var body: some View {
        GlassScreen {
            VStack(alignment: .leading, spacing: 14) {
                GlassSectionHeading(title: "Prepara con GitHub", subtitle: target, symbol: "cloud")
                Text("ActionsRunner carica una copia del progetto nel branch \(BinaryRecipe.branch), e un Mac di GitHub esegue gli stessi passaggi del workflow del progetto fino alla compilazione, saltando quelli che pubblicano. "
                     + "Gli altri branch non cambiano. Possono servire parecchi minuti: puoi chiudere questa schermata. "
                     + "Se il repository è pubblico, per 7 giorni chiunque abbia un account GitHub può scaricare il risultato, compresi i file che gli script creano dai secrets.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let api {
                    GlassFieldLabel("Repository")
                    NavigationLink {
                        RepoPickerView(api: api, suggestedName: Project.sanitizedRepoName(project.name)) { repo = $0.fullName }
                    } label: {
                        HStack {
                            Text(repo.isEmpty ? "Scegli…" : repo).font(.system(.subheadline, design: .monospaced, weight: .medium))
                            Spacer()
                            GlassChevron()
                        }
                        .glassInset()
                    }
                    .buttonStyle(.plain)
                    Button { start(api) } label: { Label(isStarting ? "Preparazione…" : "Avvia", systemImage: "play.fill") }
                        .buttonStyle(LiquidGlassButtonStyle(prominent: true))
                        .disabled(repo.isEmpty || isStarting)
                } else {
                    NavigationLink { GitHubAccountView() } label: { Label("Configura il token", systemImage: "key.fill") }
                        .buttonStyle(LiquidGlassButtonStyle(prominent: true))
                }
                if let error { GlassErrorText(message: error) }
            }
            .glassSection()
        }
        .navigationTitle("Preparazione")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            api = GitHubAPI.stored
            if repo.isEmpty { repo = project.githubRepo ?? "" }
        }
    }

    private func start(_ api: GitHubAPI) {
        isStarting = true
        let project = project, source = source, target = target, repo = repo
        Task {
            do {
                let copy = try await Task.detached(priority: .userInitiated) { try Self.stage(project, source: source, target: target) }.value
                _ = runs.startCloud(CloudRunRequest(projectId: project.id, projectURL: copy, repo: repo, branch: BinaryRecipe.branch, workflowPath: BinaryRecipe.workflowPath,
                                                    workflowFile: (BinaryRecipe.workflowPath as NSString).lastPathComponent, title: "Preparazione di \(project.name)", trigger: .push,
                                                    inputs: [:], commitMessage: "ActionsRunner: prepara \(target)", syncSecrets: false, secrets: [:], variables: [:]), api: api)
                dismiss()
            } catch { self.error = OnDeviceError.describe(error) }
            isStarting = false
        }
    }

    /// Una copia del progetto in cui l'unico workflow è quello di preparazione, così il push non avvia gli altri.
    nonisolated private static func stage(_ project: Project, source: AppProject.Source, target: String) throws -> URL {
        let fm = FileManager.default
        let loaded = try OnDeviceEngine.loader(for: project, prepared: false).load(source, configuration: "Release")
        let files = try loaded.preparationFiles(for: target, binaries: project.binaries)
        // Resta fino alla prossima preparazione: il caricamento la legge dopo il ritorno da qui.
        let copy = AppPaths.caches.appendingPathComponent("framework-\(project.id.uuidString)", isDirectory: true)
        try? fm.removeItem(at: copy)
        try fm.copyItem(at: project.repoURL, to: copy)
        try? fm.removeItem(at: copy.appendingPathComponent(".github/workflows"))
        for file in files {
            let url = copy.appendingPathComponent(file.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.text.write(to: url, atomically: true, encoding: .utf8)
        }
        return copy
    }
}
