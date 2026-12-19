// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RexPortal",
    platforms: [.macOS("26.0")],
    products: [.library(name: "PortalTerminal", targets: ["PortalTerminal"])],
    targets: [
        .target(name: "PortalTerminal", exclude: ["PROVENANCE.md"], resources: [.copy("Resources/completions")]),
        .testTarget(name: "PortalTerminalTests", dependencies: ["PortalTerminal"]),
    ]
)
