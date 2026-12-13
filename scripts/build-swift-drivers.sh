#!/usr/bin/env bash
# Builds the Swift command-line drivers (bindings/swift/Drivers) that the
# integration tests spawn against a real server, and prints the directory that
# holds them; tests read it from AXTON_SWIFT_BIN. macOS only. Rebuilds the
# XCFramework from this checkout first (cargo keeps that incremental); set
# AXTON_SWIFT_KEEP_XCFRAMEWORK=1 to reuse an existing one while iterating.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/scripts/env.sh"
if [[ "$(uname -s)" != Darwin ]]; then
  echo 'The Swift drivers need a macOS host.' >&2
  exit 1
fi
if [[ "${AXTON_SWIFT_KEEP_XCFRAMEWORK:-}" != 1 || ! -d "$root/bindings/swift/AxtonMobileFFI.xcframework" ]]; then
  bash "$root/scripts/build-swift-xcframework.sh" >&2
fi
for product in axton-swift-round-trip axton-swift-sdk-host axton-swift-reopen axton-swift-action-dates; do
  swift build --package-path "$root/bindings/swift" --product "$product" >&2
done
swift build --package-path "$root/bindings/swift" --show-bin-path
