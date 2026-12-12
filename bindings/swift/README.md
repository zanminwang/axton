# AXTON for Swift: the C interface as a Swift package

`AxtonMobile` is a Swift package that links the Rust client runtime and re-exports the C functions of [bindings/mobile](../mobile/include/axton_mobile.h). It contains no client logic. The carrier contract is described in [Frontend Bindings](../../docs/engineering/architecture/frontend-sdk/bindings.md).

| Target | Kind | Content |
| --- | --- | --- |
| `AxtonMobileFFI` | Binary target | `AxtonMobileFFI.xcframework`: static libraries for macOS arm64, the iOS simulator (arm64) and iOS devices, with the C header and a module map |
| `AxtonMobile` | Swift module | `@_exported import AxtonMobileFFI`, plus the system libraries the Rust library needs |

## Build

The XCFramework is not committed. Build it from the repository root:

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim   # once
bash scripts/build-swift-xcframework.sh
```

The script needs Xcode and the Rust toolchain. It fails if the functions exported by the Rust crate and those declared in the header differ. Each slice exports only the declared `axton_mobile_*` functions; the bundled SQLite and all Rust symbols are local to the library, so an application can link its own SQLite alongside.

## Test

```sh
cd bindings/swift && swift test
```

The test opens a Store through the C functions on macOS, runs a `status` task, drains the events, closes, detaches and checks that every returned string was freed.

## Use from an application

Add the package by local path after building the XCFramework:

```swift
.package(path: "../axton/bindings/swift")
// target dependency
.product(name: "AxtonMobile", package: "swift")
```

In Xcode, use File > Add Package Dependencies > Add Local and select this directory. The minimum deployment targets are iOS 15 and macOS 12.

Every string returned by `axton_mobile_runtime_drain` or through `error_out` must be freed once with `axton_mobile_free`.
