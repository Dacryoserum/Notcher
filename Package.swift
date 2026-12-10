// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Notcher",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Notcher", targets: ["Notcher"])],
    dependencies: [
        // Licences (Sésame): activation, offline check of signed tokens, licence window.
        .package(url: "https://github.com/Dacryoserum/sesame-swift", from: "0.1.2")
    ],
    targets: [
        .target(name: "NotcherCore"),
        .executableTarget(
            name: "Notcher",
            dependencies: ["NotcherCore", .product(name: "Sesame", package: "sesame-swift")],
            resources: [.copy("Resources/MediaBridge.js")],
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("IOKit")]
        ),
        .testTarget(name: "NotcherCoreTests", dependencies: ["NotcherCore"]),
        .testTarget(name: "NotcherIntegrationTests", dependencies: ["Notcher", .product(name: "Sesame", package: "sesame-swift")])
    ]
)
