// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MacSliceCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SliceKit", targets: ["SliceKit"]),
        .library(name: "SliceIO", targets: ["SliceIO"]),
        .library(name: "SliceProfiles", targets: ["SliceProfiles"]),
        .library(name: "SliceEngine", targets: ["SliceEngine"]),
        .library(name: "SliceRender", targets: ["SliceRender"]),
        .library(name: "SliceMCP", targets: ["SliceMCP"]),
        .library(name: "SliceNet", targets: ["SliceNet"]),
        .executable(name: "macslice", targets: ["macslice"]),
    ],
    targets: [
        .target(name: "SliceKit"),
        .target(name: "SliceIO", dependencies: ["SliceKit"]),
        .target(name: "SliceProfiles", dependencies: ["SliceKit"]),
        .target(name: "SliceEngine", dependencies: ["SliceKit"]),
        .target(name: "SliceRender", dependencies: ["SliceKit"]),
        .target(name: "SliceNet", dependencies: ["SliceKit"]),
        .target(name: "SliceMCP", dependencies: ["SliceKit", "SliceIO", "SliceProfiles", "SliceEngine"]),
        .executableTarget(name: "macslice", dependencies: ["SliceKit", "SliceIO", "SliceProfiles", "SliceEngine", "SliceMCP"]),
        .testTarget(name: "SliceIOTests", dependencies: ["SliceIO"]),
        .testTarget(name: "SliceProfilesTests", dependencies: ["SliceProfiles"]),
        .testTarget(name: "SliceEngineTests", dependencies: ["SliceEngine", "SliceIO", "SliceProfiles"]),
        .testTarget(name: "SliceMCPTests", dependencies: ["SliceMCP"]),
        .testTarget(name: "SliceRenderTests", dependencies: ["SliceRender"]),
        .testTarget(name: "SliceNetTests", dependencies: ["SliceNet"]),
    ]
)
