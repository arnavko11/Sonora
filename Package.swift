// swift-tools-version: 6.0
import PackageDescription

var targets: [Target] = [
  .target(name: "CAutoMix", linkerSettings: [.linkedFramework("MediaToolbox", .when(platforms: [.iOS, .macOS]))]),
  .target(name: "SonoraCore"),
  .testTarget(name: "SonoraCoreTests", dependencies: ["SonoraCore", "CAutoMix"]),
]
var products: [Product] = [.library(name: "SonoraCore", targets: ["SonoraCore"])]
#if os(macOS)
  targets += [
    .target(name: "SonoraKit", dependencies: ["SonoraCore", "CAutoMix"], resources: [.copy("AutoMix-LICENSE.txt")]),
    .testTarget(name: "SonoraKitTests", dependencies: ["SonoraKit", "SonoraCore"]),
  ]
  products.append(.library(name: "SonoraKit", targets: ["SonoraKit"]))
#endif
let package = Package(
  name: "Sonora", platforms: [.macOS(.v15), .iOS(.v18)],
  products: products, targets: targets, swiftLanguageModes: [.v5], cxxLanguageStandard: .cxx17)
