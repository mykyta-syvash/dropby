// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Dropby",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "Dropby",
            path: "Sources/Dropby"
        )
    ],
    swiftLanguageModes: [.v6]
)
