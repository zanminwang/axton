#!/usr/bin/env bash
# Builds bindings/mobile in release for macOS arm64, the iOS simulator (arm64)
# and iOS devices, and assembles bindings/swift/AxtonMobileFFI.xcframework,
# the binary target of the Swift package in bindings/swift.
#
# Each slice is one prelinked object that exports only the functions declared
# in bindings/mobile/include/axton_mobile.h. Everything else in the Rust
# static library, the bundled SQLite included, becomes local to the object, so
# it cannot collide with a host application's own SQLite or Rust code.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/scripts/env.sh"
cd "$root"

module="AxtonMobileFFI"
header="$root/bindings/mobile/include/axton_mobile.h"
output="$root/bindings/swift/$module.xcframework"
work="$root/target/swift-xcframework"
targets=(aarch64-apple-darwin aarch64-apple-ios-sim aarch64-apple-ios)

# The minimum OS versions of bindings/swift/Package.swift. Without them the
# bundled SQLite is compiled for the installed SDK's version, and an
# application that targets an older OS links it with a warning.
export MACOSX_DEPLOYMENT_TARGET=12.0
export IPHONEOS_DEPLOYMENT_TARGET=15.0

installed="$(rustup target list --installed)"
for target in "${targets[@]}"; do
  if ! grep -qx "$target" <<<"$installed"; then
    echo "missing Rust target; run: rustup target add $target" >&2
    exit 1
  fi
done

rm -rf "$work" "$output"
# The header and module map sit in a directory named after the module, so that
# they do not collide with another XCFramework's `module.modulemap` when Xcode
# copies every static XCFramework's headers into one include directory.
mkdir -p "$work/Headers/$module"
cp "$header" "$work/Headers/$module/axton_mobile.h"
cat >"$work/Headers/$module/module.modulemap" <<MAP
module $module {
  header "axton_mobile.h"
  export *
}
MAP

# The header is the list of exports: one `_name` line per declared function.
grep -oE 'axton_mobile_[a-z_]+\(' "$header" | tr -d '(' | sort -u | sed 's/^/_/' >"$work/exports.txt"
if [[ ! -s "$work/exports.txt" ]]; then
  echo "no functions found in $header" >&2
  exit 1
fi
force=()
while read -r symbol; do
  force+=(-u "$symbol")
done <"$work/exports.txt"

# Defined global symbols of a library. Apple's `nm` exits non-zero on the
# archive members that carry Rust's LLVM bitcode, which it cannot read.
exported() {
  { nm -gU "$1" 2>/dev/null || true; } | awk 'NF >= 3 {print $NF}' | sort -u
}

libraries=()
for target in "${targets[@]}"; do
  cargo build -p axton-mobile --release --locked --target "$target"
  built="$root/target/$target/release/libaxton_mobile.a"

  # Every symbol the Rust crate exports must be declared in the header.
  exported "$built" | { grep '^_axton_mobile_' || true; } >"$work/$target.built.txt"
  if ! diff -u "$work/exports.txt" "$work/$target.built.txt"; then
    echo "$header and the symbols exported by $built differ" >&2
    exit 1
  fi

  case "$target" in
    aarch64-apple-darwin) platform=(macos "$MACOSX_DEPLOYMENT_TARGET" "$(xcrun --sdk macosx --show-sdk-version)") ;;
    aarch64-apple-ios-sim) platform=(ios-simulator "$IPHONEOS_DEPLOYMENT_TARGET" "$(xcrun --sdk iphonesimulator --show-sdk-version)") ;;
    aarch64-apple-ios) platform=(ios "$IPHONEOS_DEPLOYMENT_TARGET" "$(xcrun --sdk iphoneos --show-sdk-version)") ;;
  esac
  mkdir -p "$work/$target"
  xcrun ld -r -arch arm64 -platform_version "${platform[@]}" -exported_symbols_list "$work/exports.txt" "${force[@]}" \
    "$built" -o "$work/$target/axton_mobile.o"
  xcrun libtool -static -o "$work/$target/libaxton_mobile.a" "$work/$target/axton_mobile.o" 2>/dev/null

  exported "$work/$target/libaxton_mobile.a" >"$work/$target.final.txt"
  if ! diff -u "$work/exports.txt" "$work/$target.final.txt"; then
    echo "the prelinked library for $target exports more than the header declares" >&2
    exit 1
  fi
  libraries+=(-library "$work/$target/libaxton_mobile.a" -headers "$work/Headers")
done

xcodebuild -create-xcframework "${libraries[@]}" -output "$output"
echo "exports:"
sed 's/^_/  /' "$work/exports.txt"
du -sh "$output"
