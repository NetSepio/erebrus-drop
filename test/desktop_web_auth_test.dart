import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:erebrus_drop/features/gateway/desktop_web_auth.dart';
import 'package:erebrus_drop/features/gateway/drop_auth_client.dart';
import 'package:erebrus_drop/features/gateway/drop_auth_service.dart';
import 'package:erebrus_drop/features/gateway/drop_gateway_client.dart';
import 'package:erebrus_drop/features/gateway/gateway_session_repository.dart';
import 'package:erebrus_drop/features/wallet/solana_wallet_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/memory_session_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  tearDown(DesktopWebAuth.clearPendingState);

  String callback(Map<String, String> params) => Uri.parse(
    'erebrusdrop://auth',
  ).replace(queryParameters: params).toString();

  group('DR-12 PKCE login URL', () {
    test('sends a state and an S256 challenge of a fresh verifier', () {
      final first = Uri.parse(DesktopWebAuth.buildLoginUrl()).queryParameters;
      expect(first['redirect_uri'], 'erebrusdrop://auth');
      expect(first['code_challenge_method'], 'S256');
      expect(first['state'], isNotEmpty);
      final challenge = first['code_challenge']!;
      expect(challenge, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));

      final verifier = DesktopWebAuth.takeVerifier(first['state']!);
      expect(verifier, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
      expect(
        challenge,
        base64Url
            .encode(sha256.convert(ascii.encode(verifier)).bytes)
            .replaceAll('=', ''),
      );

      final second = Uri.parse(DesktopWebAuth.buildLoginUrl()).queryParameters;
      expect(second['state'], isNot(first['state']));
      expect(second['code_challenge'], isNot(challenge));
    });

    test('matches an independent S256 computation', () {
      // python3: base64.urlsafe_b64encode(sha256(v).digest()).rstrip(b'=')
      expect(
        DesktopWebAuth.codeChallenge(
          'dBjftJeZ4CVP-mJ0kzc7Pq4Bz4XzEi4xqPpxR4NPZ8I',
        ),
        'NFYXt73hRE5T7XbS07RgENH7qv_Gf4GIjJVDlatHflI',
      );
    });

    test('a verifier is handed out once, and only for its own state', () {
      final state = Uri.parse(
        DesktopWebAuth.buildLoginUrl(),
      ).queryParameters['state']!;
      expect(
        () => DesktopWebAuth.takeVerifier('someone-else'),
        throwsA(isA<DesktopWebAuthException>()),
      );
      // The mismatch also ends that sign-in attempt.
      expect(
        () => DesktopWebAuth.takeVerifier(state),
        throwsA(isA<DesktopWebAuthException>()),
      );
    });
  });

  group('DR-12 callbacks', () {
    test('a code callback with its state is valid', () {
      final state = Uri.parse(
        DesktopWebAuth.buildLoginUrl(),
      ).queryParameters['state']!;
      final parsed = DesktopWebAuth.parseCallback(
        callback({'code': 'one-time', 'state': state}),
      );
      expect(parsed, isNotNull);
      expect(parsed!.isValid, isTrue);
      expect(parsed.code, 'one-time');
    });

    test('a bearer token in the redirect is refused', () {
      final state = Uri.parse(
        DesktopWebAuth.buildLoginUrl(),
      ).queryParameters['state']!;
      final parsed = DesktopWebAuth.parseCallback(
        callback({
          'token': 'v4.public.session-token',
          'user_id': 'social-user',
          'state': state,
        }),
      );
      expect(parsed, isNotNull);
      expect(parsed!.isValid, isFalse);
    });

    test('a callback without a state is refused', () {
      final parsed = DesktopWebAuth.parseCallback(callback({'code': 'x'}));
      expect(parsed!.isValid, isFalse);
    });

    test('pasted tokens still parse for the manual fallback', () {
      expect(
        DesktopWebAuth.parseManualAuthInput('v4.public.pasted')!.token,
        'v4.public.pasted',
      );
      expect(
        DesktopWebAuth.parseManualAuthInput('token=v4.public.query')!.token,
        'v4.public.query',
      );
      expect(
        DesktopWebAuth.parseManualAuthInput('?code=abc&state=s')!.code,
        'abc',
      );
    });
  });

  group('DR-12 sign-in exchange', () {
    late HttpServer server;
    late DropAuthService service;
    late List<Map<String, dynamic>> exchanges;
    late List<Uri> opened;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      exchanges = [];
      opened = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/url_launcher'),
            (call) async {
              if (call.method == 'launch') {
                opened.add(Uri.parse((call.arguments as Map)['url'] as String));
                return true;
              }
              return true;
            },
          );
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/v2/auth/app-codes/exchange') {
          exchanges.add(
            jsonDecode(await utf8.decoder.bind(request).join())
                as Map<String, dynamic>,
          );
          request.response.write(
            jsonEncode({
              'access_token': 'v4.public.exchanged',
              'refresh_token': 'refresh',
              'token_type': 'Bearer',
              'expires_in': 86400,
              'refresh_expires_in': 2592000,
              'session_id': 'session',
              'user_id': 'user-1',
              'role': 'user',
            }),
          );
        } else if (request.uri.path.contains('org')) {
          request.response.write('[]');
        } else {
          request.response.statusCode = HttpStatus.notFound;
          request.response.write('{"error":"not found"}');
        }
        await request.response.close();
      });
      final base = 'http://127.0.0.1:${server.port}';
      final authClient = DropAuthClient(gatewayUrl: base);
      service = DropAuthService(
        solana: SolanaWalletService(),
        authClient: authClient,
        gatewayClient: DropGatewayClient(gatewayUrl: base),
        sessionRepository: GatewaySessionRepository(
          client: authClient,
          store: MemorySessionStore(),
        ),
      );
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('the browser callback code is exchanged with the verifier', () async {
      await service.openWebSignIn();
      expect(opened, hasLength(1));
      final state = opened.single.queryParameters['state']!;
      final challenge = opened.single.queryParameters['code_challenge']!;
      expect(DesktopWebAuth.pendingState, state);

      await service.handleWebAuthCallback(
        callback({'code': 'code-123', 'state': state}),
      );

      expect(service.error.value, isNull);
      expect(service.isSignedIn, isTrue);
      expect(service.bearerToken, 'v4.public.exchanged');
      expect(exchanges, hasLength(1));
      expect(exchanges.single['code'], 'code-123');
      expect(
        DesktopWebAuth.codeChallenge(exchanges.single['code_verifier']),
        challenge,
      );
      expect(DesktopWebAuth.pendingState, isNull);
    });

    test('a callback with another state is not exchanged', () async {
      await service.openWebSignIn();
      await service.handleWebAuthCallback(
        callback({'code': 'stolen', 'state': 'attacker-state'}),
      );
      expect(service.isSignedIn, isFalse);
      expect(exchanges, isEmpty);
      expect(service.error.value, contains('state mismatch'));
    });

    test('a token in the redirect does not sign in', () async {
      await service.openWebSignIn();
      final state = DesktopWebAuth.pendingState!;
      await service.handleWebAuthCallback(
        callback({
          'token': 'v4.public.injected',
          'user_id': 'u',
          'state': state,
        }),
      );
      expect(service.isSignedIn, isFalse);
      expect(exchanges, isEmpty);
    });

    test('a pasted callback URL with a code is exchanged too', () async {
      final state = Uri.parse(
        DesktopWebAuth.buildLoginUrl(),
      ).queryParameters['state']!;
      await service.signInWithPastedCredential(
        callback({'code': 'pasted-code', 'state': state}),
      );
      expect(service.error.value, isNull);
      expect(service.bearerToken, 'v4.public.exchanged');
      expect(exchanges.single['code'], 'pasted-code');
    });
  });
}
