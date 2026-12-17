import 'dart:async';

import 'package:erebrus_drop/features/gateway/gateway_workspace_loads.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a second load for the same workspace is skipped', () {
    final loads = GatewayWorkspaceLoads();
    final first = loads.begin(GatewayLoad.files);
    expect(first, isNotNull);
    expect(loads.begin(GatewayLoad.files), isNull);
    expect(loads.begin(GatewayLoad.nodes), isNotNull);
    loads.end(GatewayLoad.files, first!);
    expect(loads.isLoading(GatewayLoad.files), isFalse);
    expect(loads.begin(GatewayLoad.files), isNotNull);
  });

  test('switching workspace mid-fetch drops the old result', () async {
    final loads = GatewayWorkspaceLoads();
    var shown = <String>[];
    final workspaceA = Completer<List<String>>();
    final workspaceB = Completer<List<String>>();

    Future<void> refresh(Future<List<String>> fetch) async {
      final ticket = loads.begin(GatewayLoad.files);
      if (ticket == null) return;
      try {
        final files = await fetch;
        if (loads.isCurrent(ticket)) shown = files;
      } finally {
        loads.end(GatewayLoad.files, ticket);
      }
    }

    final a = refresh(workspaceA.future);
    // The user switches to workspace B while A's files are still loading.
    loads.switchWorkspace();
    expect(loads.isLoading(GatewayLoad.files), isFalse);
    final b = refresh(workspaceB.future);
    expect(loads.isLoading(GatewayLoad.files), isTrue);

    workspaceB.complete(['b.txt']);
    await b;
    workspaceA.complete(['a-secret.txt']);
    await a;

    expect(shown, ['b.txt']);
    expect(loads.isLoading(GatewayLoad.files), isFalse);
  });

  test('an old load ending does not clear a newer one', () {
    final loads = GatewayWorkspaceLoads();
    final old = loads.begin(GatewayLoad.nodes)!;
    loads.switchWorkspace();
    final current = loads.begin(GatewayLoad.nodes)!;
    loads.end(GatewayLoad.nodes, old);
    expect(loads.isLoading(GatewayLoad.nodes), isTrue);
    expect(loads.isCurrent(old), isFalse);
    expect(loads.isCurrent(current), isTrue);
  });
}
