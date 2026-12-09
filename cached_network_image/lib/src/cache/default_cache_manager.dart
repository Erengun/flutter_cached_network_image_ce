import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:math';
import 'dart:ui' as ui;

import 'package:cached_network_image_platform_interface_ce/cached_network_image_platform_interface_ce.dart';
import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:flutter/widgets.dart';
import 'package:hive_ce/hive.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/hive_impl.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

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

const _kBoxName = 'cached_network_image_cache';
const _kDefaultMaxAge = Duration(days: 30);
const _kDefaultMaxCacheObjects = 200;
const _kDefaultStalePeriod = Duration(days: 7);
const _kOrphanFileGracePeriod = Duration(minutes: 5);
const _kNoCacheDirName = 'cached_network_image_ce_nocache';
const _kServedEntryGracePeriod = Duration(seconds: 30);

/// Size at which recently served entries are swept for expired records.
/// Only a bound on bookkeeping, not on how many entries are guarded.
const _kServedEntryPruneThreshold = 64;

const _supportedFileNames = ['jpg', 'jpeg', 'png', 'tga', 'cur', 'ico', 'webp'];

/// Sanitizes a key so it doesn't exceed Hive's 255-character limit for string keys.
String _sanitizeBoxKey(String key) {
  if (key.length <= 255) return key;
  final hash = sha256.convert(utf8.encode(key)).toString();
  // 255 max limit. 255 - 64 (sha256 hex length) - 1 (underscore) = 190
  return '${key.substring(0, 190)}_$hash';
}

/// Default cache manager implementation using Hive CE for metadata storage,
/// the http package for downloads, and path_provider for file system access.
class DefaultCacheManager extends CacheManager with ImageCacheManager {
  /// Creates a [DefaultCacheManager] with optional configuration.
  ///
  /// [stalePeriod] is how long a file remains valid in the cache.
  /// [maxNrOfCacheObjects] is the maximum before cleanup triggers.
  /// [maxIdleDuration] removes files that have not been accessed for that
  /// duration instead of removing files based on [CacheEntryMetadata.validTill].
  /// [maxCacheSizeInBytes] caps the total size of cached files. When a store
  ///   pushes the cache over it, entries are evicted in [cleanupStrategy]
  ///   order. Entries handed to callers in the last 30 seconds are protected,
  ///   so the cache can briefly exceed the limit until they can be evicted.
  ///   Defaults to null (no byte limit).
  /// [cleanupOnInitialize] can defer cleanup until [startCleanup] is called.
  /// [httpClientFactory] allows injecting a custom HTTP client (useful for testing).
  /// [cacheDirectoryProvider] allows overriding where cache files are stored.
  ///   Defaults to [getTemporaryDirectory]. Pass [getApplicationSupportDirectory]
  ///   if you need a more persistent location (but note that files may be
  ///   backed up on iOS/Android).
  /// [metadataDirectoryProvider] allows overriding where Hive metadata is stored.
  ///   Defaults to [cacheDirectoryProvider] for backwards compatibility.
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
    CleanupStrategy? cleanupStrategy,
  })  : _httpClient = SharedHttpClient(httpClientFactory ?? http.Client.new),
        _cacheDirectoryProvider =
            cacheDirectoryProvider ?? getTemporaryDirectory,
        _metadataDirectoryProvider = metadataDirectoryProvider,
        _httpInterceptors = httpInterceptors,
        _cacheInterceptors = cacheInterceptors,
        _cleanupStrategy = cleanupStrategy ?? const TtlCleanupStrategy(),
        assert(maxCacheSizeInBytes == null || maxCacheSizeInBytes > 0);

  /// Duration before cached files are considered stale.
  final Duration stalePeriod;

  /// Maximum number of objects in the cache before cleanup.
  final int maxNrOfCacheObjects;

  /// Maximum time an entry may remain unaccessed before cleanup removes it.
  ///
  /// When null, cleanup keeps the legacy behavior of removing entries whose
  /// [CacheEntryMetadata.validTill] is in the past.
  final Duration? maxIdleDuration;

  /// Maximum total size in bytes of cached files.
  ///
  /// When null (the default), the cache has no byte limit.
  final int? maxCacheSizeInBytes;

  /// Whether cleanup is enabled during initialization.
  final bool cleanupOnInitialize;

  /// Optional connection parameters for HTTP timeouts.
  ///
  /// When `null` (the default), no timeouts are applied and downloads may
  /// wait indefinitely — preserving the existing behaviour.
  final ConnectionParameters? connectionParameters;

  final SharedHttpClient _httpClient;

  /// Incremented by [dispose]; streams started before it stop retrying.
  int _disposeCount = 0;

  /// Provider for the base cache directory.
  final CacheDirectoryProvider _cacheDirectoryProvider;

  /// Provider for the base Hive metadata directory.
  final CacheDirectoryProvider? _metadataDirectoryProvider;

  /// HTTP interceptors that run for every download.
  final List<HttpInterceptor> _httpInterceptors;

  /// Cache interceptors that run on hit, miss, and store events.
  final List<CacheInterceptor> _cacheInterceptors;

  /// Strategy that determines the eviction order when the cache is over capacity.
  final CleanupStrategy _cleanupStrategy;

  /// Private Hive instance to avoid conflicts with the host app's global
  /// [Hive] singleton. Each [DefaultCacheManager] gets its own isolated
  /// Hive registry.
  final HiveInterface _hive = HiveImpl();

  Box<Map>? _cacheBox;
  String? _cacheDir;
  int _metadataPathRevision = 0;

  /// Memo of [_cachedBytes], cleared whenever metadata is written.
  int? _cachedBytesTotal;

  final CleanupCoordinator _cleanup = CleanupCoordinator(
    servedEntryGracePeriod: _kServedEntryGracePeriod,
    servedEntryPruneThreshold: _kServedEntryPruneThreshold,
  );

  /// Guards [_doInit] so that concurrent callers (e.g. multiple images
  /// loading at the same time on cold start) share the same init future.
  Completer<void>? _initCompleter;

  /// Initialize Hive and open the cache metadata box.
  ///
  /// Uses a [Completer] to ensure that only one initialization runs at a
  /// time, even when multiple callers invoke this concurrently.
  Future<void> _ensureInitialized() {
    final currentCompleter = _initCompleter;
    if (currentCompleter != null) return currentCompleter.future;

    final completer = Completer<void>();
    _initCompleter = completer;

    _doInit().then((_) {
      if (!completer.isCompleted) {
        completer.complete();
      }
    }).catchError((Object e, StackTrace s) {
      // Allow retry on next call by clearing the completer that initiated
      // this initialization sequence.
      if (identical(_initCompleter, completer)) {
        _initCompleter = null;
      }
      if (!completer.isCompleted) {
        completer.completeError(e, s);
      }
    });

    return completer.future;
  }

  Future<void> _doInit() async {
    final dir = await _cacheDirectoryProvider();
    final metadataDir = _metadataDirectoryProvider == null
        ? dir
        : await _metadataDirectoryProvider!();

    // When a distinct metadataDirectoryProvider is configured, namespace the
    // cache file directory by that location. Otherwise two DefaultCacheManager
    // instances could share the same cacheDirectoryProvider while keeping
    // separate, unaware-of-each-other Hive boxes — each instance's orphan
    // sweep would then see the other's files as unknown and delete them.
    final cacheSubDir = _metadataDirectoryProvider == null
        ? 'cached_network_image_ce'
        : path.join(
            'cached_network_image_ce',
            sha256
                .convert(utf8.encode(metadataDir.path))
                .toString()
                .substring(0, 16),
          );
    _cacheDir = path.join(dir.path, cacheSubDir);
    await io.Directory(_cacheDir!).create(recursive: true);

    final hivePath = path.join(
      metadataDir.path,
      'cached_network_image_ce',
      'hive',
    );
    await io.Directory(hivePath).create(recursive: true);

    // Open the box with an explicit path on the private Hive instance.
    // This avoids calling Hive.init() which would conflict with the
    // host application's own Hive initialization.
    try {
      _cacheBox = await _hive.openBox<Map>(_kBoxName, path: hivePath);
    } on HiveError catch (e) {
      // Box corruption (e.g. "Cannot read, unknown typeId: 121").
      // Since this is a cache, we can safely delete the corrupted box
      // and start fresh. Cached images will simply be re-downloaded.
      cacheLogger.log(
        'CacheManager: Hive box corrupted, resetting cache: $e',
        CacheManagerLogLevel.warning,
      );
      await _safeDeleteBox(_kBoxName, hivePath);
      _cacheBox = await _hive.openBox<Map>(_kBoxName, path: hivePath);

      // Also remove cached files since their metadata is gone.
      await _deleteCacheFiles();
    } on io.PathNotFoundException catch (e) {
      // The OS cleared the cache directory (e.g. Android low-storage
      // eviction) while Hive was opening the box files. Hive recreates a
      // missing box directory on open, so retry once.
      cacheLogger.log(
        'CacheManager: Cache directory removed during init, retrying: $e',
        CacheManagerLogLevel.warning,
      );
      _cacheBox = await _hive.openBox<Map>(_kBoxName, path: hivePath);
    }
    _metadataPathRevision++;
    _cachedBytesTotal = null;
    _cleanup.byteLimitEvictionEnabled = maxCacheSizeInBytes != null;

    if (cleanupOnInitialize) {
      unawaited(_scheduleCleanup());
    }
  }

  /// Attempts to delete a Hive box from disk, tolerating missing files.
  ///
  /// [HiveImpl.deleteBoxFromDisk] can throw [PathNotFoundException] when
  /// auxiliary files (e.g. `.lock`) are already gone. In that case we
  /// fall back to manually deleting the `.hive` file.
  Future<void> _safeDeleteBox(String boxName, String boxPath) async {
    try {
      await _hive.deleteBoxFromDisk(boxName, path: boxPath);
    } on Object catch (_) {
      // Fallback: delete the .hive file directly.
      final boxFile = io.File(path.join(boxPath, '$boxName.hive'));
      if (await boxFile.exists()) {
        await boxFile.delete();
      }
    }
  }

  /// Deletes all cached image files in the cache directory.
  ///
  /// Called after a corruption recovery to remove orphaned files whose
  /// metadata has been lost.
  Future<void> _deleteCacheFiles() async {
    try {
      final cacheDir = io.Directory(_cacheDir!);
      if (await cacheDir.exists()) {
        await for (final entity in cacheDir.list()) {
          if (entity is io.File) {
            await entity.delete();
          }
        }
      }
    } on Object catch (e) {
      cacheLogger.log(
        'CacheManager: Error cleaning orphaned cache files: $e',
        CacheManagerLogLevel.warning,
      );
    }
  }

  String _cacheFilePath(String relativePath) {
    return path.join(_cacheDir!, relativePath);
  }

  Future<void> _ensureCacheDirectoryExists() async {
    await io.Directory(_cacheDir!).create(recursive: true);
  }

  /// Builds a relative file path from key and extension.
  String _generateRelativePath(String key, String fileExtension) {
    final hash = key.hashCode.toUnsigned(32).toRadixString(16);
    return '$hash.$fileExtension';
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
    await _ensureInitialized();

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

  /// Processes an [HttpResponseData] into cached [FileResponse] events.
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
    final fileExtension = _getFileExtensionFromUrl(url);
    final relativePath = _generateRelativePath(key, fileExtension);
    final filePath = _cacheFilePath(relativePath);
    final sanitizedKey = _sanitizeBoxKey(key);

    await _ensureCacheDirectoryExists();

    final tempFilePath =
        '$filePath.${DateTime.now().microsecondsSinceEpoch}.tmp';
    final tempFile = io.File(tempFilePath);
    final tempRelativePath = path.relative(tempFilePath, from: _cacheDir!);
    final releaseTempPath = await _cleanup.beginPathUse(tempRelativePath);
    var tempPathReserved = true;
    late final io.IOSink sink;
    try {
      sink = tempFile.openWrite();
    } on Object catch (_) {
      releaseTempPath();
      tempPathReserved = false;
      rethrow;
    }

    final requestTimeout = connectionParameters?.requestTimeout;
    final stream = requestTimeout != null
        ? response.stream.timeout(requestTimeout)
        : response.stream;

    var receivedBytes = 0;
    var downloadFinished = false;
    try {
      await for (final chunk in stream) {
        receivedBytes += chunk.length;
        sink.add(chunk);
        if (withProgress) {
          yield DownloadProgress(url, contentLength, receivedBytes);
        }
      }
      await sink.flush();
      await sink.close();
      downloadFinished = true;
    } on Object catch (_) {
      await sink.close();
      rethrow;
    } finally {
      if (!downloadFinished) {
        try {
          if (await tempFile.exists()) await tempFile.delete();
        } finally {
          releaseTempPath();
          tempPathReserved = false;
        }
      }
    }

    if (_exceedsByteLimit(receivedBytes)) {
      final File file;
      try {
        file = await _deliverUncached(
          sanitizedKey,
          relativePath,
          (deliveryPath) async {
            try {
              await tempFile.rename(deliveryPath);
            } on io.FileSystemException catch (_) {
              // The no-cache directory may be on another file system.
              await tempFile.copy(deliveryPath);
            }
            // A move, and a copy on some platforms, keep the last write
            // time, but pruning must age the delivery from now.
            await io.File(deliveryPath).setLastModified(clock.now());
          },
        );
      } finally {
        try {
          if (await tempFile.exists()) await tempFile.delete();
        } finally {
          releaseTempPath();
        }
      }
      yield FileInfo(
          file, FileSource.Online, clock.now().add(stalePeriod), url);
      return;
    }

    final releaseStore = await _cleanup.beginStore(
      sanitizedKey,
      path: relativePath,
    );
    final releaseFinalPath = await _cleanup.beginPathUse(relativePath);
    late final String deliveryPath;
    late final bool stored;
    late final DateTime validTill;
    var movedToFinalPath = false;
    try {
      final finalFile = io.File(filePath);
      try {
        await tempFile.rename(filePath);
        movedToFinalPath = true;
      } on Object catch (_) {
        io.File? backupFile;
        CleanupLease? backupPathRelease;
        try {
          if (await finalFile.exists()) {
            final backupPath =
                '$filePath.${DateTime.now().microsecondsSinceEpoch}.bak';
            final backupRelativePath =
                path.relative(backupPath, from: _cacheDir!);
            backupPathRelease = await _cleanup.beginPathUse(backupRelativePath);
            backupFile = await finalFile.rename(backupPath);
          }

          await tempFile.rename(filePath);
          movedToFinalPath = true;
        } on Object catch (_) {
          if (backupFile != null && await backupFile.exists()) {
            if (await finalFile.exists()) {
              await finalFile.delete();
            }
            await backupFile.rename(filePath);
          }
          rethrow;
        } finally {
          try {
            if (movedToFinalPath &&
                backupFile != null &&
                await backupFile.exists()) {
              await backupFile.delete();
            }
          } on Object catch (e) {
            cacheLogger.log(
              'CacheManager: Failed to delete backup file for $filePath with error:\n$e',
              CacheManagerLogLevel.warning,
            );
          } finally {
            backupPathRelease?.call();
          }
        }
      }

      // Store metadata in Hive
      validTill = clock.now().add(stalePeriod);
      final cacheHeaders = response.headers;
      final eTag = cacheHeaders['etag'];

      final metadata = CacheEntryMetadata(
        url: url,
        relativePath: relativePath,
        validTill: validTill,
        eTag: eTag,
        length: receivedBytes,
        touchedAt: clock.now(),
      );
      stored = await runOnStoreChain(
        _cacheInterceptors,
        CacheStoreData(
          url: url,
          key: key,
          metadata: metadata,
          file: io.File(filePath),
        ),
      );
      if (stored) {
        await _storeMetadata(sanitizedKey, metadata);
        deliveryPath = filePath;
      } else {
        // Interceptor rejected storage: copy to a temp file for this delivery,
        // then delete the cache-directory copy so nothing is orphaned there.
        final tempPath = await _noCachePath(path.basename(filePath));
        await io.File(filePath).copy(tempPath);
        final f = io.File(filePath);
        if (await f.exists()) await f.delete();
        deliveryPath = tempPath;
      }
      _markServed(sanitizedKey);
    } finally {
      releaseFinalPath();
      releaseStore();
      _scheduleCapacityCleanup();
      try {
        if (!movedToFinalPath && await tempFile.exists()) {
          await tempFile.delete();
        }
      } finally {
        if (tempPathReserved) releaseTempPath();
      }
    }

    final localFile = const LocalFileSystem().file(deliveryPath);
    final fileInfo = FileInfo(localFile, FileSource.Online, validTill, url);
    yield stored ? fileInfo : markStoreRejected(fileInfo);
  }

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async {
    await _ensureInitialized();

    final sanitizedKey = _sanitizeBoxKey(key);
    if (_cleanup.isEvicting(sanitizedKey)) return null;

    final raw = _cacheBox!.get(sanitizedKey);
    if (raw == null) return null;

    final metadata = CacheEntryMetadata.fromMap(raw);
    if (_cleanup.isStoring(sanitizedKey, path: metadata.relativePath)) {
      return null;
    }

    final filePath = _cacheFilePath(metadata.relativePath);
    final file = io.File(filePath);
    if (!file.existsSync()) {
      // Metadata exists but file is missing, clean up
      await _deleteMetadata(_cacheBox!, sanitizedKey);
      _metadataPathRevision++;
      return null;
    }

    final localFile = const LocalFileSystem().file(filePath);
    _markServed(sanitizedKey);
    unawaited(_touchEntry(key));
    return FileInfo(
        localFile, FileSource.Cache, metadata.validTill, metadata.url);
  }

  /// Records that [sanitizedKey] was handed to a caller, and drops entries
  /// that have outlived the grace period once the map has grown enough to be
  /// worth sweeping.
  void _markServed(String sanitizedKey) {
    _cleanup.markServed(sanitizedKey, clock.now());
  }

  /// Number of entries currently protected from eviction. Test-only.
  @visibleForTesting
  int get debugRecentlyServedCount => _cleanup.recentlyServedCount;

  /// Updates the [touchedAt] timestamp for [key] in the cache box.
  ///
  /// Re-reads the current entry immediately before writing so a concurrent
  /// update to other fields (e.g. a re-download) isn't clobbered by a touch
  /// based on stale metadata. Fire-and-forget — callers should wrap with
  /// [unawaited].
  Future<void> _touchEntry(String key) async {
    // Capture _cacheBox before the first await to guard against a concurrent
    // dispose() nulling the field while this future is suspended.
    final box = _cacheBox;
    if (box == null || !box.isOpen) return;
    final sanitizedKey = _sanitizeBoxKey(key);
    try {
      final raw = box.get(sanitizedKey);
      if (raw == null) return;
      final current = CacheEntryMetadata.fromMap(raw);
      final updated = CacheEntryMetadata(
        url: current.url,
        relativePath: current.relativePath,
        validTill: current.validTill,
        eTag: current.eTag,
        length: current.length,
        touchedAt: clock.now(),
      );
      await box.put(sanitizedKey, updated.toMap());
    } on Object catch (e) {
      cacheLogger.log(
        'CacheManager: Failed to update touchedAt for $key: $e',
        CacheManagerLogLevel.debug,
      );
    }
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
    final sanitizedKey = _sanitizeBoxKey(key);
    final relativePath = _generateRelativePath(key, fileExtension);
    if (_exceedsByteLimit(fileBytes.length)) {
      return _deliverUncached(
        sanitizedKey,
        relativePath,
        (deliveryPath) => io.File(deliveryPath).writeAsBytes(fileBytes),
      );
    }
    final releaseStore = await _cleanup.beginStore(
      sanitizedKey,
      path: relativePath,
    );
    final releasePath = await _cleanup.beginPathUse(relativePath);
    try {
      final filePath = _cacheFilePath(relativePath);

      await _ensureCacheDirectoryExists();

      final file = io.File(filePath);
      await file.writeAsBytes(fileBytes);

      final validTill = clock.now().add(maxAge);
      await _storeMetadata(
          sanitizedKey,
          CacheEntryMetadata(
            url: url,
            relativePath: relativePath,
            validTill: validTill,
            eTag: eTag,
            length: fileBytes.length,
            touchedAt: clock.now(),
          ));

      _markServed(sanitizedKey);

      return const LocalFileSystem().file(filePath);
    } finally {
      releasePath();
      releaseStore();
      _scheduleCapacityCleanup();
    }
  }

  Future<void> _storeMetadata(String key, CacheEntryMetadata metadata) async {
    final box = _cacheBox!;
    CleanupLease? releasePreviousPath;
    while (true) {
      final previousPath = box.get(key)?['relativePath'];
      if (previousPath is! String || previousPath == metadata.relativePath) {
        break;
      }
      final release = await _cleanup.beginPathUse(previousPath);
      if (box.isOpen && box.get(key)?['relativePath'] == previousPath) {
        releasePreviousPath = release;
        break;
      }
      release();
    }

    // Hive exposes pending metadata and can restore the previous map on error.
    _metadataPathRevision++;
    _cachedBytesTotal = null;
    try {
      await box.put(key, metadata.toMap());
    } finally {
      _metadataPathRevision++;
      _cachedBytesTotal = null;
      releasePreviousPath?.call();
    }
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

  @override
  Future<void> removeFile(String key) async {
    await _ensureInitialized();

    final sanitizedKey = _sanitizeBoxKey(key);
    final releaseRemoval = await _cleanup.beginStore(sanitizedKey);
    try {
      await _deleteEntry(sanitizedKey);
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
    final releaseRemoval = await _cleanup.beginStore(sanitizedKey);
    try {
      final raw = _cacheBox!.get(sanitizedKey);
      if (raw == null ||
          CacheEntryMetadata.fromMap(raw).validTill != validTill) {
        return;
      }
      await _deleteEntry(sanitizedKey);
    } finally {
      releaseRemoval();
      _scheduleCapacityCleanup();
    }
  }

  /// Deletes the file and metadata stored for [sanitizedKey]. Callers must
  /// hold the store lease for the key.
  ///
  /// Leaves the entry alone while a concurrent store holds its path: that
  /// store replaces the entry itself.
  Future<void> _deleteEntry(String sanitizedKey) async {
    final box = _cacheBox!;
    final raw = box.get(sanitizedKey);
    if (raw == null) return;
    final metadata = CacheEntryMetadata.fromMap(raw);
    final releasePathDeletion =
        _cleanup.beginPathDeletion(metadata.relativePath);
    if (releasePathDeletion == null) return;
    try {
      final file = io.File(_cacheFilePath(metadata.relativePath));
      if (await file.exists()) {
        await file.delete();
      }
      await _deleteMetadata(box, sanitizedKey);
      _metadataPathRevision++;
    } finally {
      releasePathDeletion();
    }
  }

  static int _noCacheSequence = 0;

  /// When [_noCachePath] last pruned the no-cache directory.
  DateTime? _lastNoCachePrune;

  /// Directory outside the cache for files delivered but not cached,
  /// namespaced by this manager's cache directory. Full sweeps and
  /// [_noCachePath] delete its stale files and [emptyCache] clears it.
  io.Directory get _noCacheDirectory => io.Directory(path.join(
        io.Directory.systemTemp.path,
        _kNoCacheDirName,
        sha256.convert(utf8.encode(_cacheDir!)).toString().substring(0, 16),
      ));

  /// Creates the no-cache directory and returns a unique path in it for a
  /// file that is delivered to the caller but not cached. The extension of
  /// [fileName] is kept so the delivered file can still be resized.
  ///
  /// At most once per [_kOrphanFileGracePeriod], first deletes stale files
  /// there, so repeated deliveries within a session do not pile up.
  Future<String> _noCachePath(String fileName) async {
    final directory = await _noCacheDirectory.create(recursive: true);
    final now = clock.now();
    final lastPrune = _lastNoCachePrune;
    if (lastPrune == null ||
        now.difference(lastPrune) >= _kOrphanFileGracePeriod) {
      _lastNoCachePrune = now;
      await _deleteNoCacheFiles(olderThan: now);
    }
    return path.join(
      directory.path,
      '${path.basenameWithoutExtension(fileName)}'
      '_${DateTime.now().microsecondsSinceEpoch}_${_noCacheSequence++}'
      '${path.extension(fileName)}',
    );
  }

  /// Delivers an entry larger than [maxCacheSizeInBytes] without caching it.
  ///
  /// [write] creates the file at a [_noCachePath]. Any entry already cached
  /// for [sanitizedKey] is removed, so the oversized response replaces it,
  /// unless a concurrent store is replacing it (see [_deleteEntry]).
  Future<File> _deliverUncached(
    String sanitizedKey,
    String fileName,
    Future<void> Function(String deliveryPath) write,
  ) async {
    final releaseRemoval = await _cleanup.beginStore(sanitizedKey);
    try {
      final deliveryPath = await _noCachePath(fileName);
      try {
        await write(deliveryPath);
        await _deleteEntry(sanitizedKey);
      } on Object catch (_) {
        try {
          await io.File(deliveryPath).delete();
        } on Object catch (_) {
          // The write may not have created the file.
        }
        rethrow;
      }
      return const LocalFileSystem().file(deliveryPath);
    } finally {
      releaseRemoval();
      _scheduleCapacityCleanup();
    }
  }

  @override
  Future<void> emptyCache() async {
    await _ensureInitialized();

    // Delete all cached files
    for (final key in _cacheBox!.keys.toList()) {
      final raw = _cacheBox!.get(key);
      if (raw != null) {
        final metadata = CacheEntryMetadata.fromMap(raw);
        final file = io.File(_cacheFilePath(metadata.relativePath));
        if (await file.exists()) {
          await file.delete();
        }
      }
    }

    _cachedBytesTotal = null;
    await _cacheBox!.clear();
    _cachedBytesTotal = null;
    _metadataPathRevision++;
    await _deleteNoCacheFiles();
  }

  /// Deletes files in the no-cache directory, or only those last modified
  /// at least [_kOrphanFileGracePeriod] before [olderThan] when given.
  Future<void> _deleteNoCacheFiles({DateTime? olderThan}) async {
    try {
      final directory = _noCacheDirectory;
      if (!await directory.exists()) return;
      await for (final entity in directory.list()) {
        if (entity is! io.File) continue;
        try {
          if (olderThan != null) {
            final stat = await entity.stat();
            if (olderThan.difference(stat.modified) < _kOrphanFileGracePeriod) {
              continue;
            }
          }
          await entity.delete();
        } on Object catch (e) {
          cacheLogger.log(
            'CacheManager: Error deleting uncached file ${entity.path}: $e',
            CacheManagerLogLevel.warning,
          );
        }
      }
    } on Object catch (e) {
      cacheLogger.log(
        'CacheManager: Error listing uncached files: $e',
        CacheManagerLogLevel.warning,
      );
    }
  }

  /// Returns the total size in bytes of the images stored in the disk cache.
  ///
  /// Counts only entries tracked by the cache, not Flutter's in-memory
  /// [ImageCache]. Sizes are read from disk, so entries whose file was removed
  /// outside the cache (e.g. by the OS) count as 0. Returns 0 when the cache
  /// is empty.
  Future<int> getCacheSize() async {
    await _ensureInitialized();
    final cacheDir = _cacheDir!;
    final relativePaths = <String>{};
    for (final raw in _cacheBox!.values) {
      try {
        relativePaths.add(CacheEntryMetadata.fromMap(raw).relativePath);
      } on Object catch (_) {
        // Malformed entry: never served from the cache, so not counted.
      }
    }
    var total = 0;
    for (final relativePath in relativePaths) {
      try {
        total += await io.File(path.join(cacheDir, relativePath)).length();
      } on io.FileSystemException catch (_) {
        // File is gone; its metadata is cleaned up lazily elsewhere.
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
        // Already logged inside _cleanupOldFiles; ignore here.
      }
    }

    _httpClient.dispose();

    if (_cacheBox != null && _cacheBox!.isOpen) {
      try {
        await _cacheBox!.close();
      } on Object catch (_) {
        // Ignore errors when closing box (e.g. PathNotFoundException if the
        // cache directory was deleted before dispose was called).
      }
    }
    try {
      await _hive.close();
    } on Object catch (_) {
      // Ignore errors when closing Hive (e.g. residual lock file already gone).
    }

    _cacheBox = null;
    _cacheDir = null;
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
      _cleanupOldFiles,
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
    final box = _cacheBox;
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
    final box = _cacheBox;
    if (box == null || !box.isOpen) return 0;
    return _cachedBytesTotal ??= box.values.fold<int>(
      0,
      (total, raw) => total + (raw['length'] as int? ?? 0),
    );
  }

  /// Evicts entries in strategy order until the cache fits the byte limit.
  ///
  /// Unlike [_cleanupOldFiles], this skips the expiry and orphan sweep and
  /// does not enforce [maxNrOfCacheObjects].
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

  /// Clean up files that haven't been used in a while.
  Future<void> _cleanupOldFiles() async {
    try {
      final now = clock.now();
      _cleanup.pruneRecentlyServed(now);
      final entries = _snapshotEntries();
      final pathSnapshotRevision = _metadataPathRevision;

      await _deleteOrphanedCacheFiles(
        entries.map((entry) => entry.value.relativePath).toSet(),
        pathSnapshotRevision,
        now,
      );
      await _deleteNoCacheFiles(olderThan: now);

      // Remove expired entries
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

  /// Deletes the cached file for [entry] and then its metadata record.
  Future<CacheEvictionResult> _evictEntry(
    MapEntry<String, CacheEntryMetadata> entry,
  ) async {
    final releaseEviction = _cleanup.beginEviction(entry.key);
    if (releaseEviction == null) return CacheEvictionResult.skipped;
    CleanupLease? releasePathDeletion;
    try {
      final box = _cacheBox;
      if (box == null || !box.isOpen) return CacheEvictionResult.skipped;
      final raw = box.get(entry.key);
      if (raw == null) return CacheEvictionResult.changed;
      final current = CacheEntryMetadata.fromMap(raw);
      final candidate = entry.value;
      if (!_sameMetadata(current, candidate)) {
        return CacheEvictionResult.changed;
      }

      releasePathDeletion = _cleanup.beginPathDeletion(candidate.relativePath);
      if (releasePathDeletion == null) {
        return CacheEvictionResult.skipped;
      }

      final file = io.File(_cacheFilePath(candidate.relativePath));
      if (await file.exists()) {
        await file.delete();
      }
      await _deleteMetadata(box, entry.key);
      _metadataPathRevision++;
      return CacheEvictionResult.removed;
    } finally {
      releasePathDeletion?.call();
      releaseEviction();
    }
  }

  List<MapEntry<String, CacheEntryMetadata>> _snapshotEntries() => [
        for (final key in _cacheBox!.keys)
          MapEntry(
              key as String, CacheEntryMetadata.fromMap(_cacheBox!.get(key)!)),
      ];

  bool _sameMetadata(CacheEntryMetadata a, CacheEntryMetadata b) =>
      a.url == b.url &&
      a.relativePath == b.relativePath &&
      a.validTill == b.validTill &&
      a.eTag == b.eTag &&
      a.length == b.length &&
      a.touchedAt == b.touchedAt;

  Future<void> _deleteOrphanedCacheFiles(
    Set<String> knownRelativePaths,
    int knownPathsRevision,
    DateTime now,
  ) async {
    final cacheDir = io.Directory(_cacheDir!);
    if (!await cacheDir.exists()) return;

    var liveRelativePaths = knownRelativePaths;
    var livePathsRevision = knownPathsRevision;
    await for (final entity in cacheDir.list()) {
      if (entity is! io.File) continue;

      final relativePath = path.relative(entity.path, from: _cacheDir!);
      if (liveRelativePaths.contains(relativePath)) continue;
      final releasePathDeletion = _cleanup.beginPathDeletion(relativePath);
      if (releasePathDeletion == null) continue;

      try {
        final stat = await entity.stat();
        if (now.difference(stat.modified) < _kOrphanFileGracePeriod) continue;
        if (livePathsRevision != _metadataPathRevision) {
          liveRelativePaths = _currentTrackedPaths();
          livePathsRevision = _metadataPathRevision;
        }
        if (liveRelativePaths.contains(relativePath)) continue;
        await entity.delete();
      } on Object catch (e) {
        cacheLogger.log(
          'CacheManager: Error checking/deleting orphaned file '
          '${entity.path}: $e',
          CacheManagerLogLevel.warning,
        );
      } finally {
        releasePathDeletion();
      }
    }
  }

  Set<String> _currentTrackedPaths() {
    final box = _cacheBox;
    if (box == null || !box.isOpen) return const {};
    final relativePaths = <String>{};
    for (final raw in box.values) {
      relativePaths.add(CacheEntryMetadata.fromMap(raw).relativePath);
    }
    return relativePaths;
  }

  // ---- ImageCacheManager mixin implementation ----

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

    var runningResize = _runningResizes[resizedKey];
    if (runningResize == null) {
      var abandoned = false;
      runningResize = _fetchedResizedFile(
        url,
        key,
        resizedKey,
        headers,
        withProgress,
        maxWidth: maxWidth,
        maxHeight: maxHeight,
        abandoned: () => abandoned,
        disposeCount: disposeCount,
      ).asBroadcastStream(
        // Without listeners the download and resize still finish and are
        // cached, but failed attempts are not retried.
        onListen: (_) => abandoned = false,
        onCancel: (_) => abandoned = true,
      );
      _runningResizes[resizedKey] = runningResize;
    }
    try {
      yield* runningResize;
    } finally {
      // A consumer can abandon this stream early (for example the image
      // loader refetching after a cached file was evicted mid-read). Without
      // this, the entry would outlive its now-completed broadcast stream and
      // every later call for the same key would attach to it and never emit.
      if (_runningResizes[resizedKey] == runningResize) {
        _runningResizes.remove(resizedKey);
      }
    }
  }

  Stream<FileResponse> _fetchedResizedFile(
    String url,
    String originalKey,
    String resizedKey,
    Map<String, String>? headers,
    bool withProgress, {
    int? maxWidth,
    int? maxHeight,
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
        yield await _resizeImageFile(
          response,
          resizedKey,
          maxWidth,
          maxHeight,
        );
      }
    }
  }

  Future<FileInfo> _resizeImageFile(
    FileInfo originalFile,
    String key,
    int? maxWidth,
    int? maxHeight,
  ) async {
    final originalFileName = originalFile.file.path;
    final fileExtension = originalFileName.split('.').last;
    if (!_supportedFileNames.contains(fileExtension)) {
      return originalFile;
    }

    // Resizing keeps only the first frame, so leave animated images as-is.
    // Must run before _decodeImage, which never completes for animated
    // images until a frame is pumped.
    final ui.Codec codec;
    try {
      codec = await ui.instantiateImageCodec(
        await originalFile.file.readAsBytes(),
      );
    } on Object catch (_) {
      // Not decodable here (e.g. SVG served at a .png URL); keep the original.
      return originalFile;
    }
    final isAnimated = codec.frameCount > 1;
    codec.dispose();
    if (isAnimated) return originalFile;

    final image = await _decodeImage(originalFile.file);

    final shouldResize = (maxWidth != null && image.width > maxWidth) ||
        (maxHeight != null && image.height > maxHeight);
    if (!shouldResize) return originalFile;

    if (maxWidth != null && maxHeight != null) {
      final resizeFactorWidth = image.width / maxWidth;
      final resizeFactorHeight = image.height / maxHeight;
      final resizeFactor = max(resizeFactorHeight, resizeFactorWidth);
      maxWidth = (image.width / resizeFactor).round();
      maxHeight = (image.height / resizeFactor).round();
    }

    final resized = await _decodeImage(
      originalFile.file,
      width: maxWidth,
      height: maxHeight,
    );
    final resizedBytes =
        (await resized.toByteData(format: ui.ImageByteFormat.png))!
            .buffer
            .asUint8List();
    final maxAge = originalFile.validTill.difference(clock.now());

    final file = await putFile(
      originalFile.originalUrl,
      resizedBytes,
      key: key,
      maxAge: maxAge,
      fileExtension: fileExtension,
    );

    return FileInfo(
      file,
      originalFile.source,
      originalFile.validTill,
      originalFile.originalUrl,
    );
  }
}

Future<ui.Image> _decodeImage(
  File file, {
  int? width,
  int? height,
  bool allowUpscaling = false,
}) {
  final shouldResize = width != null || height != null;
  final fileImage = FileImage(file as io.File);
  final image = shouldResize
      ? ResizeImage(
          fileImage,
          width: width,
          height: height,
          allowUpscaling: allowUpscaling,
        )
      : fileImage as ImageProvider;
  final completer = Completer<ui.Image>();
  image.resolve(ImageConfiguration.empty).addListener(
    ImageStreamListener((info, _) {
      completer.complete(info.image);
      image.evict();
    }),
  );
  return completer.future;
}
