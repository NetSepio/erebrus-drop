import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'auth_config.dart';

/// Parsed `erebrusdrop://auth` callback from the Erebrus webapp.
class DesktopAuthCallback {
  const DesktopAuthCallback({
    this.code = '',
    required this.token,
    required this.userId,
    required this.walletAddress,
    required this.role,
    required this.state,
  });

  /// One-time sign-in code, exchanged with the PKCE verifier for a session.
  final String code;

  /// A bearer token, from pasted text only. Browser callbacks carry [code].
  final String token;
  final String userId;
  final String walletAddress;
  final String role;
  final String state;

  /// A browser callback is usable only with a code and the state it was
  /// started with. Bearer tokens in the redirect are refused: any app that
  /// registers `erebrusdrop://` could receive them, while a code is useless
  /// without the verifier that never leaves this app.
  bool get isValid => code.isNotEmpty && state.isNotEmpty;
}

/// Browser-based sign-in for desktop (and mobile fallback).
///
/// Opens `{EREBRUS_WEB_ORIGIN}/auth` with a redirect back to
/// [kErebrusAuthCallback], a `state` and a PKCE S256 `code_challenge`. The
/// webapp completes wallet/social/email auth and redirects with a one-time
/// `code`, which the app exchanges with its verifier at
/// `POST /api/v2/auth/app-codes/exchange`.
class DesktopWebAuth {
  DesktopWebAuth._();

  static String? _pendingState;
  static String? _pendingVerifier;

  static String? get pendingState => _pendingState;

  static bool isAuthCallback(String url) {
    if (url.isEmpty) return false;
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    return uri.scheme == kErebrusAuthCallbackScheme &&
        (uri.host == kErebrusAuthCallbackHost || uri.path.startsWith('/auth'));
  }

  static String buildLoginUrl() {
    final state = _newState();
    final verifier = _newVerifier();
    _pendingState = state;
    _pendingVerifier = verifier;
    return Uri.parse('$kErebrusWebOrigin$kErebrusDesktopAuthPath')
        .replace(
          queryParameters: {
            'redirect_uri': kErebrusAuthCallback,
            'state': state,
            'code_challenge': codeChallenge(verifier),
            'code_challenge_method': 'S256',
            'platform': isDesktopPlatform ? 'desktop' : 'mobile',
            'client_id': kErebrusBundleId,
          },
        )
        .toString();
  }

  /// PKCE S256: unpadded base64url of the SHA-256 of [verifier].
  static String codeChallenge(String verifier) =>
      _base64UrlNoPad(sha256.convert(ascii.encode(verifier)).bytes);

  /// Checks [state] against the sign-in in progress and hands back its
  /// verifier. The pending sign-in is cleared either way, so a code can be
  /// redeemed at most once per browser round trip.
  static String takeVerifier(String state) {
    try {
      validateState(state);
      final verifier = _pendingVerifier;
      if (verifier == null || verifier.isEmpty) {
        throw const DesktopWebAuthException(
          'Sign-in state mismatch — try again',
        );
      }
      return verifier;
    } finally {
      clearPendingState();
    }
  }

  /// Parses pasted text: full `erebrusdrop://auth?…` URL (with a code or a
  /// token), query string, or raw PASETO.
  static DesktopAuthCallback? parseManualAuthInput(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return null;

    if (trimmed.contains('://') ||
        trimmed.contains('code=') ||
        trimmed.contains('token=') ||
        trimmed.contains('paseto=')) {
      var url = trimmed;
      if (!trimmed.contains('://')) {
        url =
            '$kErebrusAuthCallback${trimmed.startsWith('?') ? trimmed : '?$trimmed'}';
      }
      final parsed = parseCallback(url);
      if (parsed != null) return parsed;
    }

    if (trimmed.startsWith('v4.')) {
      return DesktopAuthCallback(
        token: trimmed,
        userId: '',
        walletAddress: '',
        role: 'user',
        state: '',
      );
    }

    return null;
  }

  static DesktopAuthCallback? parseCallback(String url) {
    if (!isAuthCallback(url)) return null;
    final uri = Uri.parse(url);
    final params = {...uri.queryParameters, ..._fragmentParams(uri)};

    final error = params['error'] ?? params['error_description'];
    if (error != null && error.isNotEmpty) {
      throw DesktopWebAuthException(error);
    }

    final token =
        params['access_token'] ?? params['token'] ?? params['paseto'] ?? '';
    final userId = params['user_id'] ?? params['userId'] ?? '';
    final wallet =
        params['wallet'] ??
        params['wallet_address'] ??
        params['public_key'] ??
        '';
    final role = params['role'] ?? 'user';
    final state = params['state'] ?? '';
    final code = params['code'] ?? '';

    if (code.isEmpty && token.isEmpty) return null;

    return DesktopAuthCallback(
      code: code,
      token: token,
      userId: userId,
      walletAddress: wallet,
      role: role,
      state: state,
    );
  }

  static void clearPendingState() {
    _pendingState = null;
    _pendingVerifier = null;
  }

  static void validateState(String state) {
    final expected = _pendingState;
    if (expected == null || expected.isEmpty || state != expected) {
      throw const DesktopWebAuthException('Sign-in state mismatch — try again');
    }
  }

  static Map<String, String> _fragmentParams(Uri uri) {
    if (uri.fragment.isEmpty) return const {};
    return Uri.splitQueryString(uri.fragment);
  }

  static String _newState() {
    final r = Random.secure();
    return List.generate(
      16,
      (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  /// 32 random bytes as unpadded base64url: 43 characters, within RFC 7636.
  static String _newVerifier() {
    final r = Random.secure();
    return _base64UrlNoPad(List<int>.generate(32, (_) => r.nextInt(256)));
  }

  static String _base64UrlNoPad(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');
}

class DesktopWebAuthException implements Exception {
  const DesktopWebAuthException(this.message);
  final String message;

  @override
  String toString() => message;
}
