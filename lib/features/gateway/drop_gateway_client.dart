import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/export.dart' hide Digest;

import 'gateway_config.dart';
import 'gateway_http.dart';
import 'gateway_models.dart';
import 'gateway_session.dart';

/// Client for the Erebrus gateway Drop endpoints.
class DropGatewayClient {
  DropGatewayClient({
    String? gatewayUrl,
    this.bearerToken,
    this.authorization,
    Directory? stagingDirectory,
  }) : _base = GatewayHttp.normalizeBase(gatewayUrl ?? resolveGatewayUrl()),
       _ipfsGatewayBase = GatewayHttp.normalizeBase(resolveIpfsGatewayUrl()),
       _stagingDirectoryOverride = stagingDirectory;

  final Uri _base;
  final Directory? _stagingDirectoryOverride;
  Uri _ipfsGatewayBase;
  String? bearerToken;
  GatewaySessionAuthorization? authorization;

  set token(String? value) => bearerToken = value;

  /// Sets the public IPFS gateway base URL (e.g. `https://ipfs.erebrus.io`).
  set ipfsGatewayUrl(String? value) {
    _ipfsGatewayBase = GatewayHttp.normalizeBase(
      value != null && value.trim().isNotEmpty
          ? value.trim()
          : resolveIpfsGatewayUrl(),
    );
  }

  String get ipfsGatewayUrl => _ipfsGatewayBase.toString();

  /// `GET /api/v2/drop/nodes` — public or private-org Drop-capable nodes.
  Future<List<DropNode>> fetchDropNodes({
    String scope = 'public',
    String? orgId,
  }) async {
    final query = <String, String>{'scope': scope};
    if (orgId != null && orgId.isNotEmpty && scope == 'private') {
      query['org_id'] = orgId;
    }
    final map = await GatewayHttp.getJson(
      GatewayHttp.apiUri(_base, path: '/api/v2/drop/nodes', query: query),
      bearerToken: bearerToken,
      authorization: authorization,
    );
    final nodes = (map['nodes'] as List?) ?? [];
    return nodes
        .whereType<Map<dynamic, dynamic>>()
        .map((e) => DropNode.fromJson(Map<String, dynamic>.from(e)))
        .where((n) => n.nodeId.isNotEmpty)
        .toList();
  }

  /// `POST /api/v2/drop/uploads` — reserve an upload slot on a node.
  Future<DropUploadReservation> reserveUpload({
    required String nodeId,
    required int sizeBytes,
    required String filename,
    required String contentType,
    required String visibility,
    String scope = 'public',
    String? orgId,
    String? sha256,
    bool encrypted = false,
    Map<String, dynamic>? encryptionMetadata,
    String? idempotencyKey,
  }) async {
    final body = <String, dynamic>{
      'node_id': nodeId,
      'scope': scope,
      'visibility': visibility,
      'filename': filename,
      'content_type': contentType,
      'size_bytes': sizeBytes,
      'encrypted': encrypted,
      'idempotency_key': idempotencyKey ?? _randomIdempotencyKey(),
      if (orgId != null && orgId.isNotEmpty && scope == 'private')
        'org_id': orgId,
      if (sha256 != null && sha256.isNotEmpty) 'sha256': sha256,
      if (encryptionMetadata != null && encryptionMetadata.isNotEmpty)
        'encryption_metadata': encryptionMetadata,
    };
    final map = await GatewayHttp.postJson(
      GatewayHttp.apiUri(_base, path: '/api/v2/drop/uploads'),
      body,
      bearerToken: bearerToken,
      authorization: authorization,
    );
    return DropUploadReservation.fromJson(map);
  }

  /// `PUT /api/v2/drop/uploads/{upload_id}/content` — stream [file] bytes.
  /// Returns the committed file record.
  Future<DropGatewayFile> uploadContent(
    DropUploadReservation reservation,
    File file, {
    String? contentType,
    void Function(int sent, int total)? onProgress,
    GatewayTransferCancel? cancel,
  }) async {
    final uri = GatewayHttp.apiUri(
      _base,
      path: '/api/v2/drop/uploads/${reservation.uploadId}/content',
    );
    final total = await file.length();
    final map = await GatewayHttp.putBytes(
      uri,
      () => file.openRead().cast<List<int>>(),
      contentLength: total,
      contentType: contentType ?? 'application/octet-stream',
      bearerToken: bearerToken,
      authorization: authorization,
      onProgress: onProgress == null ? null : (sent) => onProgress(sent, total),
      cancel: cancel,
    );
    return DropGatewayFile.fromJson(map);
  }

  /// Convenience: reserve + upload a local file to a node.
  /// Returns the committed file (with `cid`).
  Future<DropGatewayFile> uploadFile({
    required String nodeId,
    required File file,
    required String filename,
    required String visibility,
    String scope = 'public',
    String? orgId,
    String? contentType,
    void Function(int sent, int total)? onProgress,
    GatewayTransferCancel? cancel,
  }) async {
    final digest = await hashFile(file);
    cancel?.throwIfCancelled();
    final reservation = await reserveUpload(
      nodeId: nodeId,
      sizeBytes: digest.size,
      filename: filename,
      contentType: contentType ?? 'application/octet-stream',
      visibility: visibility,
      scope: scope,
      orgId: orgId,
      sha256: digest.sha256,
    );
    cancel?.throwIfCancelled();
    return uploadContent(
      reservation,
      file,
      contentType: contentType,
      onProgress: onProgress,
      cancel: cancel,
    );
  }

  /// SHA-256 and size of [file], read in chunks on a background isolate so a
  /// multi-gigabyte video neither fills memory nor freezes the UI.
  static Future<({String sha256, int size})> hashFile(File file) {
    final path = file.path;
    return Isolate.run(() async {
      final digest = _DigestSink();
      final input = sha256.startChunkedConversion(digest);
      var size = 0;
      await for (final chunk in File(path).openRead()) {
        input.add(chunk);
        size += chunk.length;
      }
      input.close();
      return (sha256: digest.value.toString(), size: size);
    });
  }

  /// `GET /api/v2/drop/files` — caller's own Drop files.
  Future<List<DropGatewayFile>> fetchMyFiles() async {
    final map = await GatewayHttp.getJson(
      GatewayHttp.apiUri(_base, path: '/api/v2/drop/files'),
      bearerToken: bearerToken,
      authorization: authorization,
    );
    final files = (map['files'] as List?) ?? [];
    return files
        .whereType<Map<dynamic, dynamic>>()
        .map((e) => DropGatewayFile.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  /// `GET /api/v2/orgs/{org_id}/drop/files` — org Drop files.
  Future<List<DropGatewayFile>> fetchOrgFiles(String orgId) async {
    final map = await GatewayHttp.getJson(
      GatewayHttp.apiUri(_base, path: '/api/v2/orgs/$orgId/drop/files'),
      bearerToken: bearerToken,
      authorization: authorization,
    );
    final files = (map['files'] as List?) ?? [];
    return files
        .whereType<Map<dynamic, dynamic>>()
        .map((e) => DropGatewayFile.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  String _randomIdempotencyKey() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return base64Encode(bytes).replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
  }

  /// Downloads a gateway file to a temporary file, which the caller must
  /// delete once it has copied it.
  ///
  /// Tries several candidate URLs in order:
  /// 1. The authenticated gateway endpoint for the workspace's own file.
  /// 2. Server-provided `download_url` / `gateway_url`.
  /// 3. The public IPFS gateway at `{IPFS_GATEWAY_URL}/ipfs/{cid}`, for public
  ///    files only, so a private file's CID is never sent to a public gateway.
  ///
  /// If [encryptionKey] is provided and the file is encrypted, the bytes are
  /// decrypted with AES-256-GCM in chunks and the ciphertext is deleted.
  Future<File> downloadFile(
    DropGatewayFile file, {
    String? encryptionKey,
    void Function(int received, int total)? onProgress,
  }) async {
    if (file.encrypted && (encryptionKey == null || encryptionKey.isEmpty)) {
      throw GatewayException(
        'This file is encrypted. Provide a decryption key to download.',
      );
    }

    final candidates = _resolveDownloadCandidates(file);
    if (candidates.isEmpty) {
      throw GatewayException('No download URL available for this file.');
    }

    final directory = await _downloadStagingDirectory();
    await directory.create(recursive: true);
    final tempFile = await _uniqueStagingFile(
      directory,
      _safeName(file.filename),
    );

    var keepTemp = false;
    try {
      for (var i = 0; i < candidates.length; i++) {
        final url = candidates[i];
        try {
          await _downloadToTemp(
            url,
            tempFile,
            needsAuth: _needsAuthForDownload(url),
            onProgress: onProgress,
          );
          break;
        } on GatewayException catch (e) {
          if (e.statusCode == 401 ||
              e.retryAt != null ||
              e.errorCode == 'SESSION_CHANGED' ||
              e.errorCode == 'SESSION_LOGIN_REQUIRED') {
            rethrow;
          }
          // Try the next candidate on HTTP errors (404, 403, etc.).
          if (i == candidates.length - 1) rethrow;
          continue;
        }
      }

      if (file.encrypted && encryptionKey != null && encryptionKey.isNotEmpty) {
        final decryptedFile = File('${tempFile.path}.dec');
        try {
          await _decryptFileAesGcm(
            tempFile,
            decryptedFile,
            encryptionKey,
            file.encryptionMetadata,
            file.fileId,
          );
        } catch (e) {
          await _deleteQuietly(decryptedFile);
          throw GatewayException('Decryption failed: $e');
        }
        return decryptedFile;
      }

      keepTemp = true;
      return tempFile;
    } finally {
      // The ciphertext, and any partial download, never outlive this call.
      if (!keepTemp) await _deleteQuietly(tempFile);
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // The OS clears its temp folder eventually.
    }
  }

  /// Builds the ordered list of URLs to try for a file download.
  List<Uri> _resolveDownloadCandidates(DropGatewayFile file) {
    final candidates = <Uri>[];
    void addRaw(String? raw) {
      if (raw == null || raw.trim().isEmpty) return;
      final uri = Uri.tryParse(raw.trim());
      if (uri == null) return;
      if (uri.hasAbsolutePath && !uri.hasScheme) {
        candidates.add(_base.resolve(raw.trim()));
      } else {
        candidates.add(uri);
      }
    }

    // The workspace's own files come through the gateway with the session
    // first; the public IPFS gateway would learn the CID of every download.
    if (file.fileId.isNotEmpty) {
      candidates.add(
        GatewayHttp.apiUri(
          _base,
          path: '/api/v2/drop/files/${file.fileId}/content',
        ),
      );
    }
    addRaw(file.downloadUrl);
    addRaw(file.gatewayUrl);
    if (file.isPublic && file.cid?.isNotEmpty == true) {
      candidates.add(
        GatewayHttp.apiUri(_ipfsGatewayBase, path: '/ipfs/${file.cid}'),
      );
    }

    // Deduplicate while preserving order.
    final seen = <String>{};
    return candidates.where((u) => seen.add(u.toString())).toList();
  }

  /// Whether a download URL needs the bearer token.
  bool _needsAuthForDownload(Uri url) {
    return url.origin == _base.origin &&
        (url.path.startsWith('/api/v2/drop/files/') ||
            url.path.startsWith('/api/v2/drop/uploads/'));
  }

  /// Downloads [url] to [tempFile] and throws [GatewayException] on HTTP errors.
  Future<void> _downloadToTemp(
    Uri url,
    File tempFile, {
    required bool needsAuth,
    void Function(int received, int total)? onProgress,
  }) => GatewayHttp.protectedRequest(
    authorization: needsAuth ? authorization : null,
    bearerToken: needsAuth ? bearerToken : null,
    send: (token) => _downloadAttempt(url, tempFile, token, onProgress),
  );

  Future<void> _downloadAttempt(
    Uri url,
    File tempFile,
    String? token,
    void Function(int received, int total)? onProgress,
  ) async {
    GatewayHttp.checkRetryAfter(url);
    final client = GatewayHttp.createClient();
    try {
      final request = await client
          .getUrl(url)
          .timeout(const Duration(seconds: 20));
      request.followRedirects = token == null;
      if (token != null && token.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      final response = await request.close().timeout(
        const Duration(seconds: 60),
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final body = await utf8.decoder.bind(response).join();
        final failure = GatewayHttp.responseException(
          response.statusCode,
          body,
          retryAfter: response.headers.value(HttpHeaders.retryAfterHeader),
        );
        GatewayHttp.recordRetryAfter(url, failure);
        throw failure;
      }
      final sink = tempFile.openWrite();
      var received = 0;
      final total = response.contentLength;
      try {
        await for (final chunk in response) {
          received += chunk.length;
          sink.add(chunk);
          onProgress?.call(received, total);
        }
      } finally {
        await sink.close();
      }
    } on SocketException catch (e) {
      throw GatewayException('Cannot reach Erebrus: ${e.message}');
    } on TimeoutException {
      throw GatewayException('Download timed out');
    } finally {
      client.close(force: true);
    }
  }

  Future<Directory> _downloadStagingDirectory() async {
    final override = _stagingDirectoryOverride;
    if (override != null) return override;
    final temp = await getTemporaryDirectory();
    return Directory(
      '${temp.path}${Platform.pathSeparator}erebrus_drop_downloads',
    );
  }

  Future<File> _uniqueStagingFile(Directory directory, String name) async {
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    final random = Random.secure().nextInt(999999).toString().padLeft(6, '0');
    var candidate = File(
      '${directory.path}${Platform.pathSeparator}$base-$random$ext',
    );
    var index = 1;
    while (await candidate.exists()) {
      candidate = File(
        '${directory.path}${Platform.pathSeparator}$base-$random-$index$ext',
      );
      index++;
    }
    return candidate;
  }

  String _safeName(String name) {
    final safe = name
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '-')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return safe.isEmpty ? 'download' : safe;
  }

  /// Decrypts [source] into [target] using AES-256-GCM, a chunk at a time
  /// so the whole file is never held in memory.
  ///
  /// The [keyText] is treated as:
  ///   - a base64-encoded 32-byte key if it is 44 characters,
  ///   - a hex 32-byte key if it is 64 hex characters,
  ///   - otherwise it is hashed with SHA-256 to produce a 32-byte key.
  ///
  /// The 12-byte nonce is read from `metadata['iv']` or `metadata['nonce']`
  /// (base64). If absent, a deterministic nonce is derived from [fileId] so
  /// files encrypted without a stored nonce can still be decrypted.
  ///
  /// GCM releases plaintext before it checks the tag, so [target] is only
  /// trustworthy once this returns; the caller deletes it on failure.
  Future<void> _decryptFileAesGcm(
    File source,
    File target,
    String keyText,
    Map<String, dynamic>? metadata,
    String fileId,
  ) async {
    final key = _deriveKey(keyText);
    var nonce = _decodeNonce(metadata);
    if (nonce == null || nonce.length != 12) {
      final hash = sha256.convert(utf8.encode(fileId)).bytes;
      nonce = Uint8List.fromList(hash.take(12).toList());
    }

    final cipher = GCMBlockCipher(
      AESEngine(),
    )..init(false, AEADParameters(KeyParameter(key), 128, nonce, Uint8List(0)));
    final sink = target.openWrite();
    try {
      void feed(List<int> chunk) {
        final input = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
        final out = Uint8List(input.length + 2 * cipher.blockSize);
        final written = cipher.processBytes(input, 0, input.length, out, 0);
        if (written > 0) sink.add(Uint8List.sublistView(out, 0, written));
      }

      await for (final chunk in source.openRead()) {
        feed(chunk);
      }
      // If the server returns the auth tag separately in metadata, it
      // follows the ciphertext.
      final tagBase64 = (metadata?['tag'] ?? metadata?['auth_tag'])?.toString();
      if (tagBase64 != null && tagBase64.isNotEmpty) {
        feed(base64Decode(tagBase64));
      }
      final out = Uint8List(4 * cipher.blockSize);
      final written = cipher.doFinal(out, 0);
      if (written > 0) sink.add(Uint8List.sublistView(out, 0, written));
    } on ArgumentError catch (e) {
      throw StateError('Decryption failed: ${e.message}');
    } finally {
      await sink.close();
    }
  }

  Uint8List _deriveKey(String keyText) {
    if (keyText.length == 44) {
      try {
        final decoded = base64Decode(keyText);
        if (decoded.length == 32) return Uint8List.fromList(decoded);
      } catch (_) {}
    }
    if (keyText.length == 64) {
      try {
        final decoded = _hexDecode(keyText);
        if (decoded.length == 32) return Uint8List.fromList(decoded);
      } catch (_) {}
    }
    return Uint8List.fromList(sha256.convert(utf8.encode(keyText)).bytes);
  }

  Uint8List? _decodeNonce(Map<String, dynamic>? metadata) {
    final raw = metadata?['iv'] ?? metadata?['nonce'];
    if (raw == null) return null;
    final text = raw.toString();
    if (text.isEmpty) return null;
    try {
      if (text.length == 24) {
        // 12 bytes encoded as hex.
        return _hexDecode(text);
      }
      return base64Decode(text);
    } catch (_) {
      return utf8.encode(text) as Uint8List?;
    }
  }

  Uint8List _hexDecode(String hex) {
    final bytes = <int>[];
    for (var i = 0; i < hex.length; i += 2) {
      final byte = int.parse(hex.substring(i, i + 2), radix: 16);
      bytes.add(byte);
    }
    return Uint8List.fromList(bytes);
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? _value;

  Digest get value => _value!;

  @override
  void add(Digest data) => _value = data;

  @override
  void close() {}
}
