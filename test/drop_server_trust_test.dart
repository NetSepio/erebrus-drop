import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:erebrus_drop/core/drop_models.dart';
import 'package:erebrus_drop/server/drop_server.dart';
import 'package:flutter_test/flutter_test.dart';

const _password = 'correct horse';

void main() {
  late Directory root;
  late DropServer server;
  late String baseUrl;

  Future<void> start({
    RoomPermission permission = RoomPermission.fullAccess,
    String? password,
  }) async {
    root = await Directory.systemTemp.createTemp('erebrus_trust_');
    await File('${root.path}/song.mp3').writeAsString('id3');
    await File(
      '${root.path}/page.html',
    ).writeAsString('<script>alert(sessionStorage.dropToken)</script>');
    await File('${root.path}/drawing.svg').writeAsString('<svg/>');
    await Directory('${root.path}/Albums').create();
    server = DropServer();
    final session = await server.startForTesting(
      rootDirectory: root,
      permission: permission,
      password: password,
    );
    baseUrl = session.baseUrl;
  }

  tearDown(() async {
    await server.stop();
    if (await root.exists()) await root.delete(recursive: true);
  });

  group('DR-01 server-to-server routes', () {
    test('pull and push are gone and never reach out', () async {
      await start();
      final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var outbound = 0;
      target.listen((request) async {
        outbound++;
        request.response.write('secret');
        await request.response.close();
      });
      addTearDown(() => target.close(force: true));
      final targetUrl = 'http://127.0.0.1:${target.port}';

      final pull = await _send('POST', '$baseUrl/api/server/pull', {
        'sourceBaseUrl': '$targetUrl/api/tags?x=',
        'item': {'id': 'x', 'name': 'loot.txt', 'type': 'file'},
      });
      final push = await _send('POST', '$baseUrl/api/server/push', {
        'targetBaseUrl': targetUrl,
        'itemId': _id('/song.mp3'),
      });

      expect(pull.status, HttpStatus.notFound);
      expect(push.status, HttpStatus.notFound);
      expect(outbound, 0);
      expect(File('${root.path}/loot.txt').existsSync(), isFalse);
      final room = jsonDecode((await _send('GET', '$baseUrl/api/room')).body);
      expect((room as Map)['capabilities']['serverToServer'], isFalse);
    });
  });

  group('DR-02 password and body limits', () {
    test('rooms refuse passwords shorter than the minimum', () async {
      expect(DropServer.passwordProblem(''), contains('Enter'));
      expect(DropServer.passwordProblem('1234567'), contains('8 characters'));
      expect(DropServer.passwordProblem('12345678'), isNull);
      root = await Directory.systemTemp.createTemp('erebrus_trust_');
      server = DropServer();
      await expectLater(
        server.startForTesting(rootDirectory: root, password: 'short'),
        throwsStateError,
      );
      expect(server.isRunning, isFalse);
    });

    test('login rejects an oversized body before reading it', () async {
      await start(password: _password);
      final reply = await _rawRequest(
        Uri.parse(baseUrl).port,
        'POST /api/auth/login HTTP/1.1\r\n'
        'Host: localhost\r\n'
        'Content-Type: application/json\r\n'
        'Content-Length: ${8 * 1024 * 1024 * 1024}\r\n\r\n',
      );
      expect(reply, startsWith('HTTP/1.1 413'));
    });

    test('login stops reading a chunked body past the cap', () async {
      await start(password: _password);
      final chunk = 'x' * (70 * 1024);
      // The body never ends: a server that read it all would never answer,
      // and _rawRequest would time out.
      final reply = await _rawRequest(
        Uri.parse(baseUrl).port,
        'POST /api/auth/login HTTP/1.1\r\n'
        'Host: localhost\r\n'
        'Content-Type: application/json\r\n'
        'Transfer-Encoding: chunked\r\n\r\n'
        '${chunk.length.toRadixString(16)}\r\n$chunk\r\n',
      );
      // The host hangs up with unread bytes in flight, so the client may see
      // a reset instead of the 413.
      if (reply.isNotEmpty) expect(reply, startsWith('HTTP/1.1 413'));
      final room = await _send('GET', '$baseUrl/api/room');
      expect(room.status, HttpStatus.ok);
    });

    test('the password check does not block other requests', () async {
      await start(password: _password);
      final order = <String>[];
      final login = _send('POST', '$baseUrl/api/auth/login', {
        'password': _password,
      }).then((reply) => order.add('login ${reply.status}'));
      // Give the login a head start so its PBKDF2 run is under way.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final room = _send(
        'GET',
        '$baseUrl/api/room',
      ).then((reply) => order.add('room ${reply.status}'));
      await Future.wait([login, room]);
      expect(order, ['room 200', 'login 200']);
    });

    test(
      'wrong passwords back off per address, even for the right one',
      () async {
        await start(password: _password);
        // Verified once, a WebDAV credential is remembered and skips the check.
        final dav = await _send('PROPFIND', '$baseUrl/dav/', null, {
          'Depth': '0',
          'Authorization': _basic(_password),
        });
        expect(dav.status, 207);

        for (var i = 0; i < 5; i++) {
          final wrong = await _send('POST', '$baseUrl/api/auth/login', {
            'password': 'guess-$i-guess',
          });
          expect(wrong.status, HttpStatus.unauthorized, reason: 'attempt $i');
        }
        final locked = await _send('POST', '$baseUrl/api/auth/login', {
          'password': _password,
        });
        expect(locked.status, HttpStatus.tooManyRequests);
        expect(int.parse(locked.headers.value('retry-after')!), greaterThan(0));

        final davGuess = await _send('PROPFIND', '$baseUrl/dav/', null, {
          'Depth': '0',
          'Authorization': _basic('wrong-password'),
        });
        expect(davGuess.status, HttpStatus.tooManyRequests);

        final davCached = await _send('PROPFIND', '$baseUrl/dav/', null, {
          'Depth': '0',
          'Authorization': _basic(_password),
        });
        expect(davCached.status, 207);
      },
    );

    test('a burst of parallel guesses is cut off', () async {
      await start(password: _password);
      final replies = await Future.wait([
        for (var i = 0; i < 12; i++)
          _send('POST', '$baseUrl/api/auth/login', {'password': 'guess-$i'}),
      ]);
      final statuses = replies.map((reply) => reply.status).toList();
      expect(
        statuses.where((status) => status == HttpStatus.unauthorized).length,
        5,
        reason: '$statuses',
      );
      expect(
        statuses.where((status) => status == HttpStatus.tooManyRequests),
        hasLength(7),
      );
    });

    test('the right password still logs in', () async {
      await start(password: _password);
      final reply = await _send('POST', '$baseUrl/api/auth/login', {
        'password': _password,
      });
      expect(reply.status, HttpStatus.ok);
      final token = (jsonDecode(reply.body) as Map)['token'] as String;
      final files = await _send('GET', '$baseUrl/api/files?path=%2F', null, {
        'Authorization': 'Bearer $token',
      });
      expect(files.status, HttpStatus.ok);
    });
  });

  group('DR-03 streaming and inline content', () {
    test('media-only rooms list and stream media, nothing else', () async {
      await start(permission: RoomPermission.mediaStreamingOnly);
      const formats = {
        'song.FLAC': 'audio/flac',
        'song.opus': 'audio/ogg',
        'film.mkv': 'video/x-matroska',
      };
      for (final name in formats.keys) {
        await File('${root.path}/$name').writeAsString('media');
      }
      final listing = await _send('GET', '$baseUrl/api/files?path=%2F');
      final names = ((jsonDecode(listing.body) as Map)['items'] as List)
          .map((item) => (item as Map)['name'])
          .toList();
      expect(names, unorderedEquals(['Albums', 'song.mp3', ...formats.keys]));
      for (final entry in formats.entries) {
        final result = await _send(
          'GET',
          '$baseUrl/api/files/${_id('/${entry.key}')}/stream',
        );
        expect(result.status, HttpStatus.ok);
        expect(result.headers.contentType?.mimeType, entry.value);
      }

      final song = await _send(
        'GET',
        '$baseUrl/api/files/${_id('/song.mp3')}/stream',
      );
      expect(song.status, HttpStatus.ok);
      expect(song.body, 'id3');
      expect(song.headers.value('content-disposition'), isNull);
      expect(song.headers.value('x-content-type-options'), 'nosniff');
      expect(song.headers.value('content-security-policy'), 'sandbox');

      for (final path in ['/page.html', '/drawing.svg']) {
        final stream = await _send(
          'GET',
          '$baseUrl/api/files/${_id(path)}/stream',
        );
        expect(stream.status, HttpStatus.forbidden, reason: path);
        expect(stream.body, isNot(contains('script')));
        final download = await _send(
          'GET',
          '$baseUrl/api/files/${_id(path)}/download',
        );
        expect(download.status, HttpStatus.forbidden, reason: path);
      }
      final propfind = await _send('PROPFIND', '$baseUrl/dav/', null, {
        'Depth': '1',
      });
      expect(propfind.body, contains('song.mp3'));
      expect(propfind.body, isNot(contains('page.html')));
    });

    test('HTML and SVG are never served inline', () async {
      await start();
      final stream = await _send(
        'GET',
        '$baseUrl/api/files/${_id('/page.html')}/stream',
      );
      expect(stream.status, HttpStatus.forbidden);

      final download = await _send(
        'GET',
        '$baseUrl/api/files/${_id('/page.html')}/download',
      );
      expect(download.status, HttpStatus.ok);
      expect(
        download.headers.value('content-disposition'),
        startsWith('attachment'),
      );
      expect(download.headers.value('content-security-policy'), 'sandbox');
      expect(download.headers.value('x-content-type-options'), 'nosniff');

      for (final name in ['page.html', 'drawing.svg']) {
        final dav = await _send('GET', '$baseUrl/dav/$name');
        expect(dav.status, HttpStatus.ok, reason: name);
        expect(
          dav.headers.value('content-disposition'),
          startsWith('attachment'),
          reason: name,
        );
        expect(dav.headers.value('content-security-policy'), 'sandbox');
      }
      final davSong = await _send('GET', '$baseUrl/dav/song.mp3');
      expect(davSong.headers.value('content-disposition'), isNull);

      final api = await _send('GET', '$baseUrl/api/room');
      expect(api.headers.value('x-content-type-options'), 'nosniff');
    });
  });

  group('DR-11 error bodies', () {
    test('errors do not reveal host paths', () async {
      await start();
      await File('${root.path}/a.txt').writeAsString('a');
      await Directory('${root.path}/b/inner').create(recursive: true);
      final reply = await _send(
        'PATCH',
        '$baseUrl/api/files/${_id('/a.txt')}',
        {'name': 'b'},
      );
      expect(reply.status, greaterThanOrEqualTo(400));
      final json = jsonDecode(reply.body) as Map;
      expect(json.keys, ['error']);
      expect(reply.body, isNot(contains(root.path)));
      expect(reply.body, isNot(contains(root.resolveSymbolicLinksSync())));
    });
  });
}

String _id(String path) =>
    base64Url.encode(utf8.encode(path)).replaceAll('=', '');

String _basic(String password) =>
    'Basic ${base64.encode(utf8.encode('guest:$password'))}';

Future<({int status, HttpHeaders headers, String body})> _send(
  String method,
  String url, [
  Map<String, Object?>? json,
  Map<String, String>? headers,
]) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(method, Uri.parse(url));
    headers?.forEach(request.headers.set);
    if (json != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(json));
    }
    final response = await request.close();
    return (
      status: response.statusCode,
      headers: response.headers,
      body: await utf8.decoder.bind(response).join(),
    );
  } finally {
    client.close(force: true);
  }
}

/// Sends [head] on a raw socket and returns whatever the server answers
/// before it closes the connection.
Future<String> _rawRequest(int port, String head) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  final reply = StringBuffer();
  final done = Completer<void>();
  socket.listen(
    (data) => reply.write(utf8.decode(data, allowMalformed: true)),
    onError: (_) {
      if (!done.isCompleted) done.complete();
    },
    onDone: () {
      if (!done.isCompleted) done.complete();
    },
  );
  try {
    socket.write(head);
    await socket.flush();
  } on SocketException {
    // The server may hang up before the whole request is written.
  }
  await done.future.timeout(const Duration(seconds: 10));
  socket.destroy();
  return reply.toString();
}
