import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:mime/mime.dart';
import 'package:path_provider/path_provider.dart';

import '../core/drop_models.dart';
import '../core/host_folder_bridge.dart';
import '../core/platform_network.dart';
import '../core/storage_guard.dart';
import '../core/transfer_guard.dart';
import 'host_file_cache.dart';
import 'zip_stream.dart';

class DropServer {
  static final DropServer _instance = DropServer._internal();
  factory DropServer() => _instance;
  DropServer._internal();

  static const int defaultPort = 8787;
  static const int lastFallbackPort = 8799;
  static const int defaultMaxUploadBytes = 2 * 1024 * 1024 * 1024;
  static const Duration _folderUsageScanTtl = Duration(minutes: 5);
  static const Duration _folderUsageScanYield = Duration(milliseconds: 8);
  static const int _folderUsageScanBatchSize = 25;
  static const int _folderUsageScanMaxEntries = 20000;
  static const int minPasswordLength = 8;
  static const int _maxJsonBytes = 64 * 1024;
  static const int _maxUploadCheckBytes = 1024 * 1024;
  static const Duration _tokenLifetime = Duration(hours: 2);

  /// A pull from a joined room fails when no bytes arrive for this long.
  @visibleForTesting
  static Duration pullIdleTimeout = const Duration(seconds: 30);

  /// How long the other host may take to stage a file before sending it.
  static const Duration _pullResponseTimeout = Duration(minutes: 10);

  HttpServer? _server;
  DropRoomSession? _session;
  Timer? _expiryTimer;
  Directory? _dropDirectory;

  /// Invoked when a burn-mode room reaches its [DropRoomSession.expiresAt].
  /// The host app performs the actual teardown (which calls [stop]); this is
  /// only the signal. Fired at most once per session.
  void Function()? onSessionExpired;
  final HostFolderBridge _hostFolderBridge = HostFolderBridge();
  final HostFileCache _hostFileCache = HostFileCache();
  _PasswordRecord? _passwordRecord;
  StorageSnapshot? _lastStorageSnapshot;
  DateTime? _lastStorageSnapshotAt;
  Future<StorageSnapshot>? _storageSnapshotInFlight;
  final Map<String, DateTime> _tokens = <String, DateTime>{};
  final _LoginThrottle _loginThrottle = _LoginThrottle();

  /// WebDAV clients send Basic credentials on every request. A credential
  /// that passed once is remembered (by its SHA-256) so the slow password
  /// check runs once per client instead of once per request.
  final Map<String, DateTime> _verifiedBasic = <String, DateTime>{};
  final Map<String, Future<bool>> _basicChecks = <String, Future<bool>>{};
  _FolderUsageCache? _folderUsageCache;
  Future<void>? _folderUsageScanInFlight;
  bool _folderUsageRescanRequested = false;
  int _folderUsageScanGeneration = 0;

  DropRoomSession? get session => _session;

  bool get isRunning => _server != null;

  /// Why [password] cannot protect a room, or null when it can. Every guess
  /// costs a PBKDF2 run and failures back off, but a short password is still
  /// guessable from anywhere on the network.
  static String? passwordProblem(String password) {
    final length = password.trim().length;
    if (length == 0) {
      return 'Enter a room password or turn off Require password.';
    }
    if (length < minPasswordLength) {
      return 'Use a room password of at least $minPasswordLength characters.';
    }
    return null;
  }

  /// Whether the running room has passed its burn-mode expiry. Backstop for the
  /// [_expiryTimer], which does not fire while the OS suspends the app; callers
  /// re-check this on foreground/resume.
  bool get isExpired {
    final expiresAt = _session?.expiresAt;
    return expiresAt != null && !DateTime.now().isBefore(expiresAt);
  }

  /// Number of currently-valid guest tokens — a live proxy for how many guests
  /// have joined this room (drives the "N joined" pill on the host dashboard).
  /// Expired tokens are pruned on read.
  int get activeGuestCount {
    final now = DateTime.now();
    _tokens.removeWhere((_, expiresAt) => now.isAfter(expiresAt));
    return _tokens.length;
  }

  Future<DropRoomSession> startForTesting({
    required Directory rootDirectory,
    Duration? expiry,
    RoomPermission permission = RoomPermission.fullAccess,
    String? hostFolderUri,
    String? password,
  }) async {
    if (_server != null) {
      return _session!;
    }
    final problem = password == null ? null : passwordProblem(password);
    if (problem != null) {
      throw StateError(problem);
    }
    await rootDirectory.create(recursive: true);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    final createdAt = DateTime.now();
    final expiresAt = expiry == null ? null : createdAt.add(expiry);
    _dropDirectory = rootDirectory;
    _passwordRecord = password == null
        ? null
        : await _PasswordRecord.create(password);
    _session = DropRoomSession(
      id: _randomToken(16),
      name: 'Test Drop Room',
      deviceName: 'Test Host',
      baseUrl: 'http://${server.address.address}:${server.port}',
      localIp: server.address.address,
      port: server.port,
      authRequired: password != null,
      permission: permission,
      createdAt: createdAt,
      expiresAt: expiresAt,
      roomDirectory: rootDirectory,
      defaultUploadPath: '/',
      hostFolderUri: hostFolderUri,
      hostFolderName: hostFolderUri == null ? null : 'Test folder',
    );
    _scheduleExpiry(expiresAt);
    unawaited(_serve(server));
    return _session!;
  }

  Future<DropRoomSession> start(DropRoomConfig config) async {
    if (_server != null) {
      return _session!;
    }
    if ((config.hostFolderUri ?? '').trim().isEmpty) {
      throw StateError(
        'Select a Drop folder from phone storage before starting a room.',
      );
    }
    final problem = config.authRequired
        ? passwordProblem(config.password)
        : null;
    if (problem != null) {
      throw StateError(problem);
    }
    final passwordRecord = config.authRequired
        ? await _PasswordRecord.create(config.password)
        : null;

    final tempDirectory = await getTemporaryDirectory();
    final roomDirectory = Directory('${tempDirectory.path}/ErebrusDropRuntime');
    await roomDirectory.create(recursive: true);

    final localIp = await PlatformNetwork.bestLocalIp();
    final server = await _bindServer();
    final port = server.port;
    final createdAt = DateTime.now();
    final expiresAt = config.expiry == null
        ? null
        : createdAt.add(config.expiry!);

    _dropDirectory = null;
    _passwordRecord = passwordRecord;
    _session = DropRoomSession(
      id: _randomToken(16),
      name: config.name.trim().isEmpty
          ? 'Erebrus Drop Room'
          : config.name.trim(),
      deviceName: config.deviceName.trim().isEmpty
          ? Platform.localHostname
          : config.deviceName.trim(),
      baseUrl: 'http://$localIp:$port',
      localIp: localIp,
      port: port,
      authRequired: config.authRequired,
      permission: config.permission,
      createdAt: createdAt,
      expiresAt: expiresAt,
      roomDirectory: roomDirectory,
      defaultUploadPath: _normalizeRoomPath(config.defaultUploadPath),
      hostFolderUri: config.hostFolderUri,
      hostFolderName: config.hostFolderName,
      hostFolderPlatform: config.hostFolderPlatform,
    );

    _scheduleExpiry(expiresAt);
    _scheduleFolderUsageScan(force: true);
    unawaited(_serve(server));
    return _session!;
  }

  /// Arms the burn-mode auto-expiry. A no-op when the room never expires.
  void _scheduleExpiry(DateTime? expiresAt) {
    _expiryTimer?.cancel();
    _expiryTimer = null;
    if (expiresAt == null) return;
    final remaining = expiresAt.difference(DateTime.now());
    _expiryTimer = Timer(remaining.isNegative ? Duration.zero : remaining, () {
      _expiryTimer = null;
      if (_server == null) return; // already stopped
      onSessionExpired?.call();
    });
  }

  Future<void> stop() async {
    _expiryTimer?.cancel();
    _expiryTimer = null;
    _tokens.clear();
    _loginThrottle.clear();
    _verifiedBasic.clear();
    _basicChecks.clear();
    final server = _server;
    _server = null;
    _session = null;
    _passwordRecord = null;
    _lastStorageSnapshot = null;
    _lastStorageSnapshotAt = null;
    _storageSnapshotInFlight = null;
    _folderUsageScanGeneration++;
    _folderUsageCache = null;
    _folderUsageRescanRequested = false;
    await server?.close(force: true);
    await _hostFileCache.clear();
  }

  Future<void> updateHostFolder({
    required String? hostFolderUri,
    required String? hostFolderName,
    required String? hostFolderPlatform,
  }) async {
    final session = _requireSession();
    _session = DropRoomSession(
      id: session.id,
      name: session.name,
      deviceName: session.deviceName,
      baseUrl: session.baseUrl,
      localIp: session.localIp,
      port: session.port,
      authRequired: session.authRequired,
      permission: session.permission,
      createdAt: session.createdAt,
      expiresAt: session.expiresAt,
      roomDirectory: session.roomDirectory,
      defaultUploadPath: '/',
      hostFolderUri: hostFolderUri,
      hostFolderName: hostFolderName,
      hostFolderPlatform: hostFolderPlatform,
    );
    _folderUsageScanGeneration++;
    _folderUsageCache = null;
    _folderUsageRescanRequested = false;
    _invalidateStorageSnapshot();
    _scheduleFolderUsageScan(force: true);
  }

  Future<void> openFile(DropFileItem item) async {
    final session = _requireSession();
    if (session.usesExternalHostFolder) {
      await _hostFolderBridge.openFile(
        rootUri: session.hostFolderUri!,
        path: item.path,
      );
      return;
    }
    final entity = _entityFromId(item.id);
    if (entity is! File || !await entity.exists()) {
      throw const FileSystemException('File was not found.');
    }
    await _hostFolderBridge.openLocalFile(
      path: entity.path,
      name: item.name,
      mimeType: item.mimeType ?? _mimeType(entity.path),
    );
  }

  Future<void> shareFile(DropFileItem item) async {
    final session = _requireSession();
    if (item.type == 'folder') {
      throw const FileSystemException('Share a file, not a folder.');
    }
    if (session.usesExternalHostFolder) {
      await _hostFolderBridge.shareFile(
        rootUri: session.hostFolderUri!,
        path: item.path,
      );
      return;
    }
    final entity = _entityFromId(item.id);
    if (entity is! File || !await entity.exists()) {
      throw const FileSystemException('File was not found.');
    }
    await _hostFolderBridge.shareLocalFile(
      path: entity.path,
      name: item.name,
      mimeType: item.mimeType ?? _mimeType(entity.path),
    );
  }

  Future<void> deleteFile(DropFileItem item) async {
    final session = _requireSession();
    if (item.type == 'folder') {
      throw const FileSystemException('Delete a file, not a folder.');
    }
    if (session.usesExternalHostFolder) {
      await _hostFolderBridge.deleteFile(
        rootUri: session.hostFolderUri!,
        path: item.path,
      );
      _folderUsageScanGeneration++;
      _folderUsageCache = null;
      _folderUsageRescanRequested = false;
      _invalidateStorageSnapshot();
      _scheduleFolderUsageScan(force: true);
      return;
    }
    final entity = _entityFromId(item.id);
    if (entity is! File || !await entity.exists()) {
      throw const FileSystemException('File was not found.');
    }
    await entity.delete();
    _invalidateStorageSnapshot();
  }

  Future<DropFileItem> importLocalFile({
    required File file,
    required String name,
    String folderPath = '/',
    String? mimeType,
  }) async {
    final session = _requireSession();
    final safeName = _sanitizeName(name);
    if (safeName.isEmpty) {
      throw const FileSystemException('Choose a file name.');
    }
    if (session.usesExternalHostFolder) {
      final item = await _hostFolderBridge.copyFileInto(
        rootUri: session.hostFolderUri!,
        folderPath: _guestPathForRequest(folderPath),
        sourcePath: file.path,
        name: safeName,
        mimeType: mimeType ?? _mimeType(safeName),
      );
      _requestFolderUsageRescan();
      return _itemFromHostFolderItem(item);
    }
    final directory = Directory(_resolveGuestRoomPath(folderPath).path);
    await directory.create(recursive: true);
    final target = await _uniqueFile(directory, safeName);
    await file.copy(target.path);
    _invalidateStorageSnapshot();
    return _itemFromEntity(target);
  }

  Future<void> pullFileFromRoom({
    required String sourceBaseUrl,
    required String sourceToken,
    required DropFileItem item,
    String destinationPath = '/',
    void Function(int received, int total)? onProgress,
    TransferCancel? cancel,
  }) async {
    if (item.type == 'folder') {
      throw const FileSystemException('Pull a file, not a folder.');
    }
    final tempDirectory = await getTemporaryDirectory();
    final transferDirectory = Directory(
      '${tempDirectory.path}/ErebrusDropServerTransfers',
    );
    await transferDirectory.create(recursive: true);
    final temp = await _uniqueFile(transferDirectory, '.${item.name}.part');
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 8);
    final watchdog = IdleWatchdog(
      pullIdleTimeout,
      () => client.close(force: true),
    );
    final stopListening = cancel?.onCancel(() => client.close(force: true));
    try {
      final request = await client.getUrl(
        Uri.parse('$sourceBaseUrl/api/files/${item.id}/download'),
      );
      if (sourceToken.isNotEmpty) {
        request.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer $sourceToken',
        );
      }
      watchdog.kick(_pullResponseTimeout);
      final response = await request.close();
      if (response.statusCode >= 400) {
        final body = await utf8.decoder.bind(response).join();
        throw FileSystemException(
          body.isEmpty ? 'Could not pull remote file.' : body,
        );
      }
      final sink = temp.openWrite();
      var received = 0;
      try {
        watchdog.kick();
        await for (final chunk in response) {
          watchdog.kick();
          received += chunk.length;
          sink.add(chunk);
          onProgress?.call(received, response.contentLength);
        }
      } finally {
        watchdog.stop();
        await sink.close();
      }
      if (response.contentLength >= 0 && received != response.contentLength) {
        throw const FileSystemException('The other Drop Room stopped sending.');
      }
      if (cancel?.isCancelled == true) throw const TransferCancelledException();
      await importLocalFile(
        file: temp,
        name: item.name,
        folderPath: destinationPath,
        mimeType: item.mimeType,
      );
    } catch (error) {
      if (cancel?.isCancelled == true) throw const TransferCancelledException();
      if (watchdog.fired) {
        throw const FileSystemException(
          'The other Drop Room stopped responding. Check that it is still open on the same Wi-Fi.',
        );
      }
      rethrow;
    } finally {
      watchdog.stop();
      stopListening?.call();
      client.close(force: true);
      if (await temp.exists()) {
        await temp.delete();
      }
    }
  }

  /// Why files of [sizes] bytes cannot be received right now (too large for
  /// the room or not enough free space), or null when they fit.
  Future<String?> uploadShortfall(List<({String name, int size})> files) async {
    final oversize = StorageGuard.oversizeMessage(
      files: files,
      maxUploadBytes: defaultMaxUploadBytes,
    );
    if (oversize != null) return oversize;
    _invalidateStorageSnapshot();
    final snapshot = await storageSnapshot();
    return StorageGuard.shortfallMessage(
      requiredBytes: StorageGuard.requiredBytes(files.map((f) => f.size)),
      availableBytes: snapshot.availableBytes,
    );
  }

  /// A path on the volume that receives uploads, for desktop free-space stats.
  String? _storageProbePath() {
    final session = _session;
    final uri = session?.hostFolderUri;
    if (uri != null && (Platform.isMacOS || Platform.isLinux)) {
      return uri.startsWith('file://') ? Uri.parse(uri).toFilePath() : uri;
    }
    return session?.roomDirectory.path ?? _dropDirectory?.path;
  }

  Future<StorageSnapshot> storageSnapshot() async {
    final cached = _lastStorageSnapshot;
    final cachedAt = _lastStorageSnapshotAt;
    if (cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < const Duration(seconds: 2)) {
      return cached;
    }
    final inFlight = _storageSnapshotInFlight;
    if (inFlight != null) {
      return inFlight;
    }
    final future = _buildStorageSnapshot();
    _storageSnapshotInFlight = future;
    try {
      final snapshot = await future;
      _lastStorageSnapshot = snapshot;
      _lastStorageSnapshotAt = DateTime.now();
      return snapshot;
    } finally {
      if (identical(_storageSnapshotInFlight, future)) {
        _storageSnapshotInFlight = null;
      }
    }
  }

  Future<StorageSnapshot> _buildStorageSnapshot() async {
    final dropDirectory = _dropDirectory;
    final session = _session;
    final roomDirectory = session?.roomDirectory;
    final storageStats = await PlatformNetwork.getStorageStats(
      path: _storageProbePath(),
    );
    final external = session?.usesExternalHostFolder == true;
    final folderUsage = external ? _folderUsageCacheFor(session!) : null;
    if (external) {
      _scheduleFolderUsageScan();
    }
    final externalUsedBytes = folderUsage?.usedBytes;
    return StorageSnapshot(
      dropUsedBytes: external
          ? externalUsedBytes ?? 0
          : dropDirectory == null
          ? 0
          : await _directorySize(dropDirectory),
      roomUsedBytes: external
          ? externalUsedBytes ?? 0
          : roomDirectory == null
          ? 0
          : await _directorySize(roomDirectory),
      availableBytes: storageStats['availableBytes'],
      totalBytes: storageStats['totalBytes'],
      maxUploadBytes: defaultMaxUploadBytes,
      folderUsedBytes: externalUsedBytes,
      folderScanStatus: external
          ? folderUsage?.status ?? 'queued'
          : 'unavailable',
      folderScannedAt: folderUsage?.scannedAt,
      folderScanMessage: folderUsage?.message,
      folderScannedFileCount: folderUsage?.fileCount,
      folderScannedFolderCount: folderUsage?.folderCount,
    );
  }

  _FolderUsageCache? _folderUsageCacheFor(DropRoomSession session) {
    final cache = _folderUsageCache;
    if (cache == null || cache.rootUri != session.hostFolderUri) {
      return null;
    }
    return cache;
  }

  void _scheduleFolderUsageScan({bool force = false}) {
    final session = _session;
    if (session?.usesExternalHostFolder != true) {
      return;
    }
    final rootUri = session!.hostFolderUri!;
    final cache = _folderUsageCacheFor(session);
    final now = DateTime.now();
    if (!force && cache != null) {
      final active = cache.status == 'queued' || cache.status == 'scanning';
      final fresh =
          cache.scannedAt != null &&
          now.difference(cache.scannedAt!) < _folderUsageScanTtl;
      if (active || fresh) {
        return;
      }
    }

    if (_folderUsageScanInFlight != null) {
      _folderUsageRescanRequested = _folderUsageRescanRequested || force;
      if (cache != null && cache.status != 'scanning') {
        _folderUsageCache = cache.copyWith(
          status: 'queued',
          updatedAt: now,
          message: 'Folder usage scan queued.',
        );
        _invalidateStorageSnapshot();
      }
      return;
    }

    final generation = ++_folderUsageScanGeneration;
    _folderUsageCache = _FolderUsageCache(
      rootUri: rootUri,
      usedBytes: cache?.usedBytes,
      fileCount: cache?.fileCount ?? 0,
      folderCount: cache?.folderCount ?? 0,
      status: 'queued',
      scannedAt: cache?.scannedAt,
      updatedAt: now,
      message: cache?.usedBytes == null
          ? 'Folder usage scan queued.'
          : 'Updating cached folder usage.',
    );
    _invalidateStorageSnapshot();

    late final Future<void> scan;
    scan = _runFolderUsageScan(rootUri: rootUri, generation: generation)
        .whenComplete(() {
          if (identical(_folderUsageScanInFlight, scan)) {
            _folderUsageScanInFlight = null;
          }
          if (_folderUsageRescanRequested) {
            _folderUsageRescanRequested = false;
            _scheduleFolderUsageScan(force: true);
          }
        });
    _folderUsageScanInFlight = scan;
  }

  Future<void> _runFolderUsageScan({
    required String rootUri,
    required int generation,
  }) async {
    final previous = _folderUsageCache?.usedBytes;
    final startedAt = DateTime.now();
    _folderUsageCache = _FolderUsageCache(
      rootUri: rootUri,
      usedBytes: previous,
      fileCount: 0,
      folderCount: 0,
      status: 'scanning',
      updatedAt: startedAt,
      message: previous == null
          ? 'Scanning selected folder.'
          : 'Refreshing folder usage.',
    );
    _invalidateStorageSnapshot();

    var bytes = 0;
    var fileCount = 0;
    var folderCount = 0;
    var visited = 0;
    var skippedFolders = 0;
    final pending = Queue<String>()..add('/');

    while (pending.isNotEmpty) {
      if (!_isFolderUsageScanCurrent(rootUri, generation)) {
        return;
      }
      final path = pending.removeFirst();
      List<HostFolderItem> items;
      try {
        items = await _hostFolderBridge.list(rootUri: rootUri, path: path);
      } catch (_) {
        skippedFolders++;
        continue;
      }

      for (final item in items) {
        if (!_isFolderUsageScanCurrent(rootUri, generation)) {
          return;
        }
        visited++;
        if (item.type == 'folder') {
          folderCount++;
          pending.add(_normalizeRoomPath(item.path));
        } else {
          fileCount++;
          bytes += max(0, item.sizeBytes);
        }

        if (visited >= _folderUsageScanMaxEntries) {
          _folderUsageCache = _FolderUsageCache(
            rootUri: rootUri,
            usedBytes: bytes,
            fileCount: fileCount,
            folderCount: folderCount,
            status: 'partial',
            scannedAt: DateTime.now(),
            updatedAt: DateTime.now(),
            message:
                'Scanned the first $_folderUsageScanMaxEntries items. Folder may be larger.',
          );
          _invalidateStorageSnapshot();
          return;
        }

        if (visited % _folderUsageScanBatchSize == 0) {
          _folderUsageCache = _FolderUsageCache(
            rootUri: rootUri,
            usedBytes: previous,
            fileCount: fileCount,
            folderCount: folderCount,
            status: 'scanning',
            scannedAt: _folderUsageCache?.scannedAt,
            updatedAt: DateTime.now(),
            message: 'Scanned $fileCount files in $folderCount folders...',
          );
          _invalidateStorageSnapshot();
          await Future<void>.delayed(_folderUsageScanYield);
        }
      }
    }

    if (!_isFolderUsageScanCurrent(rootUri, generation)) {
      return;
    }
    final completeAt = DateTime.now();
    _folderUsageCache = _FolderUsageCache(
      rootUri: rootUri,
      usedBytes: bytes,
      fileCount: fileCount,
      folderCount: folderCount,
      status: skippedFolders == 0 ? 'ready' : 'partial',
      scannedAt: completeAt,
      updatedAt: completeAt,
      message: skippedFolders == 0
          ? 'Scanned $fileCount files in $folderCount folders.'
          : 'Scanned $fileCount files. $skippedFolders folders could not be read.',
    );
    _invalidateStorageSnapshot();
  }

  bool _isFolderUsageScanCurrent(String rootUri, int generation) {
    return _folderUsageScanGeneration == generation &&
        _session?.hostFolderUri == rootUri &&
        _session?.usesExternalHostFolder == true;
  }

  void _requestFolderUsageRescan() {
    _invalidateStorageSnapshot();
    _scheduleFolderUsageScan(force: true);
  }

  Future<File> saveTextSnippet({
    required String title,
    required String body,
    String source = 'manual',
    String folderPath = '/',
  }) async {
    final session = _requireSession();
    if (session.usesExternalHostFolder) {
      final temp = await _writeTempTextFile(title: title, body: body);
      try {
        final item = await _hostFolderBridge.copyFileInto(
          rootUri: session.hostFolderUri!,
          folderPath: _guestPathForRequest(folderPath),
          sourcePath: temp.path,
          name: _entityName(temp),
          mimeType: 'text/plain',
        );
        _requestFolderUsageRescan();
        return File(item.path);
      } finally {
        if (await temp.exists()) {
          await temp.delete();
        }
      }
    }
    final textDirectory = Directory(_resolveGuestRoomPath(folderPath).path);
    await textDirectory.create(recursive: true);
    final timestamp = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '-')
        .replaceAll('.', '-');
    final safeTitle = _sanitizeName(title.isEmpty ? 'Text snippet' : title);
    final file = File('${textDirectory.path}/$timestamp-$safeTitle.txt');
    await file.writeAsString(body);
    _invalidateStorageSnapshot();
    return file;
  }

  Future<List<DropFileItem>> listFiles(String roomPath) async {
    final session = _requireSession();
    if (session.usesExternalHostFolder) {
      final items = await _hostFolderBridge.list(
        rootUri: session.hostFolderUri!,
        path: _normalizeRoomPath(roomPath),
      );
      return items.map(_itemFromHostFolderItem).toList();
    }
    final directory = Directory(_resolveRoomPath(roomPath).path);
    if (!await directory.exists()) {
      return <DropFileItem>[];
    }
    final children = await directory.list().toList();
    children.sort((a, b) {
      final aIsDir = a is Directory;
      final bIsDir = b is Directory;
      if (aIsDir != bIsDir) {
        return aIsDir ? -1 : 1;
      }
      return _entityName(
        a,
      ).toLowerCase().compareTo(_entityName(b).toLowerCase());
    });
    final items = <DropFileItem>[];
    for (final entity in children) {
      if (_entityName(entity).startsWith('.')) {
        continue;
      }
      try {
        items.add(await _itemFromEntity(entity));
      } on FileSystemException {
        continue;
      }
    }
    return items;
  }

  Future<HttpServer> _bindServer() async {
    Object? lastError;
    for (var port = defaultPort; port <= lastFallbackPort; port++) {
      try {
        final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
        _server = server;
        return server;
      } on SocketException catch (error) {
        lastError = error;
      }
    }
    throw StateError('No Drop Room ports are available: $lastError');
  }

  Future<void> _serve(HttpServer server) async {
    // Never let a browser guess a type: a guest's upload must not be read as
    // HTML or script because of what its bytes look like.
    server.defaultResponseHeaders.set('X-Content-Type-Options', 'nosniff');
    await for (final request in server) {
      unawaited(_handleRequest(request));
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      final path = request.uri.path;
      if (path == '/' || path == '/index.html') {
        await _serveIndex(request);
        return;
      }
      if (path == '/dav' || path.startsWith('/dav/')) {
        await _handleWebDav(request);
        return;
      }
      if (path == '/logo.png' && request.method == 'GET') {
        await _serveClientAsset(request, 'logo.png');
        return;
      }
      if (path == '/api/room' && request.method == 'GET') {
        await _json(request, _roomJson());
        return;
      }
      if (path == '/api/auth/login' && request.method == 'POST') {
        await _login(request);
        return;
      }
      if (path == '/api/storage' && request.method == 'GET') {
        if (!_isAuthorized(request)) {
          await _unauthorized(request);
          return;
        }
        await _json(request, (await storageSnapshot()).toJson());
        return;
      }
      if (path == '/api/files' && request.method == 'GET') {
        if (!_isAuthorized(request)) {
          await _unauthorized(request);
          return;
        }
        if (!await _permits(request, 'view')) return;
        final roomPath = request.uri.queryParameters['path'] ?? '/';
        final guestPath = _guestPathForRequest(roomPath);
        await _json(request, {
          'path': guestPath,
          'items': _guestVisible(
            await listFiles(guestPath),
          ).map((item) => item.toJson()).toList(),
        });
        return;
      }
      if (path == '/api/folders' && request.method == 'POST') {
        if (!_isAuthorized(request)) {
          await _unauthorized(request);
          return;
        }
        if (!await _permits(request, 'create_folder')) return;
        final body = await _readJson(request);
        final folderPath = body['path']?.toString() ?? '/New Folder';
        final session = _requireSession();
        if (session.usesExternalHostFolder) {
          await _hostFolderBridge.createFolder(
            rootUri: session.hostFolderUri!,
            path: _guestPathForRequest(folderPath),
          );
          _requestFolderUsageRescan();
        } else {
          await Directory(
            _resolveGuestRoomPath(folderPath).path,
          ).create(recursive: true);
          _invalidateStorageSnapshot();
        }
        await _json(request, {'ok': true}, statusCode: HttpStatus.created);
        return;
      }
      if (path == '/api/text' && request.method == 'POST') {
        if (!_isAuthorized(request)) {
          await _unauthorized(request);
          return;
        }
        if (!await _permits(request, 'text')) return;
        final body = await _readJson(request);
        final session = _requireSession();
        final file = await saveTextSnippet(
          title: body['title']?.toString() ?? 'Text snippet',
          body: body['body']?.toString() ?? '',
          source: body['source']?.toString() ?? 'browser',
          folderPath: session.defaultUploadPath,
        );
        await _json(request, {
          'ok': true,
          'id': session.usesExternalHostFolder
              ? _encodeId(file.path)
              : _idForFile(file),
        });
        return;
      }
      if (path == '/api/files/upload/check' && request.method == 'POST') {
        if (!_isAuthorized(request)) {
          await _unauthorized(request);
          return;
        }
        if (!await _permits(request, 'upload')) return;
        await _uploadCheck(request);
        return;
      }
      if (path == '/api/files/upload' && request.method == 'POST') {
        if (!_isAuthorized(request)) {
          await _unauthorized(request);
          return;
        }
        if (!await _permits(request, 'upload')) return;
        await _uploadFile(request);
        return;
      }
      if (path == '/api/files/bundle' && request.method == 'GET') {
        if (!_isAuthorized(request)) {
          await _unauthorized(request);
          return;
        }
        if (!await _permits(request, 'download')) return;
        await _downloadBundle(request);
        return;
      }
      final segments = request.uri.pathSegments;
      if (segments.length == 4 &&
          segments[0] == 'api' &&
          segments[1] == 'files') {
        final id = segments[2];
        final action = segments[3];
        if (action == 'download' && request.method == 'GET') {
          if (!_isAuthorized(request)) {
            await _unauthorized(request);
            return;
          }
          if (!await _permits(request, 'download')) return;
          await _downloadFile(request, id, asAttachment: true);
          return;
        }
        if (action == 'stream' &&
            (request.method == 'GET' || request.method == 'HEAD')) {
          if (!_isAuthorized(request)) {
            await _unauthorized(request);
            return;
          }
          if (!await _permits(request, 'streaming')) return;
          if (!_isPlayableMedia(_mimeType(_decodeId(id)))) {
            await _json(request, {
              'error':
                  'Only audio and video can be streamed. Download the file instead.',
            }, statusCode: HttpStatus.forbidden);
            return;
          }
          await _downloadFile(request, id, asAttachment: false);
          return;
        }
        if (action == 'bundle' && request.method == 'GET') {
          if (!_isAuthorized(request)) {
            await _unauthorized(request);
            return;
          }
          if (!await _permits(request, 'download')) return;
          await _downloadBundle(request, ids: <String>[id]);
          return;
        }
      }
      if (segments.length == 3 &&
          segments[0] == 'api' &&
          segments[1] == 'files') {
        final id = segments[2];
        if (request.method == 'DELETE') {
          if (!_isAuthorized(request)) {
            await _unauthorized(request);
            return;
          }
          if (!await _permits(request, 'delete')) return;
          if (_requireSession().usesExternalHostFolder) {
            await _json(request, {
              'error':
                  'Delete for OS-selected folders is not enabled in this build.',
            }, statusCode: HttpStatus.notImplemented);
            return;
          }
          final entity = _entityFromId(id, enforceGuestScope: true);
          if (entity is File && await entity.exists()) {
            await entity.delete();
          } else if (entity is Directory && await entity.exists()) {
            await entity.delete(recursive: true);
          }
          await _json(request, {'ok': true});
          return;
        }
        if (request.method == 'PATCH') {
          if (!_isAuthorized(request)) {
            await _unauthorized(request);
            return;
          }
          if (!await _permits(request, 'rename')) return;
          if (_requireSession().usesExternalHostFolder) {
            await _json(request, {
              'error':
                  'Rename for OS-selected folders is not enabled in this build.',
            }, statusCode: HttpStatus.notImplemented);
            return;
          }
          await _renameEntity(request, id);
          return;
        }
      }
      await _notFound(request);
    } on _UploadTooLargeException {
      await _respondSafely(request, {
        'error': 'This file is larger than the room upload limit.',
      }, statusCode: HttpStatus.requestEntityTooLarge);
    } on _BodyTooLargeException {
      try {
        await _rejectUpload(
          request,
          'That request is too large.',
          HttpStatus.requestEntityTooLarge,
        );
      } catch (_) {
        await _respondSafely(request, {
          'error': 'That request is too large.',
        }, statusCode: HttpStatus.requestEntityTooLarge);
      }
    } catch (error) {
      if (StorageGuard.isOutOfSpace(error)) {
        _invalidateStorageSnapshot();
        await _respondSafely(request, {
          'error':
              'The host device ran out of storage. Free up space and try again.',
        }, statusCode: HttpStatus.insufficientStorage);
        return;
      }
      // The details name host paths, so they stay in the host's log.
      debugPrint(
        'Drop Room ${request.method} ${request.uri.path} failed: $error',
      );
      if (error is FileSystemException) {
        await _respondSafely(
          request,
          {
            'error': error.osError == null
                ? error.message
                : 'That file or folder could not be accessed.',
          },
          statusCode: _isScopeViolation(error)
              ? HttpStatus.forbidden
              : HttpStatus.badRequest,
        );
        return;
      }
      await _respondSafely(request, {
        'error': 'Something went wrong in this Drop Room.',
      }, statusCode: HttpStatus.internalServerError);
    }
  }

  /// Error replies can race a half-sent response (e.g. a download that failed
  /// mid-stream); writing headers twice would throw out of the handler.
  Future<void> _respondSafely(
    HttpRequest request,
    Map<String, Object?> body, {
    required int statusCode,
  }) async {
    try {
      await _json(request, body, statusCode: statusCode);
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  /// Answers an upload that will not be accepted and drops the connection,
  /// so the client stops streaming a body nobody will read.
  Future<void> _rejectUpload(
    HttpRequest request,
    String message,
    int statusCode,
  ) async {
    final body = utf8.encode(jsonEncode({'error': message}));
    request.response
      ..statusCode = statusCode
      ..persistentConnection = false
      ..contentLength = body.length
      ..headers.contentType = ContentType.json
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    final socket = await request.response.detachSocket();
    try {
      socket.add(body);
      await socket.flush();
    } finally {
      socket.destroy();
    }
  }

  bool _isScopeViolation(FileSystemException error) {
    final message = error.message;
    return message.startsWith('Path is outside') ||
        message.startsWith('Guests can only') ||
        message.startsWith('WebDAV path');
  }

  Future<void> _uploadCheck(HttpRequest request) async {
    // A large batch lists every file name, so this body may be bigger.
    final body = await _readJson(request, limit: _maxUploadCheckBytes);
    final files = (body['files'] as List? ?? const [])
        .whereType<Map>()
        .map(
          (file) => (
            name: file['name']?.toString() ?? 'file',
            size: (file['size'] as num?)?.toInt() ?? 0,
          ),
        )
        .toList();
    final shortfall = await uploadShortfall(files);
    final snapshot = await storageSnapshot();
    await _json(request, {
      'ok': shortfall == null,
      'error': ?shortfall,
      'availableBytes': snapshot.availableBytes,
      'maxUploadBytes': defaultMaxUploadBytes,
      'requiredBytes': StorageGuard.requiredBytes(files.map((f) => f.size)),
    });
  }

  Future<void> _serveIndex(HttpRequest request) async {
    final html = await rootBundle.loadString(
      'assets/web/drop_client/index.html',
    );
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.html
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..write(html);
    await request.response.close();
  }

  Future<void> _serveClientAsset(HttpRequest request, String name) async {
    final bytes = await rootBundle.load('assets/web/drop_client/$name');
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.parse(_mimeType(name))
      ..headers.set(HttpHeaders.cacheControlHeader, 'public, max-age=3600')
      ..add(bytes.buffer.asUint8List());
    await request.response.close();
  }

  Future<void> _login(HttpRequest request) async {
    final passwordRecord = _passwordRecord;
    if (passwordRecord == null) {
      final token = _issueToken();
      await _json(request, _authJson(token));
      return;
    }
    final address = _remoteAddress(request);
    final wait = _loginThrottle.begin(address);
    if (wait != null) {
      await _tooManyAttempts(request, wait);
      return;
    }
    var matched = false;
    try {
      final body = await _readJson(request);
      final password = body['password']?.toString() ?? '';
      matched = await passwordRecord.matches(password);
    } finally {
      _loginThrottle.finish(address, success: matched);
    }
    if (!matched) {
      await _json(request, {
        'error': 'Wrong password. Ask the host for the current room password.',
      }, statusCode: HttpStatus.unauthorized);
      return;
    }
    final token = _issueToken();
    await _json(request, _authJson(token));
  }

  Future<void> _tooManyAttempts(HttpRequest request, Duration wait) {
    final seconds = max(1, (wait.inMilliseconds / 1000).ceil());
    request.response.headers.set(HttpHeaders.retryAfterHeader, '$seconds');
    return _json(request, {
      'error':
          'Too many wrong passwords from this device. Try again in $seconds seconds.',
    }, statusCode: HttpStatus.tooManyRequests);
  }

  String _remoteAddress(HttpRequest request) {
    return request.connectionInfo?.remoteAddress.address ?? 'unknown';
  }

  Future<void> _uploadFile(HttpRequest request) async {
    final destinationPath =
        request.uri.queryParameters['path'] ??
        _requireSession().defaultUploadPath;
    final contentType = request.headers.contentType;
    final name = _sanitizeName(
      request.uri.queryParameters['name'] ??
          'upload-${DateTime.now().millisecondsSinceEpoch}',
    );
    final contentLength = request.contentLength;
    if (contentLength > 0) {
      final shortfall = await uploadShortfall([
        (name: name, size: contentLength),
      ]);
      if (shortfall != null) {
        await _rejectUpload(
          request,
          shortfall,
          contentLength > defaultMaxUploadBytes
              ? HttpStatus.requestEntityTooLarge
              : HttpStatus.insufficientStorage,
        );
        return;
      }
    }
    if (contentType?.mimeType == 'multipart/form-data') {
      await _uploadMultipart(request, destinationPath);
      return;
    }
    final temp = await _tempUploadFile(name);
    try {
      await _writeStreamToFile(request, temp);
      final item = await importLocalFile(
        file: temp,
        name: name,
        folderPath: destinationPath,
        mimeType: contentType?.mimeType ?? _mimeType(name),
      );
      await _json(request, {
        'ok': true,
        'item': item.toJson(),
      }, statusCode: HttpStatus.created);
    } finally {
      if (await temp.exists()) {
        await temp.delete();
      }
    }
  }

  Future<void> _uploadMultipart(
    HttpRequest request,
    String fallbackDestinationPath,
  ) async {
    final contentType = request.headers.contentType;
    final boundary = contentType?.parameters['boundary'];
    if (boundary == null || boundary.isEmpty) {
      await _json(request, {
        'error': 'Multipart upload is missing a boundary.',
      }, statusCode: HttpStatus.badRequest);
      return;
    }

    // Parts are streamed straight to temp files; holding a multi-gigabyte
    // body in memory would crash a phone.
    var received = 0;
    final items = <Map<String, Object?>>[];
    final destination =
        request.uri.queryParameters['path'] ?? fallbackDestinationPath;
    final parts = request.cast<List<int>>().transform(
      MimeMultipartTransformer(boundary),
    );
    await for (final part in parts) {
      final parameters = _headerParameters(part.headers['content-disposition']);
      final partName = parameters['name'];
      if (partName != 'file' && partName != 'files' && partName != 'upload') {
        await part.drain<void>();
        continue;
      }
      final rawName =
          parameters['filename'] ??
          'upload-${DateTime.now().millisecondsSinceEpoch}';
      final name = _sanitizeName(rawName);
      final temp = await _tempUploadFile(name);
      try {
        received += await _writeStreamToFile(
          part,
          temp,
          limit: defaultMaxUploadBytes - received,
        );
        final item = await importLocalFile(
          file: temp,
          name: name,
          folderPath: destination,
          mimeType: part.headers['content-type'] ?? _mimeType(name),
        );
        items.add(item.toJson());
      } finally {
        if (await temp.exists()) {
          await temp.delete();
        }
      }
    }
    if (items.isEmpty) {
      await _json(request, {
        'error': 'Multipart upload did not include any file parts.',
      }, statusCode: HttpStatus.badRequest);
      return;
    }
    await _json(request, {
      'ok': true,
      'items': items,
    }, statusCode: HttpStatus.created);
  }

  Future<void> _downloadFile(
    HttpRequest request,
    String id, {
    required bool asAttachment,
  }) async {
    final session = _requireSession();
    if (session.usesExternalHostFolder) {
      final path = _decodeId(id);
      await _sendHostFolderFile(
        request,
        _guestPathForRequest(path),
        asAttachment: asAttachment,
      );
      return;
    }
    final entity = _entityFromId(id, enforceGuestScope: true);
    if (entity is! File || !await entity.exists()) {
      await _notFound(request);
      return;
    }
    await _downloadLocalFile(
      request,
      entity,
      mimeType: _mimeType(entity.path),
      fileName: _entityName(entity),
      asAttachment: asAttachment,
    );
  }

  Future<void> _downloadBundle(HttpRequest request, {List<String>? ids}) async {
    final requestedIds =
        ids ??
        (request.uri.queryParametersAll['id'] ??
            request.uri.queryParameters['ids']?.split(',') ??
            const <String>[]);
    final safeIds = requestedIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toList();
    final bundleName = _sanitizeName(
      request.uri.queryParameters['name'] ?? 'erebrus-drop-bundle',
    );
    // Only names and sizes are gathered here. Each file is read once, as the
    // archive streams, so a bundle needs no temp copy of the folder or of the
    // ZIP itself.
    final entries = await _zipEntriesForIds(safeIds);
    if (entries.isEmpty) {
      await _json(request, {
        'error': 'Choose at least one file or folder to bundle.',
      }, statusCode: HttpStatus.badRequest);
      return;
    }
    final response = request.response;
    response.statusCode = HttpStatus.ok;
    response.headers
      ..contentType = ContentType('application', 'zip')
      ..set(HttpHeaders.cacheControlHeader, 'no-store')
      ..set('Content-Security-Policy', 'sandbox')
      ..set(
        HttpHeaders.contentDisposition,
        'attachment; filename="${bundleName.replaceAll('"', '')}.zip"',
      );
    // The size is not known until the last file is read, so the body is
    // chunked and cannot be resumed with a range request.
    try {
      await response.addStream(
        zipStream(
          Stream.fromIterable(entries),
          zip64Threshold: zip64ThresholdForTesting,
        ),
      );
      await response.close();
    } catch (error) {
      // Headers are already sent; cutting the connection is the only way to
      // tell the client the archive is incomplete.
      debugPrint('Drop Room bundle failed: $error');
      try {
        (await response.detachSocket(writeHeaders: false)).destroy();
      } catch (_) {
        // Already gone.
      }
    }
  }

  /// Lowers the ZIP64 threshold so tests can check ZIP64 bundles without
  /// writing 4 GiB.
  @visibleForTesting
  int zip64ThresholdForTesting = 0xffffffff;

  Future<void> _handleWebDav(HttpRequest request) async {
    try {
      final auth = await _webDavAuthorization(request);
      if (auth.retryAfter != null) {
        request.response.headers.set(
          HttpHeaders.retryAfterHeader,
          '${max(1, (auth.retryAfter!.inMilliseconds / 1000).ceil())}',
        );
        await _webDavError(request, HttpStatus.tooManyRequests);
        return;
      }
      if (!auth.allowed) {
        request.response.headers.set(
          HttpHeaders.wwwAuthenticateHeader,
          'Basic realm="Erebrus Drop"',
        );
        await _webDavError(request, HttpStatus.unauthorized);
        return;
      }
      final capability = switch (request.method) {
        'OPTIONS' || 'LOCK' || 'UNLOCK' => null,
        'PROPFIND' => 'view',
        'GET' || 'HEAD' => 'download',
        'PUT' => 'upload',
        'MKCOL' => 'create_folder',
        'DELETE' => 'delete',
        'MOVE' => 'rename',
        _ => null,
      };
      if (capability != null && !_allows(capability)) {
        await _webDavError(request, HttpStatus.forbidden);
        return;
      }
      switch (request.method) {
        case 'OPTIONS':
          await _webDavOptions(request);
        case 'PROPFIND':
          await _webDavPropfind(request);
        case 'GET':
        case 'HEAD':
          await _webDavDownload(request);
        case 'PUT':
          await _webDavPut(request);
        case 'MKCOL':
          await _webDavMkcol(request);
        case 'DELETE':
          await _webDavDelete(request);
        case 'MOVE':
          await _webDavMove(request);
        case 'LOCK':
          await _webDavLock(request);
        case 'UNLOCK':
          request.response.statusCode = HttpStatus.noContent;
          await request.response.close();
        default:
          await _webDavError(request, HttpStatus.methodNotAllowed);
      }
    } on _UploadTooLargeException {
      await _webDavError(request, HttpStatus.requestEntityTooLarge);
    } on FileSystemException catch (error) {
      await _webDavError(
        request,
        StorageGuard.isOutOfSpace(error)
            ? HttpStatus.insufficientStorage
            : HttpStatus.forbidden,
      );
    } on FormatException {
      await _webDavError(request, HttpStatus.forbidden);
    } catch (error) {
      if (!StorageGuard.isOutOfSpace(error)) rethrow;
      await _webDavError(request, HttpStatus.insufficientStorage);
    }
  }

  Future<void> _webDavOptions(HttpRequest request) async {
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.set('DAV', '1')
      ..headers.set(
        HttpHeaders.allowHeader,
        'OPTIONS, PROPFIND, GET, HEAD, PUT, MKCOL, DELETE, MOVE',
      )
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    await request.response.close();
  }

  Future<void> _webDavPropfind(HttpRequest request) async {
    final path = _webDavRoomPath(request.uri);
    final depth = request.headers.value('Depth') ?? 'infinity';
    final item = await _webDavItem(path);
    if (item == null) {
      await _webDavError(request, HttpStatus.notFound);
      return;
    }
    final items = <DropFileItem>[item];
    if (item.type == 'folder' && depth != '0') {
      items.addAll(_guestVisible(await listFiles(path)));
    }
    final xml = StringBuffer()
      ..write('<?xml version="1.0" encoding="utf-8"?>')
      ..write('<D:multistatus xmlns:D="DAV:">');
    for (final entry in items) {
      xml.write(_webDavResponseXml(entry));
    }
    xml.write('</D:multistatus>');
    request.response
      ..statusCode = 207
      ..headers.contentType = ContentType(
        'application',
        'xml',
        charset: 'utf-8',
      )
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..write(xml.toString());
    await request.response.close();
  }

  Future<void> _webDavDownload(HttpRequest request) async {
    final path = _webDavRoomPath(request.uri);
    final item = await _webDavItem(path);
    if (item == null) {
      await _webDavError(request, HttpStatus.notFound);
      return;
    }
    if (item.type == 'folder') {
      await _webDavError(request, HttpStatus.methodNotAllowed);
      return;
    }
    await _downloadPath(request, item.path, asAttachment: false);
  }

  Future<void> _webDavPut(HttpRequest request) async {
    final path = _webDavRoomPath(request.uri);
    if (path == '/') {
      await _webDavError(request, HttpStatus.conflict);
      return;
    }
    final existing = await _webDavItem(path);
    final parent = _parentRoomPath(path);
    final name = path.split('/').where((part) => part.isNotEmpty).last;
    if (request.contentLength > 0 &&
        await uploadShortfall([(name: name, size: request.contentLength)]) !=
            null) {
      await _webDavError(request, HttpStatus.insufficientStorage);
      return;
    }
    final temp = await _tempUploadFile(name);
    try {
      await _writeStreamToFile(request, temp);
      await importLocalFile(
        file: temp,
        name: name,
        folderPath: parent,
        mimeType: request.headers.contentType?.mimeType ?? _mimeType(name),
      );
    } finally {
      if (await temp.exists()) {
        await temp.delete();
      }
    }
    request.response.statusCode = existing == null
        ? HttpStatus.created
        : HttpStatus.noContent;
    await request.response.close();
  }

  Future<void> _webDavMkcol(HttpRequest request) async {
    final path = _webDavRoomPath(request.uri);
    if (path == '/' || await _webDavItem(path) != null) {
      await _webDavError(request, HttpStatus.methodNotAllowed);
      return;
    }
    final session = _requireSession();
    if (session.usesExternalHostFolder) {
      await _hostFolderBridge.createFolder(
        rootUri: session.hostFolderUri!,
        path: _guestPathForRequest(path),
      );
      _requestFolderUsageRescan();
    } else {
      await Directory(_resolveGuestRoomPath(path).path).create(recursive: true);
      _invalidateStorageSnapshot();
    }
    request.response.statusCode = HttpStatus.created;
    await request.response.close();
  }

  Future<void> _webDavDelete(HttpRequest request) async {
    final path = _webDavRoomPath(request.uri);
    final item = await _webDavItem(path);
    if (item == null || path == '/') {
      await _webDavError(request, HttpStatus.notFound);
      return;
    }
    final session = _requireSession();
    if (session.usesExternalHostFolder) {
      if (item.type == 'folder') {
        await _webDavError(request, HttpStatus.methodNotAllowed);
        return;
      }
      await _hostFolderBridge.deleteFile(
        rootUri: session.hostFolderUri!,
        path: item.path,
      );
      _requestFolderUsageRescan();
    } else {
      final entity = _entityFromId(item.id, enforceGuestScope: true);
      if (entity is Directory) {
        await entity.delete(recursive: true);
      } else if (entity is File) {
        await entity.delete();
      }
      _invalidateStorageSnapshot();
    }
    request.response.statusCode = HttpStatus.noContent;
    await request.response.close();
  }

  Future<void> _webDavMove(HttpRequest request) async {
    final session = _requireSession();
    final destination = request.headers.value('Destination');
    if (destination == null) {
      await _webDavError(request, HttpStatus.badRequest);
      return;
    }
    final sourcePath = _webDavRoomPath(request.uri);
    final destinationPath = _webDavRoomPath(Uri.parse(destination));
    if (sourcePath == '/' || destinationPath == '/') {
      await _webDavError(request, HttpStatus.forbidden);
      return;
    }
    final sourceItem = await _webDavItem(sourcePath);
    if (sourceItem == null) {
      await _webDavError(request, HttpStatus.notFound);
      return;
    }
    final destinationParent = _parentRoomPath(destinationPath);
    final destinationParentItem = await _webDavItem(destinationParent);
    if (destinationParentItem?.type != 'folder') {
      await _webDavError(request, HttpStatus.conflict);
      return;
    }
    final destinationItem = await _webDavItem(destinationPath);
    final destinationExists = destinationItem != null;
    final overwrite = _webDavOverwrite(request);
    if (destinationExists && !overwrite) {
      await _webDavError(request, HttpStatus.preconditionFailed);
      return;
    }
    if (_isPathWithin(destinationPath, sourcePath)) {
      await _webDavError(request, HttpStatus.forbidden);
      return;
    }
    if (sourcePath == destinationPath) {
      request.response.statusCode = destinationExists
          ? HttpStatus.noContent
          : HttpStatus.created;
      await request.response.close();
      return;
    }
    if (session.usesExternalHostFolder) {
      await _moveExternalWebDavEntity(
        session: session,
        sourcePath: sourcePath,
        destinationPath: destinationPath,
        destinationExists: destinationExists,
      );
      _requestFolderUsageRescan();
      request.response.statusCode = destinationExists
          ? HttpStatus.noContent
          : HttpStatus.created;
      await request.response.close();
      return;
    }
    await _moveLocalWebDavEntity(
      sourcePath: sourcePath,
      destinationPath: destinationPath,
      destinationExists: destinationExists,
    );
    _invalidateStorageSnapshot();
    request.response.statusCode = destinationExists
        ? HttpStatus.noContent
        : HttpStatus.created;
    await request.response.close();
  }

  Future<void> _moveExternalWebDavEntity({
    required DropRoomSession session,
    required String sourcePath,
    required String destinationPath,
    required bool destinationExists,
  }) async {
    final rootUri = session.hostFolderUri!;
    String? backupPath;
    if (destinationExists) {
      backupPath = await _webDavOverwriteBackupPath(destinationPath);
      await _hostFolderBridge.moveItem(
        rootUri: rootUri,
        path: _guestPathForRequest(destinationPath),
        destinationPath: _guestPathForRequest(backupPath),
      );
    }
    try {
      await _hostFolderBridge.moveItem(
        rootUri: rootUri,
        path: _guestPathForRequest(sourcePath),
        destinationPath: _guestPathForRequest(destinationPath),
      );
      if (backupPath != null) {
        try {
          await _hostFolderBridge.deleteFile(
            rootUri: rootUri,
            path: _guestPathForRequest(backupPath),
          );
        } catch (_) {
          // The requested MOVE has already succeeded. A leftover hidden backup
          // is better than turning a successful client operation into a failure.
        }
      }
    } catch (_) {
      if (backupPath != null && await _webDavItem(destinationPath) == null) {
        try {
          await _hostFolderBridge.moveItem(
            rootUri: rootUri,
            path: _guestPathForRequest(backupPath),
            destinationPath: _guestPathForRequest(destinationPath),
          );
        } catch (_) {
          // Preserve the original platform error for the WebDAV response.
        }
      }
      rethrow;
    }
  }

  Future<void> _moveLocalWebDavEntity({
    required String sourcePath,
    required String destinationPath,
    required bool destinationExists,
  }) async {
    final source = _entityFromId(
      _encodeId(sourcePath),
      enforceGuestScope: true,
    );
    if (!await source.exists()) {
      throw const FileSystemException('Source does not exist.');
    }
    final target = _resolveGuestRoomPath(destinationPath);
    FileSystemEntity? backup;
    if (destinationExists) {
      final existing = _entityFromId(
        _encodeId(destinationPath),
        enforceGuestScope: true,
      );
      backup = await _moveExistingDestinationAside(existing);
    }
    try {
      if (source is Directory) {
        await source.rename(target.path);
      } else if (source is File) {
        await source.rename(target.path);
      }
      if (backup != null && await backup.exists()) {
        if (backup is Directory) {
          await backup.delete(recursive: true);
        } else {
          await backup.delete();
        }
      }
    } catch (_) {
      if (backup != null && await backup.exists() && !await target.exists()) {
        if (backup is Directory) {
          await backup.rename(target.path);
        } else if (backup is File) {
          await backup.rename(target.path);
        }
      }
      rethrow;
    }
  }

  Future<String> _webDavOverwriteBackupPath(String destinationPath) async {
    final parent = _parentRoomPath(destinationPath);
    final name = _normalizeRoomPath(
      destinationPath,
    ).split('/').where((part) => part.isNotEmpty).last;
    var index = 0;
    while (true) {
      final candidateName =
          '.erebrus-move-overwrite-${DateTime.now().microsecondsSinceEpoch}-$index-$name';
      final candidatePath = parent == '/'
          ? '/$candidateName'
          : '$parent/$candidateName';
      if (await _webDavItem(candidatePath) == null) {
        return candidatePath;
      }
      index++;
    }
  }

  Future<FileSystemEntity> _moveExistingDestinationAside(
    FileSystemEntity existing,
  ) async {
    final parent = existing.parent;
    final name = _entityName(existing);
    var index = 0;
    while (true) {
      final candidatePath =
          '${parent.path}/.erebrus-move-overwrite-${DateTime.now().microsecondsSinceEpoch}-$index-$name';
      final candidateFile = File(candidatePath);
      final candidateDirectory = Directory(candidatePath);
      if (!await candidateFile.exists() && !await candidateDirectory.exists()) {
        if (existing is Directory) {
          return existing.rename(candidatePath);
        }
        return (existing as File).rename(candidatePath);
      }
      index++;
    }
  }

  Future<void> _webDavLock(HttpRequest request) async {
    final token = _randomToken(16);
    final xml =
        '<?xml version="1.0" encoding="utf-8"?>'
        '<D:prop xmlns:D="DAV:"><D:lockdiscovery><D:activelock>'
        '<D:locktype><D:write/></D:locktype>'
        '<D:lockscope><D:exclusive/></D:lockscope>'
        '<D:depth>0</D:depth><D:timeout>Second-3600</D:timeout>'
        '<D:locktoken><D:href>opaquelocktoken:$token</D:href></D:locktoken>'
        '</D:activelock></D:lockdiscovery></D:prop>';
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.set('Lock-Token', '<opaquelocktoken:$token>')
      ..headers.contentType = ContentType(
        'application',
        'xml',
        charset: 'utf-8',
      )
      ..write(xml);
    await request.response.close();
  }

  Future<void> _downloadPath(
    HttpRequest request,
    String path, {
    required bool asAttachment,
  }) async {
    final session = _requireSession();
    final guestPath = _guestPathForRequest(path);
    if (session.usesExternalHostFolder) {
      await _sendHostFolderFile(request, guestPath, asAttachment: asAttachment);
      return;
    }
    final entity = _entityFromId(_encodeId(guestPath), enforceGuestScope: true);
    if (entity is! File || !await entity.exists()) {
      await _webDavError(request, HttpStatus.notFound);
      return;
    }
    await _downloadLocalFile(
      request,
      entity,
      mimeType: _mimeType(entity.path),
      fileName: _entityName(entity),
      asAttachment: asAttachment,
    );
  }

  Future<DropFileItem?> _webDavItem(String path) async {
    final guestPath = _guestPathForRequest(path);
    if (guestPath == '/') {
      final session = _requireSession();
      return DropFileItem(
        id: _encodeId('/'),
        name: session.hostFolderName ?? 'Erebrus Drop',
        type: 'folder',
        path: '/',
        sizeBytes: 0,
        createdAt: session.createdAt,
        modifiedAt: DateTime.now(),
        mimeType: null,
        streamable: false,
      );
    }
    final session = _requireSession();
    if (session.usesExternalHostFolder) {
      final children = await listFiles(_parentRoomPath(guestPath));
      for (final item in children) {
        if (item.path == guestPath) return item;
      }
      return null;
    }
    final entity = _entityFromId(_encodeId(guestPath), enforceGuestScope: true);
    if (!await entity.exists()) return null;
    return _itemFromEntity(entity);
  }

  String _webDavResponseXml(DropFileItem item) {
    final isFolder = item.type == 'folder';
    final href = _webDavHref(item.path, isFolder: isFolder);
    final modified = HttpDate.format(item.modifiedAt.toUtc());
    final contentType = item.mimeType ?? 'application/octet-stream';
    return '<D:response>'
        '<D:href>${_xmlEscape(href)}</D:href>'
        '<D:propstat><D:prop>'
        '<D:displayname>${_xmlEscape(item.name)}</D:displayname>'
        '<D:resourcetype>${isFolder ? '<D:collection/>' : ''}</D:resourcetype>'
        '<D:getlastmodified>${_xmlEscape(modified)}</D:getlastmodified>'
        '${isFolder ? '' : '<D:getcontentlength>${item.sizeBytes}</D:getcontentlength>'}'
        '${isFolder ? '' : '<D:getcontenttype>${_xmlEscape(contentType)}</D:getcontenttype>'}'
        '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
        '</D:response>';
  }

  String _webDavHref(String path, {required bool isFolder}) {
    final normalized = _normalizeRoomPath(path);
    final suffix = normalized == '/'
        ? ''
        : normalized
              .split('/')
              .where((part) => part.isNotEmpty)
              .map(Uri.encodeComponent)
              .join('/');
    final href = suffix.isEmpty ? '/dav/' : '/dav/$suffix';
    return isFolder && !href.endsWith('/') ? '$href/' : href;
  }

  String _webDavRoomPath(Uri uri) {
    final segments = uri.pathSegments;
    if (segments.isEmpty || segments.first != 'dav') {
      throw const FileSystemException('WebDAV path is outside /dav.');
    }
    final roomSegments = <String>[];
    for (final segment in segments.skip(1)) {
      if (segment.isEmpty) continue;
      if (segment == '.' ||
          segment == '..' ||
          segment.contains('/') ||
          segment.contains('\\') ||
          segment.contains('\u0000')) {
        throw const FileSystemException('WebDAV path is forbidden.');
      }
      final safe = _sanitizeName(segment);
      if (safe.isEmpty) {
        throw const FileSystemException('WebDAV path is forbidden.');
      }
      roomSegments.add(safe);
    }
    return roomSegments.isEmpty ? '/' : '/${roomSegments.join('/')}';
  }

  String _parentRoomPath(String path) {
    final parts = _normalizeRoomPath(
      path,
    ).split('/').where((part) => part.isNotEmpty).toList();
    if (parts.isEmpty) return '/';
    parts.removeLast();
    return parts.isEmpty ? '/' : '/${parts.join('/')}';
  }

  Future<({bool allowed, Duration? retryAfter})> _webDavAuthorization(
    HttpRequest request,
  ) async {
    const allowed = (allowed: true, retryAfter: null);
    const denied = (allowed: false, retryAfter: null);
    if (_isAuthorized(request)) return allowed;
    final passwordRecord = _passwordRecord;
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (passwordRecord == null) return allowed;
    if (header == null || !header.startsWith('Basic ')) return denied;
    final key = sha256.convert(utf8.encode(header)).toString();
    final verifiedUntil = _verifiedBasic[key];
    if (verifiedUntil != null) {
      if (DateTime.now().isBefore(verifiedUntil)) return allowed;
      _verifiedBasic.remove(key);
    }
    // A client opening a folder sends several requests at once with the same
    // credential; they share one check.
    final pending = _basicChecks[key];
    if (pending != null) {
      return await pending ? allowed : denied;
    }
    final address = _remoteAddress(request);
    final wait = _loginThrottle.begin(address);
    if (wait != null) return (allowed: false, retryAfter: wait);
    final check = _checkBasicPassword(passwordRecord, header);
    _basicChecks[key] = check;
    var matched = false;
    try {
      matched = await check;
    } finally {
      _basicChecks.remove(key);
      _loginThrottle.finish(address, success: matched);
    }
    if (!matched) return denied;
    if (_verifiedBasic.length >= 64) _verifiedBasic.clear();
    _verifiedBasic[key] = DateTime.now().add(_tokenLifetime);
    return allowed;
  }

  Future<bool> _checkBasicPassword(
    _PasswordRecord passwordRecord,
    String header,
  ) async {
    try {
      final decoded = utf8.decode(base64.decode(header.substring(6).trim()));
      final separator = decoded.indexOf(':');
      final password = separator < 0
          ? decoded
          : decoded.substring(separator + 1);
      return await passwordRecord.matches(password);
    } catch (_) {
      return false;
    }
  }

  bool _webDavOverwrite(HttpRequest request) {
    final value = request.headers.value('Overwrite')?.trim().toUpperCase();
    return value == null || value == 'T';
  }

  bool _isPathWithin(String candidatePath, String parentPath) {
    final candidate = _normalizeRoomPath(candidatePath);
    final parent = _normalizeRoomPath(parentPath);
    return parent != '/' && candidate.startsWith('$parent/');
  }

  Future<void> _webDavError(HttpRequest request, int statusCode) async {
    request.response
      ..statusCode = statusCode
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    await request.response.close();
  }

  String _xmlEscape(String value) {
    return value
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }

  Future<List<ZipStreamEntry>> _zipEntriesForIds(List<String> ids) async {
    final session = _requireSession();
    final entries = <ZipStreamEntry>[];
    if (session.usesExternalHostFolder) {
      for (final id in ids) {
        final path = _decodeId(id);
        _guestPathForRequest(path);
        await _collectExternalZipEntries(
          path: path,
          zipPrefix: _zipRootName(path),
          entries: entries,
        );
      }
      return entries;
    }

    for (final id in ids) {
      final entity = _entityFromId(id, enforceGuestScope: true);
      if (entity is File && await entity.exists()) {
        final size = (await entity.stat()).size;
        entries.add(_localZipEntry(_entityName(entity), entity, size));
      } else if (entity is Directory && await entity.exists()) {
        await _collectLocalZipEntries(
          directory: entity,
          zipPrefix: _entityName(entity),
          entries: entries,
        );
      }
    }
    return entries;
  }

  ZipStreamEntry _localZipEntry(String path, File file, int size) =>
      ZipStreamEntry(path: path, expectedSize: size, open: file.openRead);

  Future<void> _collectExternalZipEntries({
    required String path,
    required String zipPrefix,
    required List<ZipStreamEntry> entries,
  }) async {
    final session = _requireSession();
    final rootUri = session.hostFolderUri!;
    try {
      final children = await _hostFolderBridge.list(
        rootUri: rootUri,
        path: path,
      );
      for (final child in children) {
        final childZipPath = '$zipPrefix/${_sanitizeName(child.name)}';
        if (child.type == 'folder') {
          await _collectExternalZipEntries(
            path: child.path,
            zipPrefix: childZipPath,
            entries: entries,
          );
        } else {
          entries.add(
            ZipStreamEntry(
              path: childZipPath,
              expectedSize: child.sizeBytes,
              open: () => _readHostFolderFile(rootUri, child.path),
            ),
          );
        }
      }
    } on PlatformException {
      entries.add(
        ZipStreamEntry(
          path: _zipRootName(path),
          open: () => _readHostFolderFile(rootUri, path),
        ),
      );
    }
  }

  /// Reads one file from the selected Drop folder for a bundle: in place
  /// where the platform allows, otherwise through a cached copy that is
  /// deleted as soon as the file has been streamed.
  Stream<List<int>> _readHostFolderFile(String rootUri, String path) async* {
    final local = await _hostFolderBridge.localFile(
      rootUri: rootUri,
      path: path,
    );
    if (local != null) {
      yield* local.openRead();
      return;
    }
    HostFileReader? reader;
    try {
      reader = await _hostFolderBridge.openFileReader(
        rootUri: rootUri,
        path: path,
      );
    } on PlatformException {
      reader = null;
    }
    if (reader != null) {
      try {
        yield* reader.read(0, reader.size);
      } finally {
        await reader.close();
      }
      return;
    }
    final cached = await _hostFolderBridge.copyFileToCache(
      rootUri: rootUri,
      path: path,
    );
    final file = File(cached.path);
    try {
      yield* file.openRead();
    } finally {
      if (await file.exists()) await file.delete();
    }
  }

  Future<void> _collectLocalZipEntries({
    required Directory directory,
    required String zipPrefix,
    required List<ZipStreamEntry> entries,
  }) async {
    await for (final entity in directory.list(followLinks: false)) {
      final name = _entityName(entity);
      if (name.startsWith('.') || name.endsWith('.part')) continue;
      final zipPath = '$zipPrefix/$name';
      if (entity is Directory) {
        await _collectLocalZipEntries(
          directory: entity,
          zipPrefix: zipPath,
          entries: entries,
        );
      } else if (entity is File) {
        entries.add(
          _localZipEntry(zipPath, entity, (await entity.stat()).size),
        );
      }
    }
  }

  String _zipRootName(String path) {
    final parts = _normalizeRoomPath(
      path,
    ).split('/').where((part) => part.isNotEmpty);
    return parts.isEmpty ? 'Drop Folder' : _sanitizeName(parts.last);
  }

  Future<void> _downloadLocalFile(
    HttpRequest request,
    File entity, {
    required String mimeType,
    required String fileName,
    required bool asAttachment,
  }) async {
    await _sendRanged(
      request,
      size: (await entity.stat()).size,
      mimeType: mimeType,
      fileName: fileName,
      asAttachment: asAttachment,
      open: entity.openRead,
    );
  }

  /// Serves a file from the selected Drop folder without copying it where the
  /// platform allows: desktop reads it in place and Android reads byte ranges
  /// natively. Elsewhere one cached copy is shared by every range request, so
  /// seeking in a video does not copy the whole file again each time.
  Future<void> _sendHostFolderFile(
    HttpRequest request,
    String path, {
    required bool asAttachment,
  }) async {
    final rootUri = _requireSession().hostFolderUri!;
    final local = await _hostFolderBridge.localFile(
      rootUri: rootUri,
      path: path,
    );
    if (local != null) {
      await _downloadLocalFile(
        request,
        local,
        mimeType: _mimeType(local.path),
        fileName: _entityName(local),
        asAttachment: asAttachment,
      );
      return;
    }
    HostFileReader? reader;
    try {
      reader = await _hostFolderBridge.openFileReader(
        rootUri: rootUri,
        path: path,
      );
    } on PlatformException {
      reader = null; // Not a seekable document; use the cached copy below.
    }
    if (reader != null) {
      try {
        await _sendRanged(
          request,
          size: reader.size,
          mimeType: reader.mimeType,
          fileName: reader.name,
          asAttachment: asAttachment,
          open: reader.read,
        );
      } finally {
        await reader.close();
      }
      return;
    }
    final cached = await _hostFileCache.acquire(
      key: '$rootUri|$path',
      copy: () =>
          _hostFolderBridge.copyFileToCache(rootUri: rootUri, path: path),
    );
    try {
      await _downloadLocalFile(
        request,
        File(cached.path),
        mimeType: cached.mimeType,
        fileName: cached.name,
        asAttachment: asAttachment,
      );
    } finally {
      _hostFileCache.release('$rootUri|$path');
    }
  }

  /// Writes [size] bytes from [open] honoring a single HTTP Range header,
  /// including suffix ranges (`bytes=-500`). Unsatisfiable ranges get 416.
  Future<void> _sendRanged(
    HttpRequest request, {
    required int size,
    required String mimeType,
    required String fileName,
    required bool asAttachment,
    required Stream<List<int>> Function(int start, int end) open,
  }) async {
    final range = request.headers.value(HttpHeaders.rangeHeader);
    final response = request.response;
    response.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..contentType = ContentType.parse(mimeType)
      ..set(HttpHeaders.cacheControlHeader, 'no-store')
      // A file opened in the browser runs in an opaque origin with scripts
      // off, so it cannot read the room session or call the room API.
      ..set('Content-Security-Policy', 'sandbox');
    // Only audio and video play inline; HTML, SVG, PDF and everything else
    // is handed to the browser as a download.
    if (asAttachment || !_isPlayableMedia(mimeType)) {
      response.headers.set(
        HttpHeaders.contentDisposition,
        'attachment; filename="${fileName.replaceAll('"', '')}"',
      );
    }

    var start = 0;
    var end = size - 1;
    final match = range == null
        ? null
        : RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range.trim());
    if (match != null) {
      final first = match.group(1)!;
      final last = match.group(2)!;
      if (first.isEmpty && last.isNotEmpty) {
        start = max(0, size - int.parse(last));
      } else if (first.isNotEmpty) {
        start = int.parse(first);
        if (last.isNotEmpty) end = min(int.parse(last), size - 1);
      }
      if (start >= size || start > end || (first.isEmpty && last.isEmpty)) {
        response
          ..statusCode = HttpStatus.requestedRangeNotSatisfiable
          ..headers.set(HttpHeaders.contentRangeHeader, 'bytes */$size')
          ..contentLength = 0;
        await response.close();
        return;
      }
      response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$size',
        );
    } else {
      response.statusCode = HttpStatus.ok;
    }

    response.contentLength = max(0, end - start + 1);
    if (request.method == 'HEAD' || size == 0) {
      await response.close();
      return;
    }
    await response.addStream(open(start, end + 1));
    await response.close();
  }

  Future<void> _renameEntity(HttpRequest request, String id) async {
    final entity = _entityFromId(id, enforceGuestScope: true);
    final body = await _readJson(request);
    final newName = _sanitizeName(body['name']?.toString() ?? '');
    if (newName.isEmpty) {
      await _json(request, {
        'error': 'Choose a file or folder name.',
      }, statusCode: HttpStatus.badRequest);
      return;
    }
    final parent = entity.parent;
    final nextPath = '${parent.path}/$newName';
    if (entity is File) {
      await entity.rename(nextPath);
    } else if (entity is Directory) {
      await entity.rename(nextPath);
    }
    await _json(request, {'ok': true});
  }

  Map<String, Object?> _roomJson() {
    final session = _requireSession();
    return {
      'roomId': session.id,
      'roomName': session.name,
      'deviceName': session.deviceName,
      'devicePlatform': Platform.operatingSystem,
      'deviceType': Platform.isAndroid || Platform.isIOS ? 'phone' : 'desktop',
      'authRequired': session.authRequired,
      'permissions': session.permission.apiValues,
      'serverVersion': '1.1.0',
      'baseUrl': session.baseUrl,
      'defaultUploadPath': session.defaultUploadPath,
      'hostFolderName': session.hostFolderName,
      'hostFolderPlatform': session.hostFolderPlatform,
      'storageSource': session.usesExternalHostFolder
          ? 'external'
          : 'appManaged',
      'scopePath': session.permission == RoomPermission.dropFolderOnly
          ? session.defaultUploadPath
          : '/',
      'scopedToDefaultFolder':
          session.permission == RoomPermission.dropFolderOnly,
      'capabilities': {
        'upload': true,
        'multipartUpload': true,
        'download': true,
        'bundleDownload': true,
        'folders': true,
        'streaming': true,
        'text': true,
        'webdav': true,
        'ocr': false,
        'serverToServer': false,
      },
      'webdavUrl': '${session.baseUrl}/dav',
    };
  }

  Map<String, Object?> _authJson(String token) {
    final session = _requireSession();
    final expiresAt = _tokens[token]!;
    return {
      'token': token,
      'expiresAt': expiresAt.toIso8601String(),
      'permissions': session.permission.apiValues,
      'scopePath': session.permission == RoomPermission.dropFolderOnly
          ? session.defaultUploadPath
          : '/',
    };
  }

  /// Whether the room's permission preset grants [capability]. Streaming is
  /// also allowed wherever downloads are, since it reads the same bytes.
  bool _allows(String capability) {
    final granted = _requireSession().permission.apiValues;
    if (granted.contains(capability)) return true;
    return capability == 'streaming' && granted.contains('download');
  }

  /// Answers 403 and returns false when the room does not grant [capability].
  Future<bool> _permits(HttpRequest request, String capability) async {
    if (_allows(capability)) return true;
    await _json(request, {
      'error': _forbiddenMessage(capability),
    }, statusCode: HttpStatus.forbidden);
    return false;
  }

  String _forbiddenMessage(String capability) {
    return switch (capability) {
      'view' => 'The host turned off browsing in this room.',
      'upload' => 'The host turned off uploads in this room.',
      'download' ||
      'streaming' => 'The host turned off downloads in this room.',
      'create_folder' => 'The host turned off new folders in this room.',
      'text' => 'The host turned off text notes in this room.',
      'delete' => 'The host turned off deleting in this room.',
      'rename' => 'The host turned off renaming in this room.',
      _ => 'The host does not allow that in this room.',
    };
  }

  bool _isAuthorized(HttpRequest request) {
    if (_passwordRecord == null) {
      return true;
    }
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    final tokenFromHeader = header != null && header.startsWith('Bearer ')
        ? header.substring(7)
        : null;
    final token =
        tokenFromHeader ??
        request.headers.value('x-drop-token') ??
        request.uri.queryParameters['token'];
    if (token == null) {
      return false;
    }
    final expiresAt = _tokens[token];
    if (expiresAt == null || DateTime.now().isAfter(expiresAt)) {
      _tokens.remove(token);
      return false;
    }
    return true;
  }

  String _issueToken() {
    final token = _randomToken(32);
    _tokens[token] = DateTime.now().add(_tokenLifetime);
    return token;
  }

  /// Reads a JSON object body of at most [limit] bytes. Login reads one
  /// before any credential check, so the cap is what keeps a multi-gigabyte
  /// POST from exhausting the host's memory.
  Future<Map<String, Object?>> _readJson(
    HttpRequest request, {
    int limit = _maxJsonBytes,
  }) async {
    if (request.contentLength > limit) {
      throw const _BodyTooLargeException();
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in request) {
      if (bytes.length + chunk.length > limit) {
        throw const _BodyTooLargeException();
      }
      bytes.add(chunk);
    }
    final body = utf8.decode(bytes.takeBytes());
    if (body.trim().isEmpty) {
      return <String, Object?>{};
    }
    final decoded = jsonDecode(body);
    return decoded is Map<String, Object?> ? decoded : <String, Object?>{};
  }

  Future<void> _json(
    HttpRequest request,
    Map<String, Object?> body, {
    int statusCode = HttpStatus.ok,
  }) async {
    request.response
      ..statusCode = statusCode
      ..headers.contentType = ContentType.json
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..write(jsonEncode(body));
    await request.response.close();
  }

  Future<void> _unauthorized(HttpRequest request) {
    return _json(request, {
      'error': 'This Drop Room needs a valid session. Log in again.',
    }, statusCode: HttpStatus.unauthorized);
  }

  Future<void> _notFound(HttpRequest request) {
    return _json(request, {
      'error': 'That Drop Room item was not found.',
    }, statusCode: HttpStatus.notFound);
  }

  DropRoomSession _requireSession() {
    final session = _session;
    if (session == null) {
      throw StateError('Drop Room is not running');
    }
    return session;
  }

  Future<int> _directorySize(Directory directory) async {
    if (!await directory.exists()) {
      return 0;
    }
    var total = 0;
    await for (final entity in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File) {
        final name = _entityName(entity);
        if (name.startsWith('.') || name.endsWith('.part')) {
          continue;
        }
        try {
          total += await entity.length();
        } on FileSystemException {
          // Upload temp files can disappear between list() and length().
          continue;
        }
      }
    }
    return total;
  }

  Future<DropFileItem> _itemFromEntity(FileSystemEntity entity) async {
    final stat = await entity.stat();
    final isDirectory = entity is Directory;
    final name = _entityName(entity);
    final id = isDirectory
        ? _idForDirectory(entity)
        : _idForFile(entity as File);
    final mimeType = isDirectory ? null : _mimeType(entity.path);
    return DropFileItem(
      id: id,
      name: name,
      type: isDirectory ? 'folder' : 'file',
      path: _relativeRoomPath(entity),
      sizeBytes: isDirectory ? 0 : stat.size,
      createdAt: stat.changed,
      modifiedAt: stat.modified,
      mimeType: mimeType,
      streamable:
          mimeType?.startsWith('video/') == true ||
          mimeType?.startsWith('audio/') == true,
    );
  }

  DropFileItem _itemFromHostFolderItem(HostFolderItem item) {
    final isDirectory = item.type == 'folder';
    final mimeType = isDirectory ? null : item.mimeType ?? _mimeType(item.name);
    return DropFileItem(
      id: _encodeId(item.path),
      name: item.name,
      type: isDirectory ? 'folder' : 'file',
      path: _normalizeRoomPath(item.path),
      sizeBytes: isDirectory ? 0 : item.sizeBytes,
      createdAt: item.modifiedAt,
      modifiedAt: item.modifiedAt,
      mimeType: mimeType,
      streamable:
          mimeType?.startsWith('video/') == true ||
          mimeType?.startsWith('audio/') == true,
    );
  }

  Future<File> _writeTempTextFile({
    required String title,
    required String body,
  }) async {
    final tempDirectory = await getTemporaryDirectory();
    final textDirectory = Directory('${tempDirectory.path}/ErebrusDropText');
    await textDirectory.create(recursive: true);
    final timestamp = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '-')
        .replaceAll('.', '-');
    final safeTitle = _sanitizeName(title.isEmpty ? 'Text snippet' : title);
    final file = File('${textDirectory.path}/$timestamp-$safeTitle.txt');
    await file.writeAsString(body);
    return file;
  }

  Future<File> _tempUploadFile(String name) async {
    final tempDirectory = await _stagingDirectory();
    final tempUploadDirectory = Directory(
      '${tempDirectory.path}/ErebrusDropUploads',
    );
    await tempUploadDirectory.create(recursive: true);
    return _uniqueFile(
      tempUploadDirectory,
      '.${DateTime.now().microsecondsSinceEpoch}-${_sanitizeName(name)}.part',
    );
  }

  /// The app temp folder, or the system one where path_provider is not
  /// available (headless tests).
  Future<Directory> _stagingDirectory() async {
    try {
      return await getTemporaryDirectory();
    } catch (_) {
      return Directory.systemTemp;
    }
  }

  /// Writes [source] to [target], returning the byte count. Throws
  /// [_UploadTooLargeException] past [limit] bytes.
  Future<int> _writeStreamToFile(
    Stream<List<int>> source,
    File target, {
    int limit = defaultMaxUploadBytes,
  }) async {
    // Flushing every few MiB keeps memory flat and surfaces a full disk while
    // the upload is still running instead of after the last byte arrives.
    const flushEvery = 8 * 1024 * 1024;
    var received = 0;
    var unflushed = 0;
    final sink = target.openWrite();
    try {
      await for (final chunk in source) {
        received += chunk.length;
        if (received > limit) {
          throw const _UploadTooLargeException();
        }
        sink.add(chunk);
        unflushed += chunk.length;
        if (unflushed >= flushEvery) {
          unflushed = 0;
          await sink.flush();
        }
      }
      await sink.flush();
    } finally {
      try {
        await sink.close();
      } catch (_) {
        // The flush above already reported the write failure.
      }
    }
    return received;
  }

  Map<String, String> _headerParameters(String? header) {
    final parameters = <String, String>{};
    if (header == null) return parameters;
    for (final segment in header.split(';').skip(1)) {
      final separator = segment.indexOf('=');
      if (separator <= 0) continue;
      final key = segment.substring(0, separator).trim().toLowerCase();
      var value = segment.substring(separator + 1).trim();
      if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
        value = value.substring(1, value.length - 1);
      }
      parameters[key] = value;
    }
    return parameters;
  }

  Future<File> _uniqueFile(Directory directory, String requestedName) async {
    final safe = _sanitizeName(requestedName).isEmpty
        ? 'download'
        : _sanitizeName(requestedName);
    final dot = safe.lastIndexOf('.');
    final base = dot > 0 ? safe.substring(0, dot) : safe;
    final extension = dot > 0 ? safe.substring(dot) : '';
    var candidate = File('${directory.path}/$safe');
    var index = 1;
    while (await candidate.exists()) {
      candidate = File('${directory.path}/$base-$index$extension');
      index++;
    }
    return candidate;
  }

  FileSystemEntity _entityFromId(String id, {bool enforceGuestScope = false}) {
    final path = _decodeId(id);
    final resolvedPath = enforceGuestScope
        ? _resolveGuestRoomPath(path).path
        : _resolveRoomPath(path).path;
    final directory = Directory(resolvedPath);
    if (directory.existsSync()) {
      return directory;
    }
    return File(resolvedPath);
  }

  String _idForFile(File file) => _encodeId(_relativeRoomPath(file));

  String _idForDirectory(Directory directory) =>
      _encodeId(_relativeRoomPath(directory));

  String _encodeId(String path) {
    return base64Url.encode(utf8.encode(path)).replaceAll('=', '');
  }

  String _decodeId(String id) {
    final padding = '=' * ((4 - id.length % 4) % 4);
    return utf8.decode(base64Url.decode('$id$padding'));
  }

  File _resolveRoomPath(String requestedPath) {
    final session = _requireSession();
    final normalized = _normalizeRoomPath(requestedPath);
    final withoutLeadingSlash = normalized == '/'
        ? ''
        : normalized.substring(1);
    final target = File('${session.roomDirectory.path}/$withoutLeadingSlash');
    final rootPath = session.roomDirectory.absolute.path;
    final targetPath = target.absolute.path;
    if (requestedPath.contains('..') ||
        targetPath != rootPath && !targetPath.startsWith('$rootPath/')) {
      throw const FileSystemException('Path is outside this Drop Room');
    }
    return target;
  }

  File _resolveGuestRoomPath(String requestedPath) {
    return _resolveRoomPath(_guestPathForRequest(requestedPath));
  }

  String _guestPathForRequest(String requestedPath) {
    final session = _requireSession();
    final normalized = _normalizeRoomPath(requestedPath);
    if (session.permission != RoomPermission.dropFolderOnly) {
      return normalized;
    }
    final scope = session.defaultUploadPath;
    if (scope == '/') {
      return normalized;
    }
    if (normalized == '/') {
      return scope;
    }
    if (normalized == scope || normalized.startsWith('$scope/')) {
      return normalized;
    }
    throw const FileSystemException(
      'Guests can only access the host selected drop folder',
    );
  }

  String _normalizeRoomPath(String input) {
    final clean = input.trim().isEmpty ? '/' : input.trim();
    final parts = clean
        .split('/')
        .where((part) => part.isNotEmpty && part != '.' && part != '..')
        .map(_sanitizeName)
        .where((part) => part.isNotEmpty)
        .toList();
    return parts.isEmpty ? '/' : '/${parts.join('/')}';
  }

  String _relativeRoomPath(FileSystemEntity entity) {
    final root = _requireSession().roomDirectory.absolute.path;
    final path = entity.absolute.path;
    if (path == root) {
      return '/';
    }
    return path.substring(root.length).replaceAll('\\', '/');
  }

  String _sanitizeName(String name) {
    return name
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '-')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  String _entityName(FileSystemEntity entity) {
    return entity.uri.pathSegments.where((segment) => segment.isNotEmpty).last;
  }

  bool _isPlayableMedia(String mimeType) {
    final type = mimeType.toLowerCase();
    return type.startsWith('audio/') || type.startsWith('video/');
  }

  /// A "Media streaming only" room shows guests folders and the media they
  /// can play, not the names of every other file in it.
  List<DropFileItem> _guestVisible(List<DropFileItem> items) {
    if (_requireSession().permission != RoomPermission.mediaStreamingOnly) {
      return items;
    }
    return items
        .where((item) => item.type == 'folder' || item.streamable)
        .toList();
  }

  String _mimeType(String path) {
    final extension = path.split('.').last.toLowerCase();
    switch (extension) {
      case 'png':
        return 'image/png';
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'gif':
        return 'image/gif';
      case 'webp':
        return 'image/webp';
      case 'svg':
        return 'image/svg+xml';
      case 'pdf':
        return 'application/pdf';
      case 'txt':
      case 'log':
      case 'md':
        return 'text/plain';
      case 'html':
        return 'text/html';
      case 'json':
        return 'application/json';
      case 'mp4':
        return 'video/mp4';
      case 'mov':
        return 'video/quicktime';
      case 'm4v':
        return 'video/x-m4v';
      case 'webm':
        return 'video/webm';
      case 'flac':
        return 'audio/flac';
      case 'opus':
      case 'ogg':
        return 'audio/ogg';
      case 'mkv':
        return 'video/x-matroska';
      case 'mp3':
        return 'audio/mpeg';
      case 'm4a':
        return 'audio/mp4';
      case 'wav':
        return 'audio/wav';
      case 'zip':
        return 'application/zip';
      default:
        return 'application/octet-stream';
    }
  }

  String _randomToken(int byteLength) {
    final random = Random.secure();
    final bytes = List<int>.generate(byteLength, (_) => random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  void _invalidateStorageSnapshot() {
    _lastStorageSnapshot = null;
    _lastStorageSnapshotAt = null;
  }
}

class _UploadTooLargeException implements Exception {
  const _UploadTooLargeException();
}

class _FolderUsageCache {
  const _FolderUsageCache({
    required this.rootUri,
    required this.usedBytes,
    required this.fileCount,
    required this.folderCount,
    required this.status,
    required this.updatedAt,
    this.scannedAt,
    this.message,
  });

  final String rootUri;
  final int? usedBytes;
  final int fileCount;
  final int folderCount;
  final String status;
  final DateTime updatedAt;
  final DateTime? scannedAt;
  final String? message;

  _FolderUsageCache copyWith({
    int? usedBytes,
    int? fileCount,
    int? folderCount,
    String? status,
    DateTime? updatedAt,
    DateTime? scannedAt,
    String? message,
  }) {
    return _FolderUsageCache(
      rootUri: rootUri,
      usedBytes: usedBytes ?? this.usedBytes,
      fileCount: fileCount ?? this.fileCount,
      folderCount: folderCount ?? this.folderCount,
      status: status ?? this.status,
      updatedAt: updatedAt ?? this.updatedAt,
      scannedAt: scannedAt ?? this.scannedAt,
      message: message ?? this.message,
    );
  }
}

class _PasswordRecord {
  _PasswordRecord({
    required this.salt,
    required this.hash,
    required this.iterations,
  });

  static Future<_PasswordRecord> create(String password) async {
    final random = Random.secure();
    final salt = Uint8List.fromList(
      List<int>.generate(16, (_) => random.nextInt(256)),
    );
    const iterations = 120000;
    return _PasswordRecord(
      salt: salt,
      iterations: iterations,
      hash: await _derive(password, salt, iterations),
    );
  }

  final Uint8List salt;
  final Uint8List hash;
  final int iterations;

  Future<bool> matches(String password) async {
    final candidate = await _derive(password, salt, iterations);
    if (candidate.length != hash.length) {
      return false;
    }
    var diff = 0;
    for (var i = 0; i < hash.length; i++) {
      diff |= hash[i] ^ candidate[i];
    }
    return diff == 0;
  }

  /// 120k PBKDF2 rounds take hundreds of milliseconds on a phone, so they run
  /// off the UI isolate that also serves the room.
  static Future<Uint8List> _derive(
    String password,
    Uint8List salt,
    int iterations,
  ) {
    return Isolate.run(() => _pbkdf2(password, salt, iterations));
  }

  static Uint8List _pbkdf2(String password, Uint8List salt, int iterations) {
    const keyLength = 32;
    final hmac = Hmac(sha256, utf8.encode(password));
    final block = Uint8List(salt.length + 4)
      ..setAll(0, salt)
      ..buffer.asByteData().setUint32(salt.length, 1, Endian.big);
    var digest = Uint8List.fromList(hmac.convert(block).bytes);
    final result = Uint8List.fromList(digest);
    for (var i = 1; i < iterations; i++) {
      digest = Uint8List.fromList(hmac.convert(digest).bytes);
      for (var j = 0; j < result.length; j++) {
        result[j] ^= digest[j];
      }
    }
    return Uint8List.sublistView(result, 0, keyLength);
  }
}

class _BodyTooLargeException implements Exception {
  const _BodyTooLargeException();
}

/// Per-address backoff for room password checks (login and WebDAV Basic).
///
/// The first [freeAttempts] wrong passwords cost nothing; each later one
/// doubles the lockout, up to [maxLockout]. Checks still running count against
/// the free attempts, so a burst of parallel guesses is cut off too.
class _LoginThrottle {
  static const int freeAttempts = 5;
  static const Duration baseLockout = Duration(seconds: 2);
  static const Duration maxLockout = Duration(minutes: 5);
  static const Duration forgetAfter = Duration(minutes: 15);
  static const int _maxTrackedAddresses = 1024;

  final Map<String, _LoginAttempts> _byAddress = <String, _LoginAttempts>{};

  /// Null when [address] may check a password now; otherwise how long to wait.
  Duration? begin(String address) {
    final now = DateTime.now();
    final attempts = _byAddress[address];
    if (attempts != null) {
      final lockedUntil = attempts.lockedUntil;
      if (lockedUntil != null && now.isBefore(lockedUntil)) {
        return lockedUntil.difference(now);
      }
      // Past the free attempts only one check may run at a time.
      if (attempts.inFlight > 0 &&
          attempts.failures + attempts.inFlight >= freeAttempts) {
        return const Duration(seconds: 1);
      }
    }
    if (attempts == null && _byAddress.length >= _maxTrackedAddresses) {
      _prune(now);
    }
    (_byAddress[address] ??= _LoginAttempts()).inFlight++;
    return null;
  }

  void finish(String address, {required bool success}) {
    final attempts = _byAddress[address];
    if (attempts == null) return;
    attempts.inFlight = max(0, attempts.inFlight - 1);
    if (success) {
      attempts
        ..failures = 0
        ..lockedUntil = null;
    } else {
      final now = DateTime.now();
      attempts
        ..failures += 1
        ..lastFailureAt = now;
      final over = attempts.failures - freeAttempts;
      if (over >= 0) {
        final seconds = min(
          baseLockout.inSeconds * pow(2, min(over, 16)).toInt(),
          maxLockout.inSeconds,
        );
        attempts.lockedUntil = now.add(Duration(seconds: seconds));
      }
    }
    if (attempts.failures == 0 && attempts.inFlight == 0) {
      _byAddress.remove(address);
    }
  }

  void clear() => _byAddress.clear();

  void _prune(DateTime now) {
    _byAddress.removeWhere((_, attempts) {
      if (attempts.inFlight > 0) return false;
      final lockedUntil = attempts.lockedUntil;
      if (lockedUntil != null && now.isBefore(lockedUntil)) return false;
      final last = attempts.lastFailureAt;
      return last == null || now.difference(last) > forgetAfter;
    });
    if (_byAddress.length >= _maxTrackedAddresses) {
      // Still full of live lockouts: drop the oldest rather than grow.
      final oldest = _byAddress.entries.toList()
        ..sort(
          (a, b) => (a.value.lastFailureAt ?? now).compareTo(
            b.value.lastFailureAt ?? now,
          ),
        );
      for (final entry in oldest.take(_byAddress.length ~/ 4)) {
        _byAddress.remove(entry.key);
      }
    }
  }
}

class _LoginAttempts {
  int failures = 0;
  int inFlight = 0;
  DateTime? lockedUntil;
  DateTime? lastFailureAt;
}
