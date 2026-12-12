// swift-tools-version: 5.7
import PackageDescription

// Trimmed copy of CodeEditLanguages 0.1.20. Highlighting runs on TextMate grammars in
// rust-core, so the ~90 MB Tree-sitter parser container and its query bundle are left out.
// Because this local package has the same identity as the upstream URL, SwiftPM uses it
// in place of the copy CodeEditSourceEditor would otherwise fetch.
let package = Package(
    name: "CodeEditLanguages",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "CodeEditLanguages", targets: ["CodeEditLanguages"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ChimeHQ/SwiftTreeSitter.git", from: "0.9.0"),
    ],
    targets: [
        .target(name: "CodeEditLanguages", dependencies: ["SwiftTreeSitter"]),
    ]
)
