// swift-tools-version: 5.10
// Motore di compilazione sul dispositivo. Contiene codice derivato da Appwright (AGPL-3.0) e
// AgentKit (Apache-2.0): vedi NOTICE alla radice del repository.
import PackageDescription

let package = Package(
    name: "OnDeviceKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "OnDeviceKit", targets: ["OnDeviceKit"])],
    targets: [
        .target(name: "OnDeviceObjC"),
        .target(name: "OnDeviceRun", exclude: ["templates.inc", "decode.inc", "host.inc", "fork.inc"]),
        .target(name: "OnDeviceKit", dependencies: ["OnDeviceObjC", "OnDeviceRun"]),
        .testTarget(name: "OnDeviceKitTests", dependencies: ["OnDeviceKit"], exclude: ["Fixtures"]),
    ]
)
