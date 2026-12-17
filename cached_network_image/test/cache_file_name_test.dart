import 'dart:io' as io;

import 'package:cached_network_image_ce/src/cache/default_cache_manager.dart'
    as native;
import 'package:cached_network_image_ce/src/cache/default_cache_manager_web.dart'
    as web;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/hive_impl.dart';
import 'package:path/path.dart' as path;

// Two keys with the same `String.hashCode` on the Dart VM. Before cache file
// names were derived from SHA-256, both were stored under the same file name.
const _keyA = 'https://example.com/img/20392.png';
const _keyB = 'https://example.com/img/27428.png';

const _metaBoxName = 'cached_network_image_cache';

String _legacyFileName(String key, String fileExtension) =>
    '${key.hashCode.toUnsigned(32).toRadixString(16)}.$fileExtension';

void main() {
  test('the test keys share a legacy file name', () {
    expect(_keyA, isNot(_keyB));
    expect(_legacyFileName(_keyA, 'png'), _legacyFileName(_keyB, 'png'));
  });

  group('IO cache file names', () {
    late io.Directory dir;

    setUp(() {
      dir = io.Directory.systemTemp.createTempSync('cache_file_name_io_');
    });

    tearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } on Object catch (_) {}
    });

    native.DefaultCacheManager newManager() =>
        native.DefaultCacheManager(cacheDirectoryProvider: () async => dir);

    test('keys with the same hashCode get different files', () async {
      final manager = newManager();
      addTearDown(manager.dispose);

      final fileA =
          await manager.putFile(_keyA, [1, 1, 1], fileExtension: 'png');
      final fileB = await manager.putFile(_keyB, [2, 2], fileExtension: 'png');

      expect(fileA.path, isNot(fileB.path));
      expect(path.extension(fileA.path), '.png');
      expect(path.basenameWithoutExtension(fileA.path), hasLength(64));

      final cachedA = await manager.getFileFromCache(_keyA);
      final cachedB = await manager.getFileFromCache(_keyB);
      expect(await cachedA!.file.readAsBytes(), [1, 1, 1]);
      expect(await cachedB!.file.readAsBytes(), [2, 2]);
    });

    test('an entry stored under a legacy file name still loads', () async {
      final first = newManager();
      final stored =
          await first.putFile(_keyA, [7, 8, 9], fileExtension: 'png');
      await first.dispose();

      // Rewrite the entry as an earlier version stored it.
      final legacyName = _legacyFileName(_keyA, 'png');
      final legacyFile = io.File(stored.path)
          .renameSync(path.join(path.dirname(stored.path), legacyName));
      final hive = HiveImpl();
      final box = await hive.openBox<Map>(
        _metaBoxName,
        path: path.join(dir.path, 'cached_network_image_ce', 'hive'),
      );
      final raw = Map<dynamic, dynamic>.of(box.get(_keyA)!);
      raw['relativePath'] = legacyName;
      await box.put(_keyA, raw);
      await hive.close();

      final manager = newManager();
      addTearDown(manager.dispose);

      final cached = await manager.getFileFromCache(_keyA);
      expect(cached, isNotNull);
      expect(path.basename(cached!.file.path), legacyName);
      expect(await cached.file.readAsBytes(), [7, 8, 9]);

      // The orphan sweep keeps the legacy file, since metadata refers to it.
      await manager.debugRunCleanup();
      expect(legacyFile.existsSync(), isTrue);
      final again = await manager.getFileFromCache(_keyA);
      expect(await again!.file.readAsBytes(), [7, 8, 9]);
    });
  });

  group('Web cache file names', () {
    late io.Directory hiveDir;
    late HiveInterface hive;

    setUp(() {
      hiveDir = io.Directory.systemTemp.createTempSync('cache_file_name_web_');
      hive = HiveImpl()..init(hiveDir.path);
    });

    tearDown(() async {
      await hive.close();
      try {
        hiveDir.deleteSync(recursive: true);
      } on Object catch (_) {}
    });

    test('keys with the same hashCode get different files', () async {
      final manager = web.DefaultCacheManager(hiveInstance: hive);
      addTearDown(manager.dispose);

      final fileA =
          await manager.putFile(_keyA, [1, 1, 1], fileExtension: 'png');
      final fileB = await manager.putFile(_keyB, [2, 2], fileExtension: 'png');

      expect(fileA.path, isNot(fileB.path));
      expect(path.extension(fileA.path), '.png');
      expect(path.basenameWithoutExtension(fileA.path), hasLength(64));

      final cachedA = await manager.getFileFromCache(_keyA);
      final cachedB = await manager.getFileFromCache(_keyB);
      expect(cachedA!.file.path, isNot(cachedB!.file.path));
      // Reading A after B was materialized still gives A's bytes.
      expect(await cachedA.file.readAsBytes(), [1, 1, 1]);
      expect(await cachedB.file.readAsBytes(), [2, 2]);
    });

    test('an entry stored under a legacy file name still loads', () async {
      final first = web.DefaultCacheManager(hiveInstance: hive);
      await first.putFile(_keyA, [7, 8, 9], fileExtension: 'png');
      await first.dispose();

      final legacyName = _legacyFileName(_keyA, 'png');
      final box = await hive.openBox<Map>(_metaBoxName);
      final raw = Map<dynamic, dynamic>.of(box.get(_keyA)!);
      raw['relativePath'] = legacyName;
      await box.put(_keyA, raw);
      await box.close();

      final manager = web.DefaultCacheManager(hiveInstance: hive);
      addTearDown(manager.dispose);

      final cached = await manager.getFileFromCache(_keyA);
      expect(cached, isNotNull);
      expect(path.basename(cached!.file.path), legacyName);
      expect(await cached.file.readAsBytes(), [7, 8, 9]);
    });
  });
}
