// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FolioWeft",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "FolioWeftCore", targets: ["FolioWeftCore"]),
        .executable(name: "FolioWeft", targets: ["FolioWeft"]),
    ],
    dependencies: [.package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")],
    targets: [
        .target(name: "FolioWeftCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(name: "FolioWeft", dependencies: ["FolioWeftCore"]),
        .testTarget(name: "FolioWeftCoreTests", dependencies: ["FolioWeftCore"]),
        .testTarget(name: "FolioWeftTests", dependencies: ["FolioWeft", "FolioWeftCore"]),
    ]
)
