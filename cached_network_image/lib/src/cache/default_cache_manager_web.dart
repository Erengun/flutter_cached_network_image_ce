import 'dart:async';
import 'dart:convert';

import 'package:cached_network_image_platform_interface_ce/cached_network_image_platform_interface_ce.dart';
import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:file/file.dart';
import 'package:file/memory.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive_ce/hive.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/hive_impl.dart';
import 'package:http/http.dart' as http;

import 'cache_directory_provider.dart';
import 'cache_entry_metadata.dart';
import 'cleanup_coordinator.dart';
import 'cleanup_strategy.dart';
import 'interceptors/cache_interceptor.dart';
import 'interceptors/http_interceptor.dart';
import 'interceptors/interceptor_runner.dart';
import 'interceptors/response_body.dart';
import 'shared_http_client.dart';

export 'cache_directory_provider.dart';
export 'cache_entry_metadata.dart';

const _kMetaBoxName = 'cached_network_image_cache';
const _kDataBoxName = 'cached_network_image_data';
const _kDefaultMaxAge = Duration(days: 30);
const _kDefaultMaxCacheObjects = 200;
const _kDefaultStalePeriod = Duration(days: 7);
const _kServedEntryGracePeriod = Duration(seconds: 30);
const _kServedEntryPruneThreshold = 64;

/// Sanitizes a key so it doesn't exceed Hive's 255-character limit for string keys.
String _sanitizeBoxKey(String key) {
  if (key.length <= 255) return key;
  final hash = sha256.convert(utf8.encode(key)).toString();
  // 255 max limit. 255 - 64 (sha256 hex length) - 1 (underscore) = 190
  return '${key.substring(0, 190)}_$hash';
}

/// Web-specific [DefaultCacheManager] that stores both metadata and raw
/// image bytes in Hive boxes (backed by IndexedDB on web).
///
/// Because there is no real file system on the web, cached "files" are
/// materialised as in-memory [File] objects using [MemoryFileSystem].
class DefaultCacheManager extends CacheManager with ImageCacheManager {
  /// Creates a [DefaultCacheManager] for the web platform.
  ///
  /// [stalePeriod] controls how long a cached entry remains valid.
  /// [maxNrOfCacheObjects] caps the number of entries before cleanup.
  /// [maxIdleDuration] removes entries that have not been accessed for that
  /// duration instead of removing entries based on expiry.
  /// [maxCacheSizeInBytes] caps the total size of cached entries. When a
  ///   store pushes the cache over it, entries are evicted in
  ///   [cleanupStrategy] order. Entries handed to callers in the last 30
  ///   seconds are protected, so the cache can briefly exceed the limit until
  ///   they can be evicted. Defaults to null (no byte limit).
  /// [cleanupOnInitialize] can defer cleanup until [startCleanup] is called.
  /// [httpClientFactory] allows injecting a custom HTTP client for testing.
  /// [httpInterceptors] run for every download and [cacheInterceptors] for
  ///   every lookup and store, as on IO. They only run with
  ///   [ImageRenderMethodForWeb.HttpGet]: [ImageRenderMethodForWeb.HtmlImage]
  ///   lets the browser load the image and bypasses the cache manager.
  /// [cacheDirectoryProvider] and [metadataDirectoryProvider] are accepted so
  ///   the same call compiles on every platform. They are ignored on the web,
  ///   where entries are stored in IndexedDB.
  /// [hiveInstance] allows injecting a pre-initialised Hive instance
  /// (useful for VM tests that need `Hive.init(path)` called first).
  DefaultCacheManager({
    this.stalePeriod = _kDefaultStalePeriod,
    this.maxNrOfCacheObjects = _kDefaultMaxCacheObjects,
    this.maxIdleDuration,
    this.maxCacheSizeInBytes,
    this.cleanupOnInitialize = true,
    this.connectionParameters,
    http.Client Function()? httpClientFactory,
    CacheDirectoryProvider? cacheDirectoryProvider,
    CacheDirectoryProvider? metadataDirectoryProvider,
    List<HttpInterceptor> httpInterceptors = const [],
    List<CacheInterceptor> cacheInterceptors = const [],
    @visibleForTesting HiveInterface? hiveInstance,
    CleanupStrategy? cleanupStrategy,
  })  : _httpClient = SharedHttpClient(httpClientFactory ?? http.Client.new),
        _httpInterceptors = httpInterceptors,
        _cacheInterceptors = cacheInterceptors,
        _hive = hiveInstance ?? HiveImpl(),
        _cleanupStrategy = cleanupStrategy ?? const TtlCleanupStrategy(),
        assert(maxCacheSizeInBytes == null || maxCacheSizeInBytes > 0);

  /// Duration before cached files are considered stale.
  final Duration stalePeriod;

  /// Maximum number of objects in the cache before cleanup.
  final int maxNrOfCacheObjects;

  /// Maximum time an entry may remain unaccessed before cleanup removes it.
  ///
  /// When null, cleanup keeps the legacy expiry-based behavior.
  final Duration? maxIdleDuration;

  /// Maximum total size in bytes of cached entries.
  ///
  /// When null (the default), the cache has no byte limit.
  final int? maxCacheSizeInBytes;

  /// Whether cleanup is enabled during initialization.
  final bool cleanupOnInitialize;

  /// Optional connection parameters for HTTP timeouts.
  ///
  /// When `null` (the default), no timeouts are applied and downloads may
  /// wait indefinitely — preserving the existing behaviour.
  ///
  /// **Note:** On the web platform, timeouts only apply when using
  /// [ImageRenderMethodForWeb.HttpGet]. The [ImageRenderMethodForWeb.HtmlImage]
  /// render path bypasses the cache manager's HTTP layer entirely and is
  /// handled by the browser.
  final ConnectionParameters? connectionParameters;

  final SharedHttpClient _httpClient;

  /// Incremented by [dispose]; streams started before it stop retrying.
  int _disposeCount = 0;

  /// HTTP interceptors that run for every download.
  final List<HttpInterceptor> _httpInterceptors;

  /// Cache interceptors that run for every lookup and store.
  final List<CacheInterceptor> _cacheInterceptors;

  /// In-memory file system used to materialise cached bytes as [File] objects.
  final MemoryFileSystem _memFs = MemoryFileSystem();

  /// Private Hive instance to avoid conflicts with the host app's Hive usage.
  final HiveInterface _hive;

  final CleanupStrategy _cleanupStrategy;

  Box<Map>? _metaBox;
  LazyBox<List<int>>? _dataBox;
  final _storedVersions = Expando<Object>();

  /// Memo of [_cachedBytes], cleared whenever metadata is written.
  int? _cachedBytesTotal;

  /// Guards [_doInit] so concurrent callers share one init future.
  Completer<void>? _initCompleter;

  final CleanupCoordinator _cleanup = CleanupCoordinator(
    servedEntryGracePeriod: _kServedEntryGracePeriod,
    servedEntryPruneThreshold: _kServedEntryPruneThreshold,
  );

  Future<void> _ensureInitialized() {
    final currentCompleter = _initCompleter;
    if (currentCompleter != null) return currentCompleter.future;

    final completer = Completer<void>();
    _initCompleter = completer;

    _doInit().then((_) {
      if (!completer.isCompleted) completer.complete();
    }).catchError((Object e, StackTrace s) {
      if (identical(_initCompleter, completer)) _initCompleter = null;
      if (!completer.isCompleted) completer.completeError(e, s);
    });

    return completer.future;
  }

  Future<void> _doInit() async {
    // On web, Hive uses IndexedDB — no path argument needed.
    // We use a private HiveImpl instance to avoid conflicts with the
    // host app's own Hive boxes.
    try {
      _metaBox = await _hive.openBox<Map>(_kMetaBoxName);
      _dataBox = await _hive.openLazyBox<List<int>>(_kDataBoxName);
    } on HiveError catch (e) {
      // Box corruption (e.g. "Cannot read, unknown typeId: 121").
      // Since this is a cache, we can safely delete the corrupted boxes
      // and start fresh. Cached images will simply be re-downloaded.
      cacheLogger.log(
        'CacheManager: Hive box corrupted, resetting cache: $e',
        CacheManagerLogLevel.warning,
      );
      await _safeDeleteBox(_kMetaBoxName);
      await _safeDeleteBox(_kDataBoxName);
      _metaBox = await _hive.openBox<Map>(_kMetaBoxName);
      _dataBox = await _hive.openLazyBox<List<int>>(_kDataBoxName);
    }
    _cachedBytesTotal = null;
    _cleanup.byteLimitEvictionEnabled = maxCacheSizeInBytes != null;

    if (cleanupOnInitialize) {
      unawaited(_scheduleCleanup());
    }
  }

  /// Attempts to delete a Hive box from disk, tolerating missing files.
  ///
  /// [HiveImpl.deleteBoxFromDisk] can throw [PathNotFoundException] when
  /// auxiliary files (e.g. `.lock`) are already gone. We swallow the error
  /// since we're already in a corruption-recovery path.
  Future<void> _safeDeleteBox(String boxName) async {
    try {
      await _hive.deleteBoxFromDisk(boxName);
    } on Object catch (_) {
      // Best-effort: if the box files are already gone, that's fine.
    }
  }

  /// Gets the file extension from a URL.
  String _getFileExtensionFromUrl(String url) {
    try {
      final uri = Uri.parse(url);
      final pathSegment =
          uri.pathSegments.isNotEmpty ? uri.pathSegments.last : '';
      if (pathSegment.contains('.')) {
        return pathSegment.split('.').last.toLowerCase();
      }
    } on Object catch (_) {
      // Ignore parse errors
    }
    return 'file';
  }

  /// Materialises raw [bytes] as an in-memory [File].
  File _bytesToFile(String relativePath, List<int> bytes) {
    final file = _memFs.file('/$relativePath');
    file.writeAsBytesSync(bytes);
    return file;
  }

  // ---------------------------------------------------------------
  // BaseCacheManager
  // ---------------------------------------------------------------

  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) =>
      _getFileStream(url, key ?? url, headers, withProgress);

  /// [getFileStream], where [abandoned] can also stop retries while the
  /// stream still has a listener, and [disposeCount] is the [_disposeCount]
  /// the caller started with.
  Stream<FileResponse> _getFileStream(
    String url,
    String key,
    Map<String, String>? headers,
    bool withProgress, {
    bool Function()? abandoned,
    int? disposeCount,
  }) {
    final startDisposeCount = disposeCount ?? _disposeCount;
    var listenerCanceled = false;
    final controller = StreamController<FileResponse>(
      onCancel: () => listenerCanceled = true,
    );
    _pushFileToStream(
      controller,
      url,
      key,
      headers,
      withProgress,
      () =>
          !listenerCanceled &&
          !(abandoned?.call() ?? false) &&
          startDisposeCount == _disposeCount,
    );
    return controller.stream;
  }

  Future<void> _pushFileToStream(
    StreamController<FileResponse> controller,
    String url,
    String key,
    Map<String, String>? headers,
    bool withProgress,
    bool Function() retryAllowed,
  ) async {
    try {
      await _ensureInitialized();
    } on Object catch (e, stackTrace) {
      if (controller.hasListener) {
        controller.addError(e, stackTrace);
      }
      await controller.close();
      return;
    }

    FileInfo? cachedFile;
    try {
      cachedFile = await getFileFromCache(key);
    } on Object catch (e) {
      cacheLogger.log(
        'CacheManager: Failed to load cached file for $url with error:\n$e',
        CacheManagerLogLevel.debug,
      );
    }
    // Identifies the entry a 404 refresh may remove: any store replaces it
    // with a later validTill.
    final observedValidTill = cachedFile?.validTill;
    if (cachedFile != null) {
      final isExpired = cachedFile.validTill.isBefore(clock.now());
      final CacheHitOutcome hitOutcome;
      try {
        hitOutcome = await runOnHitChain(
          _cacheInterceptors,
          CacheHitData(fileInfo: cachedFile, key: key, isExpired: isExpired),
        );
      } on Object catch (e, stackTrace) {
        if (controller.hasListener) controller.addError(e, stackTrace);
        await controller.close();
        return;
      }
      if (hitOutcome is CacheHitReturn) {
        cachedFile = hitOutcome.fileInfo;
        controller.add(cachedFile);
        withProgress = false;
      } else {
        // CacheHitRejected — treat as a miss, force re-download.
        // withProgress stays as-is so progress events fire during re-download.
        cachedFile = null;
      }
    }

    if (cachedFile == null || cachedFile.validTill.isBefore(clock.now())) {
      if (cachedFile == null) {
        // Run onMiss chain — interceptor may provide a synthetic response
        final FileInfo? syntheticFile;
        try {
          syntheticFile = await runOnMissChain(
            _cacheInterceptors,
            CacheMissData(key: key, url: url),
          );
        } on Object catch (e, stackTrace) {
          if (controller.hasListener) controller.addError(e, stackTrace);
          await controller.close();
          return;
        }
        if (syntheticFile != null) {
          controller.add(syntheticFile);
          await controller.close();
          return;
        }
      }
      try {
        await for (final response
            in _downloadFile(url, key, headers, withProgress, retryAllowed)) {
          if (response is DownloadProgress && withProgress) {
            controller.add(response);
          }
          if (response is FileInfo) {
            controller.add(response);
          }
        }
      } on Object catch (e) {
        cacheLogger.log(
          'CacheManager: Failed to download file from $url with error:\n$e',
          CacheManagerLogLevel.debug,
        );
        if (cachedFile == null && controller.hasListener) {
          controller.addError(e);
        }
        if (cachedFile != null &&
            e is HttpExceptionWithStatus &&
            e.statusCode == 404) {
          if (controller.hasListener) {
            controller.addError(e);
          }
          await _removeIfUnchanged(key, observedValidTill!);
        }
      }
    }
    await controller.close();
  }

  Stream<FileResponse> _downloadFile(
    String url,
    String key,
    Map<String, String>? headers,
    bool withProgress,
    bool Function() retryAllowed,
  ) async* {
    cacheLogger.log(
      'CacheManager: Downloading $url',
      CacheManagerLogLevel.verbose,
    );

    // Splice 1: run onRequest chain — may mutate url/headers or short-circuit
    final reqData = HttpRequestData(
      url: url,
      headers: Map<String, String>.from(headers ?? {}),
    );
    final reqOutcome = await runOnRequestChain(_httpInterceptors, reqData);
    if (reqOutcome is HttpRequestResolved) {
      // An interceptor short-circuited: skip client.send() entirely
      yield* _processResponse(url, key, withProgress, reqOutcome.response);
      return;
    }

    var request = (reqOutcome as HttpRequestProceed).data;
    var retryCount = 0;
    // A retry reads the body from the start; progress must not go backwards.
    var reportedBytes = 0;
    Completer<void>? nextRetryDone;
    // The error a pending retry replaces, thrown if the retry is refused.
    (Object, StackTrace)? refusedError;
    // Each pass is one attempt; an onError retry() starts the next one.
    while (true) {
      // Completed when this attempt settles, if it is a retry.
      final retryDone = nextRetryDone;
      nextRetryDone = null;
      if (retryDone != null && !retryAllowed()) {
        // Canceled or disposed while the failed attempt was cleaned up.
        retryDone.complete();
        final (error, stackTrace) = refusedError!;
        Error.throwWithStackTrace(error, stackTrace);
      }
      SharedHttpClientResponse? clientResponse;
      TrackedResponseBody? body;
      try {
        clientResponse = await _httpClient.send(
          uri: Uri.parse(request.url),
          headers: request.headers,
          connectionTimeout: connectionParameters?.connectionTimeout,
        );
        body = TrackedResponseBody(clientResponse.response);
        // A retry settles once its response arrives, so a slow body does not
        // hold up other retries, and an onResponse hook can wait for it.
        retryDone?.complete();

        // Splice 2: run onResponse chain — interceptors may replace the response
        final processedRes = await runOnResponseChain(
          _httpInterceptors,
          HttpResponseData(response: body.response, originalUrl: url),
        );

        // _processResponse reads the stream; client must remain open until done.
        // `await for`, unlike `yield*`, throws status and body errors into the
        // catch below, so they reach onError.
        await for (final event
            in _processResponse(url, key, withProgress, processedRes)) {
          if (event is DownloadProgress) {
            if (event.downloaded <= reportedBytes) continue;
            reportedBytes = event.downloaded;
          }
          // A replacement that did not use the original body leaves it unread.
          if (event is FileInfo) await body.cancelIfUnread();
          yield event;
        }
        return;
      } catch (e, st) {
        await body?.cancelIfUnread();
        // Free the client lease now; onError may wait out a retry backoff.
        clientResponse?.release();
        if (retryDone != null && !retryDone.isCompleted) {
          // Settle before onError runs, so an interceptor that waits on this
          // attempt can free its slot before it retries again.
          retryDone.complete();
          await retryDone.future;
        }

        // Splice 3: run onError chain for all errors (network, status, stream)
        final errorOutcome = await runOnErrorChain(
          _httpInterceptors,
          e,
          st,
          request: request,
          originalUrl: url,
          retryCount: retryCount,
        );
        switch (errorOutcome) {
          case HttpErrorResolved(:final response):
            await for (final event
                in _processResponse(url, key, withProgress, response)) {
              if (event is DownloadProgress) {
                if (event.downloaded <= reportedBytes) continue;
                reportedBytes = event.downloaded;
              }
              yield event;
            }
            return;
          case HttpErrorRetry(
              request: final retried,
              :final done,
              :final error,
              :final stackTrace
            ):
            if (!retryAllowed()) {
              // Nobody wants this download any more: fail instead.
              done.complete();
              Error.throwWithStackTrace(error, stackTrace);
            }
            request = retried;
            nextRetryDone = done;
            refusedError = (error, stackTrace);
            retryCount++;
          case HttpErrorRethrow(:final error, :final stackTrace):
            Error.throwWithStackTrace(error, stackTrace);
        }
      } finally {
        await body?.cancelIfUnread();
        clientResponse?.release();
        if (retryDone != null && !retryDone.isCompleted) retryDone.complete();
      }
    }
  }

  /// Reads an [HttpResponseData] and stores it as a cached entry.
  ///
  /// Shared by the normal download path, onRequest-resolve short-circuit,
  /// and onError-resolve recovery path.
  Stream<FileResponse> _processResponse(
    String url,
    String key,
    bool withProgress,
    HttpResponseData resData,
  ) async* {
    final response = resData.response;

    if (response.statusCode != 200 && response.statusCode != 202) {
      await cancelResponseBody(response.stream);
      throw HttpExceptionWithStatus(
        response.statusCode,
        'Invalid statusCode: ${response.statusCode}',
        uri: Uri.parse(url),
      );
    }

    final contentLength = response.contentLength;
    final allBytes = <int>[];
    var receivedBytes = 0;

    final requestTimeout = connectionParameters?.requestTimeout;
    final stream = requestTimeout != null
        ? response.stream.timeout(requestTimeout)
        : response.stream;

    await for (final chunk in stream) {
      receivedBytes += chunk.length;
      allBytes.addAll(chunk);
      if (withProgress) {
        yield DownloadProgress(url, contentLength, receivedBytes);
      }
    }

    // Store metadata + data in Hive.
    final validTill = clock.now().add(stalePeriod);
    final cacheHeaders = response.headers;
    final eTag = cacheHeaders['etag'];
    final fileExtension = _getFileExtensionFromUrl(url);
    final relativePath =
        '${key.hashCode.toUnsigned(32).toRadixString(16)}.$fileExtension';
    final metadata = CacheEntryMetadata(
      url: url,
      relativePath: relativePath,
      validTill: validTill,
      eTag: eTag,
      length: receivedBytes,
    );
    if (_cacheInterceptors.isNotEmpty) {
      // A throwaway file system keeps the bytes only while the caller holds
      // the file, so a rejected store leaves nothing behind.
      final downloaded = MemoryFileSystem().file('/$relativePath')
        ..writeAsBytesSync(allBytes);
      final store = await runOnStoreChain(
        _cacheInterceptors,
        CacheStoreData(
            url: url, key: key, metadata: metadata, file: downloaded),
      );
      if (!store) {
        yield markStoreRejected(
          FileInfo(downloaded, FileSource.Online, validTill, url),
        );
        return;
      }
    }
    final file = await _storeFile(_sanitizeBoxKey(key), metadata, allBytes);
    yield FileInfo(file, FileSource.Online, validTill, url);
  }

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async {
    await _ensureInitialized();

    final sanitizedKey = _sanitizeBoxKey(key);
    if (_cleanup.isEvicting(sanitizedKey) || _cleanup.isStoring(sanitizedKey)) {
      return null;
    }

    final metaBox = _metaBox!;
    final dataBox = _dataBox!;
    final raw = metaBox.get(sanitizedKey);
    if (raw == null) return null;

    final metadata = CacheEntryMetadata.fromMap(raw);
    final version = _storedVersions[raw] ??= Object();

    final bytes = await dataBox.get(sanitizedKey);
    if (!metaBox.isOpen ||
        _cleanup.isEvicting(sanitizedKey) ||
        _cleanup.isStoring(sanitizedKey)) {
      return null;
    }
    final current = metaBox.get(sanitizedKey);
    if (current == null || !identical(version, _storedVersions[current])) {
      return null;
    }
    if (bytes == null) {
      // The lazy read may have started before a replacement finished.
      if (!dataBox.containsKey(sanitizedKey)) {
        await _deleteMetadata(metaBox, sanitizedKey);
      }
      return null;
    }

    final file = _bytesToFile(metadata.relativePath, bytes);
    _markServed(sanitizedKey);
    unawaited(_touchEntry(sanitizedKey));
    return FileInfo(
      file,
      FileSource.Cache,
      metadata.validTill,
      metadata.url,
    );
  }

  @override
  Future<File> putFile(
    String url,
    List<int> fileBytes, {
    String? key,
    String? eTag,
    Duration maxAge = _kDefaultMaxAge,
    String fileExtension = 'file',
  }) async {
    await _ensureInitialized();

    key ??= url;
    final relativePath =
        '${key.hashCode.toUnsigned(32).toRadixString(16)}.$fileExtension';
    return _storeFile(
      _sanitizeBoxKey(key),
      CacheEntryMetadata(
        url: url,
        relativePath: relativePath,
        validTill: clock.now().add(maxAge),
        eTag: eTag,
        length: fileBytes.length,
      ),
      fileBytes,
    );
  }

  Future<File> _storeFile(
    String key,
    CacheEntryMetadata metadata,
    List<int> bytes,
  ) async {
    final metaBox = _metaBox!;
    final dataBox = _dataBox!;
    final releaseStore = await _cleanup.beginStore(key, exclusive: true);
    try {
      final previousPath = metaBox.get(key)?['relativePath'];
      if (_exceedsByteLimit(metadata.length)) {
        // Delivered but not cached; it replaces any entry stored for [key].
        await _deleteEntry(
          metaBox,
          dataBox,
          key,
          previousPath is String ? previousPath : null,
        );
        // A throwaway file system keeps the bytes only while the caller
        // holds the file.
        return MemoryFileSystem().file('/${metadata.relativePath}')
          ..writeAsBytesSync(bytes);
      }
      final stored = metadata.toMap()
        ..['touchedAt'] = clock.now().millisecondsSinceEpoch;
      _cachedBytesTotal = null;
      try {
        await metaBox.put(key, stored);
        await dataBox.put(key, bytes);
      } on Object catch (_) {
        _cachedBytesTotal = null;
        // A failed overwrite must not pair the new metadata with old bytes.
        for (final box in <BoxBase<dynamic>>[metaBox, dataBox]) {
          try {
            await box.delete(key);
          } on Object catch (e) {
            cacheLogger.log(
              'CacheManager: Failed to discard incomplete store for $key: $e',
              CacheManagerLogLevel.warning,
            );
          }
        }
        _cachedBytesTotal = null;
        if (previousPath is String) {
          _deleteMaterializedFile(key, previousPath);
        }
        rethrow;
      }
      _markServed(key);
      return _bytesToFile(metadata.relativePath, bytes);
    } finally {
      releaseStore();
      _scheduleCapacityCleanup();
    }
  }

  @override
  Future<void> removeFile(String key) async {
    await _ensureInitialized();
    final sanitizedKey = _sanitizeBoxKey(key);
    final metaBox = _metaBox!;
    final dataBox = _dataBox!;
    final releaseRemoval =
        await _cleanup.beginStore(sanitizedKey, exclusive: true);
    try {
      final raw = metaBox.get(sanitizedKey);
      final relativePath =
          raw == null ? null : CacheEntryMetadata.fromMap(raw).relativePath;
      await _deleteEntry(metaBox, dataBox, sanitizedKey, relativePath);
    } finally {
      releaseRemoval();
      _scheduleCapacityCleanup();
    }
  }

  /// Removes the entry for [key] unless it was replaced since it was read with
  /// [validTill], so a newer entry stored during a retry is kept.
  Future<void> _removeIfUnchanged(String key, DateTime validTill) async {
    await _ensureInitialized();
    final sanitizedKey = _sanitizeBoxKey(key);
    final metaBox = _metaBox!;
    final dataBox = _dataBox!;
    final releaseRemoval =
        await _cleanup.beginStore(sanitizedKey, exclusive: true);
    try {
      final raw = metaBox.get(sanitizedKey);
      if (raw == null) return;
      final metadata = CacheEntryMetadata.fromMap(raw);
      if (metadata.validTill != validTill) return;
      await _deleteEntry(metaBox, dataBox, sanitizedKey, metadata.relativePath);
    } finally {
      releaseRemoval();
      _scheduleCapacityCleanup();
    }
  }

  Future<void> _deleteEntry(
    Box<Map> metaBox,
    LazyBox<List<int>> dataBox,
    String key,
    String? relativePath,
  ) async {
    await dataBox.delete(key);
    if (relativePath != null) {
      _deleteMaterializedFile(key, relativePath);
    }
    await _deleteMetadata(metaBox, key);
  }

  /// Deletes the metadata for [key], keeping [_cachedBytesTotal] current
  /// without a rescan. Hive hides the entry as soon as the delete starts.
  Future<void> _deleteMetadata(Box<Map> box, String key) async {
    final total = _cachedBytesTotal;
    final length = box.get(key)?['length'] as int? ?? 0;
    final deletion = box.delete(key);
    _cachedBytesTotal = total == null ? null : total - length;
    try {
      await deletion;
    } on Object catch (_) {
      _cachedBytesTotal = null;
      rethrow;
    }
  }

  void _deleteMaterializedFile(String key, String relativePath) {
    try {
      final file = _memFs.file('/$relativePath');
      if (file.existsSync()) file.deleteSync();
    } on Object catch (e) {
      cacheLogger.log(
        'CacheManager: Error deleting materialized file for $key: $e',
        CacheManagerLogLevel.warning,
      );
    }
  }

  @override
  Future<void> emptyCache() async {
    await _ensureInitialized();
    for (final raw in _metaBox!.values) {
      final metadata = CacheEntryMetadata.fromMap(raw);
      try {
        final file = _memFs.file('/${metadata.relativePath}');
        if (file.existsSync()) {
          await file.delete();
        }
      } on Object catch (e) {
        cacheLogger.log(
          'CacheManager: Error deleting materialized file during emptyCache: $e',
          CacheManagerLogLevel.warning,
        );
      }
    }
    _cachedBytesTotal = null;
    await _metaBox!.clear();
    _cachedBytesTotal = null;
    await _dataBox!.clear();
  }

  /// Returns the total size in bytes of the images stored in IndexedDB.
  ///
  /// Counts only entries tracked by the cache, not Flutter's in-memory
  /// [ImageCache]. Returns 0 when the cache is empty.
  Future<int> getCacheSize() async {
    await _ensureInitialized();
    final metaBox = _metaBox!;
    final dataBox = _dataBox!;
    var total = 0;
    for (final key in metaBox.keys) {
      // Ignore incomplete entries without stored bytes.
      if (!dataBox.containsKey(key)) continue;
      try {
        total += CacheEntryMetadata.fromMap(metaBox.get(key)!).length;
      } on Object catch (_) {
        // Malformed entry: never served from the cache, so not counted.
      }
    }
    return total;
  }

  @override
  Future<void> dispose() async {
    _disposeCount++;
    _cleanup.capacityCleanupEnabled = false;
    _cleanup.beginDispose();
    _cleanup.cancelCapacityRetry();
    final inFlightInit = _initCompleter;
    if (inFlightInit != null) {
      try {
        await inFlightInit.future;
      } on Object catch (_) {
        // Ignore init errors during dispose.
      }
    }

    final inFlightCleanup = _cleanup.cleanupFuture;
    if (inFlightCleanup != null) {
      try {
        await inFlightCleanup;
      } on Object catch (_) {
        // Already logged inside _cleanupOldEntries; ignore here.
      }
    }

    _httpClient.dispose();

    if (_metaBox != null && _metaBox!.isOpen) {
      await _metaBox!.close();
    }
    if (_dataBox != null && _dataBox!.isOpen) {
      await _dataBox!.close();
    }

    _metaBox = null;
    _dataBox = null;
    _cachedBytesTotal = null;
    _initCompleter = null;
    _cleanup.reset();
  }

  /// Runs the eviction sweep synchronously, for tests that need to observe
  /// its result without racing the unawaited sweep started by [_doInit].
  @visibleForTesting
  Future<void> debugRunCleanup() async {
    await _ensureInitialized();
    await _scheduleCleanup();
  }

  /// Enables cleanup and waits for one cleanup sweep to finish.
  ///
  /// Concurrent calls share the same in-flight sweep. Once enabled, cleanup
  /// remains enabled and stores above [maxNrOfCacheObjects] schedule a
  /// coalesced background sweep.
  Future<void> startCleanup() async {
    await _ensureInitialized();
    _cleanup.capacityCleanupEnabled = true;
    await _scheduleCleanup();
  }

  Future<void> _scheduleCleanup({bool capacity = false}) {
    return _cleanup.schedule(
      _cleanupOldEntries,
      _isOverCapacity,
      capacity: capacity,
    );
  }

  /// Only a store above [maxNrOfCacheObjects] needs the full sweep; byte
  /// overflow alone is handled by the lighter byte pass.
  void _scheduleCapacityCleanup() {
    if (_cleanup.capacityCleanupEnabled && _isOverCount()) {
      unawaited(_scheduleCleanup(capacity: true));
    } else if (_cleanup.byteLimitEvictionEnabled && _isOverByteLimit()) {
      unawaited(_scheduleByteLimitEviction());
    }
  }

  /// Retries capacity eviction once protected entries become evictable,
  /// choosing the pass the same way as [_scheduleCapacityCleanup].
  Future<void> _retryCapacityCleanup() =>
      _cleanup.capacityCleanupEnabled && _isOverCount()
          ? _scheduleCleanup(capacity: true)
          : _scheduleByteLimitEviction();

  /// Does nothing once [dispose] has started.
  Future<void> _scheduleByteLimitEviction() {
    if (!_cleanup.byteLimitEvictionEnabled) return Future<void>.value();
    return _cleanup.schedule(
      _evictOverByteLimit,
      _isOverByteLimit,
      capacity: true,
      fullSweep: false,
    );
  }

  /// The byte part stays off once [dispose] has started, so full sweeps and
  /// their reruns stop evicting by bytes too.
  bool _isOverCapacity() =>
      _isOverCount() ||
      (_cleanup.byteLimitEvictionEnabled && _isOverByteLimit());

  bool _isOverCount() {
    final box = _metaBox;
    try {
      return box != null && box.isOpen && box.length > maxNrOfCacheObjects;
    } on Object catch (_) {
      return false;
    }
  }

  bool _exceedsByteLimit(int length) {
    final limit = maxCacheSizeInBytes;
    return limit != null && length > limit;
  }

  bool _isOverByteLimit() {
    final limit = maxCacheSizeInBytes;
    if (limit == null) return false;
    try {
      return _cachedBytes() > limit;
    } on Object catch (_) {
      return false;
    }
  }

  /// Sum of the stored lengths of all entries. Entries without a length
  /// count as zero bytes.
  int _cachedBytes() {
    final box = _metaBox;
    if (box == null || !box.isOpen) return 0;
    return _cachedBytesTotal ??= box.values.fold<int>(
      0,
      (total, raw) => total + (raw['length'] as int? ?? 0),
    );
  }

  /// Evicts entries in strategy order until the cache fits the byte limit.
  ///
  /// Unlike [_cleanupOldEntries], this skips the expiry sweep and does not
  /// enforce [maxNrOfCacheObjects].
  Future<void> _evictOverByteLimit() async {
    // A pass queued behind another may start after dispose has begun.
    if (!_cleanup.byteLimitEvictionEnabled) return;
    try {
      _cleanup.pruneRecentlyServed(clock.now());
      await _cleanup.evictOverCapacity(
        now: clock.now,
        isOverCapacity: _isOverByteLimit,
        candidates: () => _cleanupStrategy.sortForEviction(_snapshotEntries()),
        evict: _evictEntry,
        retry: _retryCapacityCleanup,
      );
    } on Object catch (e) {
      cacheLogger.log(
        'CacheManager: Error during byte limit eviction: $e',
        CacheManagerLogLevel.warning,
      );
    }
  }

  bool _isSweepable(CacheEntryMetadata metadata, DateTime now) {
    final idleDuration = maxIdleDuration;
    if (idleDuration == null) return metadata.validTill.isBefore(now);
    return now.difference(metadata.effectiveTouchedAt) >= idleDuration;
  }

  void _markServed(String key) {
    _cleanup.markServed(key, clock.now());
  }

  /// Whether the shared in-memory file system holds a file at [path].
  /// Test-only.
  @visibleForTesting
  bool debugIsMaterialized(String path) => _memFs.file(path).existsSync();

  /// Number of entries currently protected from eviction. Test-only.
  @visibleForTesting
  int get debugRecentlyServedCount => _cleanup.recentlyServedCount;

  Future<void> _touchEntry(String key) async {
    final box = _metaBox;
    if (box == null || !box.isOpen) return;
    try {
      final raw = box.get(key);
      if (raw == null) return;
      final current = CacheEntryMetadata.fromMap(raw);
      final updated = CacheEntryMetadata(
        url: current.url,
        relativePath: current.relativePath,
        validTill: current.validTill,
        eTag: current.eTag,
        length: current.length,
        touchedAt: clock.now(),
      ).toMap();
      // Access-time updates preserve the version of the stored bytes.
      _storedVersions[updated] = _storedVersions[raw] ??= Object();
      await box.put(key, updated);
    } on Object catch (e) {
      cacheLogger.log(
        'CacheManager: Failed to update touchedAt for $key: $e',
        CacheManagerLogLevel.debug,
      );
    }
  }

  /// Clean up entries that have expired.
  Future<void> _cleanupOldEntries() async {
    try {
      final now = clock.now();
      _cleanup.pruneRecentlyServed(now);
      final entries = _snapshotEntries();

      // Remove expired entries.
      for (final entry in entries) {
        if (_isSweepable(entry.value, now) && !_cleanup.protects(entry.key)) {
          await _evictEntry(entry);
        }
      }

      await _cleanup.evictOverCapacity(
        now: clock.now,
        isOverCapacity: _isOverCapacity,
        candidates: () => _cleanupStrategy.sortForEviction(_snapshotEntries()),
        evict: _evictEntry,
        retry: _retryCapacityCleanup,
      );
    } on Object catch (e) {
      cacheLogger.log(
        'CacheManager: Error during cleanup: $e',
        CacheManagerLogLevel.warning,
      );
    }
  }

  Future<CacheEvictionResult> _evictEntry(
    MapEntry<String, CacheEntryMetadata> entry,
  ) async {
    final releaseEviction = _cleanup.beginEviction(entry.key);
    if (releaseEviction == null) return CacheEvictionResult.skipped;
    try {
      final box = _metaBox;
      if (box == null || !box.isOpen) return CacheEvictionResult.skipped;
      final raw = box.get(entry.key);
      if (raw == null) return CacheEvictionResult.changed;
      final current = _legacyAwareMetadata(CacheEntryMetadata.fromMap(raw));
      if (!_sameMetadata(current, entry.value)) {
        return CacheEvictionResult.changed;
      }
      await _deleteEntry(box, _dataBox!, entry.key, current.relativePath);
      return CacheEvictionResult.removed;
    } finally {
      releaseEviction();
    }
  }

  List<MapEntry<String, CacheEntryMetadata>> _snapshotEntries() => [
        for (final key in _metaBox!.keys)
          MapEntry(
            key as String,
            _legacyAwareMetadata(
              CacheEntryMetadata.fromMap(_metaBox!.get(key)!),
            ),
          ),
      ];

  CacheEntryMetadata _legacyAwareMetadata(CacheEntryMetadata metadata) =>
      metadata.touchedAt == null
          ? CacheEntryMetadata(
              url: metadata.url,
              relativePath: metadata.relativePath,
              validTill: metadata.validTill,
              eTag: metadata.eTag,
              length: metadata.length,
              touchedAt: DateTime.fromMillisecondsSinceEpoch(0),
            )
          : metadata;

  bool _sameMetadata(CacheEntryMetadata a, CacheEntryMetadata b) =>
      a.url == b.url &&
      a.relativePath == b.relativePath &&
      a.validTill == b.validTill &&
      a.eTag == b.eTag &&
      a.length == b.length &&
      a.touchedAt == b.touchedAt;

  // ---------------------------------------------------------------
  // ImageCacheManager
  // ---------------------------------------------------------------

  final Map<String, Stream<FileResponse>> _runningResizes = {};

  @override
  Stream<FileResponse> getImageFile(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
    int? maxHeight,
    int? maxWidth,
  }) =>
      _getImageFile(
        url,
        key,
        headers,
        withProgress,
        maxHeight,
        maxWidth,
        // Taken now, as getFileStream does: the body below starts on listen.
        _disposeCount,
      );

  Stream<FileResponse> _getImageFile(
    String url,
    String? key,
    Map<String, String>? headers,
    bool withProgress,
    int? maxHeight,
    int? maxWidth,
    int disposeCount,
  ) async* {
    // On web, we don't support disk-based image resizing.
    // Just forward to getFileStream.
    if (maxHeight == null && maxWidth == null) {
      yield* _getFileStream(
        url,
        key ?? url,
        headers,
        withProgress,
        disposeCount: disposeCount,
      );
      return;
    }

    key ??= url;
    var resizedKey = 'resized';
    if (maxWidth != null) resizedKey += '_w$maxWidth';
    if (maxHeight != null) resizedKey += '_h$maxHeight';
    resizedKey += '_$key';

    final fromCache = await getFileFromCache(resizedKey);
    if (fromCache != null) {
      yield fromCache;
      if (fromCache.validTill.isAfter(clock.now())) {
        return;
      }
      withProgress = false;
    }

    // On web we can't resize images on disk, so we store the original
    // under the resized key so that the cache-key system still works.
    var runningResize = _runningResizes[resizedKey];
    if (runningResize == null) {
      var abandoned = false;
      runningResize = _fetchAndStoreAsResized(
        url,
        key,
        resizedKey,
        headers,
        withProgress,
        abandoned: () => abandoned,
        disposeCount: disposeCount,
      ).asBroadcastStream(
        // Without listeners the download still finishes and is cached, but
        // failed attempts are not retried.
        onListen: (_) => abandoned = false,
        onCancel: (_) => abandoned = true,
      );
      _runningResizes[resizedKey] = runningResize;
    }
    try {
      yield* runningResize;
    } finally {
      if (_runningResizes[resizedKey] == runningResize) {
        _runningResizes.remove(resizedKey);
      }
    }
  }

  Stream<FileResponse> _fetchAndStoreAsResized(
    String url,
    String originalKey,
    String resizedKey,
    Map<String, String>? headers,
    bool withProgress, {
    required bool Function() abandoned,
    required int disposeCount,
  }) async* {
    await for (final response in _getFileStream(
      url,
      originalKey,
      headers,
      withProgress,
      abandoned: abandoned,
      disposeCount: disposeCount,
    )) {
      if (response is DownloadProgress) {
        yield response;
      }
      if (response is FileInfo && isStoreRejected(response)) {
        yield response;
      } else if (response is FileInfo) {
        // Store the original bytes under the resized key.
        final bytes = await response.file.readAsBytes();
        final file = await putFile(
          url,
          bytes,
          key: resizedKey,
          maxAge: response.validTill.difference(clock.now()),
        );
        yield FileInfo(
          file,
          response.source,
          response.validTill,
          response.originalUrl,
        );
      }
    }
  }
}
