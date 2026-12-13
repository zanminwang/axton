// Whole-number Floats (AXTON-37): a Dart `double` of 0, 1, -1 or 1e15 is
// encoded as `1.0` and saved as `1`; the act still settles, and the server's
// rows read back as the same doubles.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:axton/axton.dart' as sdk;
import '../action-e2e/generated.dart' as app;

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

Future<void> main(List<String> args) async {
  final [url, path, library] = args;
  final keepAlive = ReceivePort();
  final diagnostics = <String>[];
  final client = await app.GeneratedClient.open(
    path: path,
    stream: 'User:alice',
    connection: sdk.StoreConnection(
      url: url,
      token: () => 'alice',
      onError: (error) => diagnostics.add(error.toString()),
    ),
    libraryPath: library,
  );
  Future<T> settled<T>(Future<T> wait, String label) => wait.timeout(
    const Duration(seconds: 10),
    onTimeout: () => throw StateError('$label never settled: $diagnostics'),
  );
  try {
    for (final x in [0.0, 1.0, -1.0, 1e15, -0.0, 0.5]) {
      final id = 'dart-pin-$x';
      final call = await client.mutations.placePin(
        app.PlacePinInput(
          pin: app.PinCreate(id: id, x: x, ys: [x, 0.5, 2.0]),
          at: x,
        ),
      );
      final outcome = await settled(call.wait(), 'PlacePin x=$x');
      final expected = x == 0 ? 0.0 : x;
      check(
        outcome is sdk.CallSuccess<app.PlacePinOutput> &&
            outcome.result.pin.x == expected &&
            outcome.result.pin.x.isNegative == expected.isNegative &&
            outcome.result.at == expected &&
            outcome.result.pin.ys.join(',') == [expected, 0.5, 2.0].join(','),
        'PlacePin x=$x result: $outcome',
      );
      final read = await client.models.pin.get(app.PinIdentity(id: id));
      check(
        read != null &&
            read.x == expected &&
            read.x.isNegative == expected.isNegative &&
            read.ys.join(',') == [expected, 0.5, 2.0].join(','),
        'Pin x=$x reads back',
      );
    }
    final moved = await settled(
      (await client.mutations.movePin(
        app.MovePinInput(
          pin: app.MovePinPinUpdate(
            id: 'dart-pin-0.5',
            x: const app.Present(1.0),
            ys: const app.Present([0.0, 1.0]),
          ),
        ),
      )).wait(),
      'MovePin x=1',
    );
    check(
      moved is sdk.CallSuccess<app.MovePinOutput> &&
          moved.result.pin.x == 1.0 &&
          moved.result.pin.ys.join(',') == '0.0,1.0',
      'MovePin result: $moved',
    );
    check((await client.syncState())['pending'] == 0, 'nothing pending');
    stdout.writeln('Dart whole-number Floats: passed');
  } finally {
    await client.close();
    keepAlive.close();
  }
}
