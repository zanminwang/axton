// A server refusal that no retry can change ends the connection, and
// `bootstrap()` fails with its code instead of waiting
// (crates/client/src/sync/refusal.rs, bindings/common/tests/refusal_matrix.rs):
// the same core as the TypeScript and Swift clients, through Dart's own HTTP
// host, which hands the runtime the body's `code`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:axton/axton.dart';
import 'package:test/test.dart';
import 'store_fixture.dart';
import 'fake_transport.dart';

void main() {
  const schema = {
    'models': <Object>[],
    'enums': <Object>[],
    'actions': [
      {
        'name': 'Ping',
        'version': 1,
        'kind': 'query',
        'inputs': <Object>[],
        'outputs': <Object>[],
      },
    ],
  };
  final library = Platform.environment['AXTON_LIBRARY']!;
  late Directory directory;
  setUp(
    () async =>
        directory = await Directory.systemTemp.createTemp('axton-refusal-'),
  );
  tearDown(() => directory.delete(recursive: true));

  /// A server answering every handshake `status` with `{"code": code}`.
  Future<HttpServer> refusing(int status, String code) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (request.uri.path == '/sync/handshake') {
        await utf8.decoder.bind(request).join();
        request.response.statusCode = status;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'code': code}));
        await request.response.close();
        return;
      }
      if (!await answerEmptyBackground(request)) {
        request.response.statusCode = 503;
        await request.response.close();
      }
    });
    return server;
  }

  Future<Object?> outcome(Future<void> bootstrap, Duration within) => bootstrap
      .then<Object?>((_) => 'succeeded', onError: (Object error) => error)
      .timeout(within, onTimeout: () => 'still waiting');

  for (final (status, code, terminal) in [
    (403, 'store.binding', true),
    (403, 'stream.forbidden', true),
    (426, 'protocol.unsupported', true),
    (403, 'client.owner_mismatch', false),
  ]) {
    test(
      '$status $code: bootstrap ${terminal ? 'fails at once' : 'keeps waiting'}',
      () async {
        final server = await refusing(status, code);
        final client = await Client.open(
          path: '${directory.path}/db',
          schema: schema,
          stream: 'User:viewer',
          connection: offlineStoreConnection(),
          libraryPath: library,
        );
        try {
          final errors = <Object>[];
          await client.connection?.close();
          await client.connect(
            SyncServer(
              url: 'http://127.0.0.1:${server.port}',
              token: () => 't',
            ),
            onError: errors.add,
          );
          final first = await outcome(
            client.bootstrap(),
            const Duration(seconds: 2),
          );
          if (!terminal) {
            expect(first, 'still waiting');
            expect(errors.whereType<AdmissionRefused>(), isEmpty);
            return;
          }
          expect(first, isA<BootstrapFailedException>());
          expect((first as BootstrapFailedException).code, code);
          final again = await outcome(
            client.bootstrap(),
            const Duration(milliseconds: 500),
          );
          expect((again as BootstrapFailedException).code, code);
          expect(errors.whereType<AdmissionRefused>(), hasLength(1));
        } finally {
          await client.close();
          await server.close(force: true);
        }
      },
    );
  }

  test(
    'a Stream spelling a UUID in uppercase is refused when the Store opens',
    () async {
      const uuid = '0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
      for (final stream in [
        'User:${uuid.toUpperCase()}',
        'User:${uuid.substring(0, 35)}D',
      ]) {
        await expectLater(
          Client.open(
            path: '${directory.path}/refused',
            schema: schema,
            stream: stream,
            connection: offlineStoreConnection(),
            libraryPath: library,
          ),
          throwsA(predicate((Object e) => '$e'.contains('uppercase'))),
          reason: stream,
        );
      }
      var index = 0;
      for (final stream in [
        'Team-A',
        'User:ABCDEF',
        'User:$uuid',
        'Key:${uuid.toUpperCase()}AB',
      ]) {
        final client = await Client.open(
          path: '${directory.path}/${index++}',
          schema: schema,
          stream: stream,
          connection: offlineStoreConnection(),
          libraryPath: library,
        );
        await client.close();
      }
    },
  );
}
