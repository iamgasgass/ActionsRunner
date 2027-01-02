import Foundation
import Testing
@testable import OnDeviceKit

/// Una sorgente di pacchetti con branch e framework già compilati.
private final class RemotePackages: PackageSource, @unchecked Sendable {
    private let lock = NSLock()
    var branches: [String: String] = [:]
    var archives: [String: [UInt8]] = [:]
    var artifacts: [String: Data] = [:]
    private var log: [String] = []
    var requests: [String] { lock.withLock { log } }

    func tags(of identity: PackageIdentity) async throws -> [PackageTag] { throw PackageSourceError.noReleases(identity) }
    func commit(of identity: PackageIdentity, branch: String) async throws -> String {
        lock.withLock { log.append("branch \(branch)") }
        guard let commit = branches[branch] else { throw PackageSourceError.noBranch(identity, branch) }
        return commit
    }
    func archive(of identity: PackageIdentity, tag: PackageTag, to file: URL) async throws {
        lock.withLock { log.append("archivio \(tag.name.prefix(4))") }
        guard let bytes = archives[tag.name] else { throw PackageSourceError.notFound(identity) }
        try Data(bytes).write(to: file)
    }
    func artifact(at url: URL, to file: URL) async throws {
        lock.withLock { log.append(url.absoluteString) }
        guard let data = artifacts[url.absoluteString] else { throw PackageSourceError.badResponse }
        try data.write(to: file)
    }
}

@Suite struct PackageCompatibilityTests {
    private static let commitA = String(repeating: "a", count: 40), commitB = String(repeating: "b", count: 40)

    private static func package(_ value: String) -> [UInt8] {
        FakePackageSource.archive(["Package.swift": """
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "Kit", products: [.library(name: "Kit", targets: ["Kit"])], targets: [.target(name: "Kit")])
        """, "Sources/Kit/K.swift": "public let valore = \"\(value)\""], root: "Kit-x")
    }

    private static func project(_ package: String, resolved: String? = nil) throws -> TempProject {
        let temp = try TempProject([
            "project.yml": """
            {"name": "A", "packages": {"Kit": \(package)},
             "targets": {"A": {"type": "application", "platform": "iOS", "sources": ["App"], "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.a", "GENERATE_INFOPLIST_FILE": true},
               "dependencies": [{"package": "Kit", "product": "Kit"}]}}}
            """, "App/A.swift": "import Kit\n@main struct A {}"])
        if let resolved { try temp.write("Package.resolved", resolved) }
        return temp
    }

    @Test func buildsAPackageFromABranchAndFollowsIt() async throws {
        let remote = RemotePackages()
        remote.archives = [Self.commitA: Self.package("a"), Self.commitB: Self.package("b")]
        remote.branches = ["sviluppo/nuovo": Self.commitA]
        var setup = try BuildTests.Setup(try Self.project(#"{"url": "https://github.com/x/kit", "branch": "sviluppo/nuovo"}"#))
        setup.source = remote
        _ = try await setup.build(target: "A")
        #expect(setup.fake.modules == ["Kit", "A"])
        _ = try await setup.build(target: "A")
        #expect(setup.fake.modules.count == 2 && remote.requests.filter { $0 == "archivio aaaa" }.count == 1)
        remote.branches["sviluppo/nuovo"] = Self.commitB
        _ = try await setup.build(target: "A")
        #expect(setup.fake.modules.dropFirst(2).first == "Kit" && remote.requests.last == "archivio bbbb")
        remote.branches = [:]
        await #expect(throws: OnDeviceError.self) { try await setup.build(target: "A") }
    }

    @Test func keepsTheCommitPinnedByXcodeAndReadsRevisions() async throws {
        let remote = RemotePackages()
        remote.archives = [Self.commitA: Self.package("a")]
        remote.branches = ["main": Self.commitB]
        let resolved = #"{"pins": [{"location": "https://github.com/x/kit", "state": {"branch": "main", "revision": "\#(Self.commitA)"}}], "version": 2}"#
        var pinned = try BuildTests.Setup(try Self.project(#"{"url": "https://github.com/x/kit", "branch": "main"}"#, resolved: resolved))
        pinned.source = remote
        _ = try await pinned.build(target: "A")
        var revision = try BuildTests.Setup(try Self.project(#"{"url": "https://github.com/x/kit", "revision": "\#(Self.commitA)"}"#))
        revision.source = remote
        _ = try await revision.build(target: "A")
        #expect(remote.requests == ["archivio aaaa", "archivio aaaa"])
        var short = try BuildTests.Setup(try Self.project(#"{"url": "https://github.com/x/kit", "revision": "aaaaaaa"}"#))
        short.source = remote
        await #expect(throws: OnDeviceError.self) { try await short.build(target: "A") }
    }

    @Test func aBranchWinsOverVersionsButNotOverAnotherBranch() {
        let main = VersionRequirement.reference("main"), versions = VersionRequirement.upToNextMajor(from: SemanticVersion(1, 0, 0))
        #expect(main.intersection(versions) == main && versions.intersection(main) == main && main.intersection(main) == main)
        #expect(main.intersection(.reference("altro")) == nil)
        for bad in ["", "../x", "a b", "-x", "/x", "x/", "a//b", "a\nb", "a?b", "a%2f", String(repeating: "a", count: 201)] { #expect(!VersionRequirement.isSafeReference(bad), "\(bad)") }
        #expect(PackageTag.isCommit(Self.commitA) && !PackageTag.isCommit("main") && !PackageTag.isCommit(String(repeating: "g", count: 40)))
        #expect(throws: PackageSourceError.self) {
            try PackageSourceStore(root: FileManager.default.temporaryDirectory).directory(for: PackageIdentity(owner: "x", repo: "y"), tag: PackageTag(name: "../..", version: SemanticVersion(0, 0, 0), commit: nil))
        }
    }

    /// Un framework dinamico per iPhone, il più piccolo riconosciuto.
    private static func framework(_ name: String, extra: [String: String] = [:]) throws -> Data {
        let temp = try TempProject()
        var binary = Data()
        for value: UInt32 in [0xFEED_FACF, 0x0100_000C, 0, 6, 0, 0, 0, 0] { withUnsafeBytes(of: value.littleEndian) { binary.append(contentsOf: $0) } }
        var entries: [ZipWriter.Entry] = [
            .file("\(name).xcframework/Info.plist", data: try BinaryTests.info([("ios-arm64", "\(name).framework", nil, nil)]), executable: false),
            .file("\(name).xcframework/ios-arm64/\(name).framework/\(name)", data: binary, executable: true),
            .file("\(name).xcframework/ios-arm64/\(name).framework/Headers/\(name).h", data: Data(), executable: false)]
        for (path, text) in extra { entries.append(.file(path, data: Data(text.utf8), executable: false)) }
        let file = temp.root.appendingPathComponent("f.zip")
        try ZipWriter.write(entries, to: file)
        return try Data(contentsOf: file)
    }

    private static func binaryPackage(_ target: String) throws -> TempProject {
        let temp = try project(#"{"path": "Kit"}"#)
        try temp.write("Kit/Package.swift", """
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "Kit", products: [.library(name: "Kit", targets: ["Kit"])], targets: [.target(name: "Kit", dependencies: ["Motore"]), \(target)])
        """)
        try temp.write("Kit/Sources/Kit/K.swift", "import Motore")
        return temp
    }

    @Test func downloadsChecksLinksAndEmbedsBinaryTargets() async throws {
        let zip = try Self.framework("Motore"), address = "https://esempio.it/Motore.zip"
        let remote = RemotePackages()
        remote.artifacts[address] = zip
        let checksum = MachOHash.sha256Hex(of: zip)
        var setup = try BuildTests.Setup(try Self.binaryPackage(#".binaryTarget(name: "Motore", url: "\#(address)", checksum: "\#(checksum)")"#))
        setup.source = remote
        let output = try await setup.build(target: "A")
        #expect(setup.fake.modules == ["Kit", "A"])
        let folder = setup.engine.root.appendingPathComponent("cache").path
        for module in ["Kit", "A"] {
            let call = try #require(setup.fake.calls.first { $0.value(after: "-module-name") == module })
            #expect(call.contains { $0.hasPrefix(folder) && $0.hasSuffix("Motore.xcframework/ios-arm64") }, "\(module)")
        }
        let link = try #require(setup.fake.calls.last { $0.contains("-platform_version") })
        #expect(link.contains { $0.hasSuffix("Motore.framework/Motore") })
        #expect(FileTree.allFiles(in: output.app).map(\.0).contains("Frameworks/Motore.framework/Motore"))
        _ = try await setup.build(target: "A")
        #expect(remote.requests == [address] && setup.fake.modules.count == 2)
    }

    @Test func refusesTamperedOrUnsafeArtifacts() async throws {
        let address = "https://esempio.it/Motore.zip"
        func attempt(_ data: Data, target: String) async throws {
            let remote = RemotePackages()
            remote.artifacts[address] = data
            var setup = try BuildTests.Setup(try Self.binaryPackage(target))
            setup.source = remote
            await #expect(throws: OnDeviceError.self) { try await setup.build(target: "A") }
            let left = FileTree.allFiles(in: setup.engine.root.appendingPathComponent("cache")).map(\.0).filter { $0.contains("Motore") || $0.hasSuffix(".zip") }
            #expect(left.isEmpty, "\(left)")
        }
        let zip = try Self.framework("Motore")
        try await attempt(zip, target: #".binaryTarget(name: "Motore", url: "\#(address)", checksum: "\#(String(repeating: "0", count: 64))")"#)
        try await attempt(zip, target: #".binaryTarget(name: "Motore", url: "http://esempio.it/Motore.zip", checksum: "\#(MachOHash.sha256Hex(of: zip))")"#)
        let junk = Data("non è uno zip".utf8)
        try await attempt(junk, target: #".binaryTarget(name: "Motore", url: "\#(address)", checksum: "\#(MachOHash.sha256Hex(of: junk))")"#)
        // `ZipWriter` rifiuta i nomi pericolosi: lo si altera dopo, a parità di lunghezza.
        var evil = try Self.framework("Motore", extra: ["aa/bb/fuori.txt": "x"])
        for _ in 0..<2 { if let range = evil.range(of: Data("aa/bb/fuori".utf8)) { evil.replaceSubrange(range, with: Data("../../fuori".utf8)) } }
        try await attempt(evil, target: #".binaryTarget(name: "Motore", url: "\#(address)", checksum: "\#(MachOHash.sha256Hex(of: evil))")"#)
    }

    @Test func readsBinaryTargetsInsideThePackage() async throws {
        let zipped = try Self.binaryPackage(#".binaryTarget(name: "Motore", path: "Binari/Motore.zip")"#)
        try zipped.write("Kit/Binari/Motore.zip", try Self.framework("Motore"))
        let setup = try BuildTests.Setup(zipped)
        let output = try await setup.build(target: "A")
        #expect(FileTree.allFiles(in: output.app).map(\.0).contains("Frameworks/Motore.framework/Motore"))
        await #expect(throws: OnDeviceError.self) { try await BuildTests.Setup(try Self.binaryPackage(#".binaryTarget(name: "Motore", path: "../../fuori.xcframework")"#)).build(target: "A") }
    }

    @Test func preparesSystemModulesOnce() throws {
        let setup = try BuildTests.Setup(try Self.project(#"{"path": "Kit"}"#))
        try setup.builder.prepareSystemModules()
        #expect(setup.fake.modules == ["Moduli"])
        try setup.builder.prepareSystemModules()
        #expect(setup.fake.modules.count == 1)
        let folders = BuildFolders(root: setup.engine.root.appendingPathComponent("cache"))
        #expect(BuildMarker.takeInterrupted(folders) == nil && !FileManager.default.fileExists(atPath: folders.work("system-modules").path))
        setup.fake.failModule = "Moduli"
        try FileManager.default.removeItem(at: folders.moduleCaches)
        #expect(throws: OnDeviceError.self) { try setup.builder.prepareSystemModules() }
        setup.fake.failModule = nil
        try setup.builder.prepareSystemModules()
        #expect(setup.fake.modules.count == 3)
    }

    @Test func packagesFromOtherHosts() throws {
        func id(_ url: String) -> String? { try? PackageURL.normalize(url).id }
        #expect(["https://github.com/O/r.git", "git@github.com:o/r.git", "ssh://git@github.com/o/R"].map(id) == ["o/r", "o/r", "o/r"])
        #expect(id("https://gitlab.com/gruppo/altro/r.git") == "gitlab.com/gruppo/altro/r" && id("git@bitbucket.org:o_1/r.git") == "bitbucket.org/o_1/r")
        for bad in ["https://github.com/a/b/c", "https://gitlab.com/../r/x", "https://gitlab.com/r", "https://bitbucket.org/a/b/c", "http://gitlab.com/a/b", "git@example.com:a/b", "https://x@github.com/a/b", "https://gitlab.com/a//b"] { #expect(id(bad) == nil, "\(bad)") }
        let store = PackageSourceStore(root: FileManager.default.temporaryDirectory), tag = PackageTag(name: "1.0.0", version: SemanticVersion(1, 0, 0), commit: nil)
        #expect(try store.directory(for: PackageURL.normalize("https://gitlab.com/a/b/c"), tag: tag).path.hasSuffix("/gitlab.com/a/b/c/1.0.0"))
        #expect(throws: PackageSourceError.self) { try store.directory(for: PackageIdentity(owner: "a/..", repo: "r", host: "gitlab.com"), tag: tag) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PROVA_RETE"] != nil)) func downloadsFromOtherHosts() async throws {
        let source = GitHubPackageSource(token: nil)
        for url in ["https://gitlab.com/gitlab-org/gitlab-test.git", "git@bitbucket.org:atlassian/aui.git"] {
            let identity = try PackageURL.normalize(url), tag = try #require(try await source.tags(of: identity).first), file = try makeScratchDirectory().appendingPathComponent("a.tar.gz")
            try await source.archive(of: identity, tag: tag, to: file)
            print("RETE", identity, tag.name, try Data(contentsOf: file).prefix(2) == Data([0x1f, 0x8b]))
        }
    }

    /// Scrive in `ONDEVICE_REAL_PREPARE` ciò che l'app aggiungerebbe al progetto per prepararlo su GitHub.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_REAL_PREPARE"] != nil)) func writesThePreparationOfARealProject() throws {
        let environment = ProcessInfo.processInfo.environment, out = URL(fileURLWithPath: environment["ONDEVICE_REAL_PREPARE"]!)
        let project = try ProjectLoader(root: URL(fileURLWithPath: environment["ONDEVICE_REAL"]!)) { try TempProject.parse($0) }.load(configuration: "Release")
        for file in try project.preparationFiles(for: environment["ONDEVICE_REAL_TARGET"] ?? "App", binaries: nil) {
            let url = out.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Che cosa si legge dai progetti delle cartelle in `ONDEVICE_READ`, separate da `:`, e che cosa ne compila GitHub.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_READ"] != nil)) func readsRealProjects() throws {
        for folder in ProcessInfo.processInfo.environment["ONDEVICE_READ"]!.split(separator: ":").map(String.init) {
            let loader = ProjectLoader(root: URL(fileURLWithPath: folder), sdkVersion: "27.2") { try TempProject.parse($0) }
            print("LETTO == \((folder as NSString).lastPathComponent) GitHub: \(loader.gitHubBuild().map { "\($0)" } ?? "non si sa")")
            for source in loader.candidates() {
                let start = Date()
                do {
                    let project = try loader.load(source, configuration: "Release")
                    print("LETTO \(Date().timeIntervalSince(start)) s \(source)\(project.packages.isEmpty ? "" : " pacchetti \(project.packages.map(\.name))")")
                    for target in project.targets where target.kind != .other {
                        print("LETTO   \(target.kind) \(target.name) \(target.bundleIdentifier ?? "-") v\(target.settings["MARKETING_VERSION"] ?? "-") swift \(target.files.swift.count) c \(target.files.native.count) risorse \(target.files.resources.count) cataloghi \(target.files.assetCatalogs.count) script \(target.scripts.count) prodotti \(target.products.map(\.name)) dipende \(target.dependencies) binari \(target.binaries.map(\.name)) framework \(target.frameworks + target.weakFrameworks) librerie \(target.systemLibraries) mancano \(target.missing.map(\.lastPathComponent)) config \(target.missingConfigurations.map(\.lastPathComponent))")
                    }
                } catch { print("LETTO \(source) ERRORE \(OnDeviceError.describe(error))") }
            }
        }
    }

    /// Un progetto vero con i suoi pacchetti, scaricati da Internet; il compilatore è finto. `ONDEVICE_REAL`: cartella, `ONDEVICE_REAL_TARGET`: app.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_REAL"] != nil)) func plansARealProject() async throws {
        let environment = ProcessInfo.processInfo.environment, temp = try TempProject(), fm = FileManager.default
        try fm.removeItem(at: temp.root)
        try fm.copyItem(at: URL(fileURLWithPath: environment["ONDEVICE_REAL"]!), to: temp.root)
        var setup = try BuildTests.Setup(temp)
        setup.source = GitHubPackageSource(token: nil)
        let result: Result<BuildOutput, Error>
        do { result = .success(try await setup.build(target: environment["ONDEVICE_REAL_TARGET"] ?? "App", configuration: "Release")) } catch { result = .failure(error) }
        for event in setup.events.all { print("VERO \(event)".prefix(700)) }
        print("VERO moduli: \(setup.fake.modules)")
        _ = try result.get()
    }
}

/// `ONDEVICE_NIBS`: cartella di progetti; dice quali storyboard e `.xib` non si traducono e perché.
@Suite struct InterfaceCompatibilityTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONDEVICE_NIBS"] != nil)) func explainsInterfaces() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ONDEVICE_NIBS"]!)
        for (path, url) in FileTree.items(in: root, root: root) where InterfaceFiles.extensions.contains(url.pathExtension.lowercased()) { print("NIB \(path): \(InterfaceFiles.problem(url) ?? "ok")") }
    }
}
