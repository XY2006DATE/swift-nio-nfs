// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "swift-nio-nfs",
    platforms: [.iOS(.v16), .macOS(.v13), .visionOS(.v1)],
    products: [.library(name: "NIONFSAsync", targets: ["NIONFSAsync"])],
    dependencies: [.package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0")],
    targets: [
        .target(name: "NIONFSAsync", dependencies: [
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio")
        ]),
        .testTarget(name: "NIONFSAsyncTests", dependencies: ["NIONFSAsync"])
    ]
)
