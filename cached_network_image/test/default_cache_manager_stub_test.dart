// Reads source files and uses CacheInterceptor, which web does not export.
@TestOn('vm')
library;

import 'dart:io';

import 'package:cached_network_image_ce/cached_network_image.dart';
import 'package:cached_network_image_ce/src/cache/default_cache_manager_stub.dart'
    as stub;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// IO constructor parameters the web [DefaultCacheManager] does not declare.
const _ioOnlyParams = {'cacheInterceptors'};

/// Named parameters of the `DefaultCacheManager({...})` constructor in the
/// file at [path], as `dart format` writes them: one per line, a long one
/// wrapped over several lines that end with the last one's comma.
Set<String> _constructorParams(String path) {
  final lines = File(path).readAsStringSync().split('\n');
  final start = lines.indexOf('  DefaultCacheManager({');
  expect(start, isNonNegative, reason: 'constructor header not found');
  final end = lines.indexWhere((line) => line.startsWith('  })'), start);
  expect(end, greaterThan(start), reason: 'constructor end not found');

  final params = <String>{};
  var param = '';
  for (final line in lines.sublist(start + 1, end)) {
    param += ' ${line.trim()}';
    if (!param.endsWith(',')) continue;
    final declaration = param.split('=').first.replaceAll(',', '').trim();
    params.add(declaration.split(RegExp(r'[\s.]')).last);
    param = '';
  }
  return params;
}

/// Reads the public configuration fields IO and web expose, so this file
/// fails to compile if the stub drops one.
List<Object?> _stubFields(stub.DefaultCacheManager manager) => [
      manager.stalePeriod,
      manager.maxNrOfCacheObjects,
      manager.connectionParameters,
    ];

class _NoopCacheInterceptor extends CacheInterceptor {}

Set<String> _ioParams() =>
    _constructorParams('lib/src/cache/default_cache_manager.dart');

void main() {
  test('stub constructor declares every IO constructor parameter', () {
    final stubParams =
        _constructorParams('lib/src/cache/default_cache_manager_stub.dart');

    final ioParams = _ioParams();

    expect(ioParams, contains('httpClientFactory'));
    expect(stubParams, containsAll(ioParams));
  });

  test('web constructor declares every IO parameter except cacheInterceptors',
      () {
    final webParams =
        _constructorParams('lib/src/cache/default_cache_manager_web.dart');

    final ioParams = _ioParams();

    expect(ioParams, containsAll(_ioOnlyParams));
    expect(webParams, containsAll(ioParams.difference(_ioOnlyParams)));
  });

  test('stub constructor accepts the public IO parameter types', () {
    const CacheDirectoryProvider provider = _tempDirectory;

    expect(
      () => _stubFields(
        stub.DefaultCacheManager(
          cleanupStrategy: const LruCleanupStrategy(),
          httpClientFactory: http.Client.new,
          cacheDirectoryProvider: provider,
          metadataDirectoryProvider: _tempDirectory,
          httpInterceptors: const <HttpInterceptor>[],
          cacheInterceptors: [_NoopCacheInterceptor()],
        ),
      ),
      throwsUnsupportedError,
    );
  });
}

Future<Directory> _tempDirectory() async => Directory.systemTemp;
