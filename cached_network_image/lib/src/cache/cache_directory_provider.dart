import 'dart:io' as io;

/// Signature for a function that returns a cache base directory.
///
/// On IO it defaults to `getTemporaryDirectory` when not specified. The web
/// cache manager accepts it but ignores it, since entries live in IndexedDB.
typedef CacheDirectoryProvider = Future<io.Directory> Function();
