// swift-tools-version: 6.0
import PackageDescription

var targets: [Target] = [
    .target(name: "SonoraCore"),
    .testTarget(name: "SonoraCoreTests", dependencies: ["SonoraCore"])
]
var products: [Product] = [.library(name: "SonoraCore", targets: ["SonoraCore"])]
#if os(macOS)
targets += [.target(name: "SonoraKit", dependencies: ["SonoraCore"]),
            .testTarget(name: "SonoraKitTests", dependencies: ["SonoraKit", "SonoraCore"])]
products.append(.library(name: "SonoraKit", targets: ["SonoraKit"]))
#endif
let package = Package(name: "Sonora", platforms: [.macOS(.v15), .iOS(.v18)],
                      products: products, targets: targets, swiftLanguageModes: [.v5])
