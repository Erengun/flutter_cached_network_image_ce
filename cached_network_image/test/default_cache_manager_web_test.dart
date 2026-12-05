import 'dart:async';
import 'dart:io' as io;

import 'package:cached_network_image_ce/cached_network_image.dart'
    show CleanupStrategy, LruCleanupStrategy;
import 'package:cached_network_image_ce/src/cache/default_cache_manager_web.dart';
import 'package:cached_network_image_platform_interface_ce/cached_network_image_platform_interface_ce.dart';
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/hive_impl.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

import 'support/http_clients.dart';

/// A custom object that forces Hive to write a user-defined typeId into
/// the box file. When the box is later opened without this adapter
/// registered, Hive throws [HiveError] with "unknown typeId".
class _CorruptPayload {
  _CorruptPayload(this.data);
  final String data;
}

/// Adapter with typeId 121 — the exact id reported in issue #12.
class _CorruptPayloadAdapter extends TypeAdapter<_CorruptPayload> {
  @override
  final int typeId = 121;

  @override
  _CorruptPayload read(BinaryReader reader) =>
      _CorruptPayload(reader.readString());

  @override
  void write(BinaryWriter writer, _CorruptPayload obj) =>
      writer.writeString(obj.data);
}

final class _WebTestHive extends HiveImpl {
  final data = _WebTestDataBox();

  @override
  Future<LazyBox<E>> openLazyBox<E>(
    String name, {
    HiveCipher? encryptionCipher,
    int? keyCrc,
    KeyComparator? keyComparator,
    CompactionStrategy? compactionStrategy,
    bool crashRecovery = true,
    String? path,
    String? collection,
    List<int>? encryptionKey,
  }) async =>
      data as LazyBox<E>;
}

final class _WebTestDataBox extends Fake implements LazyBox<List<int>> {
  final entries = <dynamic, List<int>>{};
  Future<void> Function()? beforeReadReturns;
  Future<void> Function(List<int>)? beforeWrite;
  Future<void> Function(dynamic)? beforeDelete;

  @override
  Future<List<int>?> get(dynamic key, {List<int>? defaultValue}) async {
    final result = entries[key] ?? defaultValue;
    await beforeReadReturns?.call();
    return result;
  }

  @override
  Future<void> put(dynamic key, List<int> value) async {
    await beforeWrite?.call(value);
    entries[key] = value;
  }

  @override
  Future<void> delete(dynamic key) async {
    await beforeDelete?.call(key);
    entries.remove(key);
  }

  @override
  bool containsKey(dynamic key) => entries.containsKey(key);

  @override
  bool get isOpen => true;

  @override
  Future<void> close() async {}
}

void main() {
  late io.Directory hiveTempDir;
  late HiveInterface testHive;

  setUp(() {
    hiveTempDir =
        io.Directory.systemTemp.createTempSync('web_cache_manager_test_');
    testHive = HiveImpl();
    testHive.init(hiveTempDir.path);
  });

  tearDown(() async {
    await testHive.close();
    try {
      hiveTempDir.deleteSync(recursive: true);
    } on Object catch (_) {}
  });

  // =====================================================================
  // Constructor
  // =====================================================================

  group('WebCacheManager constructor', () {
    test('uses default values', () {
      final manager = DefaultCacheManager(hiveInstance: testHive);
      expect(manager.stalePeriod, const Duration(days: 7));
      expect(manager.maxNrOfCacheObjects, 200);
      expect(manager.maxIdleDuration, isNull);
      expect(manager.cleanupOnInitialize, isTrue);
    });

    test('accepts custom values', () {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        stalePeriod: const Duration(days: 14),
        maxNrOfCacheObjects: 50,
        maxIdleDuration: const Duration(hours: 1),
        cleanupOnInitialize: false,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      expect(manager.stalePeriod, const Duration(days: 14));
      expect(manager.maxNrOfCacheObjects, 50);
      expect(manager.maxIdleDuration, const Duration(hours: 1));
      expect(manager.cleanupOnInitialize, isFalse);
    });

    test('accepts custom httpClientFactory', () {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('', 200),
        ),
      );
      expect(manager, isA<DefaultCacheManager>());
    });
  });

  // =====================================================================
  // putFile / getFileFromCache / removeFile / emptyCache
  // =====================================================================

  group('WebCacheManager cache operations', () {
    late DefaultCacheManager manager;

    setUp(() {
      manager = DefaultCacheManager(hiveInstance: testHive);
    });

    tearDown(() async {
      try {
        await manager.emptyCache();
        await manager.dispose();
      } on Object catch (_) {}
    });

    test('putFile stores data and getFileFromCache retrieves it', () async {
      final bytes = [1, 2, 3, 4, 5];
      const url = 'https://example.com/put-test.png';

      final file = await manager.putFile(url, bytes, fileExtension: 'png');
      final readBytes = await file.readAsBytes();
      expect(readBytes, bytes);

      final cached = await manager.getFileFromCache(url);
      expect(cached, isNotNull);
      expect(cached!.originalUrl, url);
      expect(cached.source, FileSource.Cache);

      final cachedBytes = await cached.file.readAsBytes();
      expect(cachedBytes, bytes);
    });

    test('putFile with custom key', () async {
      const url = 'https://example.com/custom-key.png';
      const key = 'my-custom-key';

      await manager.putFile(url, [1, 2, 3], key: key, fileExtension: 'png');

      // Retrieving by key should work
      final cached = await manager.getFileFromCache(key);
      expect(cached, isNotNull);
      expect(cached!.originalUrl, url);

      // Retrieving by URL should NOT work (key is different)
      final byUrl = await manager.getFileFromCache(url);
      expect(byUrl, isNull);
    });

    test('putFile with eTag stores metadata', () async {
      const url = 'https://example.com/etag-test.png';
      await manager.putFile(
        url,
        [1, 2, 3],
        eTag: '"test-etag-123"',
        fileExtension: 'png',
      );
      final cached = await manager.getFileFromCache(url);
      expect(cached, isNotNull);
    });

    test('putFile with custom maxAge', () async {
      const url = 'https://example.com/maxage.png';
      await manager.putFile(
        url,
        [1, 2, 3],
        maxAge: const Duration(hours: 1),
        fileExtension: 'png',
      );

      final cached = await manager.getFileFromCache(url);
      expect(cached, isNotNull);
      expect(cached!.validTill.isAfter(DateTime.now()), isTrue);
      // Should expire within ~1 hour, not 30 days
      expect(
        cached.validTill.isBefore(
          DateTime.now().add(const Duration(hours: 2)),
        ),
        isTrue,
      );
    });

    test('putFile overwrites existing entry', () async {
      const url = 'https://example.com/overwrite.png';

      await manager.putFile(url, [1, 2, 3], fileExtension: 'png');
      await manager.putFile(url, [4, 5, 6, 7], fileExtension: 'png');

      final cached = await manager.getFileFromCache(url);
      expect(cached, isNotNull);
      final bytes = await cached!.file.readAsBytes();
      expect(bytes, [4, 5, 6, 7]);
    });

    test('getFileFromCache returns null for non-existent key', () async {
      final cached = await manager.getFileFromCache('non-existent-key');
      expect(cached, isNull);
    });

    test('removeFile deletes the entry', () async {
      const url = 'https://example.com/remove-test.png';
      await manager.putFile(url, [1, 2, 3], fileExtension: 'png');

      final cached = await manager.getFileFromCache(url);
      expect(cached, isNotNull);

      await manager.removeFile(url);

      final afterRemove = await manager.getFileFromCache(url);
      expect(afterRemove, isNull);
    });

    test('emptyCache clears all entries', () async {
      await manager.putFile(
        'https://example.com/empty-1.png',
        [1],
        fileExtension: 'png',
      );
      await manager.putFile(
        'https://example.com/empty-2.png',
        [2],
        fileExtension: 'png',
      );

      await manager.emptyCache();

      expect(
        await manager.getFileFromCache('https://example.com/empty-1.png'),
        isNull,
      );
      expect(
        await manager.getFileFromCache('https://example.com/empty-2.png'),
        isNull,
      );
    });

    test('getCacheSize sums cached bytes and drops on remove/empty', () async {
      expect(await manager.getCacheSize(), 0);

      const url1 = 'https://example.com/size-1.png';
      const url2 = 'https://example.com/size-2.png';
      await manager.putFile(url1, List.filled(10, 1), fileExtension: 'png');
      await manager.putFile(url2, List.filled(32, 2), fileExtension: 'png');
      expect(await manager.getCacheSize(), 42);

      await manager.removeFile(url1);
      expect(await manager.getCacheSize(), 32);

      await manager.emptyCache();
      expect(await manager.getCacheSize(), 0);
    });

    test('getCacheSize ignores malformed metadata entries', () async {
      await manager.putFile(
        'https://example.com/size-ok.png',
        List.filled(32, 1),
        fileExtension: 'png',
      );
      final metaBox = testHive.box<Map>('cached_network_image_cache');
      await metaBox.put('__bad_length__', {'length': 'not-an-int'});
      // Has a length but lacks the url that CacheEntryMetadata.fromMap needs.
      await metaBox.put('__no_url__', {'length': 5});

      expect(await manager.getCacheSize(), 32);
    });

    test('getCacheSize skips metadata whose bytes were never stored', () async {
      await manager.putFile(
        'https://example.com/size-ok.png',
        List.filled(32, 1),
        fileExtension: 'png',
      );
      await testHive.box<Map>('cached_network_image_cache').put(
            'https://example.com/no-bytes.png',
            CacheEntryMetadata(
              url: 'https://example.com/no-bytes.png',
              relativePath: 'no-bytes.png',
              validTill: DateTime.now().add(const Duration(days: 1)),
              length: 10,
            ).toMap(),
          );

      expect(await manager.getCacheSize(), 32);
    });
  });

  group('WebCacheManager overlapping stores and reads', () {
    late _WebTestHive hive;
    late DefaultCacheManager manager;
    const url = 'https://example.com/replacement.png';

    setUp(() {
      hive = _WebTestHive()..init(hiveTempDir.path);
      manager = DefaultCacheManager(
        hiveInstance: hive,
        cleanupOnInitialize: false,
      );
      addTearDown(manager.dispose);
    });

    test('same-key stores commit their metadata and bytes in order', () async {
      var now = DateTime.utc(2026);
      await withClock(Clock(() => now), () async {
        final firstWrite = Completer<void>();
        final finishFirstWrite = Completer<void>();
        hive.data.beforeWrite = (bytes) async {
          if (bytes.length == 1) {
            firstWrite.complete();
            await finishFirstWrite.future;
          }
        };
        final first =
            manager.putFile(url, [1], maxAge: const Duration(days: 1));
        await firstWrite.future;
        final second = manager.putFile(url, [2, 3]);
        try {
          await Future<void>.delayed(Duration.zero);
          expect(hive.data.entries, isEmpty);
          expect(await manager.getFileFromCache(url), isNull);
          now = now.add(const Duration(hours: 2));
        } finally {
          finishFirstWrite.complete();
        }
        await Future.wait([first, second]);

        final raw = hive.box<Map>('cached_network_image_cache').get(url)!;
        expect(raw['touchedAt'], now.millisecondsSinceEpoch);
        expect(
            raw['validTill'], DateTime.utc(2026, 1, 31).millisecondsSinceEpoch);
        expect(await (await manager.getFileFromCache(url))!.file.readAsBytes(),
            [2, 3]);
        expect(await manager.getCacheSize(), 2);
      });
    });

    test('a read spanning an overwrite does not materialize old bytes',
        () async {
      await withClock(Clock.fixed(DateTime.utc(2026)), () async {
        await manager.putFile(url, [1]);
        final readStarted = Completer<void>();
        final finishRead = Completer<void>();
        hive.data.beforeReadReturns = () {
          readStarted.complete();
          return finishRead.future;
        };
        final read = manager.getFileFromCache(url);
        await readStarted.future;
        try {
          await manager.putFile(url, [2]);
        } finally {
          hive.data.beforeReadReturns = null;
          finishRead.complete();
        }
        expect(await read, isNull);
        expect(await (await manager.getFileFromCache(url))!.file.readAsBytes(),
            [2]);
      });
    });

    test('a failed bytes write discards the incomplete replacement', () async {
      final old = await manager.putFile(url, [1]);
      hive.data.beforeWrite =
          (_) async => throw StateError('bytes write failed');
      await expectLater(manager.putFile(url, [2, 3]), throwsStateError);
      expect(await old.exists(), isFalse);
      expect(await manager.getFileFromCache(url), isNull);
      expect(await manager.getCacheSize(), 0);
    });
  });

  // =====================================================================
  // getFileStream — download, cache hit, progress, errors
  // =====================================================================

  group('WebCacheManager getFileStream', () {
    test('downloads and caches a file on first request', () async {
      final responseData = List.generate(100, (i) => i % 256);
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response.bytes(responseData, 200),
        ),
      );

      final events = await manager
          .getFileStream('https://example.com/download.png')
          .toList();

      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos, hasLength(1));
      expect(fileInfos.first.source, FileSource.Online);

      final bytes = await fileInfos.first.file.readAsBytes();
      expect(bytes, responseData);

      // Second request should return from cache
      final events2 = await manager
          .getFileStream('https://example.com/download.png')
          .toList();
      final fileInfos2 = events2.whereType<FileInfo>().toList();
      expect(fileInfos2.isNotEmpty, isTrue);
      // First event should be from cache
      expect(fileInfos2.first.source, FileSource.Cache);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('reports download progress when withProgress is true', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient.streaming(
          (request, bodyStream) async {
            final controller = StreamController<List<int>>();
            controller.add([1, 2, 3]);
            controller.add([4, 5, 6]);
            controller.add([7, 8, 9]);
            controller.close();
            return http.StreamedResponse(
              controller.stream,
              200,
              contentLength: 9,
            );
          },
        ),
      );

      final events = await manager
          .getFileStream(
            'https://example.com/progress.png',
            withProgress: true,
          )
          .toList();

      final progressEvents = events.whereType<DownloadProgress>().toList();
      expect(progressEvents, isNotEmpty);
      // Last progress should have received 9 bytes
      expect(progressEvents.last.downloaded, 9);
      expect(progressEvents.last.totalSize, 9);

      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos, hasLength(1));

      await manager.emptyCache();
      await manager.dispose();
    });

    test('does not report progress when withProgress is false', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('abc', 200),
        ),
      );

      final events = await manager
          .getFileStream('https://example.com/no-progress.png')
          .toList();

      final progressEvents = events.whereType<DownloadProgress>().toList();
      expect(progressEvents, isEmpty);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('throws HttpExceptionWithStatus on non-200 response', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('not found', 404),
        ),
      );

      Object? error;
      try {
        await manager
            .getFileStream('https://example.com/not-found.png')
            .toList();
      } on Object catch (e) {
        error = e;
      }

      expect(error, isA<HttpExceptionWithStatus>());
      expect((error! as HttpExceptionWithStatus).statusCode, 404);

      await manager.dispose();
    });

    test('throws on 500 status', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('error', 500),
        ),
      );

      Object? error;
      try {
        await manager
            .getFileStream('https://example.com/server-error.png')
            .toList();
      } on Object catch (e) {
        error = e;
      }

      expect(error, isA<HttpExceptionWithStatus>());
      expect((error! as HttpExceptionWithStatus).statusCode, 500);

      await manager.dispose();
    });

    test('forwards custom headers to HTTP request', () async {
      Map<String, String>? receivedHeaders;
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async {
            receivedHeaders = request.headers;
            return http.Response('ok', 200);
          },
        ),
      );

      await manager.getFileStream(
        'https://example.com/headers.png',
        headers: {'Authorization': 'Bearer token123'},
      ).toList();

      expect(receivedHeaders, isNotNull);
      expect(receivedHeaders!['Authorization'], 'Bearer token123');

      await manager.emptyCache();
      await manager.dispose();
    });

    test('uses custom key when provided', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('data', 200),
        ),
      );

      await manager
          .getFileStream(
            'https://example.com/keyed.png',
            key: 'my-stream-key',
          )
          .toList();

      // Should be cached under the custom key
      final cached = await manager.getFileFromCache('my-stream-key');
      expect(cached, isNotNull);

      // The original URL key should NOT have data
      final byUrl =
          await manager.getFileFromCache('https://example.com/keyed.png');
      expect(byUrl, isNull);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('serves stale cache then redownloads', () async {
      var downloadCount = 0;
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        stalePeriod: Duration.zero, // Everything expires immediately
        httpClientFactory: () => http_testing.MockClient(
          (request) async {
            downloadCount++;
            return http.Response('data-$downloadCount', 200);
          },
        ),
      );

      // First request — download
      await manager.getFileStream('https://example.com/stale.png').toList();
      expect(downloadCount, 1);

      // Wait a tiny bit to ensure stalePeriod (zero) has passed
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Second request — should serve stale cache AND redownload
      final events2 =
          await manager.getFileStream('https://example.com/stale.png').toList();
      expect(downloadCount, 2);

      // Should have two FileInfo events: one from cache, one from download
      final fileInfos = events2.whereType<FileInfo>().toList();
      expect(fileInfos.length, equals(2));

      await manager.emptyCache();
      await manager.dispose();
    });
  });

  // =====================================================================
  // getImageFile — resize key behavior on web
  // =====================================================================

  group('WebCacheManager getImageFile', () {
    test('delegates to getFileStream when no resize params', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('image-bytes', 200),
        ),
      );

      final events =
          await manager.getImageFile('https://example.com/image.png').toList();

      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos, hasLength(1));

      await manager.emptyCache();
      await manager.dispose();
    });

    test('stores original under resized key when maxWidth is set', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('original-image', 200),
        ),
      );

      final events = await manager
          .getImageFile(
            'https://example.com/resize.png',
            maxWidth: 300,
          )
          .toList();

      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos, hasLength(1));

      // The resized key should exist in cache
      final resizedCached = await manager.getFileFromCache(
        'resized_w300_https://example.com/resize.png',
      );
      expect(resizedCached, isNotNull);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('stores original under resized key when maxHeight is set', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('original-image', 200),
        ),
      );

      await manager
          .getImageFile(
            'https://example.com/resize-h.png',
            maxHeight: 200,
          )
          .toList();

      final resizedCached = await manager.getFileFromCache(
        'resized_h200_https://example.com/resize-h.png',
      );
      expect(resizedCached, isNotNull);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('builds correct resized key with both width and height', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('img', 200),
        ),
      );

      await manager
          .getImageFile(
            'https://example.com/both.png',
            maxWidth: 400,
            maxHeight: 300,
          )
          .toList();

      final cached = await manager.getFileFromCache(
        'resized_w400_h300_https://example.com/both.png',
      );
      expect(cached, isNotNull);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('returns cached resized entry on second call', () async {
      var downloadCount = 0;
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async {
            downloadCount++;
            return http.Response('img-data', 200);
          },
        ),
      );

      await manager
          .getImageFile(
            'https://example.com/cached-resize.png',
            maxWidth: 100,
          )
          .toList();
      expect(downloadCount, 1);

      // Second call should use cache
      final events = await manager
          .getImageFile(
            'https://example.com/cached-resize.png',
            maxWidth: 100,
          )
          .toList();

      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos.first.source, FileSource.Cache);
      // Should NOT download again
      expect(downloadCount, 1);

      await manager.emptyCache();
      await manager.dispose();
    });
  });

  // =====================================================================
  // Concurrent initialization
  // =====================================================================

  group('WebCacheManager concurrent initialization', () {
    test('parallel putFile calls on cold manager all succeed', () async {
      final manager = DefaultCacheManager(hiveInstance: testHive);

      final futures = List.generate(
        10,
        (i) => manager.putFile(
          'https://example.com/web-concurrent-$i.png',
          List.filled(i + 1, i),
          fileExtension: 'png',
        ),
      );

      await Future.wait(futures);

      for (var i = 0; i < 10; i++) {
        final cached = await manager.getFileFromCache(
          'https://example.com/web-concurrent-$i.png',
        );
        expect(cached, isNotNull, reason: 'Entry $i should be cached');
        final bytes = await cached!.file.readAsBytes();
        expect(bytes.length, i + 1, reason: 'Entry $i has wrong length');
      }

      await manager.emptyCache();
      await manager.dispose();
    });

    test('mixed concurrent operations on cold manager', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('img', 200),
        ),
      );

      final futures = <Future>[
        manager.putFile(
          'https://example.com/web-mix-put.png',
          [1],
          fileExtension: 'png',
        ),
        manager.getFileFromCache('https://example.com/non-existent'),
        manager
            .getFileStream('https://example.com/web-mix-stream.png')
            .toList(),
        manager.removeFile('https://example.com/also-non-existent'),
      ];

      await Future.wait(futures);

      await manager.emptyCache();
      await manager.dispose();
    });
  });

  // =====================================================================
  // Hive box corruption recovery (#12)
  // =====================================================================

  group('WebCacheManager corruption recovery', () {
    test('recovers from corrupted Hive meta box on init', () async {
      // First, create valid entries.
      final manager1 = DefaultCacheManager(hiveInstance: testHive);
      await manager1.putFile(
        'https://example.com/corrupt-web.png',
        [1, 2, 3],
        fileExtension: 'png',
      );
      final cached1 = await manager1.getFileFromCache(
        'https://example.com/corrupt-web.png',
      );
      expect(cached1, isNotNull);
      await manager1.dispose();

      // Poison the meta box by writing an entry with a custom TypeAdapter
      // (typeId 121). When the box is reopened without the adapter,
      // Hive throws HiveError with "unknown typeId".
      final poisonHive = HiveImpl();
      poisonHive.init(hiveTempDir.path);
      poisonHive.registerAdapter(_CorruptPayloadAdapter());
      final poisonBox = await poisonHive.openBox('cached_network_image_cache');
      await poisonBox.put('__corrupt__', _CorruptPayload('bad'));
      await poisonBox.close();
      await poisonHive.close();

      // Re-create manager with a fresh Hive instance (simulating app restart).
      final freshHive = HiveImpl();
      freshHive.init(hiveTempDir.path);
      addTearDown(() => freshHive.close());

      final manager2 = DefaultCacheManager(hiveInstance: freshHive);

      // Old entry is gone (box was wiped), but no crash.
      final cached2 = await manager2.getFileFromCache(
        'https://example.com/corrupt-web.png',
      );
      expect(cached2, isNull);

      // New entries should work fine.
      await manager2.putFile(
        'https://example.com/after-web-recovery.png',
        [4, 5, 6],
        fileExtension: 'png',
      );
      final cached3 = await manager2.getFileFromCache(
        'https://example.com/after-web-recovery.png',
      );
      expect(cached3, isNotNull);
      expect(
        cached3!.originalUrl,
        'https://example.com/after-web-recovery.png',
      );

      await manager2.emptyCache();
      await manager2.dispose();
    });

    test('concurrent callers all succeed after corruption recovery', () async {
      // Create valid data, then poison the box.
      final manager1 = DefaultCacheManager(hiveInstance: testHive);
      await manager1.putFile(
        'https://example.com/pre-corrupt.png',
        [1],
        fileExtension: 'png',
      );
      await manager1.dispose();

      // Poison the meta box with an unregistered typeId entry.
      final poisonHive = HiveImpl();
      poisonHive.init(hiveTempDir.path);
      poisonHive.registerAdapter(_CorruptPayloadAdapter());
      final poisonBox = await poisonHive.openBox('cached_network_image_cache');
      await poisonBox.put('__corrupt__', _CorruptPayload('bad'));
      await poisonBox.close();
      await poisonHive.close();

      final freshHive = HiveImpl();
      freshHive.init(hiveTempDir.path);
      addTearDown(() => freshHive.close());

      final manager2 = DefaultCacheManager(hiveInstance: freshHive);

      // Fire concurrent operations — all should complete without throwing.
      final futures = List.generate(
        10,
        (i) => manager2.putFile(
          'https://example.com/web-concurrent-recovery-$i.png',
          List.filled(i + 1, i),
          fileExtension: 'png',
        ),
      );
      await Future.wait(futures);

      for (var i = 0; i < 10; i++) {
        final cached = await manager2.getFileFromCache(
          'https://example.com/web-concurrent-recovery-$i.png',
        );
        expect(cached, isNotNull, reason: 'Entry $i should exist');
      }

      await manager2.emptyCache();
      await manager2.dispose();
    });
  });

  // =====================================================================
  // Dispose / lifecycle
  // =====================================================================

  group('WebCacheManager dispose lifecycle', () {
    test('dispose closes boxes', () async {
      final manager = DefaultCacheManager(hiveInstance: testHive);
      await manager.putFile(
        'https://example.com/web-dispose.png',
        [1, 2, 3],
        fileExtension: 'png',
      );
      await manager.dispose();

      // Re-opening should work
      final manager2 = DefaultCacheManager(hiveInstance: testHive);
      final cached = await manager2.getFileFromCache(
        'https://example.com/web-dispose.png',
      );
      expect(cached, isNotNull);

      await manager2.emptyCache();
      await manager2.dispose();
    });

    test('double dispose does not throw', () async {
      final manager = DefaultCacheManager(hiveInstance: testHive);
      await manager.putFile(
        'https://example.com/web-double-dispose.png',
        [1, 2],
        fileExtension: 'png',
      );

      await manager.dispose();
      await manager.dispose();
    });

    test('emptyCache followed by dispose is safe', () async {
      final manager = DefaultCacheManager(hiveInstance: testHive);
      await manager.putFile(
        'https://example.com/web-empty-dispose.png',
        [1, 2, 3],
        fileExtension: 'png',
      );

      await manager.emptyCache();
      await manager.dispose();

      final manager2 = DefaultCacheManager(hiveInstance: testHive);
      final cached = await manager2.getFileFromCache(
        'https://example.com/web-empty-dispose.png',
      );
      expect(cached, isNull);

      await manager2.dispose();
    });

    test('operations after dispose re-initialize gracefully', () async {
      final manager = DefaultCacheManager(hiveInstance: testHive);
      await manager.putFile(
        'https://example.com/web-reuse.png',
        [1],
        fileExtension: 'png',
      );
      await manager.dispose();

      // Using the manager after dispose should re-initialize
      final cached = await manager.getFileFromCache(
        'https://example.com/web-reuse.png',
      );
      expect(cached, isNotNull);

      await manager.emptyCache();
      await manager.dispose();
    });
  });

  // =====================================================================
  // Cleanup / eviction
  // =====================================================================

  group('WebCacheManager cleanup', () {
    test('defers cleanup and uses touchedAt for idle retention', () async {
      final createdAt = DateTime.utc(2026, 1, 1);
      final writer = DefaultCacheManager(
        hiveInstance: testHive,
        cleanupOnInitialize: false,
        maxIdleDuration: const Duration(hours: 1),
      );
      await withClock(Clock.fixed(createdAt), () async {
        await writer.putFile(
          'https://example.com/web-deferred.png',
          [0],
        );
        await writer.putFile(
          'https://example.com/web-idle-old.png',
          [1],
        );
      });
      await withClock(
        Clock.fixed(createdAt.add(const Duration(minutes: 90))),
        () => writer.putFile(
          'https://example.com/web-idle-recent.png',
          [2],
        ),
      );
      await writer.dispose();

      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        cleanupOnInitialize: false,
        maxIdleDuration: const Duration(hours: 1),
      );
      await withClock(
        Clock.fixed(createdAt.add(const Duration(hours: 2))),
        () async {
          expect(
            await manager.getFileFromCache(
              'https://example.com/web-deferred.png',
            ),
            isNotNull,
            reason: 'cleanup remains deferred during initialization',
          );
          await Future<void>.delayed(const Duration(milliseconds: 10));
        },
      );
      await manager.dispose();

      final cleanupManager = DefaultCacheManager(
        hiveInstance: testHive,
        cleanupOnInitialize: false,
        maxIdleDuration: const Duration(hours: 1),
      );
      await withClock(
        Clock.fixed(createdAt.add(const Duration(hours: 2, seconds: 31))),
        () => cleanupManager.startCleanup(),
      );

      expect(
        await cleanupManager.getFileFromCache(
          'https://example.com/web-deferred.png',
        ),
        isNotNull,
      );
      expect(
        await cleanupManager.getFileFromCache(
          'https://example.com/web-idle-old.png',
        ),
        isNull,
      );
      expect(
        await cleanupManager.getFileFromCache(
          'https://example.com/web-idle-recent.png',
        ),
        isNotNull,
      );
      await cleanupManager.dispose();
    });

    test('startCleanup trims entries with the configured LRU strategy',
        () async {
      final createdAt = DateTime.utc(2026, 1, 1);
      final writer = DefaultCacheManager(
        hiveInstance: testHive,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 2,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      for (var i = 0; i < 4; i++) {
        await withClock(
          Clock.fixed(createdAt.add(Duration(minutes: i))),
          () => writer.putFile(
            'https://example.com/web-lru-$i.png',
            [i],
          ),
        );
      }
      await writer.dispose();

      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 2,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      await withClock(
        Clock.fixed(createdAt.add(const Duration(hours: 1))),
        () => manager.startCleanup(),
      );

      expect(
        await manager.getFileFromCache('https://example.com/web-lru-0.png'),
        isNull,
      );
      expect(
        await manager.getFileFromCache('https://example.com/web-lru-1.png'),
        isNull,
      );
      expect(
        await manager.getFileFromCache('https://example.com/web-lru-2.png'),
        isNotNull,
      );
      expect(
        await manager.getFileFromCache('https://example.com/web-lru-3.png'),
        isNotNull,
      );
      await manager.dispose();
    });

    test('LRU treats legacy web entries as older than touched entries',
        () async {
      final metadataBox = await testHive.openBox<Map>(
        'cached_network_image_cache',
      );
      final dataBox = await testHive.openLazyBox<List<int>>(
        'cached_network_image_data',
      );
      final createdAt = DateTime.utc(2026, 1, 1);
      await metadataBox.put('legacy', {
        'url': 'https://example.com/legacy.png',
        'relativePath': 'legacy.png',
        'validTill':
            createdAt.add(const Duration(days: 30)).millisecondsSinceEpoch,
        'length': 1,
      });
      await dataBox.put('legacy', [0]);

      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 2,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      await withClock(Clock.fixed(createdAt), () async {
        await manager.putFile('https://example.com/fresh-1.png', [1]);
        await manager.putFile('https://example.com/fresh-2.png', [2]);
      });
      await withClock(
        Clock.fixed(createdAt.add(const Duration(seconds: 31))),
        manager.startCleanup,
      );

      expect(await manager.getFileFromCache('legacy'), isNull);
      expect(
        await manager.getFileFromCache('https://example.com/fresh-1.png'),
        isNotNull,
      );
      expect(
        await manager.getFileFromCache('https://example.com/fresh-2.png'),
        isNotNull,
      );
      await manager.dispose();
    });

    test('idle cleanup expires legacy web entries without touchedAt', () async {
      final metadataBox = await testHive.openBox<Map>(
        'cached_network_image_cache',
      );
      final dataBox = await testHive.openLazyBox<List<int>>(
        'cached_network_image_data',
      );
      final now = DateTime.utc(2026, 1, 1);
      await metadataBox.put('legacy-idle', {
        'url': 'https://example.com/legacy-idle.png',
        'relativePath': 'legacy-idle.png',
        'validTill': now.add(const Duration(days: 30)).millisecondsSinceEpoch,
        'length': 1,
      });
      await dataBox.put('legacy-idle', [0]);

      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        cleanupOnInitialize: false,
        maxIdleDuration: const Duration(hours: 1),
      );
      await withClock(Clock.fixed(now), manager.startCleanup);

      expect(await manager.getFileFromCache('legacy-idle'), isNull);
      await manager.dispose();
    });

    test('capacity cleanup keeps the file returned by putFile', () async {
      final createdAt = DateTime.utc(2026, 1, 1);
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 1,
      );

      await withClock(Clock.fixed(createdAt), () {
        return manager.putFile(
          'https://example.com/web-old.png',
          [1],
          maxAge: const Duration(days: 1),
        );
      });
      await withClock(
        Clock.fixed(createdAt.add(const Duration(seconds: 31))),
        manager.startCleanup,
      );

      await withClock(
        Clock.fixed(createdAt.add(const Duration(seconds: 32))),
        () async {
          final file = await manager.putFile(
            'https://example.com/web-new.png',
            [2],
            maxAge: const Duration(minutes: 1),
          );
          await manager.startCleanup();
          expect(await file.readAsBytes(), [2]);
        },
      );

      expect(
        await manager.getFileFromCache('https://example.com/web-new.png'),
        isNotNull,
      );
      expect(
        await manager.getFileFromCache('https://example.com/web-old.png'),
        isNull,
      );
      await manager.dispose();
    });

    test('recently served bookkeeping prunes stale web entries', () async {
      final createdAt = DateTime.utc(2026, 1, 1);
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        cleanupOnInitialize: false,
      );

      await withClock(Clock.fixed(createdAt), () async {
        for (var i = 0; i <= 64; i++) {
          await manager.putFile('https://example.com/web-prune-$i.png', [i]);
        }
      });
      expect(manager.debugRecentlyServedCount, 65);

      await withClock(
        Clock.fixed(createdAt.add(const Duration(seconds: 31))),
        () => manager.putFile('https://example.com/web-prune-new.png', [0]),
      );

      expect(manager.debugRecentlyServedCount, 1);
      await manager.dispose();
    });

    test('enforces maxNrOfCacheObjects by evicting oldest entries', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 3,
        stalePeriod: const Duration(days: 1),
      );

      // Add 5 entries with staggered validTill
      for (var i = 0; i < 5; i++) {
        await manager.putFile(
          'https://example.com/cleanup-$i.png',
          [i],
          maxAge: Duration(hours: i + 1),
          fileExtension: 'png',
        );
      }

      // Trigger cleanup by disposing and re-creating
      await manager.dispose();
      final manager2 =
          DefaultCacheManager(hiveInstance: testHive, maxNrOfCacheObjects: 3);

      // The newest 3 entries should survive, oldest 2 may be cleaned up
      // (cleanup runs in background on init, wait until it finishes via polling)
      bool cleanupSuccess = false;
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final oldest = await manager2.getFileFromCache(
          'https://example.com/cleanup-0.png',
        );
        if (oldest == null) {
          cleanupSuccess = true;
          break;
        }
      }

      expect(cleanupSuccess, isTrue,
          reason: 'Background cleanup failed or timed out');

      // At minimum, the newest entries should be available
      final newest = await manager2.getFileFromCache(
        'https://example.com/cleanup-4.png',
      );
      expect(newest, isNotNull);

      await manager2.emptyCache();
      await manager2.dispose();
    });
  });

  // =====================================================================
  // Byte limit / oversized entries
  // =====================================================================

  group('WebCacheManager byte limit', () {
    List<int> bytes(int length) => List.filled(length, 0);

    Future<void> waitForEviction() =>
        Future<void>.delayed(const Duration(milliseconds: 20));

    /// Polls [getCacheSize] until it is at most [limit], for up to 2 s, and
    /// returns the last size read.
    Future<int> pollCacheSize(
      Future<int> Function() getCacheSize,
      int limit,
    ) async {
      var size = await getCacheSize();
      for (var i = 0; i < 100 && size > limit; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        size = await getCacheSize();
      }
      return size;
    }

    test('defaults to no byte limit', () {
      expect(
        DefaultCacheManager(hiveInstance: testHive).maxCacheSizeInBytes,
        isNull,
      );
    });

    test('rejects a non-positive limit', () {
      expect(
        () => DefaultCacheManager(
          hiveInstance: testHive,
          maxCacheSizeInBytes: 0,
        ),
        throwsA(isA<AssertionError>()),
      );
    });

    test('a store over the limit evicts in strategy order without startCleanup',
        () async {
      final t0 = DateTime.utc(2026, 1, 1);
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        maxCacheSizeInBytes: 100,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      addTearDown(manager.dispose);

      await withClock(Clock.fixed(t0), () {
        return manager.putFile('https://example.com/a', bytes(40), key: 'a');
      });
      await withClock(Clock.fixed(t0.add(const Duration(minutes: 1))), () {
        return manager.putFile('https://example.com/b', bytes(40), key: 'b');
      });
      await withClock(Clock.fixed(t0.add(const Duration(minutes: 2))), () {
        return manager.putFile('https://example.com/c', bytes(40), key: 'c');
      });
      await waitForEviction();

      expect(await manager.getFileFromCache('a'), isNull);
      expect(await manager.getFileFromCache('b'), isNotNull);
      expect(await manager.getFileFromCache('c'), isNotNull);
      expect(await manager.getCacheSize(), lessThanOrEqualTo(100));
    });

    test('a store finishing after dispose starts no byte pass', () async {
      final hive = _WebTestHive()..init(hiveTempDir.path);
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      hive.data.beforeDelete = (key) async {
        if (key != 'a') return;
        deleteStarted.complete();
        await releaseDelete.future;
      };
      final strategy = _HookedLruCleanupStrategy();
      final manager = DefaultCacheManager(
        hiveInstance: hive,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 50,
        cleanupStrategy: strategy,
      );
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        await manager.dispose();
        await hive.close();
      });
      final t0 = DateTime.utc(2026, 1, 1);
      var now = t0;

      var sortedAfterDispose = false;
      await withClock(Clock(() => now), () async {
        await manager.putFile('https://example.com/a', bytes(40), key: 'a');
        now = t0.add(const Duration(seconds: 31));
        await manager.putFile('https://example.com/b', bytes(40), key: 'b');
        await deleteStarted.future;

        strategy.onSort = () => sortedAfterDispose = true;
        final disposing = manager.dispose();
        await manager.putFile('https://example.com/c', bytes(40), key: 'c');
        releaseDelete.complete();
        await disposing;
      });

      expect(sortedAfterDispose, isFalse);
    });

    test('a byte pass queued before dispose does not restart after it',
        () async {
      final hive = _WebTestHive()..init(hiveTempDir.path);
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      hive.data.beforeDelete = (key) async {
        if (key != 'a') return;
        deleteStarted.complete();
        await releaseDelete.future;
      };
      final strategy = _HookedLruCleanupStrategy();
      final manager = DefaultCacheManager(
        hiveInstance: hive,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 50,
        cleanupStrategy: strategy,
      );
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        await manager.dispose();
        await hive.close();
      });
      final t0 = DateTime.utc(2026, 1, 1);
      var now = t0;

      var sortedAfterDispose = false;
      await withClock(Clock(() => now), () async {
        await manager.putFile('https://example.com/a', bytes(40), key: 'a');
        now = t0.add(const Duration(seconds: 31));
        await manager.putFile('https://example.com/b', bytes(40), key: 'b');
        await deleteStarted.future;
        // Queues another byte pass behind the one in flight.
        await manager.putFile('https://example.com/c', bytes(40), key: 'c');

        strategy.onSort = () => sortedAfterDispose = true;
        final disposing = manager.dispose();
        releaseDelete.complete();
        await disposing;
      });

      expect(sortedAfterDispose, isFalse);
    });

    test('an initialization finishing during dispose does not evict by bytes',
        () async {
      final hive = _WebTestHive()..init(hiveTempDir.path);
      final writer = DefaultCacheManager(
        hiveInstance: hive,
        cleanupOnInitialize: false,
      );
      await writer.putFile('https://example.com/a', bytes(60), key: 'a');
      await writer.dispose();

      var sorts = 0;
      final strategy = _HookedLruCleanupStrategy()..onSort = () => sorts++;
      final manager = DefaultCacheManager(
        hiveInstance: hive,
        maxCacheSizeInBytes: 50,
        cleanupStrategy: strategy,
      );
      final reader = DefaultCacheManager(
        hiveInstance: hive,
        cleanupOnInitialize: false,
      );
      addTearDown(() async {
        await manager.dispose();
        await reader.dispose();
        await hive.close();
      });

      unawaited(manager.getFileFromCache('missing'));
      await manager.dispose();

      expect(sorts, 0);
      expect(await reader.getFileFromCache('a'), isNotNull);
    });

    test('a full sweep running at dispose does not evict by bytes', () async {
      final hive = _WebTestHive()..init(hiveTempDir.path);
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      hive.data.beforeDelete = (key) async {
        if (key != 'x' || deleteStarted.isCompleted) return;
        deleteStarted.complete();
        await releaseDelete.future;
      };
      var sorts = 0;
      final strategy = _HookedLruCleanupStrategy()..onSort = () => sorts++;
      final manager = DefaultCacheManager(
        hiveInstance: hive,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 50,
        cleanupStrategy: strategy,
      );
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        await manager.dispose();
        await hive.close();
      });
      final t0 = DateTime.utc(2026, 1, 1);
      await withClock(Clock.fixed(t0), () {
        return manager.putFile('https://example.com/x', bytes(10),
            key: 'x', maxAge: const Duration(seconds: 1));
      });

      await withClock(Clock.fixed(t0.add(const Duration(hours: 1))), () async {
        // The sweep blocks deleting the expired x.
        final sweep = manager.startCleanup();
        await deleteStarted.future;
        // Over the limit: asks the sweep in flight to run again.
        for (final key in ['a', 'b']) {
          await manager.putFile('https://example.com/$key', bytes(30),
              key: key);
        }
        final disposing = manager.dispose();
        releaseDelete.complete();
        await sweep;
        await disposing;
      });

      expect(sorts, 0);
    });

    test('byte eviction does not enforce the count cap', () async {
      final t0 = DateTime.utc(2026, 1, 1);
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        maxNrOfCacheObjects: 2,
        maxCacheSizeInBytes: 1000,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      addTearDown(manager.dispose);

      for (var i = 0; i < 4; i++) {
        await withClock(Clock.fixed(t0.add(Duration(minutes: i))), () {
          return manager.putFile(
            'https://example.com/count-$i',
            bytes(10),
            key: 'count-$i',
          );
        });
      }
      await waitForEviction();

      for (var i = 0; i < 4; i++) {
        expect(await manager.getFileFromCache('count-$i'), isNotNull);
      }
    });

    test('startup sweep enforces the byte limit', () async {
      final t0 = DateTime.utc(2026, 1, 1);
      final writer = DefaultCacheManager(hiveInstance: testHive);
      await withClock(Clock.fixed(t0), () async {
        for (var i = 0; i < 3; i++) {
          await writer.putFile(
            'https://example.com/startup-$i',
            bytes(40),
            key: 'startup-$i',
          );
        }
      });
      await writer.dispose();

      final reader = DefaultCacheManager(
        hiveInstance: testHive,
        maxCacheSizeInBytes: 100,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      addTearDown(reader.dispose);

      // The startup sweep started by this first call inherits the clock.
      await withClock(
        Clock.fixed(t0.add(const Duration(hours: 1))),
        reader.getCacheSize,
      );

      expect(await pollCacheSize(reader.getCacheSize, 100), 80);
    });

    test('a protected entry is evicted by the scheduled retry', () async {
      final t0 = DateTime.utc(2026, 1, 1);
      var now = t0;
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        maxCacheSizeInBytes: 50,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      addTearDown(manager.dispose);

      await withClock(Clock(() => now), () async {
        await manager.putFile('https://example.com/a', bytes(40), key: 'a');
        now = t0.add(const Duration(seconds: 29, milliseconds: 990));
        await manager.putFile('https://example.com/b', bytes(40), key: 'b');
        await waitForEviction();

        // getCacheSize does not extend protection, unlike getFileFromCache.
        expect(await manager.getCacheSize(), 80);

        now = t0.add(const Duration(seconds: 31));
        expect(await pollCacheSize(manager.getCacheSize, 50), 40);
      });

      expect(await manager.getFileFromCache('a'), isNull);
      expect(await manager.getFileFromCache('b'), isNotNull);
    });

    test('a sweep retry under the byte limit does not enforce the count cap',
        () async {
      final t0 = DateTime.utc(2026, 1, 1);
      var now = t0;
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        maxNrOfCacheObjects: 2,
        maxCacheSizeInBytes: 1000,
        cleanupOnInitialize: false,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      addTearDown(manager.dispose);

      await withClock(Clock(() => now), () async {
        for (var i = 0; i < 3; i++) {
          await manager.putFile(
            'https://example.com/retry-$i',
            bytes(10),
            key: 'retry-$i',
          );
        }

        // All entries are protected, so the sweep arms a retry that fires
        // 10 ms later, when their protection has expired.
        now = t0.add(const Duration(seconds: 29, milliseconds: 990));
        await manager.debugRunCleanup();
        now = t0.add(const Duration(seconds: 31));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });

      for (var i = 0; i < 3; i++) {
        expect(await manager.getFileFromCache('retry-$i'), isNotNull);
      }
    });

    test('startCleanup during a byte pass still runs the full sweep', () async {
      final t0 = DateTime.utc(2026, 1, 1);
      var now = t0;
      final strategy = _HookedLruCleanupStrategy();
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        maxCacheSizeInBytes: 100,
        cleanupOnInitialize: false,
        cleanupStrategy: strategy,
      );
      addTearDown(manager.dispose);

      await withClock(Clock(() => now), () async {
        await manager.putFile('https://example.com/x', bytes(60), key: 'x');
        now = t0.add(const Duration(minutes: 1));
        await manager.putFile(
          'https://example.com/expired',
          bytes(10),
          key: 'expired',
          maxAge: Duration.zero,
        );
        now = t0.add(const Duration(minutes: 2));
        Future<void>? cleanup;
        // The byte pass started by this store calls startCleanup mid-pass.
        strategy.onSort = () => cleanup = manager.startCleanup();
        await manager.putFile('https://example.com/y', bytes(60), key: 'y');
        await cleanup;
      });

      expect(await manager.getFileFromCache('expired'), isNull);
      expect(await manager.getFileFromCache('x'), isNull);
      expect(await manager.getFileFromCache('y'), isNotNull);
    });

    test('after startCleanup, byte-only overflow skips the full sweep',
        () async {
      final t0 = DateTime.utc(2026, 1, 1);
      var now = t0;
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        maxCacheSizeInBytes: 100,
        cleanupOnInitialize: false,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      addTearDown(manager.dispose);

      await withClock(Clock(() => now), () async {
        await manager.startCleanup();
        await manager.putFile('https://example.com/x', bytes(60), key: 'x');
        now = t0.add(const Duration(minutes: 1));
        await manager.putFile(
          'https://example.com/expired',
          bytes(10),
          key: 'expired',
          maxAge: Duration.zero,
        );
        now = t0.add(const Duration(minutes: 2));
        await manager.putFile('https://example.com/y', bytes(60), key: 'y');
        await waitForEviction();
      });

      // The expiry pass belongs to the full sweep only.
      expect(await manager.getFileFromCache('expired'), isNotNull);
      expect(await manager.getFileFromCache('x'), isNull);
      expect(await manager.getFileFromCache('y'), isNotNull);
    });

    test('oversized putFile is returned but not cached', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        maxCacheSizeInBytes: 10,
      );
      addTearDown(manager.dispose);
      const url = 'https://example.com/put';

      await manager.putFile(url, bytes(5));
      final file = await manager.putFile(url, bytes(20));

      expect(await file.length(), 20);
      expect(manager.debugIsMaterialized(file.path), isFalse);
      expect(await manager.getFileFromCache(url), isNull);
      expect(await manager.getCacheSize(), 0);
      expect(
        testHive.box<Map>('cached_network_image_cache').containsKey(url),
        isFalse,
      );
      expect(
        testHive
            .lazyBox<List<int>>('cached_network_image_data')
            .containsKey(url),
        isFalse,
      );
    });

    test('oversized download is delivered but not cached', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        maxCacheSizeInBytes: 10,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response.bytes(bytes(20), 200),
        ),
      );
      addTearDown(manager.dispose);
      const url = 'https://example.com/oversized.png';

      final info = await manager
          .getFileStream(url)
          .where((response) => response is FileInfo)
          .cast<FileInfo>()
          .last;

      expect(info.source, FileSource.Online);
      expect(await info.file.length(), 20);
      expect(manager.debugIsMaterialized(info.file.path), isFalse);
      expect(await manager.getFileFromCache(url), isNull);
      expect(await manager.getCacheSize(), 0);
    });

    test('entry exactly at the limit is cached', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        maxCacheSizeInBytes: 10,
      );
      addTearDown(manager.dispose);
      const url = 'https://example.com/exact';

      await manager.putFile(url, bytes(10));

      expect(await manager.getFileFromCache(url), isNotNull);
    });
  });

  // =====================================================================
  // StreamController / http.Client lifecycle (leak checks)
  // =====================================================================

  group('WebCacheManager leak checks', () {
    test('StreamController is closed after successful download', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('data', 200),
        ),
      );

      final stream =
          manager.getFileStream('https://example.com/web-leak-ok.png');
      final events = await stream.toList();
      expect(events.whereType<FileInfo>().isNotEmpty, isTrue);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('StreamController is closed after HTTP error', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('err', 500),
        ),
      );

      Object? error;
      try {
        await manager
            .getFileStream('https://example.com/web-leak-err.png')
            .toList();
      } on Object catch (e) {
        error = e;
      }

      expect(error, isNotNull);
      await manager.dispose();
    });

    test('http.Client is reused across downloads and closed by dispose',
        () async {
      var factoryCalls = 0;
      var closeCalls = 0;
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () {
          factoryCalls++;
          final mock = http_testing.MockClient(
            (request) async => http.Response('ok', 200),
          );
          return _CloseTrackingClient(mock, onClose: () {
            closeCalls++;
          });
        },
      );

      expect(factoryCalls, 0);

      await manager
          .getFileStream('https://example.com/web-client-first.png')
          .toList();
      await manager
          .getFileStream('https://example.com/web-client-second.png')
          .toList();

      expect(factoryCalls, 1);
      expect(closeCalls, 0);

      await manager.dispose();
      expect(closeCalls, 1);

      await manager.dispose();
      expect(closeCalls, 1);
    });

    test('http.Client remains open after HTTP error until dispose', () async {
      var closeCalls = 0;
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () {
          final mock = http_testing.MockClient(
            (request) async => http.Response('fail', 500),
          );
          return _CloseTrackingClient(mock, onClose: () {
            closeCalls++;
          });
        },
      );

      try {
        await manager
            .getFileStream('https://example.com/web-client-err.png')
            .toList();
      } on Object catch (_) {}

      expect(closeCalls, 0);

      await manager.dispose();
      expect(closeCalls, 1);
    });

    test('download after dispose creates and closes a new http.Client',
        () async {
      var factoryCalls = 0;
      var closeCalls = 0;
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () {
          factoryCalls++;
          return _CloseTrackingClient(
            http_testing.MockClient(
              (request) async => http.Response('ok', 200),
            ),
            onClose: () {
              closeCalls++;
            },
          );
        },
      );

      await manager
          .getFileStream('https://example.com/web-before-dispose.png')
          .toList();
      await manager.dispose();

      await manager
          .getFileStream('https://example.com/web-after-dispose.png')
          .toList();

      expect(factoryCalls, 2);
      expect(closeCalls, 2);

      await manager.dispose();
      expect(closeCalls, 2);
    });
  });

  // =====================================================================
  // ConnectionParameters / timeout tests
  // =====================================================================

  group('WebCacheManager with ConnectionParameters', () {
    late DefaultCacheManager manager;

    tearDown(() async {
      try {
        await manager.emptyCache();
        await manager.dispose();
      } on Object catch (_) {}
    });

    test('connectionParameters defaults to null', () {
      manager = DefaultCacheManager(hiveInstance: testHive);
      expect(manager.connectionParameters, isNull);
    });

    test('accepts connectionParameters', () {
      manager = DefaultCacheManager(
        hiveInstance: testHive,
        connectionParameters: ConnectionParameters(
          connectionTimeout: const Duration(seconds: 10),
          requestTimeout: const Duration(seconds: 30),
        ),
      );
      expect(manager.connectionParameters, isNotNull);
      expect(
        manager.connectionParameters!.connectionTimeout,
        const Duration(seconds: 10),
      );
      expect(
        manager.connectionParameters!.requestTimeout,
        const Duration(seconds: 30),
      );
    });

    test('connectionTimeout triggers TimeoutException when server is slow',
        () async {
      manager = DefaultCacheManager(
        hiveInstance: testHive,
        connectionParameters: ConnectionParameters(
          connectionTimeout: const Duration(milliseconds: 100),
        ),
        httpClientFactory: () => http_testing.MockClient.streaming(
          (request, bodyStream) async {
            await Future<void>.delayed(const Duration(seconds: 10));
            return http.StreamedResponse(const Stream.empty(), 200);
          },
        ),
      );

      final stream =
          manager.getFileStream('https://example.com/slow-connect.png');
      await expectLater(stream, emitsError(isA<TimeoutException>()));
    });

    test('requestTimeout triggers TimeoutException when stream stalls',
        () async {
      manager = DefaultCacheManager(
        hiveInstance: testHive,
        connectionParameters: ConnectionParameters(
          requestTimeout: const Duration(milliseconds: 100),
        ),
        httpClientFactory: () => http_testing.MockClient.streaming(
          (request, bodyStream) async {
            final controller = StreamController<List<int>>();
            // Send one chunk then stall indefinitely.
            controller.add([1, 2, 3, 4]);
            return http.StreamedResponse(
              controller.stream,
              200,
              contentLength: 100,
            );
          },
        ),
      );

      final stream = manager.getFileStream('https://example.com/stalled.png');
      await expectLater(stream, emitsError(isA<TimeoutException>()));
    });

    test('no timeout when connectionParameters is null', () async {
      manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('data', 200),
        ),
      );

      final events = await manager
          .getFileStream('https://example.com/no-timeout.dat')
          .toList();
      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos, isNotEmpty);
    });

    test('successful download with connectionParameters set', () async {
      manager = DefaultCacheManager(
        hiveInstance: testHive,
        connectionParameters: ConnectionParameters(
          connectionTimeout: const Duration(seconds: 5),
          requestTimeout: const Duration(seconds: 5),
        ),
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('image-data', 200),
        ),
      );

      final events =
          await manager.getFileStream('https://example.com/fast.png').toList();
      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos, isNotEmpty);
      expect(fileInfos.first.source.name, 'Online');
    });

    test('client remains open after connection timeout until dispose',
        () async {
      var clientClosed = false;
      var requestAborted = false;

      manager = DefaultCacheManager(
        hiveInstance: testHive,
        connectionParameters: ConnectionParameters(
          connectionTimeout: const Duration(milliseconds: 50),
        ),
        httpClientFactory: () => AbortTrackingClient(
          onAbort: () {
            requestAborted = true;
          },
          onClose: () {
            clientClosed = true;
          },
        ),
      );

      Object? error;
      try {
        await manager
            .getFileStream('https://example.com/close-test.png')
            .toList();
      } on Object catch (caught) {
        error = caught;
      }

      await Future<void>.delayed(Duration.zero);
      expect(error, isA<TimeoutException>());
      expect(requestAborted, isTrue);
      expect(clientClosed, isFalse);
      await manager.dispose();
      expect(clientClosed, isTrue);
    });

    test('connection timeout does not abort response body after headers',
        () async {
      var bodyCompleted = false;
      var abortTriggerCompleted = false;
      var abortedBeforeBodyCompleted = false;

      manager = DefaultCacheManager(
        hiveInstance: testHive,
        connectionParameters: ConnectionParameters(
          connectionTimeout: const Duration(milliseconds: 20),
        ),
        httpClientFactory: () => http_testing.MockClient.streaming(
          (request, bodyStream) async {
            final abortable = request as http.Abortable;
            unawaited(abortable.abortTrigger!.then((_) {
              abortTriggerCompleted = true;
              if (!bodyCompleted) {
                abortedBeforeBodyCompleted = true;
              }
            }));

            final controller = StreamController<List<int>>();
            unawaited(Future<void>.delayed(
              const Duration(milliseconds: 50),
              () async {
                controller.add([1, 2, 3]);
                bodyCompleted = true;
                await controller.close();
              },
            ));
            return http.StreamedResponse(controller.stream, 200);
          },
        ),
      );

      final events = await manager
          .getFileStream('https://example.com/slow-body.png')
          .toList();
      await Future<void>.delayed(Duration.zero);

      expect(events.whereType<FileInfo>(), isNotEmpty);
      expect(bodyCompleted, isTrue);
      expect(abortTriggerCompleted, isTrue);
      expect(abortedBeforeBodyCompleted, isFalse);
    });
  });

  // ---- Hive String Key Length Limit ----

  group('Hive string key length limit fix', () {
    test('handles keys longer than 255 characters without HiveError', () async {
      final manager = DefaultCacheManager(
        hiveInstance: testHive,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('data', 200),
        ),
      );

      final longKey = 'https://example.com/very-long-url-'.padRight(300, 'a');

      // 1. putFile
      await manager.putFile(longKey, [1, 2, 3], fileExtension: 'bin');

      // 2. getFileFromCache
      final cached = await manager.getFileFromCache(longKey);
      expect(cached, isNotNull);
      expect(cached!.originalUrl, longKey);

      // 3. removeFile
      await manager.removeFile(longKey);
      final cachedAfterRemove = await manager.getFileFromCache(longKey);
      expect(cachedAfterRemove, isNull);

      await manager.emptyCache();
      await manager.dispose();
    });
  });
}

/// LRU strategy that runs [onSort] once, on its next call.
final class _HookedLruCleanupStrategy extends CleanupStrategy {
  void Function()? onSort;

  @override
  List<MapEntry<String, CacheEntryMetadata>> sortForEviction(
    List<MapEntry<String, CacheEntryMetadata>> entries,
  ) {
    final hook = onSort;
    onSort = null;
    hook?.call();
    return const LruCleanupStrategy().sortForEviction(entries);
  }
}

/// A wrapper around [http.Client] that tracks whether [close] was called.
class _CloseTrackingClient extends http.BaseClient {
  _CloseTrackingClient(this._inner, {required this.onClose});

  final http.Client _inner;
  final void Function() onClose;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    return _inner.send(request);
  }

  @override
  void close() {
    onClose();
    _inner.close();
  }
}
