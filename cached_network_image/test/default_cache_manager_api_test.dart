import 'dart:io';

import 'package:cached_network_image_ce/cached_network_image.dart';
import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

void main() {
  test('cleanup API has the same conditional-export surface', () async {
    final manager = DefaultCacheManager(
      maxNrOfCacheObjects: 2,
      maxIdleDuration: const Duration(hours: 1),
      maxCacheSizeInBytes: 1024,
      cleanupOnInitialize: false,
      cleanupStrategy: const LruCleanupStrategy(),
    );

    expect(manager.maxIdleDuration, const Duration(hours: 1));
    expect(manager.maxCacheSizeInBytes, 1024);
    expect(manager.cleanupOnInitialize, isFalse);
    expect(manager.startCleanup, isA<Future<void> Function()>());

    await manager.dispose();
  });

  test('HTTP interceptors run on web', () async {
    var sends = 0;
    final manager = DefaultCacheManager(
      httpClientFactory: () => http_testing.MockClient((request) async {
        sends++;
        if (sends == 1) throw http.ClientException('offline');
        return http.Response.bytes([1, 2, 3], 200);
      }),
      httpInterceptors: [
        RetryInterceptor(retryDelay: const Duration(milliseconds: 1)),
      ],
    );
    addTearDown(() async {
      try {
        await manager.emptyCache();
      } finally {
        await manager.dispose();
      }
    });

    final file = await manager
        .getFileStream('https://example.com/interceptor-api.png')
        .firstWhere((response) => response is FileInfo) as FileInfo;

    expect(sends, 2);
    expect(await file.file.readAsBytes(), [1, 2, 3]);
  }, skip: !kIsWeb); // IO is covered by test/interceptor/.

  test('cache interceptors run on web', () async {
    var sends = 0;
    final manager = DefaultCacheManager(
      httpClientFactory: () => http_testing.MockClient((_) async {
        sends++;
        return http.Response.bytes([1, 2, 3], 200);
      }),
      cacheInterceptors: [_RejectingStoreInterceptor()],
    );
    addTearDown(() async {
      try {
        await manager.emptyCache();
      } finally {
        await manager.dispose();
      }
    });

    const url = 'https://example.com/cache-interceptor-api.png';
    for (var i = 0; i < 2; i++) {
      await manager.getFileStream(url).firstWhere((r) => r is FileInfo);
    }

    // onStore rejected the first download, so the second one is a miss.
    expect(sends, 2);
  }, skip: !kIsWeb); // IO is covered by test/interceptor/.

  test('directory providers are accepted on every platform', () async {
    Future<Directory> provider() async => Directory.systemTemp;
    final manager = DefaultCacheManager(
      cacheDirectoryProvider: provider,
      metadataDirectoryProvider: provider,
    );

    await manager.dispose();
  });

  test('deferred cleanup trims real browser storage after replacement',
      () async {
    final manager = DefaultCacheManager(
      maxNrOfCacheObjects: 1,
      cleanupOnInitialize: false,
      cleanupStrategy: const LruCleanupStrategy(),
    );
    addTearDown(() async {
      try {
        await manager.emptyCache();
      } finally {
        await manager.dispose();
      }
    });
    final now = DateTime.utc(2026);
    await withClock(Clock.fixed(now), () async {
      await manager.putFile('https://example.com/old.png', [0], key: 'old');
    });
    await withClock(
      Clock.fixed(now.add(const Duration(seconds: 1))),
      () async {
        const url = 'https://example.com/replaced.png';
        await Future.wait([
          manager.putFile(url, [1], key: 'replacement'),
          manager.putFile(url, [2, 3], key: 'replacement'),
        ]);
        expect(await manager.getCacheSize(), 3);
      },
    );

    await withClock(
      Clock.fixed(now.add(const Duration(minutes: 1))),
      manager.startCleanup,
    );
    expect(await manager.getFileFromCache('old'), isNull);
    final replacement = await manager.getFileFromCache('replacement');
    expect(await replacement!.file.readAsBytes(), [2, 3]);
    expect(await manager.getCacheSize(), 2);
  }, skip: !kIsWeb);
}

class _RejectingStoreInterceptor extends CacheInterceptor {
  @override
  void onStore(CacheStoreData data, CacheStoreHandler handler) =>
      handler.reject();
}
