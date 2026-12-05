import 'package:cached_network_image_platform_interface_ce/cached_network_image_platform_interface_ce.dart';
import 'package:file/file.dart';
import 'package:http/http.dart' as http;

import 'cache_directory_provider.dart';
import 'cleanup_strategy.dart';
import 'interceptors/cache_interceptor.dart';
import 'interceptors/http_interceptor.dart';

export 'cache_directory_provider.dart';
export 'cache_entry_metadata.dart';

/// Stub [DefaultCacheManager] for unsupported platforms.
///
/// This is used as the fallback in the conditional import and should
/// never actually be instantiated at runtime.
class DefaultCacheManager extends CacheManager with ImageCacheManager {
  /// Declares every parameter of the IO constructor so the analyzer, which
  /// resolves the conditional export to this stub, accepts them.
  ///
  /// [httpInterceptors] and [cacheInterceptors] are IO only: the web
  /// [DefaultCacheManager] does not declare them, so code passing them does
  /// not compile for web. The web class accepts [cacheDirectoryProvider] and
  /// [metadataDirectoryProvider] but ignores them.
  DefaultCacheManager({
    this.stalePeriod = const Duration(days: 7),
    this.maxNrOfCacheObjects = 200,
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
  }) {
    throw UnsupportedError(
      'DefaultCacheManager is not supported on this platform.',
    );
  }

  /// Duration before cached files are considered stale.
  final Duration stalePeriod;

  /// Maximum number of objects in the cache before cleanup.
  final int maxNrOfCacheObjects;

  /// Optional connection parameters for HTTP timeouts.
  final ConnectionParameters? connectionParameters;

  /// Maximum time an entry may remain unaccessed before cleanup removes it.
  final Duration? maxIdleDuration;

  /// Maximum total size in bytes of cached files.
  final int? maxCacheSizeInBytes;

  /// Whether cleanup is enabled during initialization.
  final bool cleanupOnInitialize;

  /// Enables cleanup and waits for one cleanup sweep to finish.
  Future<void> startCleanup() => throw UnsupportedError('Unsupported platform');

  @override
  Future<void> dispose() => throw UnsupportedError('Unsupported platform');

  @override
  Future<void> emptyCache() => throw UnsupportedError('Unsupported platform');

  Future<int> getCacheSize() => throw UnsupportedError('Unsupported platform');

  @override
  Future<FileInfo?> getFileFromCache(String key,
          {bool ignoreMemCache = false}) =>
      throw UnsupportedError('Unsupported platform');

  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) =>
      throw UnsupportedError('Unsupported platform');

  @override
  Stream<FileResponse> getImageFile(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
    int? maxHeight,
    int? maxWidth,
  }) =>
      throw UnsupportedError('Unsupported platform');

  @override
  Future<File> putFile(
    String url,
    List<int> fileBytes, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) =>
      throw UnsupportedError('Unsupported platform');

  @override
  Future<void> removeFile(String key) =>
      throw UnsupportedError('Unsupported platform');
}
