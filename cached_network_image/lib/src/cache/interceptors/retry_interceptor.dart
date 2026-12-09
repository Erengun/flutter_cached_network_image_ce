import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:cached_network_image_platform_interface_ce/cached_network_image_platform_interface_ce.dart';
import 'package:clock/clock.dart';
import 'package:http/http.dart' as http;

import 'http_interceptor.dart';
import 'socket_error.dart' if (dart.library.io) 'socket_error_io.dart';

/// Retries failed downloads with exponential backoff.
///
/// ```dart
/// DefaultCacheManager(
///   httpInterceptors: [
///     RetryInterceptor(
///       maxAttempts: 3,
///       retryDelay: const Duration(seconds: 1),
///       maxConcurrentRetries: 3,
///       resetAfter: const Duration(minutes: 1),
///     ),
///   ],
/// );
/// ```
///
/// Put it last in `httpInterceptors`, so other interceptors see each error
/// before it is retried and a retried request keeps their changes.
///
/// Retries stop once the cache manager's stream is canceled or the manager is
/// disposed. `CachedNetworkImage` does not cancel that stream when its widget
/// goes away, so a download it started keeps retrying until [maxAttempts].
final class RetryInterceptor extends HttpInterceptor {
  RetryInterceptor({
    this.maxAttempts = 3,
    this.retryDelay = const Duration(seconds: 1),
    this.maxConcurrentRetries,
    this.resetAfter,
    bool Function(Object error)? retryIf,
  })  : assert(maxAttempts >= 1, 'maxAttempts must be at least 1'),
        assert(
          maxConcurrentRetries == null || maxConcurrentRetries >= 1,
          'maxConcurrentRetries must be at least 1',
        ),
        retryIf = retryIf ?? defaultRetryIf;

  /// Requests sent per download in total, the first one included.
  final int maxAttempts;

  /// The wait before the first retry. It doubles for each later retry, up
  /// to 2^30 times this value.
  final Duration retryDelay;

  /// How many retries may run at once across all downloads, or null for no
  /// limit. A retry holds its slot until its response arrives or it fails, so
  /// set `ConnectionParameters.connectionTimeout` too, or a retry that hangs
  /// while connecting holds its slot until the OS gives up.
  final int? maxConcurrentRetries;

  /// Once a URL uses up its attempts, later downloads of it fail without
  /// retrying until this much time has passed or a download of it succeeds.
  /// If an earlier interceptor rewrites the URL, only the time ends the wait.
  /// Null means every download gets its own attempts.
  final Duration? resetAfter;

  /// Whether an error is worth retrying. Defaults to [defaultRetryIf].
  final bool Function(Object error) retryIf;

  /// Retries network errors, including socket and TLS errors, timeouts, and
  /// HTTP 408, 429 and 5xx.
  ///
  /// On web the browser reports a request it blocked, for example by CORS or
  /// mixed content, as the same `http.ClientException` as a network error,
  /// and hides the status of a cross-origin response without CORS headers.
  /// Such requests are retried up to [maxAttempts] although they cannot
  /// succeed. Pass a [retryIf] or set [resetAfter] to limit this.
  static bool defaultRetryIf(Object error) => switch (error) {
        http.ClientException() || TimeoutException() => true,
        HttpExceptionWithStatus(:final statusCode) =>
          statusCode == 408 || statusCode == 429 || statusCode >= 500,
        _ => isSocketError(error),
      };

  int _activeRetries = 0;
  final _waitingRetries = Queue<Completer<void>>();

  /// When each URL ran out of attempts, for [resetAfter].
  final _exhaustedAt = <String, DateTime>{};

  /// Cooling-down URLs that got a 200 response. The body can still fail, so
  /// the cooldown ends only when the next download of the URL starts without
  /// an error in between.
  final _pendingResets = <String>{};

  @override
  void onRequest(HttpRequestData request, HttpRequestHandler handler) {
    // If an earlier interceptor rewrote the URL, this never matches and the
    // cooldown ends after resetAfter instead.
    if (_pendingResets.remove(request.url)) _exhaustedAt.remove(request.url);
    handler.next(request);
  }

  @override
  void onResponse(HttpResponseData response, HttpResponseHandler handler) {
    final status = response.response.statusCode;
    if ((status == 200 || status == 202) &&
        _exhaustedAt.containsKey(response.originalUrl)) {
      _pendingResets.add(response.originalUrl);
    }
    handler.next(response);
  }

  @override
  void onError(Object error, StackTrace stackTrace, HttpErrorHandler handler) {
    _pendingResets.remove(handler.originalUrl);
    if (!retryIf(error) || _coolingDown(handler)) {
      handler.next(error, stackTrace);
      return;
    }
    if (handler.retryCount + 1 >= maxAttempts) {
      _markExhausted(handler.originalUrl);
      handler.next(error, stackTrace);
      return;
    }
    unawaited(_retry(handler));
  }

  Future<void> _retry(HttpErrorHandler handler) async {
    await Future<void>.delayed(retryDelay * (1 << min(handler.retryCount, 30)));
    await _acquireSlot();
    try {
      await handler.retry();
    } finally {
      _releaseSlot();
    }
  }

  bool _coolingDown(HttpErrorHandler handler) {
    // A download already retrying keeps its attempts.
    if (resetAfter == null || handler.retryCount > 0) return false;
    final exhaustedAt = _exhaustedAt[handler.originalUrl];
    if (exhaustedAt == null) return false;
    if (clock.now().difference(exhaustedAt) < resetAfter!) return true;
    _exhaustedAt.remove(handler.originalUrl);
    return false;
  }

  void _markExhausted(String url) {
    final resetAfter = this.resetAfter;
    if (resetAfter == null) return;
    final now = clock.now();
    _exhaustedAt
      ..removeWhere((_, at) => now.difference(at) >= resetAfter)
      ..[url] = now;
    _pendingResets.removeWhere((url) => !_exhaustedAt.containsKey(url));
  }

  Future<void> _acquireSlot() {
    final limit = maxConcurrentRetries;
    if (limit == null || _activeRetries < limit) {
      _activeRetries++;
      return Future.value();
    }
    final waiter = Completer<void>();
    _waitingRetries.add(waiter);
    return waiter.future;
  }

  void _releaseSlot() {
    if (_waitingRetries.isNotEmpty) {
      // Hand the slot straight to the next waiting retry.
      _waitingRetries.removeFirst().complete();
    } else {
      _activeRetries--;
    }
  }
}
