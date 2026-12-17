import 'package:erebrus_drop/features/gateway/gateway_sheets.dart';
import 'package:erebrus_drop/ui/theme/drop_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<bool?> confirm(
    WidgetTester tester,
    List<String> names,
    String button,
  ) async {
    bool? answer;
    await tester.pumpWidget(
      MaterialApp(
        theme: DropTheme.dark(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                answer = await confirmPublicGatewayUpload(
                  context,
                  fileNames: names,
                  nodeName: 'Acme private node',
                );
              },
              child: const Text('Upload'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Upload'));
    await tester.pumpAndSettle();
    expect(find.text('Upload publicly?'), findsOneWidget);
    expect(find.textContaining('Acme private node'), findsOneWidget);
    expect(find.textContaining('not encrypted'), findsOneWidget);
    await tester.tap(find.text(button));
    await tester.pumpAndSettle();
    return answer;
  }

  testWidgets('a gateway upload goes ahead only once confirmed', (
    tester,
  ) async {
    expect(await confirm(tester, ['tax.pdf'], 'Upload publicly'), isTrue);
    expect(find.text('Upload publicly?'), findsNothing);
  });

  testWidgets('cancelling keeps the files on the device', (tester) async {
    expect(await confirm(tester, ['a.jpg', 'b.jpg'], 'Cancel'), isFalse);
  });

  testWidgets('a batch is named by its size', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: DropTheme.dark(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => confirmPublicGatewayUpload(
                context,
                fileNames: const ['a.jpg', 'b.jpg', 'c.jpg'],
                nodeName: 'Node',
              ),
              child: const Text('Upload'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Upload'));
    await tester.pumpAndSettle();
    expect(find.textContaining('3 files will be pinned'), findsOneWidget);
  });
}
