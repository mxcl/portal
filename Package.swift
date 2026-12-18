// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PortalDesktop",
    platforms: [.macOS("26.0")],
    dependencies: [.package(path: "../stargate/Terminal")],
    targets: [
        .executableTarget(name: "PortalTerminalApp", dependencies: [.product(name: "PortalTerminal", package: "Terminal")]),
        .testTarget(name: "PortalTerminalTests", dependencies: [.product(name: "PortalTerminal", package: "Terminal"), "PortalTerminalApp"]),
    ]
)
