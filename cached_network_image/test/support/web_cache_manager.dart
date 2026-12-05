import 'dart:io' as io;

import 'package:cached_network_image_ce/src/cache/default_cache_manager_web.dart';
import 'package:cached_network_image_ce/src/cache/interceptors/cache_interceptor.dart';
import 'package:cached_network_image_ce/src/cache/interceptors/http_interceptor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;

/// The web [DefaultCacheManager] on the VM, using the global [Hive].
///
/// Hive stores its boxes in [directory], or in a temp directory that is
/// removed when the test ends. Managers given the same [directory] share
/// their cache, as on one browser origin.
DefaultCacheManager webCacheManagerOnVm({
  required http.Client Function() httpClientFactory,
  List<HttpInterceptor> httpInterceptors = const [],
  List<CacheInterceptor> cacheInterceptors = const [],
  io.Directory? directory,
}) {
  var dir = directory;
  if (dir == null) {
    final temp =
        dir = io.Directory.systemTemp.createTempSync('web_cache_manager_');
    addTearDown(() {
      try {
        temp.deleteSync(recursive: true);
      } on Object catch (_) {}
    });
  }
  Hive.init(dir.path);
  addTearDown(Hive.close);
  return DefaultCacheManager(
    httpClientFactory: httpClientFactory,
    httpInterceptors: httpInterceptors,
    cacheInterceptors: cacheInterceptors,
    hiveInstance: Hive,
  );
}
