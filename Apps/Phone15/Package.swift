// swift-tools-version: 6.0
import PackageDescription

// Scripts/phone15.sh stages this manifest with the shared playback and library sources.
let package = Package(
  name: "Sonora", platforms: [.iOS(.v15)],
  products: [.library(name: "SonoraKit", targets: ["SonoraKit"])],
  targets: [
    .target(name: "CAutoMix"),
    .target(name: "SonoraCore"),
    .target(name: "SonoraKit", dependencies: ["SonoraCore", "CAutoMix"],
            resources: [.copy("AutoMix-LICENSE.txt")], swiftSettings: [.define("SONORA_IOS15")])
  ], swiftLanguageModes: [.v5], cxxLanguageStandard: .cxx17)
