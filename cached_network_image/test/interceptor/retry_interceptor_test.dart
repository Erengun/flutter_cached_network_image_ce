import 'dart:async';
import 'dart:io' as io;

import 'package:cached_network_image_ce/src/cache/default_cache_manager.dart';
import 'package:cached_network_image_ce/src/cache/interceptors/http_interceptor.dart';
import 'package:cached_network_image_ce/src/cache/interceptors/retry_interceptor.dart';
import 'package:cached_network_image_platform_interface_ce/cached_network_image_platform_interface_ce.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

import '../image_data.dart';
import '../support/web_cache_manager.dart';

const _url = 'https://example.com/a.png';

/// A fake [HttpErrorHandler] that records what the interceptor did.
final class _Probe {
  _Probe({int retryCount = 0, String url = _url}) {
    handler = HttpErrorHandler.create(
      (_, __) => nexts++,
      (_) {},
      (_, __) {},
      request: HttpRequestData(url: url, headers: {}),
      originalUrl: url,
      retryCount: retryCount,
      onRetry: (_) {
        final done = Completer<void>();
        retries.add(done);
        return done.future;
      },
    );
  }

  late final HttpErrorHandler handler;
  int nexts = 0;
  final retries = <Completer<void>>[];
}

final _transient = http.ClientException('connection reset');

void _fail(RetryInterceptor interceptor, _Probe probe, [Object? error]) =>
    interceptor.onError(error ?? _transient, StackTrace.current, probe.handler);

void _start(RetryInterceptor interceptor, {String url = _url}) =>
    interceptor.onRequest(
      HttpRequestData(url: url, headers: {}),
      HttpRequestHandler.create((_) {}, (_) {}, (_, __) {}),
    );

void _succeed(RetryInterceptor interceptor, {String url = _url}) =>
    interceptor.onResponse(
      HttpResponseData(
        response: http.StreamedResponse(const Stream.empty(), 200),
        originalUrl: url,
      ),
      HttpResponseHandler.create((_) {}, (_) {}, (_, __) {}),
    );

void main() {
  group('RetryInterceptor.defaultRetryIf', () {
    test('retries network errors, timeouts, 408, 429 and 5xx', () {
      expect(RetryInterceptor.defaultRetryIf(_transient), isTrue);
      expect(RetryInterceptor.defaultRetryIf(TimeoutException('slow')), isTrue);
      // IOClient passes these through unwrapped when a body read fails.
      expect(
        RetryInterceptor.defaultRetryIf(
          const io.SocketException('Connection reset by peer'),
        ),
        isTrue,
      );
      expect(
        RetryInterceptor.defaultRetryIf(const io.HandshakeException('bad')),
        isTrue,
      );
      for (final status in [408, 429, 500, 502, 503, 504]) {
        expect(
          RetryInterceptor.defaultRetryIf(
            HttpExceptionWithStatus(status, 'status $status'),
          ),
          isTrue,
          reason: '$status',
        );
      }
    });

    test('does not retry other client errors or unknown errors', () {
      for (final status in [400, 401, 403, 404, 410]) {
        expect(
          RetryInterceptor.defaultRetryIf(
            HttpExceptionWithStatus(status, 'status $status'),
          ),
          isFalse,
          reason: '$status',
        );
      }
      expect(RetryInterceptor.defaultRetryIf(StateError('bug')), isFalse);
    });
  });

  group('RetryInterceptor attempts and backoff', () {
    test('passes errors on once maxAttempts is reached', () {
      fakeAsync((async) {
        final interceptor = RetryInterceptor(maxAttempts: 3);

        final last = _Probe(retryCount: 2);
        _fail(interceptor, last);
        async.flushTimers();

        expect(last.nexts, 1);
        expect(last.retries, isEmpty);
      });
    });

    test('passes non-retryable errors on without retrying', () {
      fakeAsync((async) {
        final interceptor = RetryInterceptor();
        final probe = _Probe();
        _fail(
            interceptor, probe, const HttpExceptionWithStatus(404, 'missing'));
        async.flushTimers();

        expect(probe.nexts, 1);
        expect(probe.retries, isEmpty);
      });
    });

    test('uses retryIf instead of the default when given', () {
      fakeAsync((async) {
        final interceptor = RetryInterceptor(
          retryDelay: Duration.zero,
          retryIf: (error) => error is HttpExceptionWithStatus,
        );
        final notFound = _Probe();
        _fail(interceptor, notFound,
            const HttpExceptionWithStatus(404, 'missing'));
        final network = _Probe();
        _fail(interceptor, network);
        async.flushTimers();

        expect(notFound.retries, hasLength(1));
        expect(network.nexts, 1);
      });
    });

    test('waits retryDelay doubled for each earlier retry', () {
      fakeAsync((async) {
        final interceptor = RetryInterceptor(
          maxAttempts: 5,
          retryDelay: const Duration(milliseconds: 100),
        );
        final first = _Probe();
        final third = _Probe(retryCount: 2);
        _fail(interceptor, first);
        _fail(interceptor, third);

        async.elapse(const Duration(milliseconds: 99));
        expect(first.retries, isEmpty);
        async.elapse(const Duration(milliseconds: 1));
        expect(first.retries, hasLength(1));

        async.elapse(const Duration(milliseconds: 299));
        expect(third.retries, isEmpty);
        async.elapse(const Duration(milliseconds: 1));
        expect(third.retries, hasLength(1));
      });
    });

    test('caps the backoff at 2^30 times retryDelay', () {
      fakeAsync((async) {
        final interceptor = RetryInterceptor(
          maxAttempts: 100,
          retryDelay: const Duration(microseconds: 1),
        );
        final late = _Probe(retryCount: 63);
        _fail(interceptor, late);

        async.elapse(const Duration(microseconds: (1 << 30) - 1));
        expect(late.retries, isEmpty);
        async.elapse(const Duration(microseconds: 1));
        expect(late.retries, hasLength(1));
      });
    });
  });

  group('RetryInterceptor.maxConcurrentRetries', () {
    test('runs at most maxConcurrentRetries retries at once', () {
      fakeAsync((async) {
        final interceptor = RetryInterceptor(
          retryDelay: Duration.zero,
          maxConcurrentRetries: 2,
        );
        final probes = List.generate(5, (_) => _Probe());
        for (final probe in probes) {
          _fail(interceptor, probe);
        }
        async.flushTimers();

        int started() => probes.where((p) => p.retries.isNotEmpty).length;
        expect(started(), 2);

        probes
            .firstWhere((p) => p.retries.isNotEmpty)
            .retries
            .single
            .complete();
        async.flushMicrotasks();
        expect(started(), 3);

        for (final probe in probes) {
          for (final done in probe.retries) {
            if (!done.isCompleted) done.complete();
          }
        }
        async.flushMicrotasks();
        expect(started(), 5);
      });
    });

    test('rejects a limit below 1', () {
      expect(
        () => RetryInterceptor(maxConcurrentRetries: 0),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => RetryInterceptor(maxAttempts: 0),
        throwsA(isA<AssertionError>()),
      );
    });
  });

  group('RetryInterceptor.resetAfter', () {
    test('skips retries for a url whose retries ran out until resetAfter', () {
      fakeAsync((async) {
        final interceptor = RetryInterceptor(
          maxAttempts: 2,
          retryDelay: Duration.zero,
          resetAfter: const Duration(minutes: 1),
        );
        _fail(interceptor, _Probe(retryCount: 1)); // retries ran out

        final during = _Probe();
        _fail(interceptor, during);
        async.flushTimers();
        expect(during.retries, isEmpty);
        expect(during.nexts, 1);

        final otherUrl = _Probe(url: 'https://example.com/b.png');
        _fail(interceptor, otherUrl);
        async.flushTimers();
        expect(otherUrl.retries, hasLength(1));

        async.elapse(const Duration(minutes: 1));
        final after = _Probe();
        _fail(interceptor, after);
        async.flushTimers();
        expect(after.retries, hasLength(1));
      });
    });

    test('a successful download resets the url for the next download', () {
      fakeAsync((async) {
        final interceptor = RetryInterceptor(
          maxAttempts: 2,
          retryDelay: Duration.zero,
          resetAfter: const Duration(minutes: 1),
        );
        _fail(interceptor, _Probe(retryCount: 1));
        _succeed(interceptor);

        _start(interceptor);
        final next = _Probe();
        _fail(interceptor, next);
        async.flushTimers();
        expect(next.retries, hasLength(1));
      });
    });

    test('a 200 response whose body then fails keeps the cooldown', () {
      fakeAsync((async) {
        final interceptor = RetryInterceptor(
          maxAttempts: 2,
          retryDelay: Duration.zero,
          resetAfter: const Duration(minutes: 1),
        );
        _fail(interceptor, _Probe(retryCount: 1));

        _start(interceptor);
        _succeed(interceptor); // headers arrive
        final bodyFailure = _Probe();
        _fail(interceptor, bodyFailure); // then the body drops
        async.flushTimers();
        expect(bodyFailure.retries, isEmpty);

        _start(interceptor);
        final next = _Probe();
        _fail(interceptor, next);
        async.flushTimers();
        expect(next.retries, isEmpty);
      });
    });

    test('without resetAfter every download gets its own retries', () {
      fakeAsync((async) {
        final interceptor =
            RetryInterceptor(maxAttempts: 2, retryDelay: Duration.zero);
        _fail(interceptor, _Probe(retryCount: 1));

        final next = _Probe();
        _fail(interceptor, next);
        async.flushTimers();
        expect(next.retries, hasLength(1));
      });
    });
  });

  group('RetryInterceptor with DefaultCacheManager', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    late io.Directory tempDir;

    setUpAll(() {
      tempDir = io.Directory.systemTemp.createTempSync('retry_interceptor_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async =>
            call.method == 'getTemporaryDirectory' ? tempDir.path : null,
      );
    });

    tearDownAll(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        null,
      );
      try {
        tempDir.deleteSync(recursive: true);
      } on Object catch (_) {}
    });

    Future<io.File> fetch(ImageCacheManager manager, String url) async {
      await for (final response in manager.getFileStream(url)) {
        if (response is FileInfo) return response.file;
      }
      throw StateError('No FileInfo in stream');
    }

    for (final (platform, createManager) in <(
      String,
      ImageCacheManager Function({
        required http.Client Function() httpClientFactory,
        required List<HttpInterceptor> httpInterceptors,
      })
    )>[
      ('IO', DefaultCacheManager.new),
      ('web', webCacheManagerOnVm),
    ]) {
      group(platform, () {
        ImageCacheManager managerFor(
          http.Client client,
          RetryInterceptor interceptor,
        ) {
          final manager = createManager(
            httpClientFactory: () => client,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);
          return manager;
        }

        test('recovers from transient failures', () async {
          var sends = 0;
          final client = http_testing.MockClient((_) async {
            sends++;
            if (sends == 1) throw http.ClientException('offline');
            if (sends == 2) return http.Response('busy', 503);
            return http.Response.bytes(kTransparentImage, 200);
          });
          final manager = managerFor(
            client,
            RetryInterceptor(retryDelay: const Duration(milliseconds: 1)),
          );

          final file = await fetch(manager, 'https://example.com/r1.png');

          expect(sends, 3);
          expect(await file.readAsBytes(), kTransparentImage);
        });

        test('sends maxAttempts requests in total, then fails', () async {
          var sends = 0;
          final client = http_testing.MockClient((_) async {
            sends++;
            throw http.ClientException('offline');
          });
          final manager = managerFor(
            client,
            RetryInterceptor(retryDelay: const Duration(milliseconds: 1)),
          );

          await expectLater(
            fetch(manager, 'https://example.com/r2.png'),
            throwsA(isA<http.ClientException>()),
          );
          expect(sends, 3);
        });

        test('maxConcurrentRetries limits retries in flight across downloads',
            () async {
          final sendsByUrl = <String, int>{};
          var retriesInFlight = 0;
          var peakRetriesInFlight = 0;
          final client = http_testing.MockClient((request) async {
            final url = request.url.toString();
            final send = sendsByUrl[url] = (sendsByUrl[url] ?? 0) + 1;
            final isRetry = send > 1;
            if (isRetry) {
              retriesInFlight++;
              if (retriesInFlight > peakRetriesInFlight) {
                peakRetriesInFlight = retriesInFlight;
              }
            }
            await Future<void>.delayed(const Duration(milliseconds: 5));
            if (isRetry) retriesInFlight--;
            if (send <= 2) throw http.ClientException('offline');
            return http.Response.bytes(kTransparentImage, 200);
          });
          final manager = managerFor(
            client,
            RetryInterceptor(
              retryDelay: const Duration(milliseconds: 1),
              maxConcurrentRetries: 1,
            ),
          );

          final files = await Future.wait([
            for (var i = 0; i < 5; i++)
              fetch(manager, 'https://example.com/concurrent$i.png'),
          ]).timeout(const Duration(seconds: 10));

          expect(files, hasLength(5));
          expect(sendsByUrl.values, everyElement(3));
          expect(peakRetriesInFlight, 1);
        });

        test('does not retry a 404', () async {
          var sends = 0;
          final client = http_testing.MockClient((_) async {
            sends++;
            return http.Response('missing', 404);
          });
          final manager = managerFor(
            client,
            RetryInterceptor(retryDelay: const Duration(milliseconds: 1)),
          );

          await expectLater(
            fetch(manager, 'https://example.com/r3.png'),
            throwsA(isA<HttpExceptionWithStatus>()),
          );
          expect(sends, 1);
        });
      });
    }
  });
}
