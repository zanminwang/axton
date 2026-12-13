# Persisted Store boundaries

`run.sh` checks fresh-file admission and reopen. The Rust `stream_upgrade` test name is historical: its current assertion refuses the original released v0.2 fixture unchanged, then proves a separate fresh file is independent. It no longer runs an old-format migration or claims upgrade success.

Generated JavaScript, Dart and (on macOS) Swift clients refuse the original files twice with `unsupported Store format`. Read-only SQLite dumps before and after verify the original schema, rows, queued bytes and subscription metadata are unchanged. Closed snapshots use immutable reads; a nonempty WAL fails that snapshot check. Each language opens a separate fresh format-5 file, commits named Mutations, closes and reopens, then checks content, optimism and retained input. These checks prove neither migration nor automatic recovery of old pending work.

Build native artifacts, resolve generated Dart dependencies, set `AXTON_DART_LIBRARY` and run `bash integration/persistence/client/run.sh`. The generated API verifier includes this gate. There is no old-format upgrade or compatibility bridge.

On macOS the Swift leg builds the `axton-swift-reopen` driver (`scripts/build-swift-drivers.sh`, or `AXTON_SWIFT_BIN`) from the committed `generated.swift`, which `run.sh` compares with a fresh compile so a stale copy fails.
