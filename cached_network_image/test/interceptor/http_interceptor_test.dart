import 'dart:async';
import 'dart:io' as io;

import 'package:cached_network_image_ce/src/cache/default_cache_manager.dart'
    as io_cache;
import 'package:cached_network_image_ce/src/cache/interceptors/http_interceptor.dart';
import 'package:cached_network_image_platform_interface_ce/cached_network_image_platform_interface_ce.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

import '../image_data.dart';
import '../support/web_cache_manager.dart';

// Minimal PNG bytes (1x1 transparent pixel)
final _pngBytes = Uint8List.fromList([
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1F,
  0x15,
  0xC4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0A,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x62,
  0x00,
  0x01,
  0x00,
  0x00,
  0x05,
  0x00,
  0x01,
  0x0D,
  0x0A,
  0x2D,
  0xB4,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
]);

// Each test uses a unique URL to avoid cross-test cache hits.
const _url1 = 'https://example.com/test1.png';
const _url2 = 'https://example.com/test2.png';
const _url3 = 'https://example.com/test3.png';
const _url4 = 'https://example.com/test4.png';
const _url5 = 'https://example.com/test5.png';
const _url6 = 'https://example.com/test6.png';
const _url7 = 'https://example.com/test7.png';
const _url8 = 'https://example.com/404.jpg';

typedef _ManagerFactory = ImageCacheManager Function({
  required http.Client Function() httpClientFactory,
  required List<HttpInterceptor> httpInterceptors,
});

ImageCacheManager _ioManager({
  required http.Client Function() httpClientFactory,
  required List<HttpInterceptor> httpInterceptors,
}) =>
    io_cache.DefaultCacheManager(
      httpClientFactory: httpClientFactory,
      httpInterceptors: httpInterceptors,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late io.Directory testTempDir;

  setUpAll(() {
    testTempDir =
        io.Directory.systemTemp.createTempSync('http_interceptor_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async {
        if (methodCall.method == 'getTemporaryDirectory') {
          return testTempDir.path;
        }
        return null;
      },
    );
  });

  tearDownAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    try {
      testTempDir.deleteSync(recursive: true);
    } on Object catch (_) {}
  });

  // Helper: drain a FileResponse stream and return the first FileInfo.
  Future<FileInfo> firstFileInfo(Stream<FileResponse> stream) async {
    await for (final response in stream) {
      if (response is FileInfo) return response;
    }
    throw StateError('No FileInfo in stream');
  }

  for (final (platform, createManager) in <(String, _ManagerFactory)>[
    ('IO', _ioManager),
    ('web', webCacheManagerOnVm),
  ]) {
    group(platform, () {
      group('onRequest interceptor', () {
        test('mutates headers — headers appear in actual HTTP request',
            () async {
          http.BaseRequest? capturedRequest;
          final mockClient = http_testing.MockClient((request) async {
            capturedRequest = request;
            return http.Response.bytes(_pngBytes, 200);
          });

          const interceptor = _HeaderMutatingInterceptor('X-Custom', 'hello');
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          await firstFileInfo(manager.getFileStream(_url1));

          expect(capturedRequest, isNotNull);
          expect(capturedRequest!.headers['x-custom'], 'hello');
        });

        test('mutates url — different url is fetched', () async {
          const redirectedUrl = 'https://cdn.example.com/image.png';
          String? fetchedUrl;
          final mockClient = http_testing.MockClient((request) async {
            fetchedUrl = request.url.toString();
            return http.Response.bytes(_pngBytes, 200);
          });

          const interceptor = _UrlMutatingInterceptor(redirectedUrl);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          await firstFileInfo(manager.getFileStream(_url2));

          expect(fetchedUrl, redirectedUrl);
        });

        test('resolve() — client.send() is never called', () async {
          var sendCalled = false;
          final mockClient = http_testing.MockClient((request) async {
            sendCalled = true;
            return http.Response.bytes(_pngBytes, 200);
          });

          final interceptor = _ResolvingRequestInterceptor(_pngBytes);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          final info = await firstFileInfo(manager.getFileStream(_url3));

          expect(sendCalled, isFalse);
          expect(info, isA<FileInfo>());
        });
      });

      group('onResponse interceptor', () {
        test('replaces response body — downstream gets replaced bytes',
            () async {
          final original = Uint8List.fromList([0, 1, 2, 3]);
          final replacement = _pngBytes;
          var originalBodyCanceled = false;

          final mockClient = http_testing.MockClient.streaming(
            (request, bodyStream) async {
              late final StreamController<List<int>> controller;
              controller = StreamController<List<int>>(
                onCancel: () async {
                  originalBodyCanceled = true;
                  await controller.close();
                },
              );
              controller.add(original);
              return http.StreamedResponse(controller.stream, 200);
            },
          );

          final interceptor = _ResponseReplacingInterceptor(replacement);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          final info = await firstFileInfo(manager.getFileStream(_url4));

          final writtenBytes = await info.file.readAsBytes();
          expect(writtenBytes, replacement);
          expect(originalBodyCanceled, isTrue);
        });

        test('a replacement that forwards the original body can be read',
            () async {
          final mockClient = http_testing.MockClient(
            (_) async => http.Response.bytes(_pngBytes, 200),
          );

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [_BodyForwardingInterceptor()],
          );
          addTearDown(manager.dispose);

          final info = await firstFileInfo(
            manager.getFileStream('https://example.com/forwarded-body.png'),
          );

          expect(await info.file.readAsBytes(), _pngBytes);
        });

        test('onResponse sees the final url after redirects', () async {
          final finalUrl = Uri.parse('https://cdn.example.com/final.png');
          final mockClient = _FixedResponseClient(
            () => _StreamedResponseWithUrl(
              Stream.value(_pngBytes),
              200,
              url: finalUrl,
            ),
          );
          final seen = <Uri?>[];

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [_UrlRecordingInterceptor(seen)],
          );
          addTearDown(manager.dispose);

          await firstFileInfo(
            manager.getFileStream('https://example.com/redirected.png'),
          );

          expect(seen, [finalUrl]);
        });

        test('next() passes through — original response is used', () async {
          final mockClient = http_testing.MockClient((request) async {
            return http.Response.bytes(_pngBytes, 200);
          });

          final interceptor = _PassthroughResponseInterceptor();
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          final info = await firstFileInfo(manager.getFileStream(_url5));

          final writtenBytes = await info.file.readAsBytes();
          expect(writtenBytes, _pngBytes);
        });
      });

      group('onError interceptor', () {
        test('resolve() on network error — FileInfo returned, no exception',
            () async {
          final mockClient = http_testing.MockClient((request) async {
            throw const io.SocketException('Network unreachable');
          });

          final interceptor = _ErrorResolvingInterceptor(_pngBytes);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          // Should not throw
          final info = await firstFileInfo(manager.getFileStream(_url6));

          expect(info, isA<FileInfo>());
        });

        test('next() on network error — exception propagates to caller',
            () async {
          final mockClient = http_testing.MockClient((request) async {
            throw const io.SocketException('Network unreachable');
          });

          final interceptor = _PassthroughErrorInterceptor();
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          await expectLater(
            firstFileInfo(manager.getFileStream(_url7)),
            throwsA(isA<io.SocketException>()),
          );
        });

        test('invalid status code reaches onError', () async {
          final mockClient = http_testing.MockClient(
            (_) async => http.Response('Unavailable', 503),
          );

          final interceptor = _ErrorResolvingInterceptor(_pngBytes);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          final info = await firstFileInfo(
            manager.getFileStream('https://example.com/status503.png'),
          );

          expect(await info.file.readAsBytes(), _pngBytes);
        });

        test('error while reading the body reaches onError', () async {
          final mockClient = http_testing.MockClient.streaming((_, __) async {
            final body = StreamController<List<int>>();
            body
              ..add(_pngBytes.sublist(0, 8))
              ..addError(http.ClientException('connection closed'))
              ..close();
            return http.StreamedResponse(body.stream, 200);
          });

          final interceptor = _ErrorResolvingInterceptor(_pngBytes);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          final info = await firstFileInfo(
            manager.getFileStream('https://example.com/body-error.png'),
          );

          expect(await info.file.readAsBytes(), _pngBytes);
        });

        test(
            'onError next() preserves HttpExceptionWithStatus identity for 404',
            () async {
          final interceptor = _PassthroughErrorInterceptor();
          final mockClient = http_testing.MockClient(
              (_) async => http.Response('Not Found', 404));

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );

          await expectLater(
            manager.getFileStream(_url8).toList(),
            throwsA(
              isA<HttpExceptionWithStatus>()
                  .having((e) => e.statusCode, 'statusCode', 404),
            ),
          );
          await manager.dispose();
        });

        test('a failing body cancel does not replace the HTTP status',
            () async {
          final mockClient = http_testing.MockClient.streaming((_, __) async {
            return http.StreamedResponse(_FailingCancelStream(), 404);
          });

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: const [],
          );
          addTearDown(manager.dispose);

          await expectLater(
            manager
                .getFileStream('https://example.com/cancel-fails.png')
                .toList(),
            throwsA(
              isA<HttpExceptionWithStatus>()
                  .having((e) => e.statusCode, 'statusCode', 404),
            ),
          );
        });
      });

      group('onError retry()', () {
        test('a 404 refresh keeps an entry stored while it waited to retry',
            () async {
          const url = 'https://example.com/retry-404-newer.png';
          final newer = Uint8List.fromList([..._pngBytes, 0]);
          var sends = 0;
          final mockClient = http_testing.MockClient((_) async {
            sends++;
            if (sends == 1) throw http.ClientException('offline');
            return http.Response('Not Found', 404);
          });

          late ImageCacheManager manager;
          manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [
              _DelayedRetryInterceptor(
                beforeRetry: () => manager.putFile(url, newer),
              ),
            ],
          );
          addTearDown(manager.dispose);
          await manager.putFile(url, _pngBytes,
              maxAge: const Duration(seconds: -1)); // stale

          // The stream closes once the 404 handling is done.
          Object? error;
          final closed = Completer<void>();
          manager.getFileStream(url).listen(
                (_) {},
                onError: (Object e) => error = e,
                onDone: closed.complete,
              );
          await closed.future.timeout(const Duration(seconds: 5));

          expect(error, isA<HttpExceptionWithStatus>());
          expect(sends, 2);
          final kept = await manager.getFileFromCache(url);
          expect(await kept?.file.readAsBytes(), newer);
        });

        test('resends the request and caches the retried response', () async {
          final sent = <http.BaseRequest>[];
          final mockClient = http_testing.MockClient((request) async {
            sent.add(request);
            if (sent.length == 1) {
              throw http.ClientException('connection reset');
            }
            return http.Response.bytes(_pngBytes, 200);
          });

          final interceptor = _RetryingErrorInterceptor(
            maxRetries: 1,
            headers: {'x-retry': 'yes'},
          );
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          final info = await firstFileInfo(
            manager.getFileStream('https://example.com/retry1.png'),
          );

          expect(sent, hasLength(2));
          expect(sent.last.headers['x-retry'], 'yes');
          expect(await info.file.readAsBytes(), _pngBytes);
        });

        test('an error while reading the body reaches onError and is retried',
            () async {
          var sends = 0;
          final mockClient = http_testing.MockClient.streaming((_, __) async {
            sends++;
            if (sends == 1) {
              final body = StreamController<List<int>>();
              body
                ..add(_pngBytes.sublist(0, 8))
                ..addError(http.ClientException('connection closed'))
                ..close();
              return http.StreamedResponse(body.stream, 200);
            }
            return http.StreamedResponse(Stream.value(_pngBytes), 200);
          });

          final interceptor = _RetryingErrorInterceptor(maxRetries: 1);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          final info = await firstFileInfo(
            manager.getFileStream('https://example.com/retry5.png'),
          );

          expect(sends, 2);
          expect(interceptor.retryCounts, [0]);
          expect(await info.file.readAsBytes(), _pngBytes);
        });

        test('progress does not go backwards when a retry starts over',
            () async {
          var sends = 0;
          final mockClient = http_testing.MockClient.streaming((_, __) async {
            sends++;
            if (sends == 1) {
              final body = StreamController<List<int>>();
              body
                ..add(_pngBytes.sublist(0, 8))
                ..addError(http.ClientException('connection closed'))
                ..close();
              return http.StreamedResponse(body.stream, 200);
            }
            return http.StreamedResponse(
              Stream.fromIterable([
                _pngBytes.sublist(0, 4),
                _pngBytes.sublist(4, 8),
                _pngBytes.sublist(8),
              ]),
              200,
            );
          });

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [_RetryingErrorInterceptor(maxRetries: 1)],
          );
          addTearDown(manager.dispose);

          final events = await manager
              .getFileStream(
                'https://example.com/retry-progress.png',
                withProgress: true,
              )
              .toList();
          final downloaded = [
            for (final event in events)
              if (event is DownloadProgress) event.downloaded,
          ];

          expect(sends, 2);
          expect(downloaded, [8, _pngBytes.length]);
          expect(events.last, isA<FileInfo>());
        });

        test('progress does not go backwards when onError resolves', () async {
          final mockClient = http_testing.MockClient.streaming((_, __) async {
            final body = StreamController<List<int>>();
            body
              ..add(_pngBytes.sublist(0, 8))
              ..addError(http.ClientException('connection closed'))
              ..close();
            return http.StreamedResponse(body.stream, 200);
          });

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [_ChunkedErrorResolvingInterceptor()],
          );
          addTearDown(manager.dispose);

          final events = await manager
              .getFileStream(
                'https://example.com/resolve-progress.png',
                withProgress: true,
              )
              .toList();
          final downloaded = [
            for (final event in events)
              if (event is DownloadProgress) event.downloaded,
          ];

          expect(downloaded, [8, _pngBytes.length]);
          expect(events.last, isA<FileInfo>());
        });

        test('retry() settles when the response arrives, before the body ends',
            () async {
          final body = StreamController<List<int>>();
          final retrySent = Completer<void>();
          var sends = 0;
          final mockClient = http_testing.MockClient.streaming((_, __) async {
            sends++;
            if (sends == 1) throw http.ClientException('offline');
            retrySent.complete();
            return http.StreamedResponse(body.stream, 200);
          });

          final interceptor = _RetryingErrorInterceptor(maxRetries: 1);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          final file = firstFileInfo(
            manager.getFileStream('https://example.com/retry-slot.png'),
          );
          var delivered = false;
          unawaited(file.then((_) => delivered = true));
          await retrySent.future;
          await interceptor.lastRetry!.timeout(const Duration(seconds: 5));
          expect(delivered, isFalse); // the body has not been sent yet

          body
            ..add(_pngBytes)
            ..close();
          expect(await (await file).file.readAsBytes(), _pngBytes);
        });

        test('does not resend once the listener has canceled', () async {
          var sends = 0;
          final mockClient = http_testing.MockClient((_) async {
            sends++;
            throw http.ClientException('offline');
          });

          late StreamSubscription<FileResponse> subscription;
          final interceptor = _DelayedRetryInterceptor(
            beforeRetry: () => subscription.cancel(),
          );
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          subscription = manager
              .getFileStream('https://example.com/retry-canceled.png')
              .listen((_) {}, onError: (_) {});
          await interceptor.retrySettled.future
              .timeout(const Duration(seconds: 5));

          expect(sends, 1);
        });

        test('does not resend after the manager is disposed', () async {
          var sends = 0;
          final mockClient = http_testing.MockClient((_) async {
            sends++;
            throw http.ClientException('offline');
          });

          late ImageCacheManager manager;
          final interceptor = _DelayedRetryInterceptor(
            beforeRetry: () => manager.dispose(),
          );
          manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );

          await expectLater(
            manager
                .getFileStream('https://example.com/retry-disposed.png')
                .toList(),
            throwsA(isA<http.ClientException>()),
          );
          expect(sends, 1);
        });

        test('does not resend when dispose came before the download started',
            () async {
          var sends = 0;
          final mockClient = http_testing.MockClient((_) async {
            sends++;
            throw http.ClientException('offline');
          });

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [_RetryingErrorInterceptor(maxRetries: 1)],
          );

          final stream = manager
              .getFileStream('https://example.com/retry-early-dispose.png');
          final disposing = manager.dispose(); // while still initializing

          await expectLater(
              stream.toList(), throwsA(isA<http.ClientException>()));
          await disposing;
          expect(sends, 1);
        });

        test('an onResponse hook can wait for the retry it started', () async {
          var sends = 0;
          final mockClient = http_testing.MockClient((_) async {
            sends++;
            if (sends == 1) throw http.ClientException('offline');
            return http.Response.bytes(_pngBytes, 200);
          });

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [_RetryAwaitingInterceptor()],
          );
          addTearDown(manager.dispose);

          final info = await firstFileInfo(
            manager.getFileStream('https://example.com/retry-awaited.png'),
          ).timeout(const Duration(seconds: 5));

          expect(sends, 2);
          expect(await info.file.readAsBytes(), _pngBytes);
        });

        test('does not resend when dispose came before a resize started',
            () async {
          var sends = 0;
          final mockClient = http_testing.MockClient((_) async {
            sends++;
            throw http.ClientException('offline');
          });

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [_RetryingErrorInterceptor(maxRetries: 1)],
          );

          final events = manager
              .getImageFile(
                'https://example.com/retry-early-dispose-resized.png',
                maxWidth: 10,
              )
              .toList();
          final disposing = manager.dispose(); // while still initializing

          await expectLater(events, throwsA(isA<http.ClientException>()));
          await disposing;
          expect(sends, 1);
        });

        test(
            'does not resend when dispose came before an image stream is heard',
            () async {
          var sends = 0;
          final mockClient = http_testing.MockClient((_) async {
            sends++;
            throw http.ClientException('offline');
          });

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [_RetryingErrorInterceptor(maxRetries: 1)],
          );

          final stream = manager
              .getImageFile('https://example.com/retry-dispose-unsized.png');
          await manager.dispose();

          await expectLater(
              stream.toList(), throwsA(isA<http.ClientException>()));
          expect(sends, 1);
        });

        test('does not resend once a resized image stream is canceled',
            () async {
          var sends = 0;
          final mockClient = http_testing.MockClient((_) async {
            sends++;
            throw http.ClientException('offline');
          });

          late StreamSubscription<FileResponse> subscription;
          final interceptor = _DelayedRetryInterceptor(
            beforeRetry: () => subscription.cancel(),
          );
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          subscription = manager
              .getImageFile('https://example.com/retry-resized.png',
                  maxWidth: 10)
              .listen((_) {}, onError: (_) {});
          await interceptor.retrySettled.future
              .timeout(const Duration(seconds: 5));

          expect(sends, 1);
        });

        test('a canceled resize still finishes, and a new stream gets the file',
            () async {
          final started = Completer<void>();
          final release = Completer<void>();
          var sends = 0;
          final mockClient = http_testing.MockClient((_) async {
            sends++;
            started.complete();
            await release.future;
            return http.Response.bytes(kStaticWebpImage, 200);
          });

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [_RetryingErrorInterceptor(maxRetries: 1)],
          );
          addTearDown(manager.dispose);

          const url = 'https://example.com/resized-relisten.webp';
          const resizedKey = 'resized_w4_$url';
          final first = manager
              .getImageFile(url, maxWidth: 4)
              .listen((_) {}, onError: (_) {});
          await started.future.timeout(const Duration(seconds: 5));
          await first.cancel();
          release.complete();

          // The first resize, not a second request, fills the cache.
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (await manager.getFileFromCache(resizedKey) == null) {
            expect(DateTime.now().isBefore(deadline), isTrue);
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          final second = firstFileInfo(manager.getImageFile(url, maxWidth: 4));

          expect(await second.timeout(const Duration(seconds: 5)),
              isA<FileInfo>());
          expect(sends, 1);
        });

        test('a refused retry passes on the error the chain passed on',
            () async {
          final mockClient = http_testing.MockClient((_) async {
            throw http.ClientException('offline');
          });

          late ImageCacheManager manager;
          manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [
              _ErrorMappingInterceptor(),
              _DelayedRetryInterceptor(beforeRetry: () => manager.dispose()),
            ],
          );

          await expectLater(
            manager
                .getFileStream('https://example.com/retry-mapped.png')
                .toList(),
            throwsA(isA<_MappedError>()),
          );
        });

        test('downloads started after dispose can still retry', () async {
          var sends = 0;
          final mockClient = http_testing.MockClient((_) async {
            sends++;
            if (sends == 1) throw http.ClientException('offline');
            return http.Response.bytes(_pngBytes, 200);
          });

          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [_RetryingErrorInterceptor(maxRetries: 1)],
          );
          await manager.dispose();
          addTearDown(manager.dispose);

          await firstFileInfo(
            manager
                .getFileStream('https://example.com/retry-after-dispose.png'),
          );
          expect(sends, 2);
        });

        test('failed retries re-enter onError with an increasing retryCount',
            () async {
          var sends = 0;
          final mockClient = http_testing.MockClient((request) async {
            sends++;
            return http.Response('Unavailable', 503);
          });

          final interceptor = _RetryingErrorInterceptor(maxRetries: 2);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          await expectLater(
            manager.getFileStream('https://example.com/retry2.png').toList(),
            throwsA(
              isA<HttpExceptionWithStatus>()
                  .having((e) => e.statusCode, 'statusCode', 503),
            ),
          );
          expect(sends, 3);
          expect(interceptor.retryCounts, [0, 1, 2]);
          expect(
            interceptor.originalUrls.toSet(),
            {'https://example.com/retry2.png'},
          );
        });

        test(
            'retry() future settles before the retried attempt reaches onError',
            () async {
          final mockClient = http_testing.MockClient((request) async {
            throw http.ClientException('offline');
          });

          final interceptor = _RetryingErrorInterceptor(maxRetries: 1);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          await expectLater(
            manager.getFileStream('https://example.com/retry3.png').toList(),
            throwsA(isA<http.ClientException>()),
          );
          expect(interceptor.events, ['error 0', 'retry settled', 'error 1']);
        });

        test('retry() future settles when the retried download succeeds',
            () async {
          var sends = 0;
          final mockClient = http_testing.MockClient((request) async {
            sends++;
            if (sends == 1) throw http.ClientException('offline');
            return http.Response.bytes(_pngBytes, 200);
          });

          final interceptor = _RetryingErrorInterceptor(maxRetries: 1);
          final manager = createManager(
            httpClientFactory: () => mockClient,
            httpInterceptors: [interceptor],
          );
          addTearDown(manager.dispose);

          await firstFileInfo(
            manager.getFileStream('https://example.com/retry4.png'),
          );
          await interceptor.lastRetry;
          expect(interceptor.events, ['error 0', 'retry settled']);
        });
      });
    });
  }
}

// ── Test interceptor implementations ────────────────────────────────────────

class _HeaderMutatingInterceptor extends HttpInterceptor {
  const _HeaderMutatingInterceptor(this.headerName, this.headerValue);

  final String headerName;
  final String headerValue;

  @override
  void onRequest(HttpRequestData request, HttpRequestHandler handler) {
    request.headers[headerName] = headerValue;
    handler.next(request);
  }
}

class _UrlMutatingInterceptor extends HttpInterceptor {
  const _UrlMutatingInterceptor(this.newUrl);

  final String newUrl;

  @override
  void onRequest(HttpRequestData request, HttpRequestHandler handler) {
    handler.next(HttpRequestData(url: newUrl, headers: request.headers));
  }
}

class _ResolvingRequestInterceptor extends HttpInterceptor {
  const _ResolvingRequestInterceptor(this.bytes);

  final Uint8List bytes;

  @override
  void onRequest(HttpRequestData request, HttpRequestHandler handler) {
    handler.resolve(
      HttpResponseData(
        response: http.StreamedResponse(
          Stream.value(bytes),
          200,
          headers: {},
        ),
        originalUrl: request.url,
      ),
    );
  }
}

class _ResponseReplacingInterceptor extends HttpInterceptor {
  const _ResponseReplacingInterceptor(this.replacementBytes);

  final Uint8List replacementBytes;

  @override
  void onResponse(HttpResponseData response, HttpResponseHandler handler) {
    handler.next(
      HttpResponseData(
        response: http.StreamedResponse(
          Stream.value(replacementBytes),
          200,
          headers: {},
        ),
        originalUrl: response.originalUrl,
      ),
    );
  }
}

class _PassthroughResponseInterceptor extends HttpInterceptor {
  @override
  void onResponse(HttpResponseData response, HttpResponseHandler handler) {
    handler.next(response);
  }
}

class _ErrorResolvingInterceptor extends HttpInterceptor {
  const _ErrorResolvingInterceptor(this.bytes);

  final Uint8List bytes;

  @override
  void onError(Object error, StackTrace stackTrace, HttpErrorHandler handler) {
    handler.resolve(
      HttpResponseData(
        response: http.StreamedResponse(
          Stream.value(bytes),
          200,
          headers: {},
        ),
        originalUrl: 'https://example.com/image.png',
      ),
    );
  }
}

/// Resolves errors with [_pngBytes] sent in small chunks, so its progress
/// starts below what a failed attempt already reported.
class _ChunkedErrorResolvingInterceptor extends HttpInterceptor {
  @override
  void onError(Object error, StackTrace stackTrace, HttpErrorHandler handler) {
    handler.resolve(
      HttpResponseData(
        response: http.StreamedResponse(
          Stream.fromIterable([
            _pngBytes.sublist(0, 4),
            _pngBytes.sublist(4, 8),
            _pngBytes.sublist(8),
          ]),
          200,
        ),
        originalUrl: 'https://example.com/resolve-progress.png',
      ),
    );
  }
}

class _PassthroughErrorInterceptor extends HttpInterceptor {
  @override
  void onError(Object error, StackTrace stackTrace, HttpErrorHandler handler) {
    handler.next(error, stackTrace);
  }
}

class _RetryingErrorInterceptor extends HttpInterceptor {
  _RetryingErrorInterceptor({required this.maxRetries, this.headers});

  final int maxRetries;
  final Map<String, String>? headers;
  final retryCounts = <int>[];
  final originalUrls = <String>[];
  final events = <String>[];
  Future<void>? lastRetry;

  @override
  void onError(Object error, StackTrace stackTrace, HttpErrorHandler handler) {
    retryCounts.add(handler.retryCount);
    originalUrls.add(handler.originalUrl);
    events.add('error ${handler.retryCount}');
    if (handler.retryCount >= maxRetries) {
      handler.next(error, stackTrace);
      return;
    }
    final request = handler.request;
    if (headers != null) request.headers.addAll(headers!);
    lastRetry = handler.retry(request).then((_) => events.add('retry settled'));
  }
}

/// Retries the first failure after running [beforeRetry].
class _DelayedRetryInterceptor extends HttpInterceptor {
  _DelayedRetryInterceptor({required this.beforeRetry});

  final Future<void> Function() beforeRetry;
  final retrySettled = Completer<void>();

  @override
  void onError(Object error, StackTrace stackTrace, HttpErrorHandler handler) {
    if (handler.retryCount > 0) {
      handler.next(error, stackTrace);
      return;
    }
    unawaited(() async {
      await beforeRetry();
      await handler.retry();
      retrySettled.complete();
    }());
  }
}

/// Retries the first failure and holds the retried response in onResponse
/// until that retry's future settles.
class _RetryAwaitingInterceptor extends HttpInterceptor {
  Future<void>? _retry;

  @override
  Future<void> onResponse(
    HttpResponseData response,
    HttpResponseHandler handler,
  ) async {
    await _retry;
    handler.next(response);
  }

  @override
  void onError(Object error, StackTrace stackTrace, HttpErrorHandler handler) {
    if (handler.retryCount > 0) {
      handler.next(error, stackTrace);
      return;
    }
    _retry = handler.retry();
  }
}

/// A response that reports [url] as its final url, as http clients do.
final class _StreamedResponseWithUrl extends http.StreamedResponse
    implements http.BaseResponseWithUrl {
  _StreamedResponseWithUrl(super.stream, super.statusCode, {required this.url});

  @override
  final Uri url;
}

/// Returns [respond]'s response as is; MockClient would rebuild it.
class _FixedResponseClient extends http.BaseClient {
  _FixedResponseClient(this.respond);

  final http.StreamedResponse Function() respond;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      respond();
}

/// Records the final url of each response it sees.
class _UrlRecordingInterceptor extends HttpInterceptor {
  _UrlRecordingInterceptor(this.seen);

  final List<Uri?> seen;

  @override
  void onResponse(HttpResponseData response, HttpResponseHandler handler) {
    final res = response.response;
    seen.add(res is http.BaseResponseWithUrl
        ? (res as http.BaseResponseWithUrl).url
        : null);
    handler.next(response);
  }
}

/// Replaces the response with a new one that forwards the original body.
class _BodyForwardingInterceptor extends HttpInterceptor {
  @override
  void onResponse(HttpResponseData response, HttpResponseHandler handler) {
    handler.next(
      HttpResponseData(
        response: http.StreamedResponse(
          response.response.stream.map((chunk) => chunk),
          response.response.statusCode,
          headers: response.response.headers,
        ),
        originalUrl: response.originalUrl,
      ),
    );
  }
}

/// A body whose subscription fails to cancel.
class _FailingCancelStream extends Stream<List<int>> {
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _FailingCancelSubscription(
        const Stream<List<int>>.empty().listen(onData, onDone: onDone),
      );
}

class _FailingCancelSubscription implements StreamSubscription<List<int>> {
  _FailingCancelSubscription(this._inner);

  final StreamSubscription<List<int>> _inner;

  @override
  Future<void> cancel() async {
    await _inner.cancel();
    throw http.ClientException('cancel failed');
  }

  @override
  void onData(void Function(List<int>)? handleData) =>
      _inner.onData(handleData);

  @override
  void onError(Function? handleError) => _inner.onError(handleError);

  @override
  void onDone(void Function()? handleDone) => _inner.onDone(handleDone);

  @override
  void pause([Future<void>? resumeSignal]) => _inner.pause(resumeSignal);

  @override
  void resume() => _inner.resume();

  @override
  bool get isPaused => _inner.isPaused;

  @override
  Future<E> asFuture<E>([E? futureValue]) => _inner.asFuture(futureValue);
}

class _MappedError implements Exception {}

class _ErrorMappingInterceptor extends HttpInterceptor {
  @override
  void onError(Object error, StackTrace stackTrace, HttpErrorHandler handler) =>
      handler.next(_MappedError(), stackTrace);
}
