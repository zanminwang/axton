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
# The React Native pod carries its own copy of the declarations.
react_native_header="$root/packages/frontend/client-react-native/native-module/ios/AxtonNative.h"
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

# The AXTON declarations of a header, one per line. The preprocessor removes
# comments; includes are dropped first, so no SDK is needed.
declarations() {
  grep -vE '^[[:space:]]*#[[:space:]]*(include|import)' "$1" \
    | xcrun clang -E -P -x c - \
    | tr -s ' \t' ' ' \
    | grep -E '^(typedef .*\(\*axton_|[A-Za-z_][A-Za-z0-9_ *]*[ *]axton_mobile_[A-Za-z0-9_]+ ?\()' \
    | sort
}

declarations "$header" >"$work/declarations.txt"
declarations "$react_native_header" >"$work/declarations.react-native.txt"
if ! diff -u "$work/declarations.txt" "$work/declarations.react-native.txt"; then
  echo "$react_native_header and $header declare different functions" >&2
  exit 1
fi

# The header is the list of exports: one `_name` line per declared function.
sed -nE 's/^[A-Za-z_][A-Za-z0-9_ *]*[ *](axton_mobile_[A-Za-z0-9_]+) ?\(.*/_\1/p' \
  "$work/declarations.txt" | sort -u >"$work/exports.txt"
if [[ ! -s "$work/exports.txt" ]]; then
  echo "no functions found in $header" >&2
  exit 1
fi
force=()
while read -r symbol; do
  force+=(-u "$symbol")
done <"$work/exports.txt"

# Defined global symbols of a library; any `nm` failure stops the build.
exported() {
  local symbols
  symbols="$(nm -gU "$1")" || return 1
  awk 'NF >= 3 {print $NF}' <<<"$symbols" | sort -u
}

# The same for the Rust static library, where Apple's `nm` cannot read the
# members that carry Rust's LLVM bitcode (the standard library's) and exits
# non-zero. Only that error is tolerated, and never for an AXTON crate.
exported_by_cargo() {
  local symbols status=0 errors="$work/nm.errors"
  symbols="$(nm -gU "$1" 2>"$errors")" || status=$?
  if ((status != 0)); then
    if ! grep -q 'Unknown attribute kind' "$errors" \
      || grep -vE '^$|Unknown attribute kind|: no symbols$' "$errors" >&2 \
      || grep -E '\(axton_[^)]*\): Unknown attribute kind' "$errors" >&2; then
      cat "$errors" >&2
      echo "nm failed on $1 (exit $status)" >&2
      return 1
    fi
  fi
  awk 'NF >= 3 {print $NF}' <<<"$symbols" | sort -u
}

libraries=()
for target in "${targets[@]}"; do
  cargo build -p axton-mobile --release --locked --target "$target"
  built="$root/target/$target/release/libaxton_mobile.a"

  # Every symbol the Rust crate exports must be declared in the header.
  exported_by_cargo "$built" | { grep '^_axton_mobile_' || true; } >"$work/$target.built.txt"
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
  xcrun libtool -static -o "$work/$target/libaxton_mobile.a" "$work/$target/axton_mobile.o"

  exported "$work/$target/libaxton_mobile.a" >"$work/$target.final.txt"
  if ! diff -u "$work/exports.txt" "$work/$target.final.txt"; then
    echo "the prelinked library for $target exports more than the header declares" >&2
    exit 1
  fi
  libraries+=(-library "$work/$target/libaxton_mobile.a" -headers "$work/Headers")
done

xcodebuild -create-xcframework "${libraries[@]}" -output "$output"
for target in "${targets[@]}"; do
  echo "nm -gU $target:"
  nm -gU "$work/$target/libaxton_mobile.a"
done
echo "exports:"
sed 's/^_/  /' "$work/exports.txt"
du -sh "$output"
