// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CloudOnly",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "CloudOnly", targets: ["CloudOnly"])
    ],
    targets: [
        .executableTarget(
            name: "CloudOnly",
            path: "CloudOnly",
            exclude: ["Info.plist", "Resources"],
            sources: [
                "CloudOnlyApp.swift",
                "MenuView.swift",
                "AppModel.swift",
                "CloudDriveEngine.swift",
                "Cloud.swift",
                "Sweep.swift",
                "DriveIndex.swift",
                "StorageGauge.swift",
                "VideoDedupe.swift"
            ]
        ),
        .testTarget(
            name: "CloudOnlyTests",
            dependencies: ["CloudOnly"],
            path: "CloudOnlyTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
