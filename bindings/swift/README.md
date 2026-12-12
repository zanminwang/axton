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

The script needs Xcode and the Rust toolchain. It fails if the functions exported by the Rust crate and those declared in the header differ, or if the React Native module's copy of the header (`AxtonNative.h`) declares something else. Each slice exports only the declared `axton_mobile_*` functions; the bundled SQLite and all Rust symbols are local to the library, so an application can link its own SQLite alongside.

## Test

```sh
cd bindings/swift && swift test
```

The test opens a Store through the C functions on macOS, runs a `status` task, drains the events, closes and detaches. It fails after 20 seconds if an awaited event does not arrive.

It counts each non-null string where a C call returns it and each string where it is freed, and compares the two counts. This detects a returned string that the test received and did not free. It cannot detect a leak inside the library or a call site that does not count its string, and there is no allocator hook, so a double free shows only as a crash, if at all.

## Use from an application

Add the package by local path after building the XCFramework:

```swift
.package(path: "../axton/bindings/swift")
// target dependency
.product(name: "AxtonMobile", package: "swift")
```

In Xcode, use File > Add Package Dependencies > Add Local and select this directory. The minimum deployment targets are iOS 15 and macOS 12.

Every string returned by `axton_mobile_runtime_drain` or through `error_out` must be freed once with `axton_mobile_free`.

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| The build fails at link with `Undefined symbols for architecture x86_64: "_axton_mobile_free"`, after a warning `ignoring file '…libaxton_mobile.a(axton_mobile.o)': found architecture 'arm64', required architecture 'x86_64'` | The package is arm64 only; `x86_64` slices are not built. On an Intel Mac it cannot be used. For the iOS simulator on Apple silicon, build arm64 only: set `EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64` in the app target's build settings, or choose a specific simulator instead of "Any iOS Simulator Device" |
| SwiftPM reports that the `AxtonMobileFFI` binary artifact does not exist | Run `scripts/build-swift-xcframework.sh` first; the XCFramework is not committed |
