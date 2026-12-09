import 'dart:async';

import 'package:cached_network_image_platform_interface_ce/cached_network_image_platform_interface_ce.dart';
import 'package:http/http.dart' as http;

/// Wraps a response so the cache manager can tell whether anyone read its
/// body, whatever response object the interceptors pass on.
final class TrackedResponseBody {
  TrackedResponseBody(http.StreamedResponse original)
      : _source = original.stream {
    final body = _ListenTrackingStream(this);
    // Keeps the final URL after redirects, which the http clients report.
    response = original is http.BaseResponseWithUrl
        ? _StreamedResponseWithUrl(
            body,
            original.statusCode,
            url: (original as http.BaseResponseWithUrl).url,
            contentLength: original.contentLength,
            request: original.request,
            headers: original.headers,
            isRedirect: original.isRedirect,
            persistentConnection: original.persistentConnection,
            reasonPhrase: original.reasonPhrase,
          )
        : http.StreamedResponse(
            body,
            original.statusCode,
            contentLength: original.contentLength,
            request: original.request,
            headers: original.headers,
            isRedirect: original.isRedirect,
            persistentConnection: original.persistentConnection,
            reasonPhrase: original.reasonPhrase,
          );
  }

  final Stream<List<int>> _source;
  bool _read = false;

  /// The response to hand to interceptors and response processing.
  late final http.StreamedResponse response;

  /// Cancels the body if nobody has read it, to free its connection.
  Future<void> cancelIfUnread() async {
    if (_read) return;
    _read = true;
    await cancelResponseBody(_source);
  }
}

/// A [http.StreamedResponse] that keeps the final URL after redirects.
final class _StreamedResponseWithUrl extends http.StreamedResponse
    implements http.BaseResponseWithUrl {
  _StreamedResponseWithUrl(
    super.stream,
    super.statusCode, {
    required this.url,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.persistentConnection,
    super.reasonPhrase,
  });

  @override
  final Uri url;
}

final class _ListenTrackingStream extends Stream<List<int>> {
  _ListenTrackingStream(this._body);

  final TrackedResponseBody _body;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    _body._read = true;
    return _body._source.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}

/// Cancels [body] without reading it.
///
/// A failure is logged rather than thrown, so it never replaces the error
/// the caller is about to receive.
Future<void> cancelResponseBody(Stream<List<int>> body) async {
  try {
    final subscription = body.listen(
      null,
      onError: (Object _, StackTrace __) {},
    );
    await subscription.cancel();
  } on StateError catch (_) {
    // Someone already read the single-subscription body.
  } on Object catch (e) {
    cacheLogger.log(
      'CacheManager: Failed to cancel a response body: $e',
      CacheManagerLogLevel.warning,
    );
  }
}
