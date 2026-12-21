// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PortalDesktop",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(path: "Terminal"),
        .package(url: "https://github.com/mxcl/AppUpdater.git", from: "4.2.2"),
    ],
    targets: [
        .executableTarget(name: "PortalTerminalApp", dependencies: [.product(name: "PortalTerminal", package: "Terminal"), "AppUpdater"]),
        .testTarget(name: "PortalTerminalTests", dependencies: [.product(name: "PortalTerminal", package: "Terminal"), "PortalTerminalApp"]),
    ]
)
