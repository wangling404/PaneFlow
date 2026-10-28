// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "PaneFlow", platforms: [.macOS(.v13)], products: [.executable(name: "PaneFlow", targets: ["PaneFlowApp"]), .library(name: "PaneFlowCore", targets: ["PaneFlowCore"])], targets: [.target(name: "PaneFlowCore"), .executableTarget(name: "PaneFlowApp", dependencies: ["PaneFlowCore"]), .testTarget(name: "PaneFlowCoreTests", dependencies: ["PaneFlowCore"])])
