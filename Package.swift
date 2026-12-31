// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Logbook", platforms: [.macOS(.v14)],
  products: [
    .executable(name: "Logbook", targets: ["LogbookLauncher"]), .executable(name: "logbook-mcp", targets: ["LogbookMCPLauncher"]),
  ],
  targets: [
    .systemLibrary(name: "CSQLite"), .target(name: "LogbookCore", dependencies: ["CSQLite"]),
    .target(name: "Logbook", dependencies: ["LogbookCore"]), .target(name: "LogbookMCP", dependencies: ["LogbookCore"]),
    .target(name: "LogbookLive", dependencies: ["CSQLite", "LogbookCore", "Logbook", "LogbookMCP"]),
    .executableTarget(name: "LogbookLauncher", dependencies: ["Logbook", "LogbookLive"]),
    .executableTarget(name: "LogbookMCPLauncher", dependencies: ["LogbookLive"]),
    .testTarget(name: "LogbookTests", dependencies: ["LogbookCore", "Logbook", "LogbookMCP"]),
  ])
