import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

/// One file in a streamed ZIP.
class ZipStreamEntry {
  const ZipStreamEntry({
    required this.path,
    required this.open,
    this.expectedSize = -1,
  });

  /// Path inside the archive, with `/` separators.
  final String path;

  /// Opens the file's bytes. Whatever it acquires (a reader, a cached copy)
  /// is released when the stream ends or is cancelled.
  final Stream<List<int>> Function() open;

  /// The size the entry is expected to have, or -1 when unknown. Entries that
  /// may reach the ZIP64 threshold get ZIP64 local headers.
  final int expectedSize;
}

/// Streams a stored (uncompressed) ZIP archive, reading each file once.
///
/// Each entry is written with a data descriptor, so its CRC-32 and size
/// follow its bytes and nothing has to be staged on disk first. ZIP64
/// records are used for any size, offset or entry count over the classic
/// limits, so archives over 4 GiB stay valid. CRC-32 runs on a worker
/// isolate so a large bundle does not stall the UI.
///
/// [zip64Threshold] lowers the point where ZIP64 records start; tests use it
/// to exercise ZIP64 without writing 4 GiB.
Stream<List<int>> zipStream(
  Stream<ZipStreamEntry> entries, {
  int zip64Threshold = _max32,
}) async* {
  final crc = await _Crc32Worker.start();
  final records = <_CentralRecord>[];
  var offset = 0;
  try {
    await for (final entry in entries) {
      final name = _normalizePath(entry.path);
      if (name.isEmpty) continue;
      final nameBytes = utf8.encode(name);
      final localZip64 =
          entry.expectedSize < 0 || entry.expectedSize >= zip64Threshold;
      final headerOffset = offset;
      final header = _localHeader(nameBytes, zip64: localZip64);
      offset += header.length;
      yield header;

      var size = 0;
      await for (final chunk in entry.open()) {
        if (chunk.isEmpty) continue;
        crc.add(chunk);
        size += chunk.length;
        offset += chunk.length;
        yield chunk;
      }
      final value = await crc.finish();
      final descriptor = _dataDescriptor(value, size, zip64: localZip64);
      offset += descriptor.length;
      yield descriptor;
      records.add(
        _CentralRecord(
          nameBytes: nameBytes,
          crc32: value,
          size: size,
          offset: headerOffset,
        ),
      );
    }

    final centralStart = offset;
    for (final record in records) {
      final header = _centralHeader(record, zip64Threshold);
      offset += header.length;
      yield header;
    }
    final centralSize = offset - centralStart;
    final zip64 =
        records.length >= _max16 ||
        centralSize >= zip64Threshold ||
        centralStart >= zip64Threshold;
    if (zip64) {
      final zip64EndOffset = offset;
      yield _zip64EndRecord(records.length, centralSize, centralStart);
      yield _zip64EndLocator(zip64EndOffset);
    }
    yield _endRecord(
      records.length,
      centralSize,
      centralStart,
      zip64: zip64,
      zip64Threshold: zip64Threshold,
    );
  } finally {
    crc.close();
  }
}

const int _max16 = 0xffff;
const int _max32 = 0xffffffff;

/// General purpose flags: bit 3 (sizes in a data descriptor) and bit 11
/// (UTF-8 names).
const int _flags = 0x0808;

String _normalizePath(String path) => path
    .replaceAll('\\', '/')
    .split('/')
    .where((part) => part.trim().isNotEmpty && part != '.' && part != '..')
    .join('/');

class _CentralRecord {
  const _CentralRecord({
    required this.nameBytes,
    required this.crc32,
    required this.size,
    required this.offset,
  });

  final List<int> nameBytes;
  final int crc32;
  final int size;
  final int offset;
}

Uint8List _localHeader(List<int> nameBytes, {required bool zip64}) {
  final extraLength = zip64 ? 20 : 0;
  final bytes = Uint8List(30 + nameBytes.length + extraLength);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, 0x04034b50, Endian.little);
  data.setUint16(4, zip64 ? 45 : 20, Endian.little);
  data.setUint16(6, _flags, Endian.little);
  data.setUint16(8, 0, Endian.little); // stored
  data.setUint16(10, 0, Endian.little);
  data.setUint16(12, 0x21, Endian.little); // 1980-01-01
  // CRC and sizes are zero here and follow in the data descriptor.
  data.setUint32(14, 0, Endian.little);
  data.setUint32(18, zip64 ? _max32 : 0, Endian.little);
  data.setUint32(22, zip64 ? _max32 : 0, Endian.little);
  data.setUint16(26, nameBytes.length, Endian.little);
  data.setUint16(28, extraLength, Endian.little);
  bytes.setRange(30, 30 + nameBytes.length, nameBytes);
  if (zip64) {
    final extra = 30 + nameBytes.length;
    data.setUint16(extra, 0x0001, Endian.little);
    data.setUint16(extra + 2, 16, Endian.little);
    // Both sizes are zero; the descriptor carries the real ones.
  }
  return bytes;
}

Uint8List _dataDescriptor(int crc, int size, {required bool zip64}) {
  final bytes = Uint8List(zip64 ? 24 : 16);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, 0x08074b50, Endian.little);
  data.setUint32(4, crc, Endian.little);
  if (zip64) {
    data.setUint64(8, size, Endian.little);
    data.setUint64(16, size, Endian.little);
  } else {
    data.setUint32(8, size, Endian.little);
    data.setUint32(12, size, Endian.little);
  }
  return bytes;
}

Uint8List _centralHeader(_CentralRecord record, int zip64Threshold) {
  final bigSize = record.size >= zip64Threshold;
  final bigOffset = record.offset >= zip64Threshold;
  final extraValues = [
    if (bigSize) record.size, // uncompressed
    if (bigSize) record.size, // compressed
    if (bigOffset) record.offset,
  ];
  final extraLength = extraValues.isEmpty ? 0 : 4 + 8 * extraValues.length;
  final zip64 = extraValues.isNotEmpty;
  final nameBytes = record.nameBytes;
  final bytes = Uint8List(46 + nameBytes.length + extraLength);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, 0x02014b50, Endian.little);
  data.setUint16(4, zip64 ? 45 : 20, Endian.little); // made by
  data.setUint16(6, zip64 ? 45 : 20, Endian.little); // needed
  data.setUint16(8, _flags, Endian.little);
  data.setUint16(10, 0, Endian.little);
  data.setUint16(12, 0, Endian.little);
  data.setUint16(14, 0x21, Endian.little);
  data.setUint32(16, record.crc32, Endian.little);
  data.setUint32(20, bigSize ? _max32 : record.size, Endian.little);
  data.setUint32(24, bigSize ? _max32 : record.size, Endian.little);
  data.setUint16(28, nameBytes.length, Endian.little);
  data.setUint16(30, extraLength, Endian.little);
  data.setUint16(32, 0, Endian.little);
  data.setUint16(34, 0, Endian.little);
  data.setUint16(36, 0, Endian.little);
  data.setUint32(38, 0, Endian.little);
  data.setUint32(42, bigOffset ? _max32 : record.offset, Endian.little);
  bytes.setRange(46, 46 + nameBytes.length, nameBytes);
  if (zip64) {
    var at = 46 + nameBytes.length;
    data.setUint16(at, 0x0001, Endian.little);
    data.setUint16(at + 2, 8 * extraValues.length, Endian.little);
    at += 4;
    for (final value in extraValues) {
      data.setUint64(at, value, Endian.little);
      at += 8;
    }
  }
  return bytes;
}

Uint8List _zip64EndRecord(int count, int centralSize, int centralOffset) {
  final bytes = Uint8List(56);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, 0x06064b50, Endian.little);
  data.setUint64(4, 44, Endian.little); // size of the rest of this record
  data.setUint16(12, 45, Endian.little);
  data.setUint16(14, 45, Endian.little);
  data.setUint32(16, 0, Endian.little);
  data.setUint32(20, 0, Endian.little);
  data.setUint64(24, count, Endian.little);
  data.setUint64(32, count, Endian.little);
  data.setUint64(40, centralSize, Endian.little);
  data.setUint64(48, centralOffset, Endian.little);
  return bytes;
}

Uint8List _zip64EndLocator(int zip64EndOffset) {
  final bytes = Uint8List(20);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, 0x07064b50, Endian.little);
  data.setUint32(4, 0, Endian.little);
  data.setUint64(8, zip64EndOffset, Endian.little);
  data.setUint32(16, 1, Endian.little);
  return bytes;
}

Uint8List _endRecord(
  int count,
  int centralSize,
  int centralOffset, {
  required bool zip64,
  required int zip64Threshold,
}) {
  final bytes = Uint8List(22);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, 0x06054b50, Endian.little);
  data.setUint16(4, 0, Endian.little);
  data.setUint16(6, 0, Endian.little);
  final entries = zip64 && count >= _max16 ? _max16 : count;
  data.setUint16(8, entries, Endian.little);
  data.setUint16(10, entries, Endian.little);
  data.setUint32(
    12,
    zip64 && centralSize >= zip64Threshold ? _max32 : centralSize,
    Endian.little,
  );
  data.setUint32(
    16,
    zip64 && centralOffset >= zip64Threshold ? _max32 : centralOffset,
    Endian.little,
  );
  data.setUint16(20, 0, Endian.little);
  return bytes;
}

/// CRC-32 (IEEE) on a worker isolate. Chunks are posted in order and the
/// running value comes back once per file.
class _Crc32Worker {
  _Crc32Worker._(this._isolate, this._commands, this._replies);

  final Isolate _isolate;
  final SendPort _commands;
  final StreamIterator<Object?> _replies;

  static Future<_Crc32Worker> start() async {
    final replies = ReceivePort();
    final isolate = await Isolate.spawn(_crcWorkerMain, replies.sendPort);
    final iterator = StreamIterator<Object?>(replies);
    await iterator.moveNext();
    return _Crc32Worker._(isolate, iterator.current! as SendPort, iterator);
  }

  void add(List<int> chunk) {
    _commands.send(
      TransferableTypedData.fromList([
        chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
      ]),
    );
  }

  /// The CRC of everything added since the last call.
  Future<int> finish() async {
    _commands.send(null);
    await _replies.moveNext();
    return _replies.current! as int;
  }

  void close() {
    _isolate.kill(priority: Isolate.immediate);
    unawaited(_replies.cancel());
  }
}

void _crcWorkerMain(SendPort replies) {
  final commands = ReceivePort();
  replies.send(commands.sendPort);
  var crc = 0xffffffff;
  commands.listen((message) {
    if (message == null) {
      replies.send((crc ^ 0xffffffff) & 0xffffffff);
      crc = 0xffffffff;
      return;
    }
    final bytes = (message as TransferableTypedData)
        .materialize()
        .asUint8List();
    crc = crc32Update(crc, bytes);
  });
}

final Uint32List _crcTable = (() {
  final table = Uint32List(256);
  for (var index = 0; index < 256; index++) {
    var value = index;
    for (var bit = 0; bit < 8; bit++) {
      value = (value & 1) == 1 ? 0xedb88320 ^ (value >> 1) : value >> 1;
    }
    table[index] = value;
  }
  return table;
})();

/// Folds [bytes] into a running CRC-32 that starts at 0xffffffff.
int crc32Update(int crc, Uint8List bytes) {
  final table = _crcTable;
  var value = crc;
  for (var i = 0; i < bytes.length; i++) {
    value = table[(value ^ bytes[i]) & 0xff] ^ (value >> 8);
  }
  return value;
}
