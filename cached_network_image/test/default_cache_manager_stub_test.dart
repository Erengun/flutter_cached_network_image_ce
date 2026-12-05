import 'dart:io';

import 'package:cached_network_image_ce/cached_network_image.dart';
import 'package:cached_network_image_ce/src/cache/default_cache_manager_stub.dart'
    as stub;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// Named parameters of the `DefaultCacheManager({...})` constructor in
/// [source], one per line as `dart format` writes them.
Set<String> _constructorParams(String source) {
  final lines = source.split('\n');
  final start = lines.indexOf('  DefaultCacheManager({');
  expect(start, isNonNegative, reason: 'constructor header not found');
  final end = lines.indexWhere((line) => line.startsWith('  })'), start);
  expect(end, greaterThan(start), reason: 'constructor end not found');
  return lines
      .sublist(start + 1, end)
      .map((line) => line.split('=').first.trim())
      .where((param) => param.isNotEmpty && !param.startsWith('//'))
      .map((param) => param.replaceAll(',', '').split(RegExp(r'[\s.]')).last)
      .toSet();
}

class _NoopCacheInterceptor extends CacheInterceptor {}

void main() {
  test('stub constructor declares every IO constructor parameter', () {
    final io = _constructorParams(
      File('lib/src/cache/default_cache_manager.dart').readAsStringSync(),
    );
    final stubParams = _constructorParams(
      File('lib/src/cache/default_cache_manager_stub.dart').readAsStringSync(),
    );

    expect(io, contains('httpClientFactory'));
    expect(stubParams, containsAll(io));
  });

  test('stub constructor accepts the public IO parameter types', () {
    const CacheDirectoryProvider provider = _tempDirectory;

    expect(
      () => stub.DefaultCacheManager(
        cleanupStrategy: const LruCleanupStrategy(),
        httpClientFactory: http.Client.new,
        cacheDirectoryProvider: provider,
        metadataDirectoryProvider: _tempDirectory,
        httpInterceptors: const <HttpInterceptor>[],
        cacheInterceptors: [_NoopCacheInterceptor()],
      ),
      throwsUnsupportedError,
    );
  });

  test('stub exposes the public IO configuration fields', () {
    List<Object?> fields(stub.DefaultCacheManager manager) => [
          manager.stalePeriod,
          manager.maxNrOfCacheObjects,
          manager.connectionParameters,
        ];

    expect(fields, isA<Function>());
  });
}

Future<Directory> _tempDirectory() async => Directory.systemTemp;
