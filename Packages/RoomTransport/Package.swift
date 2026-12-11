// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RoomTransport",
    platforms: [.macOS(.v15), .iOS("27.0")],
    products: [.library(name: "RoomTransport", targets: ["RoomTransport"])],
    dependencies: [
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.21.2")
    ],
    targets: [
        .target(name: "RoomTransport", dependencies: [.product(name: "X509", package: "swift-certificates")]),
        .testTarget(name: "RoomTransportTests", dependencies: ["RoomTransport"])
    ],
    swiftLanguageModes: [.v5]
)
