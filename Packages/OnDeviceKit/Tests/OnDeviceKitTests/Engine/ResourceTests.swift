import Foundation
import Testing
@testable import OnDeviceKit
#if canImport(CoreData)
import CoreData
#endif

@Suite struct ResourceTests {
    /// Un modello con un po' di tutto ciò che offre l'editor di Xcode.
    static let model = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <model type="com.apple.IDECoreDataModeler.DataModel" documentVersion="1.0" lastSavedToolsVersion="22522" systemVersion="23C71" minimumToolsVersion="Automatic" sourceLanguage="Swift" userDefinedModelVersionIdentifier="uno">
        <entity name="Autore" representedClassName="Autore" syncable="YES" codeGenerationType="class">
            <attribute name="nome" attributeType="String" minValueString="1" maxValueString="40" defaultValueString="Anonimo"/>
            <attribute name="nato" optional="YES" attributeType="Date" usesScalarValueType="NO" defaultDateTimeInterval="0"/>
            <attribute name="class" optional="YES" attributeType="Integer 16" defaultValueString="3" usesScalarValueType="YES"/>
            <attribute name="quanti" optional="YES" attributeType="Integer 64" derived="YES" derivationExpression="libri.@count" usesScalarValueType="YES"/>
            <relationship name="libri" optional="YES" toMany="YES" deletionRule="Cascade" destinationEntity="Libro" inverseName="autore" inverseEntity="Libro"/>
            <uniquenessConstraints><uniquenessConstraint><constraint value="nome"/></uniquenessConstraint></uniquenessConstraints>
            <fetchIndex name="perNome"><fetchIndexElement property="nome" type="Binary" order="descending"/></fetchIndex>
            <userInfo><entry key="a" value="b"/></userInfo>
        </entity>
        <entity name="Libro" representedClassName="Libro" elementID="Volume" syncable="YES" codeGenerationType="class">
            <attribute name="codice" optional="YES" attributeType="UUID" usesScalarValueType="NO"/>
            <attribute name="dati" optional="YES" attributeType="Binary" allowsExternalBinaryDataStorage="YES"/>
            <attribute name="etichette" optional="YES" attributeType="Transformable" valueTransformerName="NSSecureUnarchiveFromDataTransformer" customClassName="[String]"/>
            <attribute name="letto" attributeType="Boolean" defaultValueString="NO" usesScalarValueType="YES"/>
            <attribute name="prezzo" optional="YES" attributeType="Decimal" minValueString="0" defaultValueString="1.5"/>
            <attribute name="sito" optional="YES" attributeType="URI"/>
            <attribute name="voto" optional="YES" attributeType="Double" minValueString="0" maxValueString="5" defaultValueString="0.0" usesScalarValueType="YES"/>
            <relationship name="autore" optional="YES" maxCount="1" deletionRule="Nullify" destinationEntity="Autore" inverseName="libri" inverseEntity="Autore"/>
            <relationship name="capitoli" optional="YES" toMany="YES" deletionRule="Deny" ordered="YES" destinationEntity="Capitolo" inverseName="libro" inverseEntity="Capitolo"/>
        </entity>
        <entity name="Fumetto" representedClassName="Fumetto" parentEntity="Libro" syncable="YES" codeGenerationType="class">
            <attribute name="colori" attributeType="Integer 32" defaultValueString="0" usesScalarValueType="YES" versionHashModifier="2"/>
        </entity>
        <entity name="Capitolo" representedClassName=".Capitolo" syncable="YES" codeGenerationType="category">
            <attribute name="titolo" optional="YES" attributeType="String" regularExpressionString="[a-z]+"/>
            <relationship name="libro" optional="YES" maxCount="1" deletionRule="Nullify" destinationEntity="Libro" inverseName="capitoli" inverseEntity="Libro"/>
        </entity>
        <entity name="Nota" representedClassName="NSManagedObject" isAbstract="YES" syncable="YES"><attribute name="testo" optional="YES" attributeType="String"/></entity>
        <fetchRequest name="Letti" entity="Libro" predicateString="letto == YES" fetchLimit="10"/>
        <configuration name="Locale"><memberEntity name="Nota"/></configuration>
    </model>
    """

    static func project() throws -> TempProject {
        try TempProject(["M.xcdatamodeld/M.xcdatamodel/contents": model, "M.xcdatamodeld/M 2.xcdatamodel/contents": model.replacingOccurrences(of: "colori", with: "tavole"),
                         "M.xcdatamodeld/.xccurrentversion": #"<plist version="1.0"><dict><key>_XCCurrentVersionName</key><string>M 2.xcdatamodel</string></dict></plist>"#])
    }

    @Test func readsModelsAndGeneratesClasses() throws {
        let temp = try Self.project()
        let (models, current) = try DataModel.versions(of: temp.root.appendingPathComponent("M.xcdatamodeld"))
        #expect(models.map(\.name) == ["M 2", "M"] && current.name == "M 2")
        let source = try #require(try current.generatedSource())
        for line in ["public class Autore: NSManagedObject {", "public class Fumetto: Libro {", "public var nome: String?", "public var `class`: Int16", "public var nato: Date?", "public var libri: NSSet?",
                     "public var autore: Autore?", "public var capitoli: NSOrderedSet?", "public var etichette: [String]?", "public var prezzo: NSDecimalNumber?", "public func addToLibri(_ value: Libro)",
                     "@objc(insertObject:inCapitoliAtIndex:)", "public var tavole: Int32", "extension Autore: Identifiable", "extension Capitolo {"] {
            #expect(source.contains(line), "\(line)")
        }
        #expect(!source.contains("class Capitolo") && !source.contains("Nota") && !source.contains("extension Fumetto: Identifiable"))
        #expect(DataModel.runtimeClassName(current.entities[3], module: "App") == "App.Capitolo" && DataModel.runtimeClassName(current.entities[0], module: "App") == "Autore")
    }

    @Test func refusesWhatItCannotTranslate() throws {
        for (from, to) in [("<userInfo>", "<nuovo/><userInfo>"), ("attributeType=\"UUID\"", "attributeType=\"Vettore\""), ("name=\"voto\"", "name=\"voto; }\""), ("</model>", "")] {
            let temp = try TempProject(["M.xcdatamodel/contents": Self.model.replacingOccurrences(of: from, with: to)])
            #expect(throws: OnDeviceError.self, "\(to)") { try DataModel(temp.root.appendingPathComponent("M.xcdatamodel")) }
        }
        #expect(!ResourceCompiler.supports(URL(fileURLWithPath: "/x.xcmappingmodel")) && ResourceCompiler.supports(URL(fileURLWithPath: "/x.mlmodel")) == CoreMLCompiler.isAvailable)
    }

    #if canImport(CoreData)
    @Test func writesModelsThatCoreDataOpens() throws {
        let temp = try Self.project()
        let files = try DataModelWriter.write(temp.root.appendingPathComponent("M.xcdatamodeld"), module: "App", into: temp.root.appendingPathComponent("out"))
        #expect(files.map(\.path) == ["M.momd/M 2.mom", "M.momd/M.mom", "M.momd/VersionInfo.plist"])
        let model = try #require(NSManagedObjectModel(contentsOf: temp.root.appendingPathComponent("out/M.momd")))
        #expect(model.entitiesByName["Fumetto"]?.attributesByName["tavole"] != nil && model.entitiesByName["Fumetto"]?.superentity?.name == "Libro")
        #expect(model.fetchRequestTemplate(forName: "Letti")?.fetchLimit == 10 && model.entities(forConfigurationName: "Locale")?.count == 1)
        #expect(model.entitiesByName["Autore"]?.uniquenessConstraints.count == 1 && model.entitiesByName["Autore"]?.indexes.contains { $0.name == "perNome" } == true)
        // Il modello funziona davvero: si salva, si convalida e si rilegge.
        for entity in model.entities { entity.managedObjectClassName = "NSManagedObject" }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: temp.root.appendingPathComponent("db.sqlite"))
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        let author = NSEntityDescription.insertNewObject(forEntityName: "Autore", into: context), book = NSEntityDescription.insertNewObject(forEntityName: "Fumetto", into: context)
        book.setValue(author, forKey: "autore")
        #expect(author.value(forKey: "nome") as? String == "Anonimo" && (author.value(forKey: "libri") as? NSSet)?.count == 1)
        try context.save()
        author.setValue("", forKey: "nome")
        #expect(throws: (any Error).self) { try context.save() }
    }

    @Test func badPredicatesAreErrorsNotCrashes() throws {
        let temp = try TempProject(["M.xcdatamodel/contents": Self.model.replacingOccurrences(of: "letto == YES", with: "letto == == (")])
        #expect(throws: OnDeviceError.self) { try DataModelWriter.write(temp.root.appendingPathComponent("M.xcdatamodel"), module: "App", into: temp.root) }
        #expect(!ResourceCompiler.supports(temp.root.appendingPathComponent("M.xcdatamodel")))
    }
    #endif

    #if os(macOS)
    private func momc(_ arguments: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["momc"] + arguments
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Lo stesso modello tradotto da Xcode: se le impronte differissero, i dati salvati da una versione non si aprirebbero con l'altra.
    @Test func matchesXcode() throws {
        let temp = try Self.project(), source = temp.root.appendingPathComponent("M.xcdatamodeld"), theirs = temp.root.appendingPathComponent("xcode")
        try FileManager.default.createDirectory(at: theirs, withIntermediateDirectories: true)
        guard try momc(["--sdkroot", "", "--iphoneos-deployment-target", "17.0", "--module", "App", source.path, theirs.appendingPathComponent("M.momd").path]) else { Issue.record("momc non è riuscito"); return }
        _ = try DataModelWriter.write(source, module: "App", into: temp.root.appendingPathComponent("nostro"))
        let reference = try #require(NSManagedObjectModel(contentsOf: theirs.appendingPathComponent("M.momd"))), own = try #require(NSManagedObjectModel(contentsOf: temp.root.appendingPathComponent("nostro/M.momd")))
        #expect(own.entityVersionHashesByName == reference.entityVersionHashesByName)
        #expect(own.versionIdentifiers == reference.versionIdentifiers)
        for (name, entity) in reference.entitiesByName {
            let mine = try #require(own.entitiesByName[name])
            #expect(mine.managedObjectClassName == entity.managedObjectClassName && mine.isAbstract == entity.isAbstract && mine.renamingIdentifier == entity.renamingIdentifier, "\(name)")
            #expect(mine.uniquenessConstraints as NSArray == entity.uniquenessConstraints as NSArray && mine.indexes.map(\.name) == entity.indexes.map(\.name), "\(name)")
            for (key, attribute) in entity.attributesByName {
                let other = try #require(mine.attributesByName[key])
                #expect("\(other.defaultValue ?? "-")" == "\(attribute.defaultValue ?? "-")" && other.attributeType == attribute.attributeType && other.isOptional == attribute.isOptional, "\(name).\(key)")
                #expect(other.validationPredicates.map(\.predicateFormat) == attribute.validationPredicates.map(\.predicateFormat), "\(name).\(key)")
                #expect(other.validationWarnings.map { "\($0)" } == attribute.validationWarnings.map { "\($0)" }, "\(name).\(key)")
                #expect(other.attributeValueClassName == attribute.attributeValueClassName && other.valueTransformerName == attribute.valueTransformerName, "\(name).\(key)")
            }
            for (key, relationship) in entity.relationshipsByName {
                let other = try #require(mine.relationshipsByName[key])
                #expect(other.maxCount == relationship.maxCount && other.minCount == relationship.minCount && other.deleteRule == relationship.deleteRule && other.isOrdered == relationship.isOrdered, "\(name).\(key)")
            }
        }
        // Le classi: stesse dichiarazioni, a parte spazi, commenti e gli apici che Xcode dimentica attorno alle parole di Swift.
        let folder = temp.root.appendingPathComponent("classi")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard try momc(["--action", "generate", "--swift-version", "5.0", "--sdkroot", "", "--iphoneos-deployment-target", "17.0", "--module", "App", source.path, folder.path]) else { Issue.record("momc --action generate non è riuscito"); return }
        let xcode = try FileTree.allFiles(in: folder).filter { $0.0.hasSuffix(".swift") }.map { try String(contentsOf: $0.1, encoding: .utf8) }.joined(separator: "\n")
        let mine = try #require(try DataModel.versions(of: source).current.generatedSource())
        func declarations(_ text: String) -> Set<String> {
            Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains("public ") || $0.hasPrefix("@objc") }.map { $0.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "`", with: "") })
        }
        #expect(declarations(xcode).subtracting(declarations(mine)).sorted() == [], "mancano")
        #expect(declarations(mine).subtracting(declarations(xcode)).sorted() == [], "in più")
        if declarations(mine) != declarations(xcode) { print("MOMC\n\(xcode)") }
    }
    #endif

    // MARK: Core ML

    @Test func writesTheClassOfAModel() throws {
        let source = try CoreMLCompiler.source(name: "Il-Mio Modello", inputs: [.init(name: "foto", kind: .image(width: 8, height: 9, format: 32)), .init(name: "class", kind: .int64), .init(name: "peso.1", kind: .double, isOptional: true)],
                                               outputs: [.init(name: "voti", kind: .dictionary(key: "String")), .init(name: "etichetta", kind: .string)])
        for line in ["class Il_Mio_Modello {", "class Il_Mio_ModelloInput : MLFeatureProvider {", "init(foto: CVPixelBuffer, `class`: Int64, peso_1: Double? = nil) {", "if featureName == \"peso.1\" { return peso_1.map { MLFeatureValue(double: $0) } }",
                     "convenience init(fotoWith foto: CGImage, `class`: Int64, peso_1: Double? = nil) throws {", "pixelsWide: 8, pixelsHigh: 9", "dictionaryValue as! [String : Double]", "forResource: \"Il-Mio Modello\""] {
            #expect(source.contains(line), "\(line)")
        }
        #expect(throws: OnDeviceError.self) { try CoreMLCompiler.source(name: "M", inputs: [.init(name: "a.b", kind: .double), .init(name: "a-b", kind: .double)], outputs: []) }
    }

    #if os(macOS)
    /// Una regressione, y = 2·x₀ + 3·x₁ + 1, scritta a mano nel formato di Core ML.
    static let regression: Data = {
        func field(_ number: Int, _ data: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(data.count) + data }
        func value(_ number: Int, _ value: Int) -> [UInt8] { varint(number << 3) + varint(value) }
        func varint(_ value: Int) -> [UInt8] { value < 128 ? [UInt8(value)] : [UInt8(value & 127) | 128] + varint(value >> 7) }
        func doubles(_ values: [Double]) -> [UInt8] { values.flatMap { value in withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) } } }
        let input = field(1, Array("x".utf8)) + field(3, field(5, field(1, varint(2)) + value(2, 65600))), output = field(1, Array("y".utf8)) + field(3, field(2, []))
        return Data(value(1, 1) + field(2, field(1, input) + field(10, output) + field(11, Array("y".utf8))) + field(300, field(1, field(1, doubles([2, 3]))) + field(2, doubles([1]))))
    }()

    @Test func compilesModelsThatPredict() throws {
        let temp = try TempProject()
        try temp.write("Somma.mlmodel", Self.regression)
        let output = try CoreMLCompiler.compile([temp.root.appendingPathComponent("Somma.mlmodel")], sources: true, into: temp.root.appendingPathComponent("out"))
        #expect(output.files.contains { $0.path.hasPrefix("Somma.mlmodelc/") })
        // La classe generata si compila e dà il risultato giusto.
        let source = try String(contentsOf: try #require(output.sources.first), encoding: .utf8).replacingOccurrences(of: "@available(iOS", with: "@available(macOS 14.0, iOS")
        try temp.write("main.swift", source + """

        let modello = try Somma(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]), configuration: MLModelConfiguration())
        print("esito", try modello.prediction(x: try MLMultiArray([1, 1])).y)
        """)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "xcrun swiftc -target arm64-apple-macos14 '\(temp.root.path)/main.swift' -o '\(temp.root.path)/prova' && '\(temp.root.path)/prova' '\(temp.root.path)/out/Somma.mlmodelc'"]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(text.contains("esito 6.0"), "\(text)")
    }
    #endif

    // MARK: Metal

    @Test func joinsShadersWithTheirHeaders() throws {
        let temp = try TempProject([
            "A.metal": "#include <metal_stdlib>\n#include \"Tipi.h\"\n#import <SwiftUI/SwiftUI_Metal.h>\nkernel void a() {}", "Sotto/B.metal": "#include \"Tipi.h\"\n  # include \"../Vicino.h\"\nkernel void b() {}\n",
            "Header/Tipi.h": "#pragma once\n#include \"Base.h\"\nstruct Tipi { int x; };", "Header/Base.h": "typedef int base;", "Vicino.h": "#define V 1",
            "SDK/System/Library/Frameworks/SwiftUI.framework/Headers/SwiftUI_Metal.h": "namespace SwiftUI {}"])
        let root = temp.root.path
        func url(_ path: String) -> URL { temp.root.appendingPathComponent(path) }
        let text = try MetalCompiler.Source([url("A.metal"), url("Sotto/B.metal")], headers: [url("Header/Tipi.h"), url("Header/Base.h")], sdk: url("SDK")).text
        #expect(text.contains("#include <metal_stdlib>") && !text.contains("pragma once") && !text.contains("\"Tipi.h\"") && !text.contains("SwiftUI/SwiftUI_Metal.h>"))
        for once in ["struct Tipi", "typedef int base", "namespace SwiftUI", "#define V 1"] { #expect(text.components(separatedBy: once).count == 2, "\(once)") }
        #expect(text.contains("#line 3 \"\(root)/A.metal\"\n") && text.contains("#line 4 \"\(root)/A.metal\"\nkernel void a() {}"))
        #expect(MetalCompiler.macros(["A", "B=2", "A=3", "C="]) == ["A": "3", "B": "2", "C": ""])
    }

    // MARK: Pacchetti

    @Test func compilesCatalogsInsidePackages() async throws {
        let temp = try TempProject([
            "project.yml": """
            {"name": "A", "packages": {"Kit": {"path": "Kit"}}, "targets": {"A": {"type": "application", "platform": "iOS", "sources": ["App"],
              "settings": {"PRODUCT_BUNDLE_IDENTIFIER": "it.prova.a", "GENERATE_INFOPLIST_FILE": true}, "dependencies": [{"package": "Kit", "product": "Kit"}]}}}
            """, "App/A.swift": "import Kit\n@main struct A {}", "Kit/Sources/Kit/K.swift": "public struct K {}",
            "Kit/Package.swift": """
            // swift-tools-version: 5.9
            import PackageDescription
            let package = Package(name: "Kit", products: [.library(name: "Kit", targets: ["Kit"])], targets: [.target(name: "Kit", resources: [.process("Risorse")])])
            """,
            "Kit/Sources/Kit/Risorse/a.txt": "x", "Kit/Sources/Kit/Risorse/M.xcassets/Contents.json": "{}", "Kit/Sources/Kit/Risorse/M.xcassets/stella.imageset/s.png": "png",
            "Kit/Sources/Kit/Risorse/M.xcassets/stella.imageset/Contents.json": #"{"images": [{"idiom": "universal", "scale": "2x", "filename": "s.png"}]}"#,
            "Kit/Sources/Kit/Risorse/M.xcassets/Sfondo.colorset/Contents.json": #"{"colors": [{"idiom": "universal", "color": {"components": {"red": "1", "green": "0", "blue": "0", "alpha": "1"}}}]}"#])
        let setup = try BuildTests.Setup(temp)
        let output = try await setup.build(target: "A")
        #expect(Set(FileTree.allFiles(in: output.app).map(\.0)).isSuperset(of: ["Kit_Kit.bundle/a.txt", "Kit_Kit.bundle/Assets.car"]))
        let call = try #require(setup.fake.calls.first { $0.value(after: "-module-name") == "Kit" })
        let generated = try #require(call.first { $0.hasSuffix("/" + AssetSymbols.fileName) })
        let text = try String(contentsOfFile: generated, encoding: .utf8)
        #expect(text.contains("bundle: Bundle.module") && !text.contains("bundle: Bundle.main"))
        #expect(try CarFile(output.app.appendingPathComponent("Kit_Kit.bundle/Assets.car")).facets.keys.sorted() == ["Sfondo"])
        _ = try await setup.build(target: "A")
        #expect(setup.fake.modules == ["Kit", "A"])
        try temp.write("Kit/Sources/Kit/Risorse/M.xcassets/Sfondo.colorset/Contents.json", #"{"colors": [{"idiom": "universal", "color": {"components": {"red": "2", "green": "0", "blue": "0", "alpha": "1"}}}]}"#)
        _ = try await setup.build(target: "A")
        #expect(setup.fake.modules.dropFirst(2).first == "Kit")
    }
}
