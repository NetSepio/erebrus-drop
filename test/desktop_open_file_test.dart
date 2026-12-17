import 'dart:io';

import 'package:erebrus_drop/core/desktop_host_folder.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.erebrus.drop/network');
  late Directory dir;
  late List<MethodCall> calls;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('erebrus_open_');
    calls = [];
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test(
    'Windows opens a guest file through ShellExecuteW, not cmd start',
    () async {
      // `_safeName` keeps these characters; on a `cmd /c start` command line
      // the `&` would run `calc`.
      final file = File('${dir.path}${Platform.pathSeparator}x&calc^%PATH%');
      await file.writeAsString('payload');

      await DesktopHostFolder.openLocalFile(
        path: file.path,
        name: 'x&calc^%PATH%',
        mimeType: 'application/octet-stream',
      );
      await DesktopHostFolder.openFile(
        rootUri: dir.path,
        path: '/x&calc^%PATH%',
      );

      expect(calls.map((call) => call.method), ['openFile', 'openFile']);
      for (final call in calls) {
        final path = (call.arguments as Map)['path'] as String;
        expect(
          File(path).resolveSymbolicLinksSync(),
          file.resolveSymbolicLinksSync(),
        );
      }
    },
  );

  test('a failed shell open reaches the caller', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(
            code: 'OPEN_FILE_UNAVAILABLE',
            message: 'No app can open this file type.',
          );
        });
    final file = File('${dir.path}${Platform.pathSeparator}notes.unknown');
    await file.writeAsString('x');

    await expectLater(
      DesktopHostFolder.openLocalFile(
        path: file.path,
        name: 'notes.unknown',
        mimeType: 'application/octet-stream',
      ),
      throwsA(
        isA<PlatformException>().having(
          (e) => e.code,
          'code',
          'OPEN_FILE_UNAVAILABLE',
        ),
      ),
    );
  });
}
