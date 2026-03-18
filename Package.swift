// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "export-reeder-starred",
    platforms: [.macOS(.v13)],
    dependencies: [
        // 10.32.0 uses realm-core 12.9.0 which supports format 9.
        .package(url: "https://github.com/realm/realm-swift.git", exact: "10.32.0"),
    ],
    targets: [
        .executableTarget(
            name: "export-reeder-starred",
            dependencies: [
                .product(name: "RealmSwift", package: "realm-swift"),
            ]
        ),
    ]
)
