// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BranchLink",
    platforms: [.macOS("26.3")],
    products: [
        .library(name: "BranchLinkCore", targets: ["BranchLinkCore"]),
        .library(name: "BranchLinkCLI", targets: ["BranchLinkCLI"]),
        .executable(name: "branchlink", targets: ["branchlink"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
    ],
    targets: [
        .target(name: "BranchLinkCore"),
        .target(name: "BranchLinkLineEditor", linkerSettings: [.linkedLibrary("edit")]),
        .target(
            name: "BranchLinkCLI",
            dependencies: [
                "BranchLinkCore",
                "BranchLinkLineEditor",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            resources: [.embedInCode("Version.xcconfig")]
        ),
        .executableTarget(name: "branchlink", dependencies: ["BranchLinkCLI"], path: "CLI"),
        .testTarget(name: "BranchLinkCoreTests", dependencies: ["BranchLinkCore", "BranchLinkCLI"]),
    ]
)
