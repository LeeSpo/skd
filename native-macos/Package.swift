// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SKDNative",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "SKDNative", targets: ["SKDNativeMain"])],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6"),
        .package(url: "https://github.com/CodeEditApp/CodeEditSourceEditor.git", exact: "0.15.2")
    ],
    targets: [
        .systemLibrary(name: "SkdRustFFI"),
        .target(
            name: "SKDCodeEditor",
            dependencies: [.product(name: "CodeEditSourceEditor", package: "CodeEditSourceEditor")]
        ),
        .target(
            name: "SKDNative",
            dependencies: ["SkdRustFFI", "SKDCodeEditor", .product(name: "SwiftTerm", package: "SwiftTerm")],
            resources: [.copy("ChromeIcons"), .copy("Appearance.json"), .copy("AppIcon.png")]
        ),
        .executableTarget(name: "SKDNativeMain", dependencies: ["SKDNative"]),
        .executableTarget(
            name: "SKDNativeChecks",
            dependencies: ["SKDNative", .product(name: "SwiftTerm", package: "SwiftTerm")],
            path: "Tests/SKDNativeTests"
        ),
    ]
)
