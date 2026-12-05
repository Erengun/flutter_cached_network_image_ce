import 'dart:io' as io;

import 'package:cached_network_image_ce/src/cache/default_cache_manager_web.dart';
import 'package:cached_network_image_ce/src/cache/interceptors/http_interceptor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;

/// The web [DefaultCacheManager] on the VM. It uses the global [Hive],
/// pointed at a temp directory that is removed when the test ends.
DefaultCacheManager webCacheManagerOnVm({
  required http.Client Function() httpClientFactory,
  required List<HttpInterceptor> httpInterceptors,
}) {
  final dir = io.Directory.systemTemp.createTempSync('web_cache_manager_');
  Hive.init(dir.path);
  addTearDown(() async {
    await Hive.close();
    try {
      dir.deleteSync(recursive: true);
    } on Object catch (_) {}
  });
  return DefaultCacheManager(
    httpClientFactory: httpClientFactory,
    httpInterceptors: httpInterceptors,
    hiveInstance: Hive,
  );
}
