import 'dart:io' as io;

/// Signature for a function that returns a cache base directory.
///
/// Defaults to `getTemporaryDirectory` when not specified.
typedef CacheDirectoryProvider = Future<io.Directory> Function();
