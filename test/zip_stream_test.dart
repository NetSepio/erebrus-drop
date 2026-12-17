import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:erebrus_drop/server/drop_server.dart';
import 'package:erebrus_drop/server/zip_stream.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Desktop folder access needs the services binding; the test binding fakes
  // HttpClient, so restore the real one for talking to the local server.
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  final files = <String, List<int>>{
    'Trip/notes.txt': utf8.encode('hello from the trip'),
    'Trip/empty.bin': <int>[],
    'Trip/Fotos/café ☕.jpg': List<int>.generate(70000, (i) => (i * 7) % 256),
    'Trip/Fotos/big.raw': List<int>.generate(300000, (i) => (i * 13) % 251),
  };

  Stream<ZipStreamEntry> entries() => Stream.fromIterable([
    for (final entry in files.entries)
      ZipStreamEntry(
        path: entry.key,
        expectedSize: entry.value.length,
        // Split into uneven chunks, as a file reader would.
        open: () => Stream.fromIterable([
          for (var i = 0; i < entry.value.length; i += 40000)
            entry.value.sublist(
              i,
              i + 40000 > entry.value.length ? entry.value.length : i + 40000,
            ),
        ]),
      ),
  ]);

  Future<Uint8List> collect(Stream<List<int>> stream) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  test('a streamed ZIP has every file with the right CRC', () async {
    final zip = _ZipReader(await collect(zipStream(entries())));
    expect(zip.usesZip64, isFalse);
    expect(zip.entries.keys, files.keys);
    for (final entry in files.entries) {
      expect(zip.entries[entry.key], entry.value, reason: entry.key);
    }
    _dump('classic.zip', zip.bytes);
  });

  test('ZIP64 records are written past the threshold', () async {
    // A 1 KiB threshold puts the big files, their offsets and the central
    // directory past it, which is what a 4 GiB bundle looks like.
    final zip = _ZipReader(
      await collect(zipStream(entries(), zip64Threshold: 1024)),
    );
    expect(zip.usesZip64, isTrue);
    expect(zip.zip64Entries, containsAll(['Trip/Fotos/big.raw']));
    expect(zip.entries.keys, files.keys);
    for (final entry in files.entries) {
      expect(zip.entries[entry.key], entry.value, reason: entry.key);
    }
    _dump('zip64.zip', zip.bytes);
  });

  test('a file that cannot be read stops the archive', () async {
    final failing = Stream.fromIterable([
      ZipStreamEntry(
        path: 'a.txt',
        open: () => Stream<List<int>>.error(const FileSystemException('gone')),
      ),
    ]);
    await expectLater(
      collect(zipStream(failing)),
      throwsA(isA<FileSystemException>()),
    );
  });

  group('DR-10 room bundles', () {
    late Directory root;
    late DropServer server;
    late String baseUrl;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('erebrus_zip_');
      for (final entry in files.entries) {
        final file = File('${root.path}/${entry.key}');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(entry.value);
      }
    });

    tearDown(() async {
      debugDefaultTargetPlatformOverride = null;
      server.zip64ThresholdForTesting = 0xffffffff;
      await server.stop();
      if (await root.exists()) await root.delete(recursive: true);
    });

    Future<Uint8List> download(String query) async {
      final client = HttpClient();
      try {
        final request = await client.getUrl(
          Uri.parse('$baseUrl/api/files/bundle?$query'),
        );
        final response = await request.close();
        expect(response.statusCode, HttpStatus.ok);
        expect(response.headers.contentType?.mimeType, 'application/zip');
        expect(
          response.headers.value(HttpHeaders.contentDisposition),
          contains('attachment'),
        );
        return await collect(response);
      } finally {
        client.close(force: true);
      }
    }

    for (final hostFolder in [false, true]) {
      final label = hostFolder ? 'a selected Drop folder' : 'app storage';
      test('a folder from $label streams as a valid ZIP', () async {
        // A selected folder is read in place on desktop hosts.
        debugDefaultTargetPlatformOverride = hostFolder
            ? TargetPlatform.macOS
            : null;
        server = DropServer();
        final session = await server.startForTesting(
          rootDirectory: root,
          hostFolderUri: hostFolder ? root.uri.toString() : null,
        );
        baseUrl = session.baseUrl;
        final zip = _ZipReader(await download('id=${_id('/Trip')}&name=trip'));
        expect(zip.entries.keys.toSet(), files.keys.toSet());
        for (final entry in files.entries) {
          expect(zip.entries[entry.key], entry.value, reason: entry.key);
        }
      });
    }

    test('a bundle past the ZIP64 threshold stays valid', () async {
      server = DropServer();
      final session = await server.startForTesting(rootDirectory: root);
      baseUrl = session.baseUrl;
      server.zip64ThresholdForTesting = 4096;
      final zip = _ZipReader(
        await download(
          'id=${_id('/Trip/Fotos')}&id=${_id('/Trip/notes.txt')}&name=b',
        ),
      );
      expect(zip.usesZip64, isTrue);
      expect(zip.entries.keys.toSet(), {
        'Fotos/café ☕.jpg',
        'Fotos/big.raw',
        'notes.txt',
      });
      expect(zip.entries['Fotos/big.raw'], files['Trip/Fotos/big.raw']);
      _dump('room-zip64.zip', zip.bytes);
    });
  });
}

String _id(String path) =>
    base64Url.encode(utf8.encode(path)).replaceAll('=', '');

/// Set ZIP_STREAM_TEST_DUMP to a folder to keep the archives for checking
/// with other tools (`unzip -t`, `python3 -m zipfile -t`).
void _dump(String name, Uint8List bytes) {
  final folder = Platform.environment['ZIP_STREAM_TEST_DUMP'];
  if (folder != null) File('$folder/$name').writeAsBytesSync(bytes);
}

/// Reads a ZIP the way unzip does: from the end of central directory record,
/// through ZIP64 records when present, to each local header and its data.
/// Checks every CRC and that each data descriptor matches the directory.
class _ZipReader {
  _ZipReader(this.bytes) {
    final data = ByteData.sublistView(bytes);
    var eocd = bytes.length - 22;
    while (eocd >= 0 && data.getUint32(eocd, Endian.little) != 0x06054b50) {
      eocd--;
    }
    if (eocd < 0) throw const FormatException('No end record');
    var count = data.getUint16(eocd + 10, Endian.little);
    var centralSize = data.getUint32(eocd + 12, Endian.little);
    var centralOffset = data.getUint32(eocd + 16, Endian.little);
    final locator = eocd - 20;
    if (locator >= 0 && data.getUint32(locator, Endian.little) == 0x07064b50) {
      usesZip64 = true;
      final record = data.getUint64(locator + 8, Endian.little);
      expect(data.getUint32(record, Endian.little), 0x06064b50);
      count = data.getUint64(record + 32, Endian.little);
      centralSize = data.getUint64(record + 40, Endian.little);
      centralOffset = data.getUint64(record + 48, Endian.little);
    }
    var at = centralOffset;
    for (var i = 0; i < count; i++) {
      expect(data.getUint32(at, Endian.little), 0x02014b50);
      final flags = data.getUint16(at + 8, Endian.little);
      expect(flags & 0x0808, 0x0808, reason: 'descriptor + UTF-8 flags');
      final crc = data.getUint32(at + 16, Endian.little);
      var compressed = data.getUint32(at + 20, Endian.little);
      var size = data.getUint32(at + 24, Endian.little);
      final nameLength = data.getUint16(at + 28, Endian.little);
      final extraLength = data.getUint16(at + 30, Endian.little);
      final commentLength = data.getUint16(at + 32, Endian.little);
      var offset = data.getUint32(at + 42, Endian.little);
      final name = utf8.decode(bytes.sublist(at + 46, at + 46 + nameLength));
      var extra = at + 46 + nameLength;
      final extraEnd = extra + extraLength;
      while (extra < extraEnd) {
        final id = data.getUint16(extra, Endian.little);
        final length = data.getUint16(extra + 2, Endian.little);
        if (id == 0x0001) {
          zip64Entries.add(name);
          var field = extra + 4;
          if (size == 0xffffffff) {
            size = data.getUint64(field, Endian.little);
            field += 8;
          }
          if (compressed == 0xffffffff) {
            compressed = data.getUint64(field, Endian.little);
            field += 8;
          }
          if (offset == 0xffffffff) {
            offset = data.getUint64(field, Endian.little);
          }
        }
        extra += 4 + length;
      }
      expect(compressed, size, reason: 'stored entries');
      expect(data.getUint32(offset, Endian.little), 0x04034b50);
      final localNameLength = data.getUint16(offset + 26, Endian.little);
      final localExtraLength = data.getUint16(offset + 28, Endian.little);
      final localZip64 = localExtraLength > 0;
      final start = offset + 30 + localNameLength + localExtraLength;
      final content = bytes.sublist(start, start + size);
      expect(_crc32(content), crc, reason: '$name CRC');
      final descriptor = start + size;
      expect(data.getUint32(descriptor, Endian.little), 0x08074b50);
      expect(data.getUint32(descriptor + 4, Endian.little), crc);
      final described = localZip64
          ? data.getUint64(descriptor + 8, Endian.little)
          : data.getUint32(descriptor + 8, Endian.little);
      expect(described, size, reason: '$name descriptor size');
      entries[name] = content;
      at = extraEnd + commentLength;
    }
    expect(at - centralOffset, centralSize);
  }

  final Uint8List bytes;
  final Map<String, List<int>> entries = <String, List<int>>{};
  final Set<String> zip64Entries = <String>{};
  bool usesZip64 = false;

  static int _crc32(List<int> bytes) =>
      crc32Update(0xffffffff, Uint8List.fromList(bytes)) ^ 0xffffffff;
}
