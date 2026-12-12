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
    // The compiler's committed Swift outputs (fixtures/swift/golden, linked
    // here), each built as its own module against the real `Axton`: a
    // mismatch between the emitter and this runtime fails the build.
    // GoldenSampleTests also runs the sample against the Rust core.
    .testTarget(name: "GoldenSampleTests", dependencies: ["Axton"], path: "Tests/GoldenSample"),
    .testTarget(name: "GoldenNamesTests", dependencies: ["Axton"], path: "Tests/GoldenNames"),
    .testTarget(name: "GoldenCompilerTests", dependencies: ["Axton"], path: "Tests/GoldenCompiler"),
  ]
)
