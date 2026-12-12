// swift-tools-version: 5.9
import PackageDescription

// The AXTON client runtime's C interface (bindings/mobile) for Swift.
// AxtonMobileFFI.xcframework is not committed; build it with
// scripts/build-swift-xcframework.sh. See README.md.
let package = Package(
  name: "AxtonMobile",
  platforms: [.iOS(.v15), .macOS(.v12)],
  products: [
    .library(name: "AxtonMobile", targets: ["AxtonMobile"])
  ],
  targets: [
    .binaryTarget(name: "AxtonMobileFFI", path: "AxtonMobileFFI.xcframework"),
    .target(
      name: "AxtonMobile",
      dependencies: ["AxtonMobileFFI"],
      // What the Rust static library needs from the system
      // (`cargo rustc -- --print native-static-libs`).
      linkerSettings: [.linkedLibrary("iconv"), .linkedFramework("CoreFoundation")]
    ),
    .testTarget(name: "AxtonMobileTests", dependencies: ["AxtonMobile"]),
  ]
)
