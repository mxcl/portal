// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RexPortal",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "PortalTerminal", exclude: ["PROVENANCE.md"], resources: [.copy("Resources/completions")]),
        .executableTarget(name: "PortalTerminalApp", dependencies: ["PortalTerminal"]),
        .testTarget(name: "PortalTerminalTests", dependencies: ["PortalTerminal", "PortalTerminalApp"]),
    ]
)
