// swift-tools-version: 6.0
import PackageDescription

// The AXTON client for Swift. `Axton` is the client an application imports;
// `AxtonMobile` is the C interface of the Rust runtime (bindings/mobile) it is
// built on. AxtonMobileFFI.xcframework is not committed; build it with
// scripts/build-swift-xcframework.sh. See README.md.
let package = Package(
  name: "AxtonMobile",
  platforms: [.iOS(.v18), .macOS(.v15)],
  products: [
    .library(name: "Axton", targets: ["Axton"]),
    .library(name: "AxtonMobile", targets: ["AxtonMobile"]),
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
    .target(name: "Axton", dependencies: ["AxtonMobile"]),
    .testTarget(name: "AxtonMobileTests", dependencies: ["AxtonMobile"]),
    .testTarget(name: "AxtonTests", dependencies: ["Axton"]),
  ]
)
