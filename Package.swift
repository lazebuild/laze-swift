// swift-tools-version: 6.4
import PackageDescription

let settings: [SwiftSetting] = [.strictMemorySafety()]

let package = Package(
    name: "laze-swift",
    // `Array.span` and `Data.span`, which give the bytes a view reads, need these.
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "Laze", targets: ["Laze"])
    ],
    targets: [
        // liblaze, which tools/laze.sh downloads.
        .binaryTarget(name: "CLaze", path: ".laze/CLaze.artifactbundle"),
        .target(
            name: "Laze", dependencies: ["CLaze"], resources: [.embedInCode("Html.laze")], swiftSettings: settings),
        .executableTarget(
            name: "Hello", dependencies: ["Laze"], path: "Examples/Hello", exclude: ["schema.json"],
            resources: [.embedInCode("Hello.laze")], swiftSettings: settings),
        .target(
            name: "Bookstore", dependencies: ["Laze"], path: "Examples/Bookstore",
            exclude: ["pages.json"],
            resources: [.embedInCode("Bookstore.laze"), .embedInCode("Pages.laze")], swiftSettings: settings),
        .testTarget(
            name: "LazeTests", dependencies: ["Laze", "Bookstore", "Hello"], exclude: ["Generated/maps.json"],
            resources: ["Api", "Basecase", "Branch", "Case", "Catalog", "Library", "Maps", "Pages", "Shop"].map {
                .embedInCode("Generated/\($0).laze")
            },
            swiftSettings: settings),
    ]
)
