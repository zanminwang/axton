# Swift package notes (AXTON-27)

Date: 2026-12-12. Base commit: `fdf3c656`. This is a dated record of three findings from packaging `bindings/mobile` for Swift: the bundled SQLite symbols, size, and how to publish. It follows the [Swift frontend survey](2026-12-12-swift-frontend-survey.md). The lasting description of the package is its [README](../../bindings/swift/README.md).

Measured on macOS 27.2 (arm64), Xcode 27.2, Swift 6.4.2, Rust 1.98.1. "Raw library" means `target/<triple>/release/libaxton_mobile.a` as `cargo build` writes it. "Packaged library" means the slice that [build-swift-xcframework.sh](../../scripts/build-swift-xcframework.sh) puts in the XCFramework.

## 1. Bundled SQLite symbols

### Finding

The raw library clashes with a host application's SQLite. The packaged library does not.

The workspace compiles SQLite 3.51.1 into the library (`rusqlite` feature `bundled`). The raw library defines 283 global `sqlite3_*` symbols and about 12,900 global symbols in total (`nm -gU`). The linker prefers a definition in a static library over one in a dynamic library, so the application's own `sqlite3_*` calls bind to AXTON's copy.

| Case | Raw library | Packaged library |
| --- | --- | --- |
| Application calls SQLite and links system `libsqlite3` (the default configuration of GRDB and of `import SQLite3`) | Links without a warning. The application's `sqlite3_libversion()` answers `3.51.1`, AXTON's copy, although it was compiled against the system's 3.54.0 headers. 292 `sqlite3_*` symbols are defined inside the executable | The application's calls answer `3.54.0` from the system library. No `sqlite3_*` symbol is defined as a global in the executable |
| Application links a second static SQLite (stands in for SQLCipher or a custom GRDB build); archives loaded on demand | Links without a warning. One copy silently serves both, chosen by link order | Links; each side uses its own copy |
| The same, with `-all_load` (as `-ObjC`-style force loading does) | Fails: `duplicate symbol '_sqlite3_vsnprintf'` and the other `sqlite3_*` symbols | Links and runs |

The first row is the dangerous one: the application runs on a SQLite version and compile options it did not choose, and nothing reports it.

One process using both copies works with the packaged library. A test program opened its own database through system SQLite and an AXTON Store, and asked each for `sqlite_version()`: the application got `3.54.0`, AXTON's `sql` task got `3.51.1`, and both databases read correctly afterwards.

### Fix (done)

The build script prelinks each slice into one object with `ld -r -exported_symbols_list`, listing only the functions declared in [axton_mobile.h](../../bindings/mobile/include/axton_mobile.h). Every other symbol, SQLite and Rust included, becomes local. After the step `nm -gU` shows exactly the six `axton_mobile_*` functions, and the script fails if it shows anything else. The same step removes unreferenced archive members, which is why the packaged library is smaller.

No source was changed and no symbol was renamed, so the Rust tests and the other carriers are unaffected.

### Not checked

- GRDB itself was not linked: fetching the package was not permitted in this session. GRDB's default build calls the system library through the same `sqlite3_*` symbols as the first row. A custom GRDB build or SQLCipher corresponds to the second and third rows.
- Two SQLite copies in one process opening the **same** database file. POSIX advisory locks do not coordinate two copies in one process, so the application must not open an AXTON Store file with its own SQLite. This holds for every AXTON carrier.

### Follow-ups

- The React Native pod still vendors the raw library ([build-ios.sh](../../packages/frontend/client-react-native/native-module/scripts/build-ios.sh)), so a React Native application that also uses a SQLite module has the clash in the first row. It should use the packaged slice.
- The same script does not set `IPHONEOS_DEPLOYMENT_TARGET`. The bundled SQLite object is then built for the installed SDK's version (`minos 27.2` here) instead of the pod's iOS 15.1. The new script sets iOS 15.0 and macOS 12.0 (raised to iOS 18.0 and macOS 15.0 with the package minimums in AXTON-29).

## 2. Size

| Item | Bytes | Approx. |
| --- | --- | --- |
| Raw library, macOS arm64 | 33,972,136 | 34.0 MB |
| Raw library, iOS simulator arm64 | 33,669,112 | 33.7 MB |
| Raw library, iOS device arm64 | 33,660,688 | 33.7 MB |
| Packaged library, macOS arm64 | 12,838,744 | 12.8 MB |
| Packaged library, iOS simulator arm64 | 12,821,944 | 12.8 MB |
| Packaged library, iOS device arm64 | 12,803,608 | 12.8 MB |
| `AxtonMobileFFI.xcframework`, three slices | about 38,500,000 | 38.5 MB on disk |
| The XCFramework zipped (`zip -ry`) | 10,975,301 | 11.0 MB |

Added size in an application, iOS device (arm64, iOS 15.0), `swiftc -O`, `-dead_strip`, then `strip`:

| Executable | Bytes |
| --- | --- |
| Without AXTON | 68,104 |
| With AXTON, all six functions referenced | 5,300,112 |
| **Added** | **5,232,008 (about 5.2 MB; about 2.4 MB after gzip)** |

The same measurement with the raw library adds 5,346,576 bytes, so prelinking does not increase the linked size. The simulator build adds 5,289,360 bytes.

The baseline is a command-line style executable, not an `.app` bundle built by Xcode. The added size is a property of what the linker keeps from the library and should carry over, but it was not measured in a real application archive. The workspace's release profile is Cargo's default (`opt-level = 3`, no LTO, unwinding panics); size-oriented profile settings were not tried.

## 3. How to publish

### Decision

Publish through a separate distribution repository, `axton-swift`, that the release workflow writes after the release assets exist. This repository keeps the sources and the local-path package.

### Why

SwiftPM resolves a remote binary target from `binaryTarget(url:checksum:)` in the `Package.swift` at the tagged commit. The release pipeline creates tag `vX.Y.Z` first and builds artifacts from it afterwards, and refuses rebuilt bytes on retry ([releasing.md](releasing.md)). The tagged commit therefore cannot contain the checksum of its own XCFramework.

| Option | Verdict |
| --- | --- |
| Distribution repository written after the assets are attached | **Chosen.** Keeps "every artifact is built from the tagged commit". Consumers clone a few kilobytes instead of this repository (about 108 MiB packed) |
| Build the XCFramework on the release pull request and commit its checksum before the tag | Rejected. Breaks the rule above, and the tagged build would have to reproduce the same bytes, which Rust and Xcode do not promise |
| Move or re-create the tag after committing the checksum | Rejected. Published tags must not move; SwiftPM caches them |
| Source-only package that builds Rust on the consumer's machine | Rejected. SwiftPM has no supported way to build Rust, and application developers would need the Rust toolchain and both iOS targets |
| Local path only | Kept for development and for use before the first release; not a release |

### Shape

- Release asset on this repository's GitHub Release: `AxtonMobileFFI.xcframework.zip` (about 11 MB), built by `scripts/build-swift-xcframework.sh` from the tagged commit.
- `axton-swift` contains a generated `Package.swift` with `binaryTarget(url:checksum:)` pointing at that asset, and a copy of the Swift sources (`bindings/swift/Sources` now; the client layer of AXTON-29 later). It is generated; nobody edits it by hand.
- The publish workflow, after the assets are attached: compute `swift package compute-checksum`, write `Package.swift`, copy the sources, commit, tag. A failed run can be repeated because the asset bytes do not change.
- Tag the distribution repository `X.Y.Z` without the `v` prefix. That is the form SwiftPM documents, and it avoids relying on prefix handling that was not tested here.
- The package manifest in this repository keeps `binaryTarget(path:)`. The distribution manifest is produced from it by replacing that one line, so the two cannot drift in targets or linker settings.

### Open for AXTON-31

- A new release job on macOS, entries in `scripts/release/manifest.mjs` and `targets.json`, and a credential that can push to `axton-swift`.
- Verification of the published package from a clean consumer project, like the Dart installed-package check.
- Whether to add `x86_64` simulator and macOS slices. The XCFramework is arm64 only today.
- None of this can run while GitHub Actions is blocked; a manual release path would use the same script and steps.

## Verification

Executed on the machine described above:

| Check | Result |
| --- | --- |
| `bash scripts/build-swift-xcframework.sh` | Three slices built; XCFramework written; exports equal the header's six functions |
| `cd bindings/swift && swift test` (macOS) | 1 test passed |
| `xcodebuild build -scheme AxtonMobile` for `generic/platform=iOS` and `generic/platform=iOS Simulator` | Both succeeded |
| `xcodebuild test -scheme AxtonMobile` on an iPhone 18 Pro simulator (iOS 27.2) | 1 test passed |
| `cargo test -p axton-mobile -p axton-binding --locked` | 44 passed (2 mobile, 42 common) |
| `nm -gU` on raw and packaged libraries | Counts and symbols in section 1 |
| SQLite cases in section 1, as macOS command-line programs built with `swiftc` | As in the table |
| A SwiftPM executable depending on the package by local path, also linking system `libsqlite3` | Built and ran; versions as in section 1 |
| Size measurements in section 2 | As in the tables |
| `packages/frontend/client-react-native/native-module/scripts/build-ios.sh simulator` | Built; `AxtonNative.h` and `axton_mobile.h` compile together with `-Wall -Werror` |

Not checked:

- Nothing ran on a physical iOS device. The device slice was built and linked into an executable, not loaded.
- The React Native pod was not built with CocoaPods and Expo; only its Rust library and header were checked.
- GRDB and SQLCipher themselves, a real application archive's size, and the publishing flow.
- CI, which cannot run while GitHub Actions is blocked.
