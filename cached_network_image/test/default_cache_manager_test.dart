import 'dart:async';
import 'dart:io' as io;
import 'dart:ui' as ui;

import 'package:cached_network_image_ce/cached_network_image.dart'
    show CleanupStrategy, LruCleanupStrategy, TtlCleanupStrategy;
import 'package:cached_network_image_ce/src/cache/default_cache_manager.dart';
import 'package:cached_network_image_ce/src/cache/interceptors/cache_interceptor.dart';
import 'package:cached_network_image_ce/src/image_provider/_image_loader.dart'
    as io_loader;
import 'package:cached_network_image_platform_interface_ce/cached_network_image_platform_interface_ce.dart';
import 'package:clock/clock.dart';
import 'package:file/file.dart' as fs;
import 'package:file/local.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show ImageChunkEvent;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/hive_impl.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:path/path.dart' as path;

import 'fake_cache_manager.dart';
import 'image_data.dart';
import 'support/http_clients.dart';

typedef _FileWriteResult = ({
  fs.File? file,
  Object? error,
  StackTrace? stackTrace,
});

/// A custom object that forces Hive to write a user-defined typeId into
/// the box file. When the box is later opened without this adapter
/// registered, Hive throws [HiveError] with "unknown typeId".
class _CorruptPayload {
  _CorruptPayload(this.data);
  final String data;
}

final class _BlockingStoreInterceptor extends CacheInterceptor {
  final Completer<void> entered = Completer<void>();
  final Completer<void> _release = Completer<void>();

  @override
  void onStore(CacheStoreData data, CacheStoreHandler handler) {
    entered.complete();
    _release.future.then((_) => handler.next(data));
  }

  void release() {
    if (!_release.isCompleted) _release.complete();
  }
}

final class _BlockingDeleteFile extends fs
    .ForwardingFileSystemEntity<fs.File, io.File> with fs.ForwardingFile {
  _BlockingDeleteFile(
    this.delegate,
    this.entered,
    this.release,
  );

  @override
  final io.File delegate;

  final Completer<void> entered;
  final Completer<void> release;

  @override
  fs.FileSystem get fileSystem => const LocalFileSystem();

  @override
  fs.Directory wrapDirectory(io.Directory delegate) =>
      fileSystem.directory(delegate.path);

  @override
  fs.File wrapFile(io.File delegate) => fileSystem.file(delegate.path);

  @override
  fs.Link wrapLink(io.Link delegate) => fileSystem.link(delegate.path);

  @override
  Future<fs.File> delete({bool recursive = false}) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return wrapFile(
      await delegate.delete(recursive: recursive) as io.File,
    );
  }
}

final class _BlockingListDirectory
    extends fs.ForwardingFileSystemEntity<fs.Directory, io.Directory>
    with fs.ForwardingDirectory {
  _BlockingListDirectory(this.delegate, this.entered, this.release);

  @override
  final io.Directory delegate;

  final Completer<void> entered;
  final Completer<void> release;

  @override
  fs.FileSystem get fileSystem => const LocalFileSystem();

  @override
  fs.Directory wrapDirectory(io.Directory delegate) =>
      fileSystem.directory(delegate.path);

  @override
  fs.File wrapFile(io.File delegate) => fileSystem.file(delegate.path);

  @override
  fs.Link wrapLink(io.Link delegate) => fileSystem.link(delegate.path);

  @override
  fs.Directory childDirectory(String basename) =>
      fileSystem.directory('${delegate.path}/$basename');

  @override
  fs.File childFile(String basename) =>
      fileSystem.file('${delegate.path}/$basename');

  @override
  fs.Link childLink(String basename) =>
      fileSystem.link('${delegate.path}/$basename');

  @override
  Stream<fs.FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    yield* super.list(recursive: recursive, followLinks: followLinks);
  }
}

/// Runs [onOpen] right before opening the delegate file.
class _BeforeOpenFile extends fs.ForwardingFileSystemEntity<fs.File, io.File>
    with fs.ForwardingFile {
  _BeforeOpenFile(this.delegate, this.onOpen, {this.beforeAppend});

  @override
  final io.File delegate;

  final void Function() onOpen;
  final Future<void> Function()? beforeAppend;

  @override
  fs.FileSystem get fileSystem => const LocalFileSystem();

  @override
  fs.Directory wrapDirectory(io.Directory delegate) =>
      fileSystem.directory(delegate.path);

  @override
  fs.File wrapFile(io.File delegate) => fileSystem.file(delegate.path);

  @override
  fs.Link wrapLink(io.Link delegate) => fileSystem.link(delegate.path);

  @override
  Future<io.RandomAccessFile> open(
      {io.FileMode mode = io.FileMode.read}) async {
    onOpen();
    final file = await delegate.open(mode: mode);
    final callback = beforeAppend;
    return callback != null && mode == io.FileMode.writeOnlyAppend
        ? _BeforeWriteFile(file, callback)
        : file;
  }
}

final class _BeforeWriteFile with fs.ForwardingRandomAccessFile {
  _BeforeWriteFile(this.delegate, this.beforeWrite);

  @override
  final io.RandomAccessFile delegate;
  final Future<void> Function() beforeWrite;

  @override
  Future<io.RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) async {
    await beforeWrite();
    return super.writeFrom(buffer, start, end);
  }
}

/// Writes through to the delegate, then holds the write open until
/// [release] completes.
final class _BlockAfterWriteFile extends fs
    .ForwardingFileSystemEntity<fs.File, io.File> with fs.ForwardingFile {
  _BlockAfterWriteFile(this.delegate, this.written, this.release);

  @override
  final io.File delegate;

  final Completer<void> written;
  final Completer<void> release;

  @override
  fs.FileSystem get fileSystem => const LocalFileSystem();

  @override
  fs.Directory wrapDirectory(io.Directory delegate) =>
      fileSystem.directory(delegate.path);

  @override
  fs.File wrapFile(io.File delegate) => fileSystem.file(delegate.path);

  @override
  fs.Link wrapLink(io.Link delegate) => fileSystem.link(delegate.path);

  @override
  Future<fs.File> writeAsBytes(
    List<int> bytes, {
    io.FileMode mode = io.FileMode.write,
    bool flush = false,
  }) async {
    await delegate.writeAsBytes(bytes, mode: mode, flush: flush);
    if (!written.isCompleted) written.complete();
    await release.future;
    return wrapFile(delegate);
  }
}

/// Counts copies and can make [rename] fail, as across file systems.
final class _MoveTrackingFile extends fs
    .ForwardingFileSystemEntity<fs.File, io.File> with fs.ForwardingFile {
  _MoveTrackingFile(
    this.delegate, {
    required this.failRename,
    this.onCopy,
    this.lastWrittenAt,
  });

  @override
  final io.File delegate;

  final bool failRename;
  final void Function()? onCopy;

  /// Backdates the file before it is moved or copied, as a download whose
  /// stream stalled after its last write would leave it.
  final DateTime? lastWrittenAt;

  @override
  fs.FileSystem get fileSystem => const LocalFileSystem();

  @override
  fs.Directory wrapDirectory(io.Directory delegate) =>
      fileSystem.directory(delegate.path);

  @override
  fs.File wrapFile(io.File delegate) => fileSystem.file(delegate.path);

  @override
  fs.Link wrapLink(io.Link delegate) => fileSystem.link(delegate.path);

  @override
  Future<fs.File> rename(String newPath) {
    if (lastWrittenAt case final at?) delegate.setLastModifiedSync(at);
    if (failRename) {
      throw io.FileSystemException('Cross-device link', newPath);
    }
    return super.rename(newPath);
  }

  @override
  Future<fs.File> copy(String newPath) {
    if (lastWrittenAt case final at?) delegate.setLastModifiedSync(at);
    onCopy?.call();
    return super.copy(newPath);
  }
}

/// LRU strategy that counts how often it sorts.
final class _CountingLruCleanupStrategy extends CleanupStrategy {
  int calls = 0;

  @override
  List<MapEntry<String, CacheEntryMetadata>> sortForEviction(
    List<MapEntry<String, CacheEntryMetadata>> entries,
  ) {
    calls++;
    return const LruCleanupStrategy().sortForEviction(entries);
  }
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late io.Directory testTempDir;

  setUpAll(() {
    testTempDir = io.Directory.systemTemp.createTempSync('cached_image_test_');

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async {
        if (methodCall.method == 'getTemporaryDirectory') {
          return testTempDir.path;
        }
        return null;
      },
    );
  });

  tearDownAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    try {
      testTempDir.deleteSync(recursive: true);
    } on Object catch (_) {
      // Ignore
    }
  });

  // ---- Constructor tests ----

  group('DefaultCacheManager constructor', () {
    test('uses default values', () {
      final manager = DefaultCacheManager();
      expect(manager.stalePeriod, const Duration(days: 7));
      expect(manager.maxNrOfCacheObjects, 200);
    });

    test('accepts custom values', () {
      final manager = DefaultCacheManager(
        stalePeriod: const Duration(days: 14),
        maxNrOfCacheObjects: 50,
      );
      expect(manager.stalePeriod, const Duration(days: 14));
      expect(manager.maxNrOfCacheObjects, 50);
    });

    test('accepts custom httpClientFactory', () {
      final manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('', 200),
        ),
      );
      expect(manager, isA<DefaultCacheManager>());
    });

    test('accepts custom cacheDirectoryProvider', () async {
      final customDir =
          io.Directory.systemTemp.createTempSync('custom_cache_dir_');
      addTearDown(() {
        try {
          customDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );

      await manager.putFile(
        'https://example.com/custom-dir.bin',
        [1, 2, 3],
        fileExtension: 'bin',
      );

      final cached =
          await manager.getFileFromCache('https://example.com/custom-dir.bin');
      expect(cached, isNotNull);

      // Verify files are in the custom directory
      final cacheSubDir =
          io.Directory('${customDir.path}/cached_network_image_ce');
      expect(cacheSubDir.existsSync(), isTrue);

      final hiveDir =
          io.Directory('${customDir.path}/cached_network_image_ce/hive');
      expect(hiveDir.existsSync(), isTrue);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('accepts custom metadataDirectoryProvider', () async {
      final cacheDir =
          io.Directory.systemTemp.createTempSync('custom_file_cache_dir_');
      final metadataDir =
          io.Directory.systemTemp.createTempSync('custom_metadata_dir_');
      addTearDown(() {
        try {
          cacheDir.deleteSync(recursive: true);
        } on Object catch (_) {}
        try {
          metadataDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => cacheDir,
        metadataDirectoryProvider: () async => metadataDir,
      );

      await manager.putFile(
        'https://example.com/custom-metadata-dir.bin',
        [1, 2, 3],
        fileExtension: 'bin',
      );

      final cached = await manager.getFileFromCache(
        'https://example.com/custom-metadata-dir.bin',
      );
      expect(cached, isNotNull);
      expect(cached!.file.path, contains(cacheDir.path));
      expect(cached.file.path, isNot(contains(metadataDir.path)));

      final cacheHiveDir =
          io.Directory('${cacheDir.path}/cached_network_image_ce/hive');
      expect(cacheHiveDir.existsSync(), isFalse);

      final metadataHiveDir =
          io.Directory('${metadataDir.path}/cached_network_image_ce/hive');
      expect(metadataHiveDir.existsSync(), isTrue);

      await manager.dispose();

      final hive = HiveImpl();
      final box = await hive.openBox<Map>(
        'cached_network_image_cache',
        path: metadataHiveDir.path,
      );
      expect(
        box.get('https://example.com/custom-metadata-dir.bin'),
        isNotNull,
      );
      await box.close();
      await hive.close();
    });

    test(
        'does not invoke cacheDirectoryProvider twice when '
        'metadataDirectoryProvider is omitted', () async {
      final providerDirs = <io.Directory>[
        io.Directory.systemTemp.createTempSync('double_invoke_a_'),
        io.Directory.systemTemp.createTempSync('double_invoke_b_'),
      ];
      addTearDown(() {
        for (final dir in providerDirs) {
          try {
            dir.deleteSync(recursive: true);
          } on Object catch (_) {}
        }
      });

      var callCount = 0;
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => providerDirs[callCount++],
      );

      await manager.putFile(
        'https://example.com/double-invoke.bin',
        [1, 2, 3],
        fileExtension: 'bin',
      );

      expect(
        callCount,
        1,
        reason: 'cacheDirectoryProvider must be resolved once and reused '
            'for metadata when metadataDirectoryProvider is omitted',
      );

      final hiveDirOnFirstCall = io.Directory(
        '${providerDirs[0].path}/cached_network_image_ce/hive',
      );
      expect(hiveDirOnFirstCall.existsSync(), isTrue);

      await manager.dispose();
    });
  });

  // ---- Concurrent initialization (race condition regression) ----

  group('DefaultCacheManager concurrent initialization', () {
    test('parallel operations on cold manager do not throw', () async {
      final manager = DefaultCacheManager();

      // Fire multiple cache operations in parallel before init completes.
      // Before the fix this would trigger multiple Hive.init / openBox calls.
      final futures = <Future>[];
      for (var i = 0; i < 10; i++) {
        futures.add(
          manager.putFile(
            'https://example.com/concurrent-$i.bin',
            [i],
            fileExtension: 'bin',
          ),
        );
      }

      // All should complete without error
      await Future.wait(futures);

      // Verify data integrity
      for (var i = 0; i < 10; i++) {
        final cached = await manager.getFileFromCache(
          'https://example.com/concurrent-$i.bin',
        );
        expect(cached, isNotNull, reason: 'Entry $i should be cached');
      }

      await manager.emptyCache();
      await manager.dispose();
    });

    test('parallel getFileFromCache on cold manager do not throw', () async {
      final manager = DefaultCacheManager();

      // Pre-populate via a single call, then dispose to reset state
      await manager.putFile(
        'https://example.com/parallel-get.bin',
        [1, 2, 3],
        fileExtension: 'bin',
      );
      await manager.dispose();

      // Now create a fresh manager and fire parallel reads
      final manager2 = DefaultCacheManager();
      final futures = List.generate(
        10,
        (_) => manager2.getFileFromCache(
          'https://example.com/parallel-get.bin',
        ),
      );

      final results = await Future.wait(futures);
      // All should return the same cached entry
      for (final result in results) {
        expect(result, isNotNull);
      }

      await manager2.emptyCache();
      await manager2.dispose();
    });
  });

  // ---- Hive isolation from host app ----

  group('DefaultCacheManager Hive isolation', () {
    test('does not conflict with global Hive singleton', () async {
      // Simulate host app calling Hive.init with a different path
      // (this would previously cause problems)
      final hostDir = io.Directory.systemTemp.createTempSync('host_hive_dir_');
      addTearDown(() {
        try {
          hostDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      // The library's DefaultCacheManager should work independently
      final manager = DefaultCacheManager();
      await manager.putFile(
        'https://example.com/isolated.bin',
        [1, 2, 3],
        fileExtension: 'bin',
      );

      final cached = await manager.getFileFromCache(
        'https://example.com/isolated.bin',
      );
      expect(cached, isNotNull);

      await manager.emptyCache();
      await manager.dispose();
    });

    test(
        'two DefaultCacheManager instances with separate dirs work independently',
        () async {
      final dir1 = io.Directory.systemTemp.createTempSync('manager1_');
      final dir2 = io.Directory.systemTemp.createTempSync('manager2_');
      addTearDown(() {
        try {
          dir1.deleteSync(recursive: true);
        } on Object catch (_) {}
        try {
          dir2.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager1 = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir1,
      );
      final manager2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir2,
      );

      await manager1.putFile(
        'https://example.com/m1.bin',
        [1],
        fileExtension: 'bin',
      );
      await manager2.putFile(
        'https://example.com/m2.bin',
        [2],
        fileExtension: 'bin',
      );

      // Both should find their own entries
      expect(
        await manager1.getFileFromCache('https://example.com/m1.bin'),
        isNotNull,
      );
      expect(
        await manager2.getFileFromCache('https://example.com/m2.bin'),
        isNotNull,
      );

      await manager1.emptyCache();
      await manager1.dispose();
      await manager2.emptyCache();
      await manager2.dispose();
    });
  });

  // ===========================================================================
  // Regression tests for Hive init issues:
  //   1. Global Hive.init() conflict with host app
  //   2. Race condition in _ensureInitialized (concurrent callers)
  //   3. Cache directory cleanup resilience
  // ===========================================================================

  // ---- Issue 1: Global Hive.init conflict ----

  group('Regression: no global Hive.init conflict', () {
    test('library works after host app calls Hive.init with a different path',
        () async {
      final hostDir = io.Directory.systemTemp.createTempSync('host_hive_init_');
      addTearDown(() {
        try {
          Hive.close();
          hostDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      // Simulate what a host app does: call the global Hive.init
      Hive.init(hostDir.path);

      // The library should still function correctly using its own private
      // Hive instance, not the global one.
      final manager = DefaultCacheManager();
      await manager.putFile(
        'https://example.com/after-host-init.bin',
        [1, 2, 3],
        fileExtension: 'bin',
      );

      final cached = await manager.getFileFromCache(
        'https://example.com/after-host-init.bin',
      );
      expect(cached, isNotNull);
      expect(cached!.originalUrl, 'https://example.com/after-host-init.bin');

      await manager.emptyCache();
      await manager.dispose();
    });

    test('host app Hive boxes remain unaffected by library usage', () async {
      final hostDir =
          io.Directory.systemTemp.createTempSync('host_hive_boxes_');
      addTearDown(() {
        try {
          Hive.close();
          hostDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      // Host app creates and uses its own box via the global Hive
      Hive.init(hostDir.path);
      final hostBox = await Hive.openBox<String>('host_app_box');
      await hostBox.put('greeting', 'hello');

      // Use the library's cache manager
      final manager = DefaultCacheManager();
      await manager.putFile(
        'https://example.com/no-interference.bin',
        [10, 20, 30],
        fileExtension: 'bin',
      );
      await manager.emptyCache();
      await manager.dispose();

      // Host box data should be completely untouched
      expect(hostBox.get('greeting'), 'hello');
      await hostBox.close();
    });

    test('library does not register boxes on the global Hive singleton',
        () async {
      // Ensure the global Hive does not know about our box
      final manager = DefaultCacheManager();
      await manager.putFile(
        'https://example.com/global-check.bin',
        [1],
        fileExtension: 'bin',
      );

      // The library's box should NOT be visible on the global Hive
      expect(Hive.isBoxOpen('cached_network_image_cache'), isFalse);

      await manager.emptyCache();
      await manager.dispose();
    });
  });

  // ---- Issue 2: Race condition in _ensureInitialized ----

  group('Regression: _ensureInitialized race condition', () {
    test('concurrent putFile calls on a cold manager all succeed', () async {
      final manager = DefaultCacheManager();

      // Launch 20 putFile calls simultaneously on a never-initialized manager.
      // Before the Completer fix, this would trigger parallel Hive.init and
      // openBox calls causing exceptions or data corruption.
      final futures = List.generate(
        20,
        (i) => manager.putFile(
          'https://example.com/race-put-$i.bin',
          List.filled(i + 1, i),
          fileExtension: 'bin',
        ),
      );

      await Future.wait(futures);

      // All 20 entries should be present and correct
      for (var i = 0; i < 20; i++) {
        final cached = await manager.getFileFromCache(
          'https://example.com/race-put-$i.bin',
        );
        expect(cached, isNotNull, reason: 'Entry $i missing');
        final bytes = await (cached!.file as io.File).readAsBytes();
        expect(bytes.length, i + 1, reason: 'Entry $i has wrong length');
      }

      await manager.emptyCache();
      await manager.dispose();
    });

    test('concurrent getFileStream calls on a cold manager all succeed',
        () async {
      var downloadCount = 0;
      final manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async {
            downloadCount++;
            return http.Response('data-${request.url}', 200);
          },
        ),
      );

      // Fire 10 getFileStream calls at the same instant
      final streams = List.generate(
        10,
        (i) => manager
            .getFileStream('https://example.com/race-stream-$i.png')
            .toList(),
      );

      final results = await Future.wait(streams);

      // Every stream should have completed with at least one FileInfo
      for (var i = 0; i < 10; i++) {
        final fileInfos = results[i].whereType<FileInfo>().toList();
        expect(
          fileInfos,
          isNotEmpty,
          reason: 'Stream $i should have a FileInfo',
        );
      }

      // All 10 URLs should have been downloaded
      expect(downloadCount, 10);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('mixed concurrent operations on a cold manager', () async {
      final manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('img', 200),
        ),
      );

      // Mix of putFile, getFileFromCache, getFileStream, removeFile
      final futures = <Future>[
        manager.putFile('https://example.com/mix-put.bin', [1],
            fileExtension: 'bin'),
        manager.getFileFromCache('https://example.com/non-existent'),
        manager.getFileStream('https://example.com/mix-stream.png').toList(),
        manager.removeFile('https://example.com/also-non-existent'),
        manager.putFile('https://example.com/mix-put2.bin', [2],
            fileExtension: 'bin'),
      ];

      // All should complete without throwing
      await Future.wait(futures);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('init failure allows retry on next call', () async {
      var callCount = 0;

      // First call will fail, second will succeed
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async {
          callCount++;
          if (callCount == 1) {
            throw const io.FileSystemException('Simulated permission error');
          }
          return testTempDir;
        },
      );

      // First call should fail
      Object? error;
      try {
        await manager.putFile(
          'https://example.com/retry-test.bin',
          [1],
          fileExtension: 'bin',
        );
      } on Object catch (e) {
        error = e;
      }
      expect(error, isA<io.FileSystemException>());

      // Second call should succeed (completer was cleared on error)
      await manager.putFile(
        'https://example.com/retry-test.bin',
        [1],
        fileExtension: 'bin',
      );
      final cached = await manager.getFileFromCache(
        'https://example.com/retry-test.bin',
      );
      expect(cached, isNotNull);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('concurrent calls during init failure all receive the same error',
        () async {
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async {
          throw const io.FileSystemException('Simulated init failure');
        },
      );

      // Launch 5 calls simultaneously, all should get the same error
      final futures = List.generate(
        5,
        (i) => manager
            .putFile(
              'https://example.com/fail-$i.bin',
              [i],
              fileExtension: 'bin',
            )
            .then((_) => null as Object?)
            .catchError((Object e) => e),
      );

      final results = await Future.wait(futures);
      for (var i = 0; i < 5; i++) {
        expect(
          results[i],
          isA<io.FileSystemException>(),
          reason: 'Call $i should have received the init error',
        );
      }
    });

    test('rapid dispose-and-reuse cycle does not corrupt state', () async {
      final manager = DefaultCacheManager();

      for (var cycle = 0; cycle < 5; cycle++) {
        await manager.putFile(
          'https://example.com/cycle-$cycle.bin',
          [cycle],
          fileExtension: 'bin',
        );
        await manager.dispose();
      }

      // After the last dispose, re-initialize and check the last entry
      final cached = await manager.getFileFromCache(
        'https://example.com/cycle-4.bin',
      );
      expect(cached, isNotNull);

      await manager.emptyCache();
      await manager.dispose();
    });
  });

  // ---- Issue 3: Cache directory / Hive metadata resilience ----

  group('Regression: cache directory resilience', () {
    test('recreates cache directory if deleted during lifetime before putFile',
        () async {
      final customDir =
          io.Directory.systemTemp.createTempSync('resilience_runtime_put_');
      addTearDown(() {
        try {
          customDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );

      await manager.putFile(
        'https://example.com/runtime-put-initial.bin',
        [1],
        fileExtension: 'bin',
      );

      final cacheSubDir =
          io.Directory('${customDir.path}/cached_network_image_ce');
      if (cacheSubDir.existsSync()) {
        cacheSubDir.deleteSync(recursive: true);
      }

      await manager.putFile(
        'https://example.com/runtime-put-after-delete.bin',
        [2, 3],
        fileExtension: 'bin',
      );

      final cached = await manager.getFileFromCache(
        'https://example.com/runtime-put-after-delete.bin',
      );
      expect(cached, isNotNull);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('recreates cache directory if deleted during lifetime before download',
        () async {
      final customDir = io.Directory.systemTemp
          .createTempSync('resilience_runtime_download_');
      addTearDown(() {
        try {
          customDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('runtime-download', 200),
        ),
      );

      await manager.putFile(
        'https://example.com/runtime-download-initial.bin',
        [1],
        fileExtension: 'bin',
      );

      final cacheSubDir =
          io.Directory('${customDir.path}/cached_network_image_ce');
      if (cacheSubDir.existsSync()) {
        cacheSubDir.deleteSync(recursive: true);
      }

      final events = await manager
          .getFileStream(
              'https://example.com/runtime-download-after-delete.png')
          .toList();
      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos, isNotEmpty);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('recovers when Hive metadata dir is deleted but cache files remain',
        () async {
      final customDir =
          io.Directory.systemTemp.createTempSync('resilience_hive_');
      addTearDown(() {
        try {
          customDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );
      await manager.putFile(
        'https://example.com/resilience.bin',
        [1, 2, 3],
        fileExtension: 'bin',
      );

      // Verify the file exists on disk
      final cached = await manager.getFileFromCache(
        'https://example.com/resilience.bin',
      );
      expect(cached, isNotNull);
      expect(await (cached!.file as io.File).exists(), isTrue);
      final filePath = cached.file.path;

      await manager.dispose();

      // Simulate OS purging the Hive directory (but not the cache files)
      final hiveDir =
          io.Directory('${customDir.path}/cached_network_image_ce/hive');
      if (hiveDir.existsSync()) {
        hiveDir.deleteSync(recursive: true);
      }

      // Verify the image file still exists
      expect(io.File(filePath).existsSync(), isTrue);

      // Re-create the manager — it should re-initialize cleanly
      final manager2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );

      // The metadata is gone so the old entry won't be found
      final cached2 = await manager2.getFileFromCache(
        'https://example.com/resilience.bin',
      );
      expect(cached2, isNull);

      // But new entries should work fine
      await manager2.putFile(
        'https://example.com/resilience-new.bin',
        [4, 5, 6],
        fileExtension: 'bin',
      );
      final newCached = await manager2.getFileFromCache(
        'https://example.com/resilience-new.bin',
      );
      expect(newCached, isNotNull);

      await manager2.emptyCache();
      await manager2.dispose();
    });

    test('reconciles orphaned cache files with a grace window', () async {
      final cacheDir =
          io.Directory.systemTemp.createTempSync('orphan_file_cache_');
      final metadataDir =
          io.Directory.systemTemp.createTempSync('orphan_metadata_');
      addTearDown(() {
        try {
          cacheDir.deleteSync(recursive: true);
        } on Object catch (_) {}
        try {
          metadataDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => cacheDir,
        metadataDirectoryProvider: () async => metadataDir,
      );

      const oldUrl = 'https://example.com/orphan-old.bin';
      const recentUrl = 'https://example.com/orphan-recent.bin';
      await manager.putFile(oldUrl, [1, 2, 3], fileExtension: 'bin');
      await manager.putFile(recentUrl, [4, 5, 6], fileExtension: 'bin');

      final oldCached = await manager.getFileFromCache(oldUrl);
      final recentCached = await manager.getFileFromCache(recentUrl);
      expect(oldCached, isNotNull);
      expect(recentCached, isNotNull);

      final oldFile = oldCached!.file as io.File;
      final recentFile = recentCached!.file as io.File;
      await manager.dispose();

      await oldFile.setLastModified(
        DateTime.now().subtract(const Duration(minutes: 10)),
      );
      await recentFile.setLastModified(DateTime.now());

      final hiveDir =
          io.Directory('${metadataDir.path}/cached_network_image_ce/hive');
      if (hiveDir.existsSync()) {
        hiveDir.deleteSync(recursive: true);
      }

      final manager2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => cacheDir,
        metadataDirectoryProvider: () async => metadataDir,
      );

      expect(await manager2.getFileFromCache(oldUrl), isNull);
      expect(await manager2.getFileFromCache(recentUrl), isNull);

      for (var i = 0; i < 150; i++) {
        if (!oldFile.existsSync()) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(oldFile.existsSync(), isFalse);
      expect(recentFile.existsSync(), isTrue);

      await manager2.dispose();
    });

    test(
        'orphan sweep from one metadataDirectoryProvider does not delete '
        'cache files owned by another sharing the same cacheDirectoryProvider',
        () async {
      final sharedCacheDir =
          io.Directory.systemTemp.createTempSync('shared_cache_dir_');
      final metadataDirA =
          io.Directory.systemTemp.createTempSync('isolation_metadata_a_');
      final metadataDirB =
          io.Directory.systemTemp.createTempSync('isolation_metadata_b_');
      addTearDown(() {
        for (final dir in [sharedCacheDir, metadataDirA, metadataDirB]) {
          try {
            dir.deleteSync(recursive: true);
          } on Object catch (_) {}
        }
      });

      final managerA = DefaultCacheManager(
        cacheDirectoryProvider: () async => sharedCacheDir,
        metadataDirectoryProvider: () async => metadataDirA,
      );
      final managerB = DefaultCacheManager(
        cacheDirectoryProvider: () async => sharedCacheDir,
        metadataDirectoryProvider: () async => metadataDirB,
      );

      const bUrl = 'https://example.com/isolation-b-only.bin';
      await managerB.putFile(bUrl, [4, 5, 6], fileExtension: 'bin');
      final bCached = await managerB.getFileFromCache(bUrl);
      expect(bCached, isNotNull);
      final bFile = bCached!.file as io.File;

      // Make B's file look old enough to be eligible for orphan deletion
      // by a sweep that has no knowledge of it.
      await bFile.setLastModified(
        DateTime.now().subtract(const Duration(minutes: 10)),
      );

      await managerA.dispose();

      // A fresh manager A instance: same cacheDirectoryProvider as B, but a
      // different metadataDirectoryProvider. Its cold-start orphan sweep
      // must not see (and delete) a file it doesn't own.
      final managerA2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => sharedCacheDir,
        metadataDirectoryProvider: () async => metadataDirA,
      );
      await managerA2.getFileFromCache('trigger-init');

      // dispose() awaits the in-flight cleanup sweep, so by the time this
      // returns the sweep has run to completion; it should find nothing of
      // B's to delete.
      await managerA2.dispose();

      expect(bFile.existsSync(), isTrue);
      expect(await managerB.getFileFromCache(bUrl), isNotNull);

      await managerB.dispose();
    });

    test('recovers when cache files are deleted but Hive metadata remains',
        () async {
      final customDir =
          io.Directory.systemTemp.createTempSync('resilience_files_');
      addTearDown(() {
        try {
          customDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );
      await manager.putFile(
        'https://example.com/file-gone.bin',
        [7, 8, 9],
        fileExtension: 'bin',
      );

      final cached =
          await manager.getFileFromCache('https://example.com/file-gone.bin');
      expect(cached, isNotNull);

      // Simulate OS purging just the cached image file (not Hive data)
      final imageFile = cached!.file as io.File;
      await imageFile.delete();

      // getFileFromCache should detect the missing file and return null
      final cached2 =
          await manager.getFileFromCache('https://example.com/file-gone.bin');
      expect(cached2, isNull);

      // New files should still work
      await manager.putFile(
        'https://example.com/file-gone.bin',
        [10, 11, 12],
        fileExtension: 'bin',
      );
      final cached3 =
          await manager.getFileFromCache('https://example.com/file-gone.bin');
      expect(cached3, isNotNull);

      await manager.emptyCache();
      await manager.dispose();
    });

    test('recovers when entire cache directory is deleted', () async {
      final customDir =
          io.Directory.systemTemp.createTempSync('resilience_all_');
      addTearDown(() {
        try {
          customDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );
      await manager.putFile(
        'https://example.com/all-gone.bin',
        [1],
        fileExtension: 'bin',
      );
      await manager.dispose();

      // Nuke the entire cache directory tree
      final cacheSubDir =
          io.Directory('${customDir.path}/cached_network_image_ce');
      if (cacheSubDir.existsSync()) {
        cacheSubDir.deleteSync(recursive: true);
      }

      // Re-create and verify it rebuilds from scratch
      final manager2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );

      final cached =
          await manager2.getFileFromCache('https://example.com/all-gone.bin');
      expect(cached, isNull);

      // Should be able to store new data
      await manager2.putFile(
        'https://example.com/rebuilt.bin',
        [2],
        fileExtension: 'bin',
      );
      final newCached =
          await manager2.getFileFromCache('https://example.com/rebuilt.bin');
      expect(newCached, isNotNull);

      await manager2.emptyCache();
      await manager2.dispose();
    });

    test('cacheDirectoryProvider can specify application support directory',
        () async {
      // Verifies the constructor parameter works for non-temp directories
      final supportDir =
          io.Directory.systemTemp.createTempSync('app_support_sim_');
      addTearDown(() {
        try {
          supportDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => supportDir,
      );

      await manager.putFile(
        'https://example.com/support-dir.bin',
        [1, 2, 3, 4, 5],
        fileExtension: 'bin',
      );

      final cached = await manager.getFileFromCache(
        'https://example.com/support-dir.bin',
      );
      expect(cached, isNotNull);

      // Check that files live inside the custom directory, not temp dir
      expect(cached!.file.path, contains(supportDir.path));
      expect(cached.file.path, isNot(contains(testTempDir.path)));

      await manager.emptyCache();
      await manager.dispose();
    });
  });

  // ---- Issue 4: Hive box corruption recovery (#12) ----
  //
  // Reproduces the exact crash: "HiveError: Cannot read, unknown typeId: 121".
  // A custom TypeAdapter writes an entry with typeId 121 into the cache box.
  // When the box is re-opened without that adapter registered, openBox throws
  // HiveError. The fix should catch this and delete + recreate the box.

  group('Regression: Hive box corruption recovery', () {
    test('recovers from corrupted Hive box on init', () async {
      final customDir = io.Directory.systemTemp.createTempSync('corrupt_hive_');
      addTearDown(() {
        try {
          customDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      // First, create a valid cache entry so files exist on disk.
      final manager1 = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );
      await manager1.putFile(
        'https://example.com/corrupt-test.bin',
        [1, 2, 3],
        fileExtension: 'bin',
      );
      final cached1 = await manager1.getFileFromCache(
        'https://example.com/corrupt-test.bin',
      );
      expect(cached1, isNotNull);
      await manager1.dispose();

      // Poison the same Hive box by writing an entry with a custom
      // TypeAdapter (typeId 121). This simulates cross-isolate corruption
      // or leftover data from a removed adapter.
      final hivePath = '${customDir.path}/cached_network_image_ce/hive';
      final poisonHive = HiveImpl();
      poisonHive.registerAdapter(_CorruptPayloadAdapter());
      final poisonBox = await poisonHive.openBox(
        'cached_network_image_cache',
        path: hivePath,
      );
      await poisonBox.put('__corrupt__', _CorruptPayload('bad'));
      await poisonBox.close();
      await poisonHive.close();

      // Re-create the manager — it should recover from corruption.
      final manager2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );

      // Old entry is gone (box was wiped), but no crash.
      final cached2 = await manager2.getFileFromCache(
        'https://example.com/corrupt-test.bin',
      );
      expect(cached2, isNull);

      // New entries should work fine.
      await manager2.putFile(
        'https://example.com/after-recovery.bin',
        [4, 5, 6],
        fileExtension: 'bin',
      );
      final cached3 = await manager2.getFileFromCache(
        'https://example.com/after-recovery.bin',
      );
      expect(cached3, isNotNull);
      expect(cached3!.originalUrl, 'https://example.com/after-recovery.bin');

      await manager2.emptyCache();
      await manager2.dispose();
    });

    test('concurrent callers all succeed after corruption recovery', () async {
      final customDir =
          io.Directory.systemTemp.createTempSync('corrupt_concurrent_');
      addTearDown(() {
        try {
          customDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      // Create a valid cache first, then poison the box.
      final manager1 = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );
      await manager1.putFile(
        'https://example.com/pre-corruption.bin',
        [1],
        fileExtension: 'bin',
      );
      await manager1.dispose();

      // Poison the box with an unregistered typeId entry.
      final hivePath = '${customDir.path}/cached_network_image_ce/hive';
      final poisonHive = HiveImpl();
      poisonHive.registerAdapter(_CorruptPayloadAdapter());
      final poisonBox = await poisonHive.openBox(
        'cached_network_image_cache',
        path: hivePath,
      );
      await poisonBox.put('__corrupt__', _CorruptPayload('bad'));
      await poisonBox.close();
      await poisonHive.close();

      // Create a new manager and fire concurrent operations.
      final manager2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );

      final futures = List.generate(
        10,
        (i) => manager2.putFile(
          'https://example.com/concurrent-$i.bin',
          List.filled(i + 1, i),
          fileExtension: 'bin',
        ),
      );

      // All should complete without throwing.
      await Future.wait(futures);

      for (var i = 0; i < 10; i++) {
        final cached = await manager2.getFileFromCache(
          'https://example.com/concurrent-$i.bin',
        );
        expect(cached, isNotNull, reason: 'Entry $i should exist');
      }

      await manager2.emptyCache();
      await manager2.dispose();
    });
  });

  // ---- Issue #77: cache directory evicted during init ----
  //
  // Android can clear the app cache directory while Hive opens the box, so
  // opening the .lock file throws PathNotFoundException. The override below
  // deletes the directory at that exact moment: right before Hive opens the
  // lock file, after the .hive file is already open.

  group('Regression: cache directory evicted during init (#77)', () {
    io.File Function(String) evictOnFirstLockFile(io.Directory baseDir) {
      var evicted = false;
      return (String p) {
        // Build the real File outside the override zone to avoid recursion.
        final file = Zone.root.run(() => io.File(p));
        if (evicted || !p.endsWith('cached_network_image_cache.lock')) {
          return file;
        }
        return _BeforeOpenFile(file, () {
          if (evicted) return;
          evicted = true;
          io.Directory('${baseDir.path}/cached_network_image_ce')
              .deleteSync(recursive: true);
        });
      };
    }

    test('recreates the hive directory and opens the box', () async {
      final customDir = io.Directory.systemTemp.createTempSync('evicted_');
      addTearDown(() {
        try {
          customDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );

      await io.IOOverrides.runZoned(
        () => manager.putFile(
          'https://example.com/evicted.bin',
          [1, 2, 3],
          fileExtension: 'bin',
        ),
        createFile: evictOnFirstLockFile(customDir),
      );

      final cached = await manager.getFileFromCache(
        'https://example.com/evicted.bin',
      );
      expect(cached, isNotNull);
      expect(
        io.File(
          '${customDir.path}/cached_network_image_ce/hive/'
          'cached_network_image_cache.hive',
        ).existsSync(),
        isTrue,
      );

      await manager.emptyCache();
      await manager.dispose();
    });

    test('concurrent callers all succeed after recovery', () async {
      final customDir =
          io.Directory.systemTemp.createTempSync('evicted_concurrent_');
      addTearDown(() {
        try {
          customDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );

      await io.IOOverrides.runZoned(
        () => Future.wait(
          List.generate(
            10,
            (i) => manager.putFile(
              'https://example.com/evicted-$i.bin',
              [i],
              fileExtension: 'bin',
            ),
          ),
        ),
        createFile: evictOnFirstLockFile(customDir),
      );

      for (var i = 0; i < 10; i++) {
        final cached = await manager.getFileFromCache(
          'https://example.com/evicted-$i.bin',
        );
        expect(cached, isNotNull, reason: 'Entry $i should exist');
      }

      await manager.emptyCache();
      await manager.dispose();
    });
  });

  // ---- putFile / getFileFromCache / removeFile / emptyCache ----

  group('DefaultCacheManager cache operations', () {
    late DefaultCacheManager manager;

    setUp(() {
      manager = DefaultCacheManager();
    });

    tearDown(() async {
      try {
        await manager.emptyCache();
        await manager.dispose();
      } on Object catch (_) {}
    });

    test('putFile stores file and getFileFromCache retrieves it', () async {
      final bytes = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10];
      final url =
          'https://example.com/put-test-${DateTime.now().millisecondsSinceEpoch}.bin';

      final file = await manager.putFile(url, bytes, fileExtension: 'bin');
      expect(await (file as io.File).exists(), isTrue);
      final readBytes = await file.readAsBytes();
      expect(readBytes, bytes);

      final cached = await manager.getFileFromCache(url);
      expect(cached, isNotNull);
      expect(cached!.originalUrl, url);
      expect(cached.source.name, 'Cache');
    });

    test('putFile with custom key', () async {
      const url = 'https://example.com/custom-key-test.bin';
      final key = 'custom-key-${DateTime.now().millisecondsSinceEpoch}';

      await manager.putFile(url, [1, 2, 3], key: key, fileExtension: 'bin');

      final cached = await manager.getFileFromCache(key);
      expect(cached, isNotNull);
      expect(cached!.originalUrl, url);
    });

    test('putFile with eTag', () async {
      final url =
          'https://example.com/etag-test-${DateTime.now().millisecondsSinceEpoch}.bin';
      await manager.putFile(url, [1, 2, 3],
          eTag: '"test-etag"', fileExtension: 'bin');
      final cached = await manager.getFileFromCache(url);
      expect(cached, isNotNull);
    });

    test('putFile with custom maxAge', () async {
      final url =
          'https://example.com/maxage-test-${DateTime.now().millisecondsSinceEpoch}.bin';
      await manager.putFile(url, [1, 2, 3],
          maxAge: const Duration(hours: 1), fileExtension: 'bin');
      final cached = await manager.getFileFromCache(url);
      expect(cached, isNotNull);
      expect(cached!.validTill.isAfter(DateTime.now()), isTrue);
    });

    test('getFileFromCache returns null for non-existent key', () async {
      final cached = await manager.getFileFromCache(
          'non-existent-${DateTime.now().millisecondsSinceEpoch}');
      expect(cached, isNull);
    });

    test('getFileFromCache returns null when file is missing on disk',
        () async {
      final url =
          'https://example.com/missing-file-${DateTime.now().millisecondsSinceEpoch}.bin';
      final file = await manager.putFile(url, [1, 2], fileExtension: 'bin');
      // Delete the actual file on disk (simulate corruption)
      await (file as io.File).delete();
      final cached = await manager.getFileFromCache(url);
      // Should return null and clean up metadata
      expect(cached, isNull);
    });

    test('removeFile deletes cached file', () async {
      final url =
          'https://example.com/remove-test-${DateTime.now().millisecondsSinceEpoch}.bin';
      await manager.putFile(url, [1, 2, 3], fileExtension: 'bin');
      expect(await manager.getFileFromCache(url), isNotNull);

      await manager.removeFile(url);
      expect(await manager.getFileFromCache(url), isNull);
    });

    test('removeFile is no-op for non-existent key', () async {
      await manager
          .removeFile('non-existent-${DateTime.now().millisecondsSinceEpoch}');
      // Should complete without error
    });

    test('emptyCache clears all files', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final url1 = 'https://example.com/empty1-$now.bin';
      final url2 = 'https://example.com/empty2-${now + 1}.bin';

      await manager.putFile(url1, [1, 2, 3], fileExtension: 'bin');
      await manager.putFile(url2, [4, 5, 6], fileExtension: 'bin');

      expect(await manager.getFileFromCache(url1), isNotNull);
      expect(await manager.getFileFromCache(url2), isNotNull);

      await manager.emptyCache();

      expect(await manager.getFileFromCache(url1), isNull);
      expect(await manager.getFileFromCache(url2), isNull);
    });

    test('getCacheSize sums cached bytes and drops on remove/empty', () async {
      await manager.emptyCache();
      expect(await manager.getCacheSize(), 0);

      final now = DateTime.now().millisecondsSinceEpoch;
      final url1 = 'https://example.com/size1-$now.bin';
      final url2 = 'https://example.com/size2-${now + 1}.bin';
      await manager.putFile(url1, List.filled(10, 1), fileExtension: 'bin');
      await manager.putFile(url2, List.filled(32, 2), fileExtension: 'bin');
      expect(await manager.getCacheSize(), 42);

      await manager.removeFile(url1);
      expect(await manager.getCacheSize(), 32);

      await manager.emptyCache();
      expect(await manager.getCacheSize(), 0);
    });

    test('getCacheSize skips entries whose file is gone from disk', () async {
      await manager.emptyCache();
      final now = DateTime.now().millisecondsSinceEpoch;
      final gone = await manager.putFile(
          'https://example.com/size-gone-$now.bin', List.filled(10, 1),
          fileExtension: 'bin');
      await manager.putFile(
          'https://example.com/size-kept-${now + 1}.bin', List.filled(32, 2),
          fileExtension: 'bin');

      await (gone as io.File).delete();

      expect(await manager.getCacheSize(), 32);
    });

    test('getCacheSize ignores malformed metadata entries', () async {
      final customDir = testTempDir.createTempSync('size_malformed_');
      final first = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );
      await first.putFile('https://example.com/size-ok.bin', List.filled(32, 1),
          fileExtension: 'bin');
      await first.dispose();

      final rawHive = HiveImpl();
      final rawBox = await rawHive.openBox<Map>(
        'cached_network_image_cache',
        path: '${customDir.path}/cached_network_image_ce/hive',
      );
      // Points at a real file but lacks the url/validTill that
      // CacheEntryMetadata.fromMap requires.
      io.File('${customDir.path}/cached_network_image_ce/malformed.bin')
          .writeAsBytesSync(List.filled(7, 0));
      await rawBox
          .put('__malformed__', {'relativePath': 'malformed.bin', 'length': 7});
      await rawBox.close();
      await rawHive.close();

      final second = DefaultCacheManager(
        cacheDirectoryProvider: () async => customDir,
      );
      addTearDown(second.dispose);

      expect(await second.getCacheSize(), 32);
    });

    test('dispose and re-initialize', () async {
      final url =
          'https://example.com/dispose-test-${DateTime.now().millisecondsSinceEpoch}.bin';
      await manager.putFile(url, [1, 2], fileExtension: 'bin');
      await manager.dispose();

      manager = DefaultCacheManager();
      final cached = await manager.getFileFromCache(url);
      expect(cached, isNotNull);
    });
  });

  // ---- Download file tests (with mock HTTP) ----

  group('DefaultCacheManager._downloadFile via getFileStream', () {
    late DefaultCacheManager manager;

    tearDown(() async {
      try {
        await manager.emptyCache();
        await manager.dispose();
      } on Object catch (_) {}
    });

    test('downloads file on cache miss', () async {
      final imageBytes = [
        0x89, 0x50, 0x4E, 0x47, // PNG header
        0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x01,
      ];

      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async {
            expect(request.url.toString(), 'https://example.com/download.png');
            return http.Response(
              String.fromCharCodes(imageBytes),
              200,
              headers: {
                'etag': '"abc123"',
                'content-length': '${imageBytes.length}',
              },
            );
          },
        ),
      );

      const url = 'https://example.com/download.png';
      final events = await manager.getFileStream(url).toList();

      // Should have at least one FileInfo
      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos, isNotEmpty);
      expect(fileInfos.first.originalUrl, url);
      expect(fileInfos.first.source.name, 'Online');
    });

    test('downloads with progress reporting', () async {
      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient.streaming(
          (request, bodyStream) async {
            final controller = StreamController<List<int>>();
            // Emit chunks
            controller.add([1, 2, 3, 4]);
            controller.add([5, 6, 7, 8]);
            controller.close();
            return http.StreamedResponse(
              controller.stream,
              200,
              contentLength: 8,
              headers: {'content-length': '8'},
            );
          },
        ),
      );

      const url = 'https://example.com/progress-test.dat';
      final events =
          await manager.getFileStream(url, withProgress: true).toList();

      final progressEvents = events.whereType<DownloadProgress>().toList();
      final fileInfos = events.whereType<FileInfo>().toList();

      expect(progressEvents, isNotEmpty);
      expect(progressEvents.last.downloaded, 8);
      expect(fileInfos, isNotEmpty);
    });

    test('passes custom headers to HTTP request', () async {
      String? receivedAuth;

      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async {
            receivedAuth = request.headers['Authorization'];
            return http.Response('data', 200);
          },
        ),
      );

      await manager.getFileStream(
        'https://example.com/auth-test.dat',
        headers: {'Authorization': 'Bearer token123'},
      ).toList();

      expect(receivedAuth, 'Bearer token123');
    });

    test('error on HTTP 404 is propagated to stream (no cached file)',
        () async {
      var responseBodyCanceled = false;
      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient.streaming(
          (request, bodyStream) async {
            late final StreamController<List<int>> controller;
            controller = StreamController<List<int>>(
              onCancel: () async {
                responseBodyCanceled = true;
                await controller.close();
              },
            );
            controller.add([1, 2, 3]);
            return http.StreamedResponse(controller.stream, 404);
          },
        ),
      );

      Object? caughtError;
      try {
        await manager
            .getFileStream('https://example.com/not-found-err.png')
            .toList();
      } on Object catch (e) {
        caughtError = e;
      }

      expect(caughtError, isA<HttpExceptionWithStatus>());
      expect((caughtError! as HttpExceptionWithStatus).statusCode, 404);
      expect(responseBodyCanceled, isTrue);
    });

    test('error on HTTP 500 is propagated to stream', () async {
      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('Server Error', 500),
        ),
      );

      Object? caughtError;
      try {
        await manager
            .getFileStream('https://example.com/server-error.png')
            .toList();
      } on Object catch (e) {
        caughtError = e;
      }

      expect(caughtError, isA<HttpExceptionWithStatus>());
      expect((caughtError! as HttpExceptionWithStatus).statusCode, 500);
    });

    test('serves from cache and skips download when file is still valid',
        () async {
      var downloadCount = 0;

      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async {
            downloadCount++;
            return http.Response('image-data', 200);
          },
        ),
      );

      const url = 'https://example.com/cache-hit-test.png';

      // First request: will download
      await manager.getFileStream(url).toList();
      expect(downloadCount, 1);

      // Second request: should serve from cache, but still "checks" for
      // freshness — the download may still happen because validTill > now
      // What we really test is that the cached FileInfo comes first
      final events = await manager.getFileStream(url).toList();
      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos, isNotEmpty);
      // First FileInfo should be from Cache
      expect(fileInfos.first.source.name, 'Cache');
    });

    test('re-downloads when cached file is expired', () async {
      var downloadCount = 0;

      manager = DefaultCacheManager(
        stalePeriod: Duration.zero, // Expire immediately
        httpClientFactory: () => http_testing.MockClient(
          (request) async {
            downloadCount++;
            return http.Response('image-data-$downloadCount', 200);
          },
        ),
      );

      const url = 'https://example.com/expire-test.png';

      // First download
      await manager.getFileStream(url).toList();
      expect(downloadCount, 1);

      // Wait a tiny bit to ensure stalePeriod (0) has passed
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Second request should re-download because file is expired
      await manager.getFileStream(url).toList();
      expect(downloadCount, 2);
    });

    test('handles 404 on re-download of existing cached entry', () async {
      var callCount = 0;
      manager = DefaultCacheManager(
        stalePeriod: Duration.zero,
        httpClientFactory: () => http_testing.MockClient(
          (request) async {
            callCount++;
            if (callCount == 1) {
              return http.Response('ok', 200);
            }
            return http.Response('Not Found', 404);
          },
        ),
      );

      const url = 'https://example.com/stale-404-test.png';

      // First download succeeds
      await manager.getFileStream(url).toList();

      // Wait for expiry
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Second download returns 404 — should remove from cache
      try {
        await manager.getFileStream(url).toList();
      } on Object catch (_) {
        // Expected: 404 error
      }

      // Wait for async removeFile to complete with retry
      FileInfo? cached;
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        cached = await manager.getFileFromCache(url);
        if (cached == null) break;
      }
      expect(cached, isNull);
    });
  });

  // ---- getFileStream with key parameter ----

  group('DefaultCacheManager.getFileStream with key', () {
    late DefaultCacheManager manager;

    setUp(() {
      manager = DefaultCacheManager();
    });

    tearDown(() async {
      try {
        await manager.emptyCache();
        await manager.dispose();
      } on Object catch (_) {}
    });

    test('uses key parameter for cache lookup', () async {
      const url = 'https://example.com/key-lookup.bin';
      final key = 'key-${DateTime.now().millisecondsSinceEpoch}';

      await manager.putFile(url, [1, 2, 3], key: key, fileExtension: 'bin');

      final events = await manager.getFileStream(url, key: key).toList();
      expect(events.whereType<FileInfo>().isNotEmpty, isTrue);
    });
  });

  // ---- getImageFile tests ----

  group('DefaultCacheManager.getImageFile', () {
    late DefaultCacheManager manager;

    tearDown(() async {
      try {
        await manager.emptyCache();
        await manager.dispose();
      } on Object catch (_) {}
    });

    test('delegates to getFileStream when no resize needed', () async {
      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('img-data', 200),
        ),
      );

      const url = 'https://example.com/no-resize.png';
      final events = await manager.getImageFile(url).toList();

      final fileInfos = events.whereType<FileInfo>().toList();
      expect(fileInfos, isNotEmpty);
    });

    test('delegates to getFileStream with headers and progress', () async {
      String? receivedAuth;

      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async {
            receivedAuth = request.headers['Authorization'];
            return http.Response('img-data', 200);
          },
        ),
      );

      const url = 'https://example.com/no-resize-headers.png';
      await manager
          .getImageFile(
            url,
            headers: {'Authorization': 'Bearer xyz'},
            withProgress: true,
          )
          .toList();

      expect(receivedAuth, 'Bearer xyz');
    });

    test('recovers when a cached file is evicted before the image is read',
        () async {
      var requests = 0;
      final inner = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient((request) async {
          requests++;
          return http.Response.bytes(kTransparentImage, 200);
        }),
      );
      manager = inner;

      const url = 'https://example.com/evicted-before-read.png';

      // Prime the cache so the next load takes the cache-hit path.
      await inner.getFileStream(url).toList();
      expect(requests, 1);

      // Reproduce the production interleaving: the eviction sweep deletes the
      // file after getFileFromCache has handed out the FileInfo but before the
      // image loader reads it.
      final evicting = EvictBeforeReadManager(inner);

      final chunkEvents = StreamController<ImageChunkEvent>()
        ..stream.listen((_) {});
      final codecs = await io_loader.ImageLoader()
          .loadImageAsync(
            url,
            null,
            chunkEvents,
            (ui.ImmutableBuffer buffer,
                    {ui.TargetImageSizeCallback? getTargetSize}) async =>
                ui.instantiateImageCodecFromBuffer(buffer),
            evicting,
            null,
            null,
            null,
            ImageRenderMethodForWeb.HttpGet,
            () {},
          )
          .toList()
          .timeout(const Duration(seconds: 10));

      expect(evicting.evictions, 1, reason: 'the race must have been staged');
      expect(codecs, hasLength(1), reason: 'the image must still decode');
      expect(requests, 2, reason: 'the refetch must have gone to the network');
    });

    test('recovers from eviction on the resize path too', () async {
      var requests = 0;
      final inner = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient((request) async {
          requests++;
          return http.Response.bytes(kTransparentImage, 200);
        }),
      );
      manager = inner;

      const url = 'https://example.com/evicted-resize-path.png';

      await inner.getFileStream(url).toList();
      expect(requests, 1);

      final evicting = EvictBeforeReadManager(inner);

      final chunkEvents = StreamController<ImageChunkEvent>()
        ..stream.listen((_) {});
      final codecs = await io_loader.ImageLoader()
          .loadImageAsync(
            url,
            null,
            chunkEvents,
            (ui.ImmutableBuffer buffer,
                    {ui.TargetImageSizeCallback? getTargetSize}) async =>
                ui.instantiateImageCodecFromBuffer(buffer),
            evicting,
            null,
            1,
            null,
            ImageRenderMethodForWeb.HttpGet,
            () {},
          )
          .toList()
          .timeout(const Duration(seconds: 10));

      expect(evicting.evictions, 1, reason: 'the race must have been staged');
      expect(codecs, hasLength(1), reason: 'the image must still decode');
    });

    test('recovers when an expired cached file is evicted before the read',
        () async {
      var requests = 0;
      final inner = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient((request) async {
          requests++;
          return http.Response.bytes(kTransparentImage, 200);
        }),
      );
      manager = inner;

      const url = 'https://example.com/evicted-expired.png';

      // An already-expired entry makes _pushFileToStream emit the stale
      // FileInfo and then carry on downloading, so the refetch happens while
      // the first request is still in flight.
      await inner.putFile(url, kTransparentImage,
          maxAge: Duration.zero, fileExtension: 'png');

      final evicting = EvictBeforeReadManager(inner);

      final chunkEvents = StreamController<ImageChunkEvent>()
        ..stream.listen((_) {});
      final codecs = await io_loader.ImageLoader()
          .loadImageAsync(
            url,
            null,
            chunkEvents,
            (ui.ImmutableBuffer buffer,
                    {ui.TargetImageSizeCallback? getTargetSize}) async =>
                ui.instantiateImageCodecFromBuffer(buffer),
            evicting,
            null,
            null,
            null,
            ImageRenderMethodForWeb.HttpGet,
            () {},
          )
          .toList()
          .timeout(const Duration(seconds: 10));

      expect(evicting.evictions, 1, reason: 'the race must have been staged');
      expect(codecs, isNotEmpty, reason: 'the image must still decode');
      expect(requests, greaterThanOrEqualTo(1));

      // Let any download abandoned by the refetch finish writing.
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });

    test('uses key parameter', () async {
      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('img-data', 200),
        ),
      );

      const url = 'https://example.com/key-image.png';
      final events = await manager.getImageFile(url, key: 'my-key').toList();
      expect(events.whereType<FileInfo>().isNotEmpty, isTrue);
    });

    test('resizes a static webp on disk', () async {
      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response.bytes(kStaticWebpImage, 200),
        ),
      );

      const url = 'https://example.com/static.webp';
      final events = await manager.getImageFile(url, maxWidth: 4).toList();
      final bytes = await events.whereType<FileInfo>().last.file.readAsBytes();

      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, 4);
      frame.image.dispose();
      codec.dispose();
    });

    test('keeps an animated webp untouched instead of flattening it', () async {
      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response.bytes(kAnimatedWebpImage, 200),
        ),
      );

      const url = 'https://example.com/animated.webp';
      final events = await manager
          .getImageFile(url, maxWidth: 4)
          .toList()
          .timeout(const Duration(seconds: 10));
      final bytes = await events.whereType<FileInfo>().last.file.readAsBytes();

      expect(bytes, kAnimatedWebpImage);
    });

    test('keeps an animated png untouched instead of flattening it', () async {
      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response.bytes(kAnimatedPngImage, 200),
        ),
      );

      const url = 'https://example.com/animated.png';
      final events = await manager
          .getImageFile(url, maxWidth: 4)
          .toList()
          .timeout(const Duration(seconds: 10));
      final bytes = await events.whereType<FileInfo>().last.file.readAsBytes();

      expect(bytes, kAnimatedPngImage);
    });

    test('keeps a file the codec cannot decode untouched', () async {
      final svg = '<svg xmlns="http://www.w3.org/2000/svg" width="8" '
              'height="8"><rect width="8" height="8"/></svg>'
          .codeUnits;
      manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response.bytes(svg, 200),
        ),
      );

      const url = 'https://example.com/vector.png';
      final events = await manager
          .getImageFile(url, maxWidth: 4)
          .toList()
          .timeout(const Duration(seconds: 10));
      final bytes = await events.whereType<FileInfo>().last.file.readAsBytes();

      expect(bytes, svg);
    });
  });

  // ---- Helper method tests ----

  group('DefaultCacheManager helper methods', () {
    test('_getFileExtensionFromUrl extracts extension', () async {
      // We test this indirectly through putFile / getFileStream
      final manager = DefaultCacheManager(
        httpClientFactory: () => http_testing.MockClient(
          (request) async => http.Response('data', 200),
        ),
      );

      // URL with extension
      await manager
          .getFileStream('https://example.com/images/photo.jpeg')
          .toList();

      // URL without extension
      await manager.getFileStream('https://example.com/images/noext').toList();

      await manager.emptyCache();
      await manager.dispose();
    });

    test('_generateRelativePath produces consistent paths', () async {
      final manager = DefaultCacheManager();
      // Same URL should produce same cache file
      const url = 'https://example.com/consistent.png';

      await manager.putFile(url, [1, 2], fileExtension: 'png');
      final cached1 = await manager.getFileFromCache(url);
      expect(cached1, isNotNull);

      await manager.emptyCache();
      await manager.dispose();
    });
  });

  // ---- _cleanupOldFiles tests ----

  group('DefaultCacheManager._cleanupOldFiles', () {
    test('does not evict an entry that was just served to a caller', () async {
      final dir = io.Directory.systemTemp.createTempSync('evict_guard_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        maxNrOfCacheObjects: 2,
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
      );
      addTearDown(() async {
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });

      final createdAt = DateTime.utc(2026, 1, 1);
      await withClock(Clock.fixed(createdAt), () async {
        // TtlCleanupStrategy evicts the earliest validTill first, so 'soonest'
        // is the natural victim.
        await manager.putFile('https://example.com/a.png', [1],
            key: 'soonest', maxAge: const Duration(hours: 1));
        await manager.putFile('https://example.com/b.png', [2],
            key: 'middle', maxAge: const Duration(hours: 2));
        await manager.putFile('https://example.com/c.png', [3],
            key: 'latest', maxAge: const Duration(hours: 3));
      });

      await withClock(
        Clock.fixed(createdAt.add(const Duration(seconds: 31))),
        () async {
          // Serving it hands a file path to a caller that has not read it yet.
          expect(await manager.getFileFromCache('soonest'), isNotNull);
          await manager.debugRunCleanup();
        },
      );

      expect(await manager.getFileFromCache('soonest'), isNotNull,
          reason: 'an entry just handed out must not be evicted');
      expect(await manager.getFileFromCache('middle'), isNull,
          reason: 'the next eligible entry is evicted instead');
      expect(await manager.getFileFromCache('latest'), isNotNull);
    });

    test('served-entry bookkeeping keeps live entries and clears on dispose',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('served_bound_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        maxNrOfCacheObjects: 1000,
        cacheDirectoryProvider: () async => dir,
      );
      addTearDown(() async {
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });

      for (var i = 0; i < 200; i++) {
        await manager.putFile('https://example.com/$i.png', [i], key: 'k$i');
        expect(await manager.getFileFromCache('k$i'), isNotNull);
      }

      // Everything here was served inside the grace period, so nothing can be
      // dropped yet; the point is that the sweep runs and the map cannot grow
      // without ever being revisited.
      expect(manager.debugRecentlyServedCount, 200);

      await manager.dispose();
      expect(manager.debugRecentlyServedCount, 0);
    });

    test('allows temporary overflow until putFile handoff protection expires',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('evict_plain_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        maxNrOfCacheObjects: 2,
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
      );
      addTearDown(() async {
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });

      final createdAt = DateTime.utc(2026, 1, 1);
      await withClock(Clock.fixed(createdAt), () async {
        await manager.putFile('https://example.com/a.png', [1],
            key: 'soonest', maxAge: const Duration(hours: 1));
        await manager.putFile('https://example.com/b.png', [2],
            key: 'middle', maxAge: const Duration(hours: 2));
        await manager.putFile('https://example.com/c.png', [3],
            key: 'latest', maxAge: const Duration(hours: 3));
        await manager.debugRunCleanup();
        expect(await manager.getFileFromCache('soonest'), isNotNull);
        expect(await manager.getFileFromCache('middle'), isNotNull);
        expect(await manager.getFileFromCache('latest'), isNotNull);
      });

      await withClock(
        Clock.fixed(createdAt.add(const Duration(seconds: 31))),
        manager.debugRunCleanup,
      );

      expect(await manager.getFileFromCache('soonest'), isNull);
      expect(await manager.getFileFromCache('middle'), isNotNull);
      expect(await manager.getFileFromCache('latest'), isNotNull);
    });

    test('re-download protects the replacement file before metadata is stored',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('redownload_guard_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });
      final storeGate = _BlockingStoreInterceptor();
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 0,
        cacheInterceptors: [storeGate],
        httpClientFactory: () => http_testing.MockClient(
          (_) async => http.Response.bytes([2], 200),
        ),
      );
      addTearDown(() async {
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      const url = 'https://example.com/replacement.bin';
      final createdAt = DateTime.utc(2026, 1, 1);
      await withClock(
        Clock.fixed(createdAt),
        () => manager.putFile(
          url,
          [1],
          key: 'replacement',
          fileExtension: 'bin',
          maxAge: Duration.zero,
        ),
      );

      var now = createdAt.add(const Duration(seconds: 31));
      await withClock(
        Clock(() => now),
        () async {
          final responses =
              manager.getFileStream(url, key: 'replacement').toList();
          await storeGate.entered.future;
          now = now.add(const Duration(seconds: 31));
          await manager.debugRunCleanup();
          storeGate.release();

          final online = (await responses)
              .whereType<FileInfo>()
              .lastWhere((info) => info.source == FileSource.Online);
          expect(await online.file.readAsBytes(), [2]);
        },
      );

      final cached = await manager.getFileFromCache('replacement');
      expect(await cached!.file.readAsBytes(), [2]);
    });

    test('pending refresh keeps a committed file at a different path readable',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('refresh_old_path_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });
      final storeGate = _BlockingStoreInterceptor();
      addTearDown(storeGate.release);
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        cacheInterceptors: [storeGate],
        httpClientFactory: () => http_testing.MockClient(
          (_) async => http.Response.bytes([2], 200),
        ),
      );
      addTearDown(() async {
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      const url = 'https://example.com/refresh.bin';
      await manager.putFile(
        url,
        [1],
        key: 'refresh',
        fileExtension: 'file',
        maxAge: Duration.zero,
      );

      final responses = manager.getFileStream(url, key: 'refresh').toList();
      await storeGate.entered.future;
      final committed = await manager.getFileFromCache('refresh');
      expect(await committed!.file.readAsBytes(), [1]);

      storeGate.release();
      final online = (await responses)
          .whereType<FileInfo>()
          .lastWhere((info) => info.source == FileSource.Online);
      expect(await online.file.readAsBytes(), [2]);
    });

    test('orphan cleanup preserves a cache-miss file while store is pending',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('pending_orphan_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });
      final storeGate = _BlockingStoreInterceptor();
      addTearDown(storeGate.release);
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        cacheInterceptors: [storeGate],
        httpClientFactory: () => http_testing.MockClient(
          (_) async => http.Response.bytes([2], 200),
        ),
      );
      addTearDown(() async {
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });

      final now = DateTime.utc(2026, 1, 1);
      await withClock(Clock.fixed(now), () async {
        final responses = manager
            .getFileStream('https://example.com/cache-miss.bin', key: 'miss')
            .toList();
        await storeGate.entered.future;

        final cacheDirectory =
            io.Directory('${dir.path}/cached_network_image_ce');
        final pendingFile = cacheDirectory
            .listSync()
            .whereType<io.File>()
            .singleWhere((file) => file.path.endsWith('.bin'));
        pendingFile.setLastModifiedSync(
          now.subtract(const Duration(minutes: 10)),
        );

        await manager.debugRunCleanup();
        expect(pendingFile.existsSync(), isTrue);

        storeGate.release();
        final online = (await responses).whereType<FileInfo>().last;
        expect(await online.file.readAsBytes(), [2]);
      });
    });

    test('capacity cleanup includes entries stored during the orphan scan',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('capacity_refresh_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 2,
      );
      addTearDown(() async {
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      final scanStarted = Completer<void>();
      final releaseScan = Completer<void>();
      addTearDown(() {
        if (!releaseScan.isCompleted) releaseScan.complete();
      });
      final cachePath = path.join(dir.path, 'cached_network_image_ce');
      final createdAt = DateTime.utc(2026, 1, 1);

      await withClock(Clock.fixed(createdAt), () async {
        await manager.putFile('https://example.com/old-1.bin', [1],
            key: 'old-1', fileExtension: 'bin');
        await manager.putFile('https://example.com/old-2.bin', [2],
            key: 'old-2', fileExtension: 'bin');
      });

      await io.IOOverrides.runZoned(
        () => withClock(
          Clock.fixed(createdAt.add(const Duration(seconds: 31))),
          () async {
            final cleanup = manager.debugRunCleanup();
            await scanStarted.future;
            final newFile = await manager.putFile(
              'https://example.com/new.bin',
              [3],
              key: 'new',
              fileExtension: 'bin',
            );
            newFile.setLastModifiedSync(
              createdAt.subtract(const Duration(minutes: 10)),
            );
            releaseScan.complete();
            await cleanup;
          },
        ),
        createDirectory: (directoryPath) {
          final directory = Zone.root.run(() => io.Directory(directoryPath));
          if (directoryPath != cachePath) return directory;
          return _BlockingListDirectory(
            directory,
            scanStarted,
            releaseScan,
          );
        },
      );

      expect(await manager.getFileFromCache('new'), isNotNull);
      final oldEntries = [
        await manager.getFileFromCache('old-1'),
        await manager.getFileFromCache('old-2'),
      ];
      expect(oldEntries.whereType<FileInfo>(), hasLength(1));
    });

    test(
        'orphan cleanup keeps a previous file when a metadata write rolls back',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('orphan_rollback_');
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
      );
      addTearDown(() async {
        await manager.dispose();
        dir.deleteSync(recursive: true);
      });
      final cachePath = path.join(dir.path, 'cached_network_image_ce');
      final writeStarted = Completer<void>();
      final rejectWrite = Completer<void>();
      final scanStarted = Completer<void>();
      final releaseScan = Completer<void>();
      var failNextWrite = false;
      var pauseScan = false;

      await io.IOOverrides.runZoned(
        () async {
          const url = 'https://example.com/rollback';
          final old = await manager.putFile(url, [1], fileExtension: 'png');
          old.setLastModifiedSync(
            DateTime.now().subtract(const Duration(hours: 1)),
          );
          failNextWrite = true;
          final failedWrite = expectLater(
            manager.putFile(url, [2], fileExtension: 'bin'),
            throwsStateError,
          );
          await writeStarted.future;
          try {
            await manager.debugRunCleanup();
            expect(await old.exists(), isTrue);

            pauseScan = true;
            final cleanup = manager.debugRunCleanup();
            await scanStarted.future;
            rejectWrite.complete();
            await failedWrite;
            releaseScan.complete();
            await cleanup;
          } finally {
            if (!rejectWrite.isCompleted) rejectWrite.complete();
            if (!releaseScan.isCompleted) releaseScan.complete();
            await failedWrite;
          }
          final cached = await manager.getFileFromCache(url);
          expect(await cached!.file.readAsBytes(), [1]);
        },
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (path.extension(filePath) != '.hive') return file;
          return _BeforeOpenFile(file, () {}, beforeAppend: () async {
            if (!failNextWrite) return;
            failNextWrite = false;
            writeStarted.complete();
            await rejectWrite.future;
            throw StateError('metadata write failed');
          });
        },
        createDirectory: (directoryPath) {
          final directory = Zone.root.run(() => io.Directory(directoryPath));
          if (!pauseScan || directoryPath != cachePath) return directory;
          return _BlockingListDirectory(directory, scanStarted, releaseScan);
        },
      );
    });

    test('capacity cleanup reorders candidates changed during eviction',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('capacity_reorder_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 66,
      );
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      final createdAt = DateTime.utc(2026, 1, 1);
      String? blockedPath;

      await withClock(Clock.fixed(createdAt), () async {
        blockedPath = (await manager.putFile(
          'https://example.com/a.bin',
          [1],
          key: 'a',
          fileExtension: 'bin',
          maxAge: const Duration(hours: 1),
        ))
            .path;
        await manager.putFile('https://example.com/b.bin', [2],
            key: 'b', fileExtension: 'bin', maxAge: const Duration(hours: 2));
        await manager.putFile('https://example.com/c.bin', [3],
            key: 'c', fileExtension: 'bin', maxAge: const Duration(hours: 3));
        for (var i = 0; i < 65; i++) {
          await manager.putFile(
            'https://example.com/extra-$i.bin',
            [i],
            key: 'extra-$i',
            fileExtension: 'bin',
            maxAge: const Duration(hours: 10),
          );
        }
      });

      var now = createdAt.add(const Duration(seconds: 31));
      await io.IOOverrides.runZoned(
        () => withClock(Clock(() => now), () async {
          final cleanup = manager.startCleanup();
          await deleteStarted.future;

          expect(await manager.getFileFromCache('b'), isNotNull);
          now = now.add(const Duration(seconds: 31));
          for (var i = 0; i < 65; i++) {
            expect(await manager.getFileFromCache('extra-$i'), isNotNull);
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));

          releaseDelete.complete();
          await cleanup;
        }),
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (filePath != blockedPath) return file;
          return _BlockingDeleteFile(file, deleteStarted, releaseDelete);
        },
      );

      expect(await manager.getFileFromCache('a'), isNull);
      expect(await manager.getFileFromCache('b'), isNull);
      expect(await manager.getFileFromCache('c'), isNotNull);
    });

    test('capacity cleanup stops when a concurrent removal reaches the limit',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('capacity_live_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 2,
      );
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      String? blockedPath;
      final createdAt = DateTime.utc(2026, 1, 1);
      await withClock(Clock.fixed(createdAt), () async {
        for (final (index, key) in ['a', 'b', 'c', 'd'].indexed) {
          final file = await manager.putFile(
            'https://example.com/$key.bin',
            [key.codeUnitAt(0)],
            key: key,
            fileExtension: 'bin',
            maxAge: Duration(days: index + 1),
          );
          if (key == 'a') blockedPath = file.path;
        }
      });

      await io.IOOverrides.runZoned(
        () => withClock(
          Clock.fixed(createdAt.add(const Duration(seconds: 31))),
          () async {
            final cleanup = manager.debugRunCleanup();
            await deleteStarted.future;
            final removeEvicted = manager.removeFile('a');
            final removalDone = expectLater(removeEvicted, completes);
            await manager.removeFile('d');
            releaseDelete.complete();
            await cleanup;
            await removalDone;
          },
        ),
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (filePath != blockedPath) return file;
          return _BlockingDeleteFile(file, deleteStarted, releaseDelete);
        },
      );

      expect(await manager.getFileFromCache('a'), isNull);
      expect(await manager.getFileFromCache('b'), isNotNull);
      expect(await manager.getFileFromCache('c'), isNotNull);
      expect(await manager.getFileFromCache('d'), isNull);
    });

    test('reads miss and writes wait while an entry is being evicted',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('eviction_guard_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      final replacementIoStarted = Completer<void>();
      var watchReplacementIo = false;
      String? blockedPath;

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
      );
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });

      await io.IOOverrides.runZoned(
        () async {
          final createdAt = DateTime.utc(2026, 1, 1);
          final stored = await withClock(
            Clock.fixed(createdAt),
            () => manager.putFile(
              'https://example.com/evicting.bin',
              [1],
              key: 'evicting',
              maxAge: Duration.zero,
            ),
          );
          blockedPath = stored.path;

          await withClock(
            Clock.fixed(createdAt.add(const Duration(seconds: 31))),
            () async {
              final cleanup = manager.debugRunCleanup();
              await deleteStarted.future;

              expect(await manager.getFileFromCache('evicting'), isNull);

              watchReplacementIo = true;
              final write = manager
                  .putFile(
                    'https://example.com/evicting.bin',
                    [2],
                    key: 'evicting',
                  )
                  .then<_FileWriteResult>(
                    (file) => (file: file, error: null, stackTrace: null),
                    onError: (Object error, StackTrace stackTrace) => (
                      file: null,
                      error: error,
                      stackTrace: stackTrace,
                    ),
                  );
              await Future<void>.delayed(Duration.zero);
              expect(replacementIoStarted.isCompleted, isFalse);

              releaseDelete.complete();
              await cleanup;
              final writeResult = await write;
              final error = writeResult.error;
              if (error != null) {
                Error.throwWithStackTrace(error, writeResult.stackTrace!);
              }
              final replacement = writeResult.file!;
              expect(replacementIoStarted.isCompleted, isTrue);
              expect(await replacement.readAsBytes(), [2]);
            },
          );
        },
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (filePath != blockedPath) return file;
          return _BlockingDeleteFile(file, deleteStarted, releaseDelete);
        },
        createDirectory: (directoryPath) {
          if (watchReplacementIo && !replacementIoStarted.isCompleted) {
            replacementIoStarted.complete();
          }
          return Zone.root.run(() => io.Directory(directoryPath));
        },
      );

      expect(await manager.getFileFromCache('evicting'), isNotNull);
    });

    test('removes expired entries during initialization', () async {
      // First, put an entry with zero stale period
      final manager1 = DefaultCacheManager(
        stalePeriod: Duration.zero,
      );

      final url =
          'https://example.com/cleanup-test-${DateTime.now().millisecondsSinceEpoch}.bin';
      await manager1.putFile(url, [1, 2, 3],
          fileExtension: 'bin', maxAge: Duration.zero);
      await manager1.dispose();

      // Wait a bit for the entry to expire
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Create a new manager — _ensureInitialized triggers _cleanupOldFiles
      final manager2 = DefaultCacheManager();

      // Trigger initialization by accessing the cache
      await manager2.getFileFromCache('dummy-key-to-trigger-init');

      // Give cleanup a moment to run (it runs unawaited)
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // The expired entry might have been cleaned up
      final cached = await manager2.getFileFromCache(url);
      // Entry should be cleaned up since it's expired
      expect(cached, isNull);

      await manager2.emptyCache();
      await manager2.dispose();
    });

    test('respects maxNrOfCacheObjects limit', () async {
      final manager = DefaultCacheManager(
        maxNrOfCacheObjects: 2,
      );

      // Add 4 entries (exceeds limit of 2)
      final now = DateTime.now().millisecondsSinceEpoch;
      for (var i = 0; i < 4; i++) {
        await manager.putFile(
          'https://example.com/limit-$i-$now.bin',
          [i],
          fileExtension: 'bin',
          maxAge: const Duration(hours: 1),
        );
      }

      await manager.dispose();

      // Re-initialize — cleanup should trim to maxNrOfCacheObjects
      final manager2 = DefaultCacheManager(
        maxNrOfCacheObjects: 2,
      );

      // Trigger initialization
      await manager2.getFileFromCache('trigger-init-$now');

      // Give cleanup time
      await Future<void>.delayed(const Duration(milliseconds: 200));

      // Count remaining entries — there should be at most 2
      var remainingCount = 0;
      for (var i = 0; i < 4; i++) {
        final cached = await manager2
            .getFileFromCache('https://example.com/limit-$i-$now.bin');
        if (cached != null) remainingCount++;
      }

      expect(remainingCount, lessThanOrEqualTo(2));

      await manager2.emptyCache();
      await manager2.dispose();
    });

    test('dispose waits for an in-flight cleanup sweep to finish', () async {
      final cacheDir =
          io.Directory.systemTemp.createTempSync('dispose_race_cache_');
      addTearDown(() {
        try {
          cacheDir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => cacheDir,
        maxNrOfCacheObjects: 2,
      );

      final now = DateTime.now().millisecondsSinceEpoch;
      const total = 30;
      for (var i = 0; i < total; i++) {
        await manager.putFile(
          'https://example.com/dispose-race-$i-$now.bin',
          [i],
          fileExtension: 'bin',
          maxAge: const Duration(hours: 1),
        );
      }
      await manager.dispose();

      // Re-initialize — construction triggers an unawaited cleanup sweep
      // that must trim `total` entries down to maxNrOfCacheObjects.
      final manager2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => cacheDir,
        maxNrOfCacheObjects: 2,
      );
      await manager2.getFileFromCache('trigger-init-$now');

      // No delay here: dispose() must itself wait for the cleanup sweep it
      // kicked off during initialization before returning.
      await manager2.dispose();

      final hiveDir =
          io.Directory('${cacheDir.path}/cached_network_image_ce/hive');
      final hive = HiveImpl();
      final box = await hive.openBox<Map>(
        'cached_network_image_cache',
        path: hiveDir.path,
      );
      expect(box.length, lessThanOrEqualTo(2));
      await box.close();
      await hive.close();
    });
  });

  // ---- CacheEntryMetadata ----

  group('CacheEntryMetadata via DefaultCacheManager', () {
    test('toMap produces correct keys', () {
      final metadata = CacheEntryMetadata(
        url: 'https://example.com/test.png',
        relativePath: 'abc123.png',
        validTill: DateTime(2025, 6, 15),
        eTag: '"etag"',
        length: 1024,
      );

      final map = metadata.toMap();
      expect(map['url'], 'https://example.com/test.png');
      expect(map['relativePath'], 'abc123.png');
      expect(map['eTag'], '"etag"');
      expect(map['length'], 1024);
    });

    test('fromMap roundtrips correctly', () {
      final original = CacheEntryMetadata(
        url: 'https://example.com/roundtrip.png',
        relativePath: 'some/path.png',
        validTill: DateTime(2026, 1, 1),
        eTag: '"v2"',
        length: 512,
      );

      final reconstructed = CacheEntryMetadata.fromMap(original.toMap());
      expect(reconstructed.url, original.url);
      expect(reconstructed.relativePath, original.relativePath);
      expect(reconstructed.validTill, original.validTill);
      expect(reconstructed.eTag, original.eTag);
      expect(reconstructed.length, original.length);
    });
  });

  // ---- ConnectionParameters / timeout tests ----

  group('DefaultCacheManager with ConnectionParameters', () {
    late DefaultCacheManager manager;

    tearDown(() async {
      try {
        await manager.emptyCache();
        await manager.dispose();
      } on Object catch (_) {}
    });

    test('connectionParameters defaults to null', () {
      manager = DefaultCacheManager();
      expect(manager.connectionParameters, isNull);
    });

    test('accepts connectionParameters', () {
      manager = DefaultCacheManager(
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
        connectionParameters: ConnectionParameters(
          connectionTimeout: const Duration(milliseconds: 100),
        ),
        httpClientFactory: () => http_testing.MockClient.streaming(
          (request, bodyStream) async {
            // Simulate a server that never responds.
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
        connectionParameters: ConnectionParameters(
          requestTimeout: const Duration(milliseconds: 100),
        ),
        httpClientFactory: () => http_testing.MockClient.streaming(
          (request, bodyStream) async {
            final controller = StreamController<List<int>>();
            // Send one chunk then stall indefinitely.
            controller.add([1, 2, 3, 4]);
            // Never close the controller — simulates a stalled transfer.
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

  // ---- touchedAt field behavior ----

  group('DefaultCacheManager touchedAt', () {
    test('putFile creates entry with non-null touchedAt', () async {
      final dir = io.Directory.systemTemp.createTempSync('touched_put_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
      );
      const url = 'https://example.com/touch-put.bin';
      await manager.putFile(url, [1, 2, 3], fileExtension: 'bin');
      await manager.dispose();

      // Read raw Hive entry to inspect touchedAt
      final hivePath = '${dir.path}/cached_network_image_ce/hive';
      final hive = HiveImpl();
      final box =
          await hive.openBox<Map>('cached_network_image_cache', path: hivePath);
      final raw = box.get(url);
      await box.close();
      await hive.close();

      expect(raw, isNotNull);
      expect(raw!['touchedAt'], isNotNull);
    });

    test('getFileFromCache updates touchedAt to a more recent time', () async {
      final dir = io.Directory.systemTemp.createTempSync('touched_get_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
      );
      const url = 'https://example.com/touch-get.bin';
      await manager.putFile(url, [1, 2, 3], fileExtension: 'bin');
      await manager.dispose();

      // Read initial touchedAt
      final hivePath = '${dir.path}/cached_network_image_ce/hive';
      final hive1 = HiveImpl();
      final box1 = await hive1.openBox<Map>(
        'cached_network_image_cache',
        path: hivePath,
      );
      final raw1 = box1.get(url);
      final t0 = raw1!['touchedAt'] as int;
      await box1.close();
      await hive1.close();

      // Wait to ensure time advances
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Access the file — triggers unawaited _touchEntry
      final manager2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
      );
      await manager2.getFileFromCache(url);
      // Pump the event loop to let the fire-and-forget write complete
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await manager2.dispose();

      // Read updated touchedAt
      final hive2 = HiveImpl();
      final box2 = await hive2.openBox<Map>(
        'cached_network_image_cache',
        path: hivePath,
      );
      final raw2 = box2.get(url);
      final t1 = raw2!['touchedAt'] as int;
      await box2.close();
      await hive2.close();

      expect(t1, greaterThan(t0));
    });
  });

  // ---- LRU / TTL cleanup strategy tests ----

  group('LRU cleanup', () {
    // Counts cached `.bin` files on disk without going through
    // getFileFromCache, which would touch entries and disturb the eviction
    // order being tested.
    Future<int> countCachedFiles(io.Directory dir) async {
      final cacheFileDir = io.Directory('${dir.path}/cached_network_image_ce');
      if (!await cacheFileDir.exists()) return 0;
      final entries = await cacheFileDir.list().toList();
      return entries
          .whereType<io.File>()
          .where((f) => f.path.endsWith('.bin'))
          .length;
    }

    test('LruCleanupStrategy evicts least-recently-accessed entries', () async {
      final dir = io.Directory.systemTemp.createTempSync('lru_cleanup_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      // Step 1: Add 5 entries with comfortably-future expiry
      final manager1 = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 2,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      final keys = ['lru-a', 'lru-b', 'lru-c', 'lru-d', 'lru-e'];
      for (final k in keys) {
        await manager1.putFile(
          'https://example.com/$k.bin',
          [1, 2, 3],
          key: k,
          fileExtension: 'bin',
          maxAge: const Duration(hours: 1),
        );
      }

      // Wait to ensure time advances past initial touchedAt values
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Step 2: Access 'lru-a' and 'lru-c' — update their touchedAt
      await manager1.getFileFromCache('lru-a');
      await manager1.getFileFromCache('lru-c');

      // Wait for fire-and-forget _touchEntry writes to complete
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await manager1.dispose();

      // Step 3: Re-create manager — _doInit triggers _cleanupOldFiles
      final manager2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        maxNrOfCacheObjects: 2,
        cleanupStrategy: const LruCleanupStrategy(),
      );

      // Trigger init, then poll the filesystem (not getFileFromCache, which
      // would touch entries) until cleanup reduces the file count to ≤ 2.
      await manager2.getFileFromCache('__trigger__');
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (await countCachedFiles(dir) <= 2) break;
      }

      // 'lru-a' and 'lru-c' were accessed last — they must survive
      expect(await manager2.getFileFromCache('lru-a'), isNotNull,
          reason: 'lru-a was recently accessed and should survive');
      expect(await manager2.getFileFromCache('lru-c'), isNotNull,
          reason: 'lru-c was recently accessed and should survive');
      // b, d, e were not accessed — they should be evicted
      expect(await manager2.getFileFromCache('lru-b'), isNull,
          reason: 'lru-b was not accessed and should be evicted');
      expect(await manager2.getFileFromCache('lru-d'), isNull,
          reason: 'lru-d was not accessed and should be evicted');
      expect(await manager2.getFileFromCache('lru-e'), isNull,
          reason: 'lru-e was not accessed and should be evicted');

      await manager2.emptyCache();
      await manager2.dispose();
    });

    test('TtlCleanupStrategy evicts earliest-expiring entries first', () async {
      final dir = io.Directory.systemTemp.createTempSync('ttl_cleanup_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      // Add 5 entries with different but all-future validTill values.
      // 'ttl-c' and 'ttl-d' have the longest TTL and should survive.
      final manager1 = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxNrOfCacheObjects: 2,
        cleanupStrategy: const TtlCleanupStrategy(),
      );

      final entries = [
        ('ttl-a', const Duration(minutes: 10)),
        ('ttl-b', const Duration(minutes: 20)),
        ('ttl-c', const Duration(hours: 10)),
        ('ttl-d', const Duration(hours: 20)),
        ('ttl-e', const Duration(minutes: 30)),
      ];
      for (final (k, age) in entries) {
        await manager1.putFile(
          'https://example.com/$k.bin',
          [1],
          key: k,
          fileExtension: 'bin',
          maxAge: age,
        );
      }
      await manager1.dispose();

      // Re-initialize to trigger cleanup
      final manager2 = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        maxNrOfCacheObjects: 2,
        cleanupStrategy: const TtlCleanupStrategy(),
      );

      await manager2.getFileFromCache('__trigger__');
      // Poll the filesystem (not getFileFromCache) until cleanup completes
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (await countCachedFiles(dir) <= 2) break;
      }

      // The 2 longest-lived entries survive
      expect(await manager2.getFileFromCache('ttl-c'), isNotNull,
          reason: 'ttl-c has 10h TTL and should survive');
      expect(await manager2.getFileFromCache('ttl-d'), isNotNull,
          reason: 'ttl-d has 20h TTL and should survive');
      // The 3 shortest-lived are evicted first
      expect(await manager2.getFileFromCache('ttl-a'), isNull,
          reason: 'ttl-a (10m TTL) should be evicted');
      expect(await manager2.getFileFromCache('ttl-b'), isNull,
          reason: 'ttl-b (20m TTL) should be evicted');
      expect(await manager2.getFileFromCache('ttl-e'), isNull,
          reason: 'ttl-e (30m TTL) should be evicted');

      await manager2.emptyCache();
      await manager2.dispose();
    });

    test(
        'LRU cleanup falls back to validTill ordering for legacy null-touchedAt entries',
        () async {
      final dir = io.Directory.systemTemp.createTempSync('lru_legacy_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });

      final hivePath = '${dir.path}/cached_network_image_ce/hive';
      final cacheFileDir = '${dir.path}/cached_network_image_ce';

      // Create cache directory structure
      await io.Directory(hivePath).create(recursive: true);

      // Inject legacy entries (no touchedAt) directly into Hive.
      // We use different validTill so the fallback ordering is deterministic.
      // Keys are short (<255) so _sanitizeBoxKey is a no-op.
      final legacyEntries = [
        ('leg-a', DateTime.now().add(const Duration(minutes: 10))),
        ('leg-b', DateTime.now().add(const Duration(minutes: 20))),
        ('leg-c', DateTime.now().add(const Duration(hours: 1))),
        ('leg-d', DateTime.now().add(const Duration(hours: 2))),
        ('leg-e', DateTime.now().add(const Duration(hours: 3))),
      ];

      final injectionHive = HiveImpl();
      final injectionBox = await injectionHive.openBox<Map>(
        'cached_network_image_cache',
        path: hivePath,
      );

      for (final (k, validTill) in legacyEntries) {
        // Build map without touchedAt (legacy entry)
        final meta = CacheEntryMetadata(
          url: 'https://example.com/$k.bin',
          relativePath: '$k.bin',
          validTill: validTill,
        );
        final map = meta.toMap(); // touchedAt is null so it's omitted
        await injectionBox.put(k, map);

        // Create a real file on disk so getFileFromCache doesn't report it missing
        final file = io.File('$cacheFileDir/$k.bin');
        await file.create(recursive: true);
        await file.writeAsBytes([1, 2, 3]);
      }

      await injectionBox.close();
      await injectionHive.close();

      // Open manager with LRU strategy and maxNrOfCacheObjects: 2
      // LRU falls back to effectiveTouchedAt = validTill for null-touchedAt entries
      // so it behaves like TTL: shortest validTill evicted first.
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        maxNrOfCacheObjects: 2,
        cleanupStrategy: const LruCleanupStrategy(),
      );

      await manager.getFileFromCache('__trigger__');
      // Poll the filesystem (not getFileFromCache) until cleanup completes
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (await countCachedFiles(dir) <= 2) break;
      }

      // Longest validTill (leg-d, leg-e) survive since effectiveTouchedAt = validTill
      expect(await manager.getFileFromCache('leg-d'), isNotNull,
          reason:
              'leg-d (2h validTill) should survive as most recently "touched"');
      expect(await manager.getFileFromCache('leg-e'), isNotNull,
          reason:
              'leg-e (3h validTill) should survive as most recently "touched"');
      // Shortest validTill entries are evicted
      expect(await manager.getFileFromCache('leg-a'), isNull,
          reason: 'leg-a (10m validTill) should be evicted first');
      expect(await manager.getFileFromCache('leg-b'), isNull,
          reason: 'leg-b (20m validTill) should be evicted');
      expect(await manager.getFileFromCache('leg-c'), isNull,
          reason: 'leg-c (1h validTill) should be evicted');

      await manager.emptyCache();
      await manager.dispose();
    });
  });
  group('DefaultCacheManager byte limit races', () {
    io.Directory tempDir(String prefix) {
      final dir = io.Directory.systemTemp.createTempSync(prefix);
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });
      return dir;
    }

    test('a store finishing after dispose starts no byte pass', () async {
      final dir = tempDir('byte_limit_dispose_store_');
      final strategy = _CountingLruCleanupStrategy();
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 50,
        cleanupStrategy: strategy,
      );
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      final t0 = DateTime.utc(2026, 1, 1);
      final blockedPath = (await withClock(
        Clock.fixed(t0),
        () => manager.putFile('https://example.com/a.bin', List.filled(40, 0),
            key: 'a', fileExtension: 'bin'),
      ))
          .path;

      await io.IOOverrides.runZoned(
        () => withClock(
          Clock.fixed(t0.add(const Duration(seconds: 31))),
          () async {
            final storeB = manager.putFile(
                'https://example.com/b.bin', List.filled(40, 0),
                key: 'b', fileExtension: 'bin');
            await deleteStarted.future;
            await storeB;
            expect(strategy.calls, 1);

            final disposing = manager.dispose();
            await manager.putFile(
                'https://example.com/c.bin', List.filled(40, 0),
                key: 'c', fileExtension: 'bin');
            releaseDelete.complete();
            await disposing;
          },
        ),
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (filePath != blockedPath) return file;
          return _BlockingDeleteFile(file, deleteStarted, releaseDelete);
        },
      );

      expect(strategy.calls, 1);
    });

    test('a byte pass queued before dispose does not restart after it',
        () async {
      final dir = tempDir('byte_limit_dispose_queued_');
      final strategy = _CountingLruCleanupStrategy();
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 50,
        cleanupStrategy: strategy,
      );
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      final t0 = DateTime.utc(2026, 1, 1);
      final blockedPath = (await withClock(
        Clock.fixed(t0),
        () => manager.putFile('https://example.com/a.bin', List.filled(40, 0),
            key: 'a', fileExtension: 'bin'),
      ))
          .path;

      await io.IOOverrides.runZoned(
        () => withClock(
          Clock.fixed(t0.add(const Duration(seconds: 31))),
          () async {
            final storeB = manager.putFile(
                'https://example.com/b.bin', List.filled(40, 0),
                key: 'b', fileExtension: 'bin');
            await deleteStarted.future;
            await storeB;
            // Queues another byte pass behind the one in flight.
            await manager.putFile(
                'https://example.com/c.bin', List.filled(40, 0),
                key: 'c', fileExtension: 'bin');
            expect(strategy.calls, 1);

            final disposing = manager.dispose();
            releaseDelete.complete();
            await disposing;
          },
        ),
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (filePath != blockedPath) return file;
          return _BlockingDeleteFile(file, deleteStarted, releaseDelete);
        },
      );

      expect(strategy.calls, 1);
    });

    test('an initialization finishing during dispose does not evict by bytes',
        () async {
      final dir = tempDir('byte_limit_dispose_init_');
      final writer = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
      );
      await writer.putFile('https://example.com/a.bin', List.filled(60, 0),
          key: 'a', fileExtension: 'bin');
      await writer.dispose();

      final strategy = _CountingLruCleanupStrategy();
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        maxCacheSizeInBytes: 50,
        cleanupStrategy: strategy,
      );
      addTearDown(manager.dispose);

      unawaited(manager.getFileFromCache('missing'));
      await manager.dispose();

      expect(strategy.calls, 0);
      final reader = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
      );
      addTearDown(reader.dispose);
      expect(await reader.getFileFromCache('a'), isNotNull);
    });

    test('a full sweep running at dispose does not evict by bytes', () async {
      final dir = tempDir('byte_limit_dispose_sweep_');
      final strategy = _CountingLruCleanupStrategy();
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 50,
        cleanupStrategy: strategy,
      );
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      final t0 = DateTime.utc(2026, 1, 1);
      final expiredPath = (await withClock(
        Clock.fixed(t0),
        () => manager.putFile('https://example.com/x.bin', List.filled(10, 0),
            key: 'x', fileExtension: 'bin', maxAge: const Duration(seconds: 1)),
      ))
          .path;

      await io.IOOverrides.runZoned(
        () => withClock(
          Clock.fixed(t0.add(const Duration(hours: 1))),
          () async {
            // The sweep blocks deleting the expired x.
            final sweep = manager.startCleanup();
            await deleteStarted.future;
            // Over the limit: asks the sweep in flight to run again.
            for (final key in ['a', 'b']) {
              await manager.putFile(
                  'https://example.com/$key.bin', List.filled(30, 0),
                  key: key, fileExtension: 'bin');
            }
            final disposing = manager.dispose();
            releaseDelete.complete();
            await sweep;
            await disposing;
          },
        ),
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (filePath != expiredPath) return file;
          return _BlockingDeleteFile(file, deleteStarted, releaseDelete);
        },
      );

      expect(strategy.calls, 0);
    });

    test('byte eviction stops when a concurrent removal reaches the limit',
        () async {
      final dir = tempDir('byte_limit_live_');
      final writer = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
      );
      String? blockedPath;
      final t0 = DateTime.utc(2026, 1, 1);
      for (final (index, key) in ['a', 'b', 'c', 'd'].indexed) {
        final file = await withClock(
          Clock.fixed(t0.add(Duration(minutes: index))),
          () => writer.putFile(
            'https://example.com/$key.bin',
            List.filled(10, 0),
            key: key,
            fileExtension: 'bin',
          ),
        );
        if (key == 'a') blockedPath = file.path;
      }
      await writer.dispose();

      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 25,
        cleanupStrategy: const LruCleanupStrategy(),
      );
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });

      await io.IOOverrides.runZoned(
        () => withClock(
          Clock.fixed(t0.add(const Duration(hours: 1))),
          () async {
            final cleanup = manager.debugRunCleanup();
            await deleteStarted.future;
            await manager.removeFile('d');
            releaseDelete.complete();
            await cleanup;
          },
        ),
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (filePath != blockedPath) return file;
          return _BlockingDeleteFile(file, deleteStarted, releaseDelete);
        },
      );

      expect(await manager.getFileFromCache('a'), isNull);
      expect(await manager.getFileFromCache('b'), isNotNull);
      expect(await manager.getFileFromCache('c'), isNotNull);
    });

    test('an oversized putFile keeps a concurrent download of the key',
        () async {
      final dir = tempDir('oversized_vs_download_');
      final storeGate = _BlockingStoreInterceptor();
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 10,
        cacheInterceptors: [storeGate],
        httpClientFactory: () => http_testing.MockClient(
          (_) async => http.Response.bytes([2], 200),
        ),
      );
      addTearDown(() async {
        storeGate.release();
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      const url = 'https://example.com/raced.bin';
      await manager.putFile(
        url,
        [1],
        fileExtension: 'bin',
        maxAge: Duration.zero,
      );

      final responses = manager.getFileStream(url).toList();
      await storeGate.entered.future;
      final oversized =
          await manager.putFile(url, List.filled(20, 0), fileExtension: 'bin');
      addTearDown(() {
        try {
          io.File(oversized.path).deleteSync();
        } on Object catch (_) {}
      });
      storeGate.release();

      final online = (await responses)
          .whereType<FileInfo>()
          .lastWhere((info) => info.source == FileSource.Online);
      expect(await online.file.readAsBytes(), [2]);
    });

    test('an oversized putFile keeps a concurrent putFile of the key',
        () async {
      final dir = tempDir('oversized_vs_put_');
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 10,
      );
      final written = Completer<void>();
      final releaseWrite = Completer<void>();
      addTearDown(() async {
        if (!releaseWrite.isCompleted) releaseWrite.complete();
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      const url = 'https://example.com/raced-put.bin';
      final cachedPath =
          (await manager.putFile(url, [1], fileExtension: 'bin')).path;

      final normal = await io.IOOverrides.runZoned(
        () async {
          final normalStore = manager.putFile(url, [2], fileExtension: 'bin');
          await written.future;
          final oversized = await manager.putFile(url, List.filled(20, 0),
              fileExtension: 'bin');
          addTearDown(() {
            try {
              io.File(oversized.path).deleteSync();
            } on Object catch (_) {}
          });
          releaseWrite.complete();
          return normalStore;
        },
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (filePath != cachedPath || written.isCompleted) return file;
          return _BlockAfterWriteFile(file, written, releaseWrite);
        },
      );

      expect(await normal.readAsBytes(), [2]);
      final cached = await manager.getFileFromCache(url);
      expect(await cached!.file.readAsBytes(), [2]);
    });

    test(
        'an oversized putFile keeps metadata a concurrent store of another '
        'extension wrote', () async {
      final dir = tempDir('oversized_vs_ext_');
      final pngWritten = Completer<void>();
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 10,
      );
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      addTearDown(() async {
        if (!releaseDelete.isCompleted) releaseDelete.complete();
        try {
          await manager.dispose();
        } on Object catch (_) {}
      });
      const url = 'https://example.com/raced-ext';
      final oldPath =
          (await manager.putFile(url, [1], fileExtension: 'jpg')).path;

      await io.IOOverrides.runZoned(
        () async {
          final oversized =
              manager.putFile(url, List.filled(20, 0), fileExtension: 'jpg');
          await deleteStarted.future;
          // Waits on the old path's deletion before replacing the metadata.
          final normal = manager.putFile(url, [2], fileExtension: 'png');
          await pngWritten.future;
          // No I/O runs between the write and that wait, so one event-loop
          // turn lets the store reach it.
          await Future<void>.delayed(Duration.zero);
          releaseDelete.complete();
          await normal;
          final delivered = await oversized;
          addTearDown(() {
            try {
              io.File(delivered.path).deleteSync();
            } on Object catch (_) {}
          });
        },
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (filePath.endsWith('.png') && !pngWritten.isCompleted) {
            return _BlockAfterWriteFile(
                file, pngWritten, Completer()..complete());
          }
          if (filePath != oldPath || deleteStarted.isCompleted) return file;
          return _BlockingDeleteFile(file, deleteStarted, releaseDelete);
        },
      );

      final cached = await manager.getFileFromCache(url);
      expect(cached, isNotNull);
      expect(await cached!.file.readAsBytes(), [2]);
    });
  });
  group('DefaultCacheManager oversized downloads', () {
    Future<(FileInfo, int)> download({
      required bool failRename,
      DateTime? lastWrittenAt,
    }) async {
      final dir = io.Directory.systemTemp.createTempSync('oversized_move_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on Object catch (_) {}
      });
      final manager = DefaultCacheManager(
        cacheDirectoryProvider: () async => dir,
        cleanupOnInitialize: false,
        maxCacheSizeInBytes: 10,
        httpClientFactory: () => http_testing.MockClient(
          (_) async => http.Response.bytes(List.filled(20, 7), 200),
        ),
      );
      addTearDown(manager.dispose);
      var copies = 0;
      final info = await io.IOOverrides.runZoned(
        () => manager
            .getFileStream('https://example.com/large.bin')
            .where((response) => response is FileInfo)
            .cast<FileInfo>()
            .last,
        createFile: (filePath) {
          final file = Zone.root.run(() => io.File(filePath));
          if (!filePath.endsWith('.tmp')) return file;
          return _MoveTrackingFile(
            file,
            failRename: failRename,
            onCopy: () => copies++,
            lastWrittenAt: lastWrittenAt,
          );
        },
      );
      addTearDown(() {
        try {
          io.File(info.file.path).deleteSync();
        } on Object catch (_) {}
      });
      expect(
          dir.listSync(recursive: true).where((e) => e.path.endsWith('.tmp')),
          isEmpty);
      // A full sweep prunes no-cache files by modification time.
      if (lastWrittenAt != null) await manager.debugRunCleanup();
      return (info, copies);
    }

    test('moves the downloaded file instead of copying it', () async {
      final (info, copies) = await download(failRename: false);

      expect(await info.file.readAsBytes(), List.filled(20, 7));
      expect(copies, 0);
    });

    test('copies the downloaded file when it cannot be moved', () async {
      final (info, copies) = await download(failRename: true);

      expect(await info.file.readAsBytes(), List.filled(20, 7));
      expect(copies, 1);
    });

    test('a moved file is not pruned for a stale last write', () async {
      final (info, _) = await download(
        failRename: false,
        lastWrittenAt: DateTime.now().subtract(const Duration(minutes: 10)),
      );

      expect(await info.file.exists(), isTrue);
    });

    test('a copied file is not pruned for a stale last write', () async {
      final (info, copies) = await download(
        failRename: true,
        lastWrittenAt: DateTime.now().subtract(const Duration(minutes: 10)),
      );

      expect(copies, 1);
      expect(await info.file.exists(), isTrue);
    });
  });
}
