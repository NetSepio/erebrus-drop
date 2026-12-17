import 'dart:async';
import 'dart:io';

import 'package:erebrus_drop/core/drop_models.dart';
import 'package:erebrus_drop/core/transfer_guard.dart';
import 'package:erebrus_drop/features/join/join_room_service.dart';
import 'package:erebrus_drop/server/drop_server.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // These tests talk to real loopback servers; the test binding would
  // otherwise answer every request with a 400.
  HttpOverrides.global = null;

  late Directory dir;
  late HttpServer host;
  late String baseUrl;
  late Future<void> Function(HttpRequest) handler;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('erebrus_join_transfer_');
    JoinRoomService.transferIdleTimeout = const Duration(milliseconds: 600);
    DropServer.pullIdleTimeout = const Duration(milliseconds: 600);
    host = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${host.port}';
    host.listen((request) => handler(request));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => dir.path,
        );
  });

  tearDown(() async {
    JoinRoomService.transferIdleTimeout = const Duration(seconds: 30);
    DropServer.pullIdleTimeout = const Duration(seconds: 30);
    await host.close(force: true);
    await DropServer().stop();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  final item = DropFileItem(
    id: 'file-1',
    name: 'movie.mp4',
    path: '/movie.mp4',
    type: 'file',
    sizeBytes: 4 * 1024 * 1024,
    createdAt: DateTime(2026),
    modifiedAt: DateTime(2026),
    mimeType: 'video/mp4',
    streamable: true,
  );

  /// Sends the headers and the first chunk, then goes quiet as a sleeping
  /// host would.
  Future<void> stallAfterFirstChunk(HttpRequest request) async {
    request.response.contentLength = item.sizeBytes;
    request.response.add(Uint8List(64 * 1024));
    await request.response.flush();
  }

  Directory staging() => Directory('${dir.path}/staging');

  group('DR-09 joined-room downloads', () {
    test('a host that stops sending fails the download', () async {
      handler = stallAfterFirstChunk;
      final stopwatch = Stopwatch()..start();
      await expectLater(
        JoinRoomService().downloadFile(
          baseUrl: baseUrl,
          token: 't',
          item: item,
          stagingDirectory: staging(),
        ),
        throwsA(
          isA<JoinRoomException>().having(
            (e) => e.message,
            'message',
            contains('stopped responding'),
          ),
        ),
      );
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 10)));
      expect(staging().listSync(), isEmpty);
    });

    test('a slow but steady download completes', () async {
      handler = (request) async {
        const chunks = 6;
        request.response.contentLength = chunks * 16 * 1024;
        for (var i = 0; i < chunks; i++) {
          request.response.add(Uint8List(16 * 1024));
          await request.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        await request.response.close();
      };
      int? saved;
      final result = await JoinRoomService().downloadFile(
        baseUrl: baseUrl,
        token: 't',
        item: item,
        stagingDirectory: staging(),
        saveDownload: (file) async {
          saved = await file.length();
          return const JoinedDownloadResult(name: 'movie.mp4', location: 'x');
        },
      );
      expect(result.name, 'movie.mp4');
      expect(saved, 6 * 16 * 1024);
    });

    test('cancel stops a download at once', () async {
      handler = stallAfterFirstChunk;
      JoinRoomService.transferIdleTimeout = const Duration(seconds: 30);
      final cancel = TransferCancel();
      final download = JoinRoomService().downloadFile(
        baseUrl: baseUrl,
        token: 't',
        item: item,
        cancel: cancel,
        stagingDirectory: staging(),
        onProgress: (received, total) => cancel.cancel(),
      );
      await expectLater(
        download.timeout(const Duration(seconds: 5)),
        throwsA(isA<TransferCancelledException>()),
      );
      expect(staging().listSync(), isEmpty);
    });
  });

  group('DR-09 joined-room uploads', () {
    test('a host that stops reading fails the upload', () async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final clients = <Socket>[];
      silent.listen((socket) {
        clients.add(socket);
        socket.listen((_) {}, onError: (_) {}).pause();
      });
      addTearDown(() async {
        for (final socket in clients) {
          socket.destroy();
        }
        await silent.close();
      });
      final file = File('${dir.path}/big.bin');
      final sink = file.openWrite();
      for (var i = 0; i < 64; i++) {
        sink.add(Uint8List(1024 * 1024));
      }
      await sink.close();

      await expectLater(
        JoinRoomService()
            .uploadFile(
              baseUrl: 'http://127.0.0.1:${silent.port}',
              token: 't',
              path: '/',
              file: file,
            )
            .timeout(const Duration(seconds: 10)),
        throwsA(
          isA<JoinRoomException>().having(
            (e) => e.message,
            'message',
            contains('stopped responding'),
          ),
        ),
      );
    });

    test('cancel stops an upload at once', () async {
      handler = (request) async {
        // Read nothing; the client fills the socket and waits.
      };
      JoinRoomService.transferIdleTimeout = const Duration(seconds: 30);
      final file = File('${dir.path}/big.bin');
      final sink = file.openWrite();
      for (var i = 0; i < 64; i++) {
        sink.add(Uint8List(1024 * 1024));
      }
      await sink.close();
      final cancel = TransferCancel();
      Timer(const Duration(milliseconds: 300), cancel.cancel);
      await expectLater(
        JoinRoomService()
            .uploadFile(
              baseUrl: baseUrl,
              token: 't',
              path: '/',
              file: file,
              cancel: cancel,
            )
            .timeout(const Duration(seconds: 5)),
        throwsA(isA<TransferCancelledException>()),
      );
    });
  });

  group('DR-09 pulling into the live room', () {
    test('a room that stops sending fails the pull', () async {
      handler = stallAfterFirstChunk;
      final root = Directory('${dir.path}/room');
      await DropServer().startForTesting(rootDirectory: root);
      await expectLater(
        DropServer()
            .pullFileFromRoom(
              sourceBaseUrl: baseUrl,
              sourceToken: 't',
              item: item,
            )
            .timeout(const Duration(seconds: 10)),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('stopped responding'),
          ),
        ),
      );
      expect(root.listSync(), isEmpty);
    });

    test('cancel stops a pull', () async {
      handler = stallAfterFirstChunk;
      DropServer.pullIdleTimeout = const Duration(seconds: 30);
      final root = Directory('${dir.path}/room');
      await DropServer().startForTesting(rootDirectory: root);
      final cancel = TransferCancel();
      await expectLater(
        DropServer()
            .pullFileFromRoom(
              sourceBaseUrl: baseUrl,
              sourceToken: 't',
              item: item,
              cancel: cancel,
              onProgress: (received, total) => cancel.cancel(),
            )
            .timeout(const Duration(seconds: 5)),
        throwsA(isA<TransferCancelledException>()),
      );
      expect(root.listSync(), isEmpty);
    });
  });
}
