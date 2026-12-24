import OnDeviceKit
import SwiftUI
import UniformTypeIdentifiers

extension Project {
    /// Framework già compilati, fuori da `repo/` per non finire nei caricamenti su GitHub.
    var binaries: BinaryStore { BinaryStore(folder: folder.appendingPathComponent("frameworks", isDirectory: true)) }
}

/// I framework già compilati di cui il progetto ha bisogno: quelli mancanti si creano su GitHub o si importano.
struct FrameworksCard: View {
    let project: Project
    let loaded: AppProject
    let target: String
    @Binding var isMissing: Bool
    @Environment(RunCenter.self) private var runs
    @State private var missing: [MissingBinary] = []
    @State private var installed: [(name: String, date: Date)] = []
    @State private var error: String?
    @State private var isImporting = false
    @State private var showImporter = false

    private var run: CloudRunModel? { runs.cloudRuns.first { $0.projectId == project.id && $0.workflowPath == BinaryRecipe.workflowPath } }
    /// La run da cui importare: finita e non ancora usata.
    private var ready: Int? {
        guard let run, run.phase == .finished, run.conclusion == .success, let id = run.runId, id != project.binaries.importedRun,
              run.artifacts.contains(where: { $0.name == BinaryRecipe.artifact }) else { return nil }
        return id
    }

    var body: some View {
        // Un contenitore sempre presente, così `task` parte anche quando non c'è nulla da mostrare.
        VStack(spacing: 0) {
            if !missing.isEmpty || !installed.isEmpty { card }
        }
        .task(id: "\(loaded.source)\(target)") { await refresh() }
        .task(id: ready) { if let ready { await importRun(ready) } }
        .onAppear { if let run, run.artifacts.isEmpty { runs.refreshCloud(run) } }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.zip, .folder]) { if case .success(let url) = $0 { Task { await importFile(url) } } }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassSectionHeading(title: "Framework già compilati", subtitle: missing.isEmpty ? "Tenuti da ActionsRunner per questo progetto." : "Il progetto li usa ma non li contiene.",
                                symbol: "shippingbox")
            ForEach(installed, id: \.name) { item in
                HStack {
                    GlassDetailRow(title: item.name, value: "Importato \(item.date.formatted(date: .abbreviated, time: .shortened))", symbol: "checkmark.seal")
                    Button(role: .destructive) { remove(item.name) } label: { Image(systemName: "trash") }.accessibilityLabel("Rimuovi \(item.name)")
                }
            }
            if !installed.isEmpty { note("Se cambi il loro codice, rimuovili e creali di nuovo.") }
            ForEach(missing) { GlassDetailRow(title: $0.name, value: $0.recipe.map { "Lo crea \($0.script)" } ?? "Manca", symbol: "exclamationmark.triangle") }
            if !missing.isEmpty { actions }
            if let error { GlassErrorText(message: error) }
        }
        .glassSection()
    }

    @ViewBuilder private var actions: some View {
        if let recipe = missing.lazy.compactMap(\.recipe).first {
            note("\(recipe.usesRust ? "Nascono da codice Rust, il cui compilatore non funziona su iPhone" : "Li produce uno script, che su iPhone non si può eseguire"): "
                 + "si creano una volta su un Mac di GitHub e poi l'app si compila sempre sul dispositivo.")
            if let run, !run.isOver {
                NavigationLink { CloudRunView(model: run) } label: { Label(run.phase.label, systemImage: "hourglass") }.buttonStyle(LiquidGlassButtonStyle())
                note("Al termine li importo da solo.")
            } else {
                if let run, ready == nil, run.isOver, run.runId != project.binaries.importedRun {
                    GlassErrorText(message: "La creazione su GitHub non è riuscita.")
                    NavigationLink { CloudRunView(model: run) } label: { Label("Vedi cosa è successo", systemImage: "text.alignleft") }.buttonStyle(LiquidGlassButtonStyle())
                }
                NavigationLink {
                    FrameworkBuildView(project: project, recipe: recipe, names: missing.filter { $0.recipe == recipe }.map(\.name))
                } label: { Label("Crea con GitHub", systemImage: "cloud") }
                    .buttonStyle(LiquidGlassButtonStyle(prominent: true))
                    .disabled(isImporting)
            }
        }
        Button { showImporter = true } label: { Label(isImporting ? "Importazione…" : "Importa da uno zip", systemImage: "folder") }
            .buttonStyle(LiquidGlassButtonStyle())
            .disabled(isImporting)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func refresh() async {
        let loaded = loaded, target = target, store = project.binaries
        // Cercare lo script legge i file del progetto.
        let found = await Task.detached(priority: .userInitiated) { loaded.missingBinaries(for: target, store: store) }.value
        guard !Task.isCancelled else { return }
        missing = found
        installed = store.installed
        isMissing = !found.isEmpty
    }

    private func remove(_ name: String) {
        do { try project.binaries.remove(name) } catch { self.error = OnDeviceError.describe(error) }
        Task { await refresh() }
    }

    private func importRun(_ id: Int) async {
        guard let run, let engine = runs.engine(for: run), let artifact = run.artifacts.first(where: { $0.name == BinaryRecipe.artifact }) else { return }
        isImporting = true
        defer { isImporting = false }
        do {
            let zip = try await engine.download(artifact)
            let store = project.binaries
            try await Task.detached(priority: .userInitiated) { try Self.install(nil, from: zip, into: store) }.value
            store.importedRun = id
            error = nil
        } catch { self.error = OnDeviceError.describe(error) }
        await refresh()
    }

    private func importFile(_ url: URL) async {
        let names = missing.map(\.name), store = project.binaries
        isImporting = true
        defer { isImporting = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                try Self.install(names, from: url, into: store)
            }.value
            error = nil
        } catch { self.error = OnDeviceError.describe(error) }
        await refresh()
    }

    /// - names: nil per prendere tutto ciò che contiene lo zip creato dal nostro workflow.
    nonisolated private static func install(_ names: [String]?, from url: URL, into store: BinaryStore) throws {
        guard url.pathExtension.lowercased() == "zip" else { return try store.install(names ?? [], from: url) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("frameworks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try ZipUtil.unzip(url, to: folder)
        let found = try names ?? FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }
        guard !found.isEmpty else { throw OnDeviceError("Lo zip è vuoto.") }
        try store.install(found, from: folder)
    }
}

private extension CloudRunModel {
    var isOver: Bool { if case .failed = phase { return true }; return phase == .finished }
}

/// Conferma e avvio del workflow che crea i framework.
private struct FrameworkBuildView: View {
    let project: Project
    let recipe: BinaryRecipe
    let names: [String]
    @Environment(RunCenter.self) private var runs
    @Environment(\.dismiss) private var dismiss
    @State private var api = GitHubAPI.stored
    @State private var repo = ""
    @State private var error: String?
    @State private var isStarting = false

    var body: some View {
        GlassScreen {
            VStack(alignment: .leading, spacing: 14) {
                GlassSectionHeading(title: "Crea con GitHub", subtitle: names.joined(separator: ", "), symbol: "cloud")
                Text("ActionsRunner carica una copia del progetto nel branch \(BinaryRecipe.branch), con un workflow che esegue solo \(recipe.script) su un Mac di GitHub. "
                     + "Gli altri branch non cambiano. La prima volta possono servire parecchi minuti: puoi chiudere questa schermata.")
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
        .navigationTitle("Framework")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            api = GitHubAPI.stored
            if repo.isEmpty { repo = project.githubRepo ?? "" }
        }
    }

    private func start(_ api: GitHubAPI) {
        isStarting = true
        let project = project, recipe = recipe, names = names, repo = repo
        Task {
            do {
                let copy = try await Task.detached(priority: .userInitiated) { try Self.stage(project, recipe: recipe, names: names) }.value
                _ = runs.startCloud(CloudRunRequest(projectId: project.id, projectURL: copy, repo: repo, branch: BinaryRecipe.branch, workflowPath: BinaryRecipe.workflowPath,
                                                    workflowFile: (BinaryRecipe.workflowPath as NSString).lastPathComponent, title: "Framework di \(project.name)", trigger: .push,
                                                    inputs: [:], commitMessage: "ActionsRunner: crea \(names.joined(separator: ", "))", syncSecrets: false, secrets: [:], variables: [:]), api: api)
                dismiss()
            } catch { self.error = OnDeviceError.describe(error) }
            isStarting = false
        }
    }

    /// Una copia del progetto in cui l'unico workflow è quello che crea i framework, così il push non avvia gli altri.
    nonisolated private static func stage(_ project: Project, recipe: BinaryRecipe, names: [String]) throws -> URL {
        let fm = FileManager.default
        let runner = WorkflowParser.loadWorkflows(in: project.repoURL).workflows.flatMap(\.jobs).compactMap { $0.runsOn?.scalarString }
            .first { label in ["macos", "xcode"].contains { label.lowercased().contains($0) } }
        // Resta fino alla prossima creazione: il caricamento la legge dopo il ritorno da qui.
        let copy = AppPaths.caches.appendingPathComponent("framework-\(project.id.uuidString)", isDirectory: true)
        try? fm.removeItem(at: copy)
        try fm.copyItem(at: project.repoURL, to: copy)
        let workflow = copy.appendingPathComponent(BinaryRecipe.workflowPath)
        try? fm.removeItem(at: workflow.deletingLastPathComponent())
        try fm.createDirectory(at: workflow.deletingLastPathComponent(), withIntermediateDirectories: true)
        try recipe.workflow(for: names, runner: runner).write(to: workflow, atomically: true, encoding: .utf8)
        return copy
    }
}
