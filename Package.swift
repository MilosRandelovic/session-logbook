// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "SessionLogbook", platforms: [.macOS(.v14)],
  products: [
    .executable(name: "SessionLogbook", targets: ["SessionLogbookLauncher"]),
    .executable(name: "session-logbook-mcp", targets: ["SessionLogbookMCPLauncher"]),
  ],
  targets: [
    .systemLibrary(name: "CSQLite"), .target(name: "LogbookCore", dependencies: ["CSQLite"]),
    .target(name: "SessionLogbook", dependencies: ["LogbookCore"]), .target(name: "SessionLogbookMCP", dependencies: ["LogbookCore"]),
    .target(name: "LogbookLive", dependencies: ["CSQLite", "LogbookCore", "SessionLogbook", "SessionLogbookMCP"]),
    .executableTarget(name: "SessionLogbookLauncher", dependencies: ["SessionLogbook", "LogbookLive"]),
    .executableTarget(name: "SessionLogbookMCPLauncher", dependencies: ["LogbookLive"]),
    .testTarget(name: "SessionLogbookTests", dependencies: ["LogbookCore", "SessionLogbook", "SessionLogbookMCP"]),
  ])
