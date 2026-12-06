<p align="center">
  <img src="https://raw.githubusercontent.com/Erengun/flutter_cached_network_image_ce/develop/banner.svg" alt="cached_network_image_ce banner" width="100%" />
</p>

<p align="center">
  <a href="https://pub.dev/packages/cached_network_image_ce"><img src="https://img.shields.io/pub/v/cached_network_image_ce.svg?style=for-the-badge" alt="pub package"></a>
  <a href="https://fluttergems.dev/packages/cached_network_image_ce/"><img src="https://img.shields.io/badge/listed%20on-Flutter%20Gems-02569B?style=for-the-badge&logo=flutter&logoColor=white" alt="Listed on Flutter Gems"></a>
  <a href="https://github.com/Erengun/flutter_cached_network_image_ce/actions/workflows/ci.yaml"><img src="https://img.shields.io/github/actions/workflow/status/Erengun/flutter_cached_network_image_ce/ci.yaml?branch=develop&style=for-the-badge&label=CI" alt="CI status"></a>
  <a href="https://opensource.org/licenses/MIT"><img src="https://img.shields.io/badge/license-MIT-purple.svg?style=for-the-badge" alt="License: MIT"></a>
</p>

# Cached Network Image (Community Edition)

A Flutter library to show images from the internet and keep them in the cache directory.

This is the actively maintained, high-performance community fork of [`cached_network_image`](https://pub.dev/packages/cached_network_image), powered by `hive_ce` instead of `sqflite` for up to 8x faster cache reads and smoother scrolling.

For the full pitch, architecture diagram, benchmarks, and package comparison table, see the [repo README](https://github.com/Erengun/flutter_cached_network_image_ce#readme). This page is the complete API reference.

---

## Why this fork exists

The original `cached_network_image` package by Baseflow is a titan in the Flutter ecosystem, used by millions. However, it has been effectively unmaintained since August 2024, leaving over 300 issues unresolved, including critical memory leaks and scroll performance bugs.

As the Flutter ecosystem evolved, the original architecture began to show its age. It relied on `sqflite` for cache management: a heavy, SQL-based solution that requires platform channels to communicate with native code. For a simple task like "checking if an image exists," this overhead caused UI jank in heavy lists.

We created the Community Edition (`_ce`) to fix this. We didn't just fork it to merge dependabot PRs. We re-engineered the caching layer.

### The architectural shift: SQLite vs. Hive

We replaced the heavy `sqflite` dependency with **[`hive_ce`](https://pub.dev/packages/hive_ce)**.

* **Old way (`sqflite`):** serialized data → Platform Channel → Java/Obj-C → SQLite → Disk. Slow, blocking.
* **New way (`hive_ce`):** Dart Memory → Direct Disk Access. Instant, non-blocking.

The result: zero-jank scrolling.

### Benchmarks

We benchmarked the cache metadata operations (checking, writing, and deleting cache entries) on an iPhone Simulator. The results speak for themselves:

| Operation | Payload Size | Original (`sqflite`) | **CE (`hive_ce`)** | **Improvement** |
| :--- | :--- | :--- | :--- | :--- |
| **Read (Hit Check)** | 10 KB | 16 ms | **2 ms** | **8.00x faster** |
| **Write (New Image)** | 10 KB | 116 ms | **29 ms** | **4.00x faster** |
| **Delete (Cleanup)** | 10 KB | 55 ms | **19 ms** | **2.89x faster** |
| **Read (Large)** | 1 MB | 8 ms | **1 ms** | **8.00x faster** |

*Note: "Read" is the most critical operation for scrolling performance, as every list item checks the cache before rendering.*

---

## Features

It's a drop-in replacement, about 99% API compatible with the original package. Cache lookups go through `hive_ce`, so they're fast and non-blocking. Unlike the original package, it caches images fully and persistently on the web via IndexedDB, and avoids RAM spikes by decoding at native image sizes instead of full resolution. HTTP and cache interceptor chains let you add auth headers, inject synthetic responses, or skip caching selectively, all without forking the package. It's still getting regular updates and bug fixes too.

## Installation

Install with:

```sh
flutter pub add cached_network_image_ce
```

## How to use

The API is identical to the original package. You can use `CachedNetworkImage` directly or via `ImageProvider`. Both approaches are fully supported with persistent IndexedDB caching on the web platform out of the box.

### Basic Usage with Placeholder

```dart
import 'package:cached_network_image_ce/cached_network_image.dart';

CachedNetworkImage(
  imageUrl: 'https://via.placeholder.com/350x150',
  placeholder: (context, url) => CircularProgressIndicator(),
  errorWidget: (context, url, error) => Icon(Icons.error),
),
```

### With Progress Indicator

```dart
CachedNetworkImage(
  imageUrl: 'https://via.placeholder.com/350x150',
  progressIndicatorBuilder: (context, url, downloadProgress) =>
      CircularProgressIndicator(value: downloadProgress.progress),
  errorWidget: (context, url, error) => Icon(Icons.error),
),
```

### Advanced Usage (ImageBuilder)

Use this when you need an `ImageProvider` for things like `DecorationImage`:

```dart
CachedNetworkImage(
  imageUrl: 'https://via.placeholder.com/200x150',
  imageBuilder: (context, imageProvider) => Container(
    decoration: BoxDecoration(
      image: DecorationImage(
        image: imageProvider,
        fit: BoxFit.cover,
        colorFilter: ColorFilter.mode(Colors.red, BlendMode.colorBurn),
      ),
    ),
  ),
  placeholder: (context, url) => CircularProgressIndicator(),
  errorWidget: (context, url, error) => Icon(Icons.error),
),
```

### Direct ImageProvider Usage

```dart
Image(image: CachedNetworkImageProvider(url))
```

### Network Timeouts (DefaultCacheManager)

You can configure network timeouts at the cache manager level using
`ConnectionParameters`.

```dart
final cacheManager = DefaultCacheManager(
  connectionParameters: ConnectionParameters(
    connectionTimeout: const Duration(seconds: 10),
    requestTimeout: const Duration(seconds: 30),
  ),
);

CachedNetworkImage(
  imageUrl: 'https://example.com/image.jpg',
  cacheManager: cacheManager,
  errorBuilder: (context, url, error) => const Icon(Icons.error),
)
```

Timeout behavior:

* `connectionTimeout`: max time waiting for response headers.
* `requestTimeout`: inactivity timeout while streaming response bytes.

Both fields are optional and nullable. If `connectionParameters` is not
provided, existing behavior is preserved (no timeout is applied).

On Flutter Web, timeout settings apply when using
`ImageRenderMethodForWeb.HttpGet`. The `HtmlImage` render method uses the
browser image pipeline and bypasses the cache manager HTTP path.

### Cache and Metadata Directories

On native IO targets, cached image files and Hive metadata can use separate
base directories.

```dart
final cacheManager = DefaultCacheManager(
  cacheDirectoryProvider: getTemporaryDirectory,
  metadataDirectoryProvider: getApplicationSupportDirectory,
);
```

If `metadataDirectoryProvider` is omitted, metadata stays under the cache
directory:

```text
<cacheBase>/cached_network_image_ce/
<cacheBase>/cached_network_image_ce/hive/
```

### Deferred and Access-Based Cleanup

Cleanup can be deferred until application-specific startup work has finished.
`maxIdleDuration` bases retention on the last write or cache access, while
`validTill` continues to control network revalidation.

```dart
final cacheManager = DefaultCacheManager(
  maxNrOfCacheObjects: 2000,
  cleanupStrategy: const LruCleanupStrategy(),
  maxIdleDuration: const Duration(days: 7),
  cleanupOnInitialize: false,
);

// After the app's initial cache revalidation has settled:
await cacheManager.startCleanup();
```

`cleanupOnInitialize` controls the startup sweep only. Runtime capacity sweeps
are opt-in: `startCleanup()` enables them for the manager's remaining lifetime
and waits for one sweep. Concurrent calls share an in-flight sweep. Once
enabled, stores that exceed `maxNrOfCacheObjects` schedule one coalesced
background sweep. Entries handed to callers remain protected for 30 seconds;
if that temporarily prevents enough evictions, stores share a retry scheduled
for the earliest protection expiry. Capacity eviction follows the configured
`cleanupStrategy`.

When `maxIdleDuration` is omitted, cleanup retains the existing behavior and
removes entries whose `validTill` is in the past. With idle retention enabled,
entries are removed when `now - effectiveTouchedAt >= maxIdleDuration`.
Native metadata written before access timestamps were introduced falls back to
`validTill`. Legacy web entries are treated as oldest because earlier web
versions never recorded access timestamps. No cache migration is required.

**Web Platform Headers Support:** Custom headers (like `Authorization`) are
only supported with `ImageRenderMethodForWeb.HttpGet`. The default
`HtmlImage` render method does not support custom headers. If you need to
send headers to authenticate image requests on Web, you must explicitly set:

```dart
CachedNetworkImage(
  imageUrl: 'https://api.example.com/image.jpg',
  httpHeaders: {'Authorization': 'Bearer token'},
  imageRenderMethodForWeb: ImageRenderMethodForWeb.HttpGet,
),
```

Note: Using `HttpGet` on Web disables the browser's default image caching
mechanisms, so images are cached via the `cache_manager` instead.

### Limiting Cache Size

`maxCacheSizeInBytes` caps the cache by total bytes, in addition to
`maxNrOfCacheObjects`.

```dart
final cacheManager = DefaultCacheManager(
  maxCacheSizeInBytes: 100 * 1024 * 1024,
);
```

The limit is enforced when an entry is stored, and during the startup sweep
(or at `startCleanup()` when cleanup is deferred with
`cleanupOnInitialize: false`). Entries are evicted in `cleanupStrategy` order
until the cache fits.

The limit is soft. Entries handed to callers stay protected for 30 seconds,
so the cache can briefly exceed the limit. A retry runs once that protection
expires.

An image larger than the limit is shown but not cached. On IO it is delivered
from a temporary file, which later cleanup sweeps or `emptyCache()` delete. On
Web it is delivered from memory and not kept after use.

Sizes come from the stored metadata, so `getCacheSize()` on IO, which reads
the files on disk, can differ slightly.

### Cache Size

`getCacheSize()` returns the total size in bytes of the images the cache
manager has stored, or `0` when the cache is empty. Flutter's in-memory
`ImageCache` is not counted.

Call it on the manager your images use. By default that is the shared
`CachedNetworkImageProvider.defaultCacheManager`. Don't create a new
`DefaultCacheManager()` just to read the size: it opens a second handle on the
same cache files.

```dart
final manager = CachedNetworkImageProvider.defaultCacheManager;
if (manager is DefaultCacheManager) {
  final int sizeInBytes = await manager.getCacheSize();
}
```

If you pass your own `DefaultCacheManager` instance to the widgets, call
`getCacheSize()` on that instance instead. A custom `BaseCacheManager`
implementation does not have `getCacheSize()`.

On Web, only images loaded with `ImageRenderMethodForWeb.HttpGet` go through
the cache manager. Images shown with the default `HtmlImage` are cached by the
browser and are not counted.

### HTTP Interceptors

Intercept and modify HTTP requests, responses, and errors before they reach the cache layer.
Useful for adding auth headers, logging, retrying, or short-circuiting with a synthetic response.
Available on every platform. On web they run only with `ImageRenderMethodForWeb.HttpGet`;
`HtmlImage` lets the browser load the image and bypasses the cache manager.

```dart
import 'package:cached_network_image_ce/cached_network_image.dart';

class AuthInterceptor extends HttpInterceptor {
  final String token;
  const AuthInterceptor(this.token);

  @override
  void onRequest(HttpRequestData request, HttpRequestHandler handler) {
    request.headers['Authorization'] = 'Bearer $token';
    handler.next(request); // pass (possibly mutated) request to next interceptor
  }
}

final manager = DefaultCacheManager(
  httpInterceptors: [AuthInterceptor('my-token')],
);
```

Each hook must call exactly one of `handler.next`, `handler.resolve`, or `handler.reject`; `onError`
may call `handler.retry()` instead. Failing to call any will stall the pipeline permanently.

| Hook | Trigger | Handler methods |
| :--- | :--- | :--- |
| `onRequest` | Before HTTP call | `next(request)` · `resolve(response)` · `reject(error)` |
| `onResponse` | After HTTP response received | `next(response)` · `resolve(response)` · `reject(error)` |
| `onError` | Sending, the status check, reading the body, or storing the file failed | `next(error, st)` · `resolve(response)` · `reject(error)` · `retry([request])` |

In `onError`, `handler.request`, `handler.originalUrl` and `handler.retryCount` describe the failed
attempt. `handler.retry()` sends the request again; a new failure comes back to `onError` with
`retryCount` one higher.

Failures while reading or storing a synthetic response, one passed to `resolve` in `onRequest` or
`onError`, do not reach `onError`; they go to the caller.

#### Retrying failed downloads

`RetryInterceptor` retries network errors, timeouts, and HTTP 408, 429 and 5xx with exponential backoff:

```dart
final manager = DefaultCacheManager(
  httpInterceptors: [
    RetryInterceptor(
      maxAttempts: 3, // requests per download, the first one included
      retryDelay: const Duration(seconds: 1), // doubles for each later retry
      maxConcurrentRetries: 3, // across all downloads
      resetAfter: const Duration(minutes: 1),
    ),
  ],
);
```

`maxConcurrentRetries` keeps an image-heavy list from retrying every failed image at once when the
network comes back. A retry holds its slot until its response arrives or it fails. A download stops
retrying once its stream is canceled (for example, the image scrolled away) or the cache manager is
disposed. Set `ConnectionParameters.connectionTimeout` too, or a retry that hangs while connecting
holds its slot until the OS gives up. With `resetAfter`, once a URL has used up its attempts, later downloads of it fail
without retrying until that time has passed or a download of it succeeds. If an earlier interceptor
rewrites the URL, only the time ends the wait. Pass `retryIf` to choose
which errors are retried. Put `RetryInterceptor` last in `httpInterceptors`.

### Cache Interceptors

Intercept cache hit, miss, and store events to control how entries are read from and written to
the cache index. On web, cache and HTTP interceptors run only with
`ImageRenderMethodForWeb.HttpGet`; `HtmlImage` lets the browser load the image.

```dart
import 'package:cached_network_image_ce/cached_network_image.dart';

// Reject storage for specific URLs (e.g. private/sensitive images).
class PrivateImageInterceptor extends CacheInterceptor {
  @override
  void onStore(CacheStoreData data, CacheStoreHandler handler) {
    if (data.url.contains('/private/')) {
      handler.reject(); // skip writing to Hive; file is delivered then deleted
    } else {
      handler.next(data);
    }
  }
}

final manager = DefaultCacheManager(
  cacheInterceptors: [PrivateImageInterceptor()],
);
```

| Hook | Trigger | Handler methods |
| :--- | :--- | :--- |
| `onHit` | Cached entry found and valid | `next(data)` · `resolve(fileInfo)` · `reject` (force re-download) |
| `onMiss` | No cached entry found | `next(data)` · `resolve(fileInfo)` (skip download entirely) |
| `onStore` | After download, before writing metadata | `next(data)` · `reject` (skip persisting; cache file deleted) |

When `onStore` rejects, the downloaded file is copied to a system-temp location, the
cache-directory copy is deleted (no orphan), and the temp copy is yielded to the caller for
this request only. With `maxWidth` or `maxHeight`, a rejected download is delivered at its
original size and is not cached under the resized key either.

`getImageFile` with `maxWidth` or `maxHeight` keeps the image under a separate resized key; a
cache hit on that key does not run `onHit`. `CacheStoreData.file` is for inspection: on web it
is an in-memory file and changes to it are not stored.

### Pre-caching Images

Download and cache images before they appear on screen, so navigation
feels instant. `preCache` reuses the same cache manager and key logic as
the widget.

```dart
// Warm the cache ahead of time (e.g. in initState or a splash screen).
await CachedNetworkImage.preCache(
  imageUrl: 'https://example.com/hero.jpg',
);

// Later, the widget loads from cache with no network wait.
CachedNetworkImage(imageUrl: 'https://example.com/hero.jpg')
```

All parameters are optional except `imageUrl`:

```dart
await CachedNetworkImage.preCache(
  imageUrl: 'https://example.com/hero.jpg',
  cacheKey: 'hero',
  headers: {'Authorization': 'Bearer token'},
  cacheManager: myCustomCacheManager,
  maxWidthDiskCache: 800,
  maxHeightDiskCache: 600,
  timeout: const Duration(seconds: 10),
);
```

Returns a `FileInfo` with the cached file path, expiry, and source. Waits
for an expired cache entry to finish refreshing before returning, and
throws a `StateError` instead of returning a stale file if that refresh
fails. `timeout`, if given, throws a `TimeoutException` when exceeded but
does not cancel the underlying download. `maxWidthDiskCache` /
`maxHeightDiskCache` throw an `ArgumentError` when `cacheManager` isn't an
`ImageCacheManager`.

### Animated Images (GIF)

Set `animate: false` to show only the first frame of a multi-frame image.
The remaining frames are never decoded.

```dart
CachedNetworkImage(
  imageUrl: 'https://example.com/animation.gif',
  animate: false,
)
```

Only the frame callbacks and the `getNextFrame()` calls for the remaining
frames are skipped. The whole file is still downloaded, cached, read back
and decoded into a codec, so `animate: false` is not a way to save bandwidth
or memory on large GIFs.

`animate` is part of the image provider key, so toggling it at runtime
resolves a different image stream. The widget paints nothing while that
stream resolves, and which frame it starts on depends on whether its key is
still held by the `ImageCache` — an animation that played before is likely
to resume where it left off rather than restart. To pause and resume in
place without changing the key, wrap the widget in a `TickerMode` instead:

```dart
TickerMode(
  enabled: !paused,
  child: CachedNetworkImage(imageUrl: 'https://example.com/animation.gif'),
)
```

`MediaQueryData.disableAnimations` pauses animated images the same way.
Both need Flutter 3.41 or newer to show the first frame when the image
loads while already paused ([flutter/flutter#176492](https://github.com/flutter/flutter/pull/176492));
on older versions a widget that mounts paused stays blank until it resumes.
`animate: false` has no such requirement and works on every supported
Flutter version.

On the web this only applies to `ImageRenderMethodForWeb.HttpGet`. The
default, `HtmlImage`, decodes through an `<img>` element whose codec reports
a single frame (`HtmlImageElementCodec.frameCount => 1` in the Flutter web
engine), so animated images never play there and there is nothing for
`animate` or `TickerMode` to stop:

```dart
CachedNetworkImage(
  imageUrl: 'https://example.com/animation.gif',
  imageRenderMethodForWeb: ImageRenderMethodForWeb.HttpGet,
)
```

If you need full playback control (play, pause, seek), read the bytes from
the cache manager yourself (`DefaultCacheManager().getFileStream(url)`, or
`DefaultCacheManagerWeb` on the web) and hand them to a package such as
`gif_view`. `CachedNetworkImageProvider` cannot do this: every load path it
offers returns an `ImageStreamCompleter`, never the bytes.

### Unsupported Image Formats (SVG, JXL, AVIF, HEIC, ...)

Flutter's built-in image codec can't decode every format. SVG never works
(it's not a raster format), and some raster formats (JXL, AVIF, HEIC, ...) may
fail depending on platform/OS codec support. When `CachedNetworkImage` detects
SVG bytes, or the codec otherwise fails to decode the cached bytes, it throws
an `UnsupportedImageFormatException` instead of leaving you with an opaque
decode error. Use the `unsupportedImageBuilder` callback to render the raw
bytes with a format-specific package of your choice, for example
[`flutter_svg`](https://pub.dev/packages/flutter_svg) for SVG, or
[`flutter_avif`](https://pub.dev/packages/flutter_avif) for AVIF:

Before using `SvgPicture.memory`, add `flutter_svg` to `pubspec.yaml`
(`dependencies: flutter_svg: ^2.2.1`) and import
`package:flutter_svg/flutter_svg.dart`.

```dart
CachedNetworkImage(
  imageUrl: 'https://example.com/image.svg',
  unsupportedImageBuilder: (context, url, bytes) {
    // `bytes` are the already-cached file bytes.
    return SvgPicture.memory(bytes); // from flutter_svg
  },
  placeholder: (context, url) => CircularProgressIndicator(),
  errorWidget: (context, url, error) => Icon(Icons.error),
),
```

The image is still downloaded and cached normally; only the rendering
path is different. If `unsupportedImageBuilder` is not set, the error falls
through to `errorWidget` with an `UnsupportedImageFormatException`.

SVG is detected ahead of time, so its exception carries
`detectedFormat: 'svg'`. Any other codec decode failure (JXL, AVIF, HEIC, or a
genuinely corrupt file) is only caught once decoding is actually attempted, so
`detectedFormat` is `null` in that case. Check the bytes yourself (e.g. magic
numbers) if you need to distinguish which format/decoder to use inside
`unsupportedImageBuilder`.

**Web caveat:** this whole mechanism requires the raw cached bytes, so it only
works with `ImageRenderMethodForWeb.HttpGet`. The default `HtmlImage` render
method hands the URL straight to the browser's native image pipeline and never
has bytes to inspect, so a decode failure there falls straight through to
`errorBuilder`/`errorWidget` as a plain error, not an
`UnsupportedImageFormatException`.

## FAQ

**Q: Will I lose my users' existing cache if I migrate?**
A: Yes. Because we switched the storage engine from SQLite to Hive, the old cache files will be ignored. Users will re-download images once as they browse. This is a one-time migration cost for a permanent performance gain.

**Q: My app crashes/pauses on errors?**
A: In Debug mode, Flutter may pause on exceptions even if they are caught. This is expected behavior for network errors (404s). In Release mode, these are handled silently by the `errorWidget`.

**Q: Why is web caching slower or using Hive for image bytes?**
A: On Mobile & Desktop (IO), this package stores image bytes directly on the native file system and uses Hive *only* for metadata. The Web platform, however, lacks a native file system. So for web we use `hive_ce` to store both metadata and the actual image bytes in IndexedDB. Serializing large byte arrays in and out of IndexedDB introduces overhead that isn't present on IO.
*Alternative:* If persistent caching across sessions isn't critical for your web users, consider conditionally using the standard `Image.network` on the web, which relies on the browser's built-in memory/HTTP caching to achieve faster decoding.

## Contributing

We welcome contributions! If you want to help maintain this essential package, please check the [CONTRIBUTING.md](CONTRIBUTING.md).

## License

This project is licensed under the MIT License.
