import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:erebrus_drop/features/gateway/drop_gateway_client.dart';
import 'package:erebrus_drop/features/gateway/gateway_http.dart';
import 'package:erebrus_drop/features/gateway/gateway_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart' hide Digest;

void main() {
  late HttpServer server;
  late Uri base;
  late Directory dir;
  late Future<void> Function(HttpRequest) handler;
  late List<HttpRequest> requests;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('erebrus_gateway_transfer_');
    requests = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      requests.add(request);
      await handler(request);
    });
  });

  tearDown(() async {
    GatewayHttp.uploadStallTimeout = const Duration(seconds: 30);
    await server.close(force: true);
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  DropGatewayClient client() => DropGatewayClient(
    gatewayUrl: base.toString(),
    bearerToken: 'session-token',
    stagingDirectory: Directory('${dir.path}/staging'),
  )..ipfsGatewayUrl = base.toString();

  Stream<List<int>> zeros(int total, {int chunk = 64 * 1024}) async* {
    for (var sent = 0; sent < total; sent += chunk) {
      yield Uint8List(chunk);
    }
  }

  group('DR-05 uploads', () {
    test('hashes in chunks, reports progress and streams the file', () async {
      final bytes = List<int>.generate(3 * 1024 * 1024 + 17, (i) => i % 251);
      final file = File('${dir.path}/clip.mp4')..writeAsBytesSync(bytes);
      Map<String, dynamic>? reservation;
      var uploaded = <int>[];
      handler = (request) async {
        if (request.method == 'POST') {
          reservation =
              jsonDecode(await utf8.decoder.bind(request).join())
                  as Map<String, dynamic>;
          request.response.write(
            jsonEncode({'upload_id': 'up-1', 'node_id': 'n'}),
          );
        } else {
          uploaded = await request.fold<List<int>>(
            [],
            (all, chunk) => all..addAll(chunk),
          );
          request.response.write(
            jsonEncode({'id': 'f-1', 'filename': 'clip.mp4', 'cid': 'bafy'}),
          );
        }
        await request.response.close();
      };
      final progress = <int>[];

      final result = await client().uploadFile(
        nodeId: 'n',
        file: file,
        filename: 'clip.mp4',
        visibility: 'public',
        onProgress: (sent, total) {
          expect(total, bytes.length);
          progress.add(sent);
        },
      );

      expect(result.cid, 'bafy');
      expect(reservation!['sha256'], sha256.convert(bytes).toString());
      expect(reservation!['size_bytes'], bytes.length);
      expect(uploaded, bytes);
      expect(progress.last, bytes.length);
      expect(progress, orderedEquals([...progress]..sort()));
    });

    test('a slow but moving upload outlives the stall timeout', () async {
      GatewayHttp.uploadStallTimeout = const Duration(seconds: 1);
      const total = 24 * 1024 * 1024;
      handler = (request) async {
        var received = 0;
        var sincePause = 0;
        final done = Completer<void>();
        late StreamSubscription<List<int>> subscription;
        subscription = request.listen(
          (chunk) {
            received += chunk.length;
            sincePause += chunk.length;
            if (sincePause >= 4 * 1024 * 1024) {
              sincePause = 0;
              subscription.pause(
                Future<void>.delayed(const Duration(milliseconds: 250)),
              );
            }
          },
          onDone: done.complete,
          onError: done.completeError,
        );
        await done.future;
        request.response.write(jsonEncode({'received': received}));
        await request.response.close();
      };
      final stopwatch = Stopwatch()..start();
      final reply = await GatewayHttp.putBytes(
        base.resolve('/slow'),
        () => zeros(total),
        contentLength: total,
        contentType: 'application/octet-stream',
      );
      expect(reply['received'], total);
      expect(
        stopwatch.elapsed,
        greaterThan(GatewayHttp.uploadStallTimeout),
        reason: 'the upload should take longer than one stall window',
      );
    });

    test('an upload that stops moving fails after the stall timeout', () async {
      GatewayHttp.uploadStallTimeout = const Duration(milliseconds: 800);
      final silent = await _SilentServer.start();
      addTearDown(silent.close);
      const total = 512 * 1024 * 1024;
      final stopwatch = Stopwatch()..start();
      await expectLater(
        GatewayHttp.putBytes(
          Uri.parse('http://127.0.0.1:${silent.port}/stalled'),
          () => zeros(total),
          contentLength: total,
          contentType: 'application/octet-stream',
        ),
        throwsA(
          isA<GatewayException>().having(
            (e) => e.message,
            'message',
            contains('stalled'),
          ),
        ),
      );
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 20)));
    });

    test('cancel stops an upload at once', () async {
      final silent = await _SilentServer.start();
      addTearDown(silent.close);
      const total = 512 * 1024 * 1024;
      final cancel = GatewayTransferCancel();
      var started = false;
      final upload = GatewayHttp.putBytes(
        Uri.parse('http://127.0.0.1:${silent.port}/cancel'),
        () => zeros(total),
        contentLength: total,
        contentType: 'application/octet-stream',
        cancel: cancel,
        onProgress: (sent) {
          if (!started) {
            started = true;
            Timer(const Duration(milliseconds: 50), cancel.cancel);
          }
        },
      );
      await expectLater(
        upload.timeout(const Duration(seconds: 10)),
        throwsA(
          isA<GatewayException>().having(
            (e) => e.errorCode,
            'errorCode',
            GatewayTransferCancel.code,
          ),
        ),
      );
    });
  });

  group('DR-06 downloads', () {
    DropGatewayFile gatewayFile({String visibility = 'public'}) =>
        DropGatewayFile.fromJson({
          'id': 'file-1',
          'filename': 'notes.txt',
          'size_bytes': 5,
          'visibility': visibility,
          'cid': 'bafycid',
        });

    test('workspace files come from the authenticated endpoint', () async {
      handler = (request) async {
        request.response.write('hello');
        await request.response.close();
      };
      final temp = await client().downloadFile(gatewayFile());
      expect(await temp.readAsString(), 'hello');
      expect(requests.map((r) => r.uri.path), [
        '/api/v2/drop/files/file-1/content',
      ]);
      expect(
        requests.single.headers.value(HttpHeaders.authorizationHeader),
        'Bearer session-token',
      );
    });

    test('public files fall back to IPFS when the gateway refuses', () async {
      handler = (request) async {
        if (request.uri.path.startsWith('/ipfs/')) {
          request.response.write('hello');
        } else {
          request.response.statusCode = HttpStatus.forbidden;
          request.response.write('{"error":"not allowed"}');
        }
        await request.response.close();
      };
      final temp = await client().downloadFile(gatewayFile());
      expect(await temp.readAsString(), 'hello');
      expect(requests.map((r) => r.uri.path), [
        '/api/v2/drop/files/file-1/content',
        '/ipfs/bafycid',
      ]);
      expect(
        requests.last.headers.value(HttpHeaders.authorizationHeader),
        isNull,
      );
    });

    test('a private file never goes to the public IPFS gateway', () async {
      handler = (request) async {
        request.response.statusCode = HttpStatus.badGateway;
        request.response.write('{"error":"node download failed"}');
        await request.response.close();
      };
      await expectLater(
        client().downloadFile(gatewayFile(visibility: 'private')),
        throwsA(isA<GatewayException>()),
      );
      expect(
        requests.map((r) => r.uri.path),
        isNot(contains(startsWith('/ipfs/'))),
      );
      expect(Directory('${dir.path}/staging').listSync(), isEmpty);
    });
  });

  group('DR-07 encrypted downloads', () {
    final key = Uint8List.fromList(List<int>.generate(32, (i) => i * 7));
    final nonce = Uint8List.fromList(List<int>.generate(12, (i) => 200 - i));
    final plaintext = Uint8List.fromList(
      List<int>.generate(2 * 1024 * 1024 + 333, (i) => (i * 31) % 256),
    );
    late Uint8List ciphertext;

    setUp(() {
      final cipher = GCMBlockCipher(AESEngine())
        ..init(
          true,
          AEADParameters(KeyParameter(key), 128, nonce, Uint8List(0)),
        );
      ciphertext = cipher.process(plaintext);
      handler = (request) async {
        request.response.add(ciphertext);
        await request.response.close();
      };
    });

    DropGatewayFile encryptedFile() => DropGatewayFile.fromJson({
      'id': 'file-2',
      'filename': 'secret.bin',
      'size_bytes': ciphertext.length,
      'visibility': 'private',
      'encrypted': true,
      'encryption_metadata': {'iv': base64Encode(nonce)},
    });

    test('decrypts in chunks and leaves no ciphertext behind', () async {
      final staging = Directory('${dir.path}/staging');
      final result = await client().downloadFile(
        encryptedFile(),
        encryptionKey: base64Encode(key),
      );
      expect(await result.readAsBytes(), plaintext);
      expect(staging.listSync().map((e) => e.path), [result.path]);
      await result.delete();
      expect(staging.listSync(), isEmpty);
    });

    test('a wrong key leaves nothing in the cache', () async {
      final wrongKey = base64Encode(Uint8List(32));
      await expectLater(
        client().downloadFile(encryptedFile(), encryptionKey: wrongKey),
        throwsA(
          isA<GatewayException>().having(
            (e) => e.message,
            'message',
            startsWith('Decryption failed'),
          ),
        ),
      );
      expect(Directory('${dir.path}/staging').listSync(), isEmpty);
    });
  });
}

/// Accepts connections and never reads from them, so a client's upload fills
/// the socket buffers and then stops moving.
class _SilentServer {
  _SilentServer._(this._socket);

  final ServerSocket _socket;
  final List<Socket> _clients = [];

  int get port => _socket.port;

  static Future<_SilentServer> start() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final server = _SilentServer._(socket);
    socket.listen((client) {
      server._clients.add(client);
      // Listen and pause at once so nothing is read.
      client.listen((_) {}, onError: (_) {}).pause();
    });
    return server;
  }

  Future<void> close() async {
    for (final client in _clients) {
      client.destroy();
    }
    await _socket.close();
  }
}
