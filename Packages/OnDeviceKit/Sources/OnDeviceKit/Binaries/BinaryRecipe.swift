import Foundation

/// Lo script del progetto che crea un framework binario, e il workflow che lo esegue su un Mac di GitHub.
///
/// Spesso il framework nasce da codice Rust, C o Go: i loro compilatori non girano su iPhone. Lo si crea una volta su GitHub e poi
/// si riusa per tutte le compilazioni sul dispositivo.
public struct BinaryRecipe: Equatable, Sendable {
    /// Percorso dello script rispetto alla radice del progetto.
    public let script: String
    public let usesRust: Bool
    /// Variabili con cui lo script produce solo ciò che serve all'iPhone.
    let environment: [String: String]

    public static let branch = "actionsrunner-frameworks"
    public static let artifact = "actionsrunner-frameworks"
    public static let workflowPath = ".github/workflows/actionsrunner-frameworks.yml"

    static func find(for name: String, in root: URL) -> BinaryRecipe? {
        guard isPlain(name) else { return nil }
        var best: (score: Int, recipe: BinaryRecipe)?
        for (relative, url) in FileTree.items(in: root, root: root, where: { !ProjectLoader.isSkipped($0) }) where ["sh", "bash", "zsh", "command"].contains(url.pathExtension) {
            guard let data = try? Data(contentsOf: url), data.count < 1 << 20, isPlain(relative) else { continue }
            let text = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { !$0.drop { $0 == " " || $0 == "\t" }.hasPrefix("#") }.joined(separator: "\n")
            guard text.contains(name) || text.contains((name as NSString).deletingPathExtension) else { continue }
            // Lo script che crea il framework, non quelli che lo usano o lo richiamano.
            guard text.contains("-create-xcframework") || text.contains("lipo ") || text.contains("libtool ") else { continue }
            let score = (text.contains("-create-xcframework") ? 10 : 0) + (text.contains(name) ? 5 : 0) - relative.split(separator: "/").count
            guard score > best?.score ?? .min else { continue }
            let onlyDevice = text.contains("${SIMULATOR:-1}")
            best = (score, BinaryRecipe(script: relative, usesRust: text.contains("cargo "), environment: onlyDevice ? ["SIMULATOR": "0"] : [:]))
        }
        return best?.recipe
    }

    /// Nome e percorso finiscono in un workflow: solo caratteri innocui.
    private static func isPlain(_ text: String) -> Bool { text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._-+ ".contains($0)) } }

    /// - runner: l'etichetta del runner macOS usata dai workflow del progetto.
    public func workflow(for names: [String], runner: String?) -> String {
        // Solo etichette semplici: il testo finisce in un file YAML.
        let label = runner.flatMap { $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) } && !$0.isEmpty ? $0 : nil } ?? "macos-latest"
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let variables = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value) " }.joined()
        let rust = !usesRust ? "" : """
              - name: Prepara Rust
                run: |
                  command -v rustup > /dev/null || { curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y; echo "$HOME/.cargo/bin" >> "$GITHUB_PATH"; export PATH="$HOME/.cargo/bin:$PATH"; }
                  rustup show active-toolchain > /dev/null 2>&1 || rustup default stable
                  rustup target add aarch64-apple-ios aarch64-apple-ios-sim

        """
        return """
        # Creato da ActionsRunner: produce i framework che il motore sul dispositivo non può compilare.
        name: Framework per ActionsRunner
        on:
          push:
            branches: [\(Self.branch)]
        permissions:
          contents: read
        jobs:
          frameworks:
            name: Crea i framework
            runs-on: \(label)
            timeout-minutes: 120
            steps:
              - uses: actions/checkout@v6
        \(rust)      - name: Esegui lo script del progetto
                run: \(variables)bash \(quoted("./" + script))
              - name: Raccogli i framework
                run: |
                  mkdir -p "$RUNNER_TEMP/frameworks"
                  for name in \(names.map(quoted).joined(separator: " ")); do
                    found=$(find . -name "$name" -not -path './.git/*' -prune | head -1)
                    [ -n "$found" ] || { echo "::error::Lo script non ha creato $name"; exit 1; }
                    ditto "$found" "$RUNNER_TEMP/frameworks/$name"
                  done
              - uses: actions/upload-artifact@v6
                with:
                  name: \(Self.artifact)
                  path: ${{ runner.temp }}/frameworks
                  if-no-files-found: error
                  retention-days: 7

        """
    }
}

/// I framework creati o importati per un progetto, tenuti fuori dai suoi file.
public struct BinaryStore: Sendable {
    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    public func url(_ name: String) -> URL? {
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public var installed: [(name: String, date: Date)] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted().map { name in
            let attributes = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
            return (name, attributes?[.modificationDate] as? Date ?? .distantPast)
        }
    }

    public func remove(_ name: String) throws { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }

    /// L'esecuzione su GitHub da cui è arrivata l'ultima importazione, per non ripeterla.
    public var importedRun: Int? {
        get { (try? String(contentsOf: folder.appendingPathComponent(".run"), encoding: .utf8)).flatMap { Int($0) } }
        nonmutating set { try? newValue.map(String.init)?.write(to: folder.appendingPathComponent(".run"), atomically: true, encoding: .utf8) }
    }

    /// Prende da `directory` i framework in `names`, a qualunque profondità, dopo averli controllati.
    public func install(_ names: [String], from directory: URL) throws {
        let fm = FileManager.default
        for name in names {
            let candidates = [directory].filter { $0.lastPathComponent == name } + Self.find(name, in: directory)
            guard let source = candidates.first else { throw OnDeviceError("Nel file scelto non c'è \(name).") }
            _ = try ResolvedBinary(source, platform: .device)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let staged = folder.appendingPathComponent(".nuovo-\(name)"), target = folder.appendingPathComponent(name)
            try? fm.removeItem(at: staged)
            try fm.copyItem(at: source, to: staged)
            try? fm.removeItem(at: target)
            try fm.moveItem(at: staged, to: target)
            // La copia conserva la data originale: qui interessa quando è stato importato.
            try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
        }
    }

    private static func find(_ name: String, in directory: URL) -> [URL] {
        FileTree.items(in: directory, root: directory).map(\.1).filter { $0.lastPathComponent == name }.sorted { $0.pathComponents.count < $1.pathComponents.count }
    }
}
