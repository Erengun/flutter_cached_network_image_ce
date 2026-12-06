import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

/// Mutable request data passed through the HTTP interceptor chain.
///
/// Interceptors may mutate [url] and [headers] in-place, or replace them
/// entirely before calling [HttpRequestHandler.next]. Once [next] is called,
/// further mutations to this object have no effect on subsequent interceptors —
/// the chain runner passes the value at the time [next] was called.
class HttpRequestData {
  HttpRequestData({required this.url, required this.headers});

  String url;
  Map<String, String> headers;
}

/// Immutable response data passed through the HTTP interceptor chain.
class HttpResponseData {
  const HttpResponseData({required this.response, required this.originalUrl});

  final http.StreamedResponse response;

  /// The URL of the original request that produced this response.
  ///
  /// This field is informational. Changing it does not affect how the response
  /// is stored in the cache — the original request URL is always used as the
  /// cache key and metadata URL.
  final String originalUrl;
}

/// Handler for [HttpInterceptor.onRequest].
///
/// Call exactly one of [next], [resolve], or [reject].
///
/// `.create()` is for internal use by the package only.
class HttpRequestHandler {
  @internal
  HttpRequestHandler.create(this._onNext, this._onResolve, this._onReject);

  final void Function(HttpRequestData) _onNext;
  final void Function(HttpResponseData) _onResolve;
  final void Function(Object, StackTrace?) _onReject;

  void next(HttpRequestData request) => _onNext(request);
  void resolve(HttpResponseData response) => _onResolve(response);
  void reject(Object error, [StackTrace? stackTrace]) =>
      _onReject(error, stackTrace);
}

/// Handler for [HttpInterceptor.onResponse].
///
/// Call [next] to pass the response to the next interceptor in the chain
/// (possibly replacing it with a different response), [resolve] to skip
/// all remaining interceptors and return this response immediately, or
/// [reject] to convert the response into an error.
///
/// A replacement response must not derive its body from the original
/// response's stream. Once the chain returns a different response instance,
/// the original body is canceled to release its connection, and reading a
/// stream derived from it throws a [StateError].
///
/// `.create()` is for internal use by the package only.
class HttpResponseHandler {
  @internal
  HttpResponseHandler.create(this._onNext, this._onResolve, this._onReject);

  final void Function(HttpResponseData) _onNext;
  final void Function(HttpResponseData) _onResolve;
  final void Function(Object, StackTrace?) _onReject;

  void next(HttpResponseData response) => _onNext(response);
  void resolve(HttpResponseData response) => _onResolve(response);
  void reject(Object error, [StackTrace? stackTrace]) =>
      _onReject(error, stackTrace);
}

/// Handler for [HttpInterceptor.onError].
///
/// Call exactly one of [next], [resolve], [reject], or [retry].
///
/// `.create()` is for internal use by the package only.
class HttpErrorHandler {
  @internal
  HttpErrorHandler.create(
    this._onNext,
    this._onResolve,
    this._onReject, {
    required this.request,
    required this.originalUrl,
    required Future<void> Function(HttpRequestData) onRetry,
    this.retryCount = 0,
  }) : _onRetry = onRetry;

  final void Function(Object, StackTrace) _onNext;
  final void Function(HttpResponseData) _onResolve;
  final void Function(Object, StackTrace?) _onReject;
  final Future<void> Function(HttpRequestData) _onRetry;

  /// The request that failed, as sent after the onRequest interceptors ran.
  final HttpRequestData request;

  /// The URL the download was started with. It is also the cache key's URL.
  final String originalUrl;

  /// How many times this download was already retried: 0 for the first
  /// attempt.
  final int retryCount;

  void next(Object error, StackTrace stackTrace) => _onNext(error, stackTrace);
  void resolve(HttpResponseData response) => _onResolve(response);
  void reject(Object error, [StackTrace? stackTrace]) =>
      _onReject(error, stackTrace);

  /// Sends [request] again, or the failed [request] when omitted.
  ///
  /// The onRequest interceptors do not run again. The response goes through
  /// the onResponse interceptors, and a new failure comes back to onError
  /// with [retryCount] one higher. Progress events never go back: the retry
  /// reports progress once it passes what earlier attempts reported.
  ///
  /// The returned future completes when the retried attempt settles: when
  /// its response arrives, before the onResponse interceptors run, or before
  /// its error reaches onError.
  ///
  /// The request is not sent if the download's listener has canceled or the
  /// cache manager was disposed since the download started; the original
  /// error is passed to the caller instead.
  Future<void> retry([HttpRequestData? request]) =>
      _onRetry(request ?? this.request);
}

/// Abstract interceptor for HTTP requests and responses.
///
/// Override any hook you need; all default to passing through unchanged.
///
/// Each hook receives a typed data object and a handler. You MUST call
/// exactly one of [handler.next], [handler.resolve], or [handler.reject]:
/// - [next]: pass (possibly mutated) data to the next interceptor
/// - [resolve]: short-circuit the chain with a synthetic response
/// - [reject]: short-circuit the chain with an error
///
/// In [onError] you may call [HttpErrorHandler.retry] instead, to send the
/// request again.
///
/// Each hook MUST call exactly one of [handler.next], [handler.resolve], or
/// [handler.reject], or in [onError] [HttpErrorHandler.retry]. Failing to call
/// any method will permanently stall the request pipeline.
abstract class HttpInterceptor {
  const HttpInterceptor();

  void onRequest(HttpRequestData request, HttpRequestHandler handler) =>
      handler.next(request);

  void onResponse(HttpResponseData response, HttpResponseHandler handler) =>
      handler.next(response);

  void onError(
    Object error,
    StackTrace stackTrace,
    HttpErrorHandler handler,
  ) =>
      handler.next(error, stackTrace);
}
