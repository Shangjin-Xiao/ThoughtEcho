import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/services/network_service.dart';
import 'package:thoughtecho/utils/http_response.dart';
import 'package:thoughtecho/models/ai_provider_settings.dart';
import 'package:thoughtecho/models/ai_settings.dart';

class MockErrorInterceptorHandler extends ErrorInterceptorHandler {
  DioException? passedError;

  @override
  void next(DioException err) {
    passedError = err;
  }
}

class TestHttpClientAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) fetchHandler;

  TestHttpClientAdapter(this.fetchHandler);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return fetchHandler(options);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  group('RetryInterceptor Tests', () {
    test(
        'should handle null or missing retryCount safely without throwing TypeError',
        () async {
      final dio = Dio();
      final interceptor = RetryInterceptor(dio: dio, retries: 0);

      final requestOptions = RequestOptions(path: 'https://example.com');
      // extra['retryCount'] is null / omitted intentionally
      final err = DioException(
        requestOptions: requestOptions,
        type: DioExceptionType.connectionTimeout,
      );
      final handler = MockErrorInterceptorHandler();

      interceptor.onError(err, handler);

      expect(requestOptions.extra['retryCount'], 0);
      expect(handler.passedError, equals(err));
    });

    test('should handle non-int numeric retryCount safely', () async {
      final dio = Dio();
      final interceptor = RetryInterceptor(dio: dio, retries: 0);

      final requestOptions = RequestOptions(
        path: 'https://example.com',
        extra: {'retryCount': 1.0},
      );
      final err = DioException(
        requestOptions: requestOptions,
        type: DioExceptionType.connectionTimeout,
      );
      final handler = MockErrorInterceptorHandler();

      interceptor.onError(err, handler);

      expect(requestOptions.extra['retryCount'], 1);
      expect(handler.passedError, equals(err));
    });

    test('should handle unexpected type in retryCount safely as 0', () async {
      final dio = Dio();
      final interceptor = RetryInterceptor(dio: dio, retries: 0);

      final requestOptions = RequestOptions(
        path: 'https://example.com',
        extra: {'retryCount': 'invalid_string'},
      );
      final err = DioException(
        requestOptions: requestOptions,
        type: DioExceptionType.connectionTimeout,
      );
      final handler = MockErrorInterceptorHandler();

      interceptor.onError(err, handler);

      expect(requestOptions.extra['retryCount'], 0);
      expect(handler.passedError, equals(err));
    });
  });

  group('NetworkService AI Headers Tests', () {
    late NetworkService networkService;

    setUp(() {
      NetworkService.instanceForTesting = null;
      networkService = NetworkService.instance;
    });

    test(
        'should build default headers when both provider and legacy settings are null',
        () {
      final headers = networkService.buildAIHeadersForTesting(null, null);

      expect(headers, isA<Map<String, String>>());
      expect(headers.length, 1);
      expect(headers['Content-Type'], 'application/json');
    });

    test('should build headers for Anthropic provider', () {
      final provider = AIProviderSettings(
        id: 'test_anthropic',
        name: 'Anthropic',
        apiUrl: 'https://api.anthropic.com/v1/messages',
        apiKey: 'test-anthropic-key',
        model: 'claude-3-haiku-20240307',
      );

      final headers = networkService.buildAIHeadersForTesting(provider, null);

      expect(headers.length, 3);
      expect(headers['Content-Type'], 'application/json');
      expect(headers['anthropic-version'], '2023-06-01');
      expect(headers['x-api-key'], 'test-anthropic-key');
      expect(headers.containsKey('Authorization'), isFalse);
    });

    test('should build headers for OpenRouter provider', () {
      final provider = AIProviderSettings(
        id: 'test_openrouter',
        name: 'OpenRouter',
        apiUrl: 'https://openrouter.ai/api/v1/chat/completions',
        apiKey: 'test-openrouter-key',
        model: 'openai/gpt-3.5-turbo',
      );

      final headers = networkService.buildAIHeadersForTesting(provider, null);

      expect(headers.length, 4);
      expect(headers['Content-Type'], 'application/json');
      expect(headers['Authorization'], 'Bearer test-openrouter-key');
      expect(headers['HTTP-Referer'], 'https://thoughtecho.app');
      expect(headers['X-Title'], 'ThoughtEcho App');
    });

    test('should build headers for standard provider (like OpenAI)', () {
      final provider = AIProviderSettings(
        id: 'test_openai',
        name: 'OpenAI',
        apiUrl: 'https://api.openai.com/v1/chat/completions',
        apiKey: 'test-openai-key',
        model: 'gpt-3.5-turbo',
      );

      final headers = networkService.buildAIHeadersForTesting(provider, null);

      expect(headers.length, 2);
      expect(headers['Content-Type'], 'application/json');
      expect(headers['Authorization'], 'Bearer test-openai-key');
    });

    test('should build headers using legacy settings if provider is null', () {
      final legacySettings = AISettings(
        apiUrl: 'https://legacy.api.com',
        apiKey: 'test-legacy-key',
        model: 'legacy-model',
      );

      final headers =
          networkService.buildAIHeadersForTesting(null, legacySettings);

      expect(headers.length, 2);
      expect(headers['Content-Type'], 'application/json');
      expect(headers['Authorization'], 'Bearer test-legacy-key');
    });

    test('should prioritize provider settings over legacy settings', () {
      final provider = AIProviderSettings(
        id: 'test_openai2',
        name: 'OpenAI',
        apiUrl: 'https://api.openai.com/v1/chat/completions',
        apiKey: 'test-openai-key',
        model: 'gpt-3.5-turbo',
      );

      final legacySettings = AISettings(
        apiUrl: 'https://legacy.api.com',
        apiKey: 'test-legacy-key',
        model: 'legacy-model',
      );

      final headers =
          networkService.buildAIHeadersForTesting(provider, legacySettings);

      expect(headers.length, 2);
      expect(headers['Content-Type'], 'application/json');
      expect(headers['Authorization'],
          'Bearer test-openai-key'); // Uses provider key
    });
  });

  group('NetworkService Initialization and Lifecycle Tests', () {
    test('init() should initialize service and create Dio instances', () async {
      NetworkService.instanceForTesting = null;
      final service = NetworkService.instance;
      await service.init();

      // 超时配置是用户可见的行为契约（通用 15s / AI 300s 接收）
      expect(service.generalDioForTesting.options.connectTimeout,
          const Duration(seconds: 15));
      expect(service.generalDioForTesting.options.receiveTimeout,
          const Duration(seconds: 15));
      expect(service.aiDioForTesting.options.receiveTimeout,
          const Duration(seconds: 300));

      // Re-initializing should be safe and idempotent
      await service.init();
      expect(service.generalDioForTesting.options.connectTimeout,
          const Duration(seconds: 15));
    });

    test('calling get or post when uninitialized should throw StateError',
        () async {
      NetworkService.instanceForTesting = null;
      final service = NetworkService.instance;

      expect(
        () => service.get('https://example.com'),
        throwsStateError,
      );

      expect(
        () => service.post('https://example.com'),
        throwsStateError,
      );

      expect(
        () => service.aiRequest(
          url: 'https://api.openai.com/v1/chat/completions',
          data: {},
        ),
        throwsStateError,
      );
    });
  });

  group('NetworkService GET and POST Tests', () {
    late NetworkService networkService;

    setUp(() async {
      NetworkService.instanceForTesting = null;
      networkService = NetworkService.instance;
      await networkService.init();
    });

    test('get() should make GET request and return HttpResponse', () async {
      networkService.generalDioForTesting.httpClientAdapter =
          TestHttpClientAdapter(
        (options) async {
          expect(options.method, 'GET');
          expect(options.uri.toString(), 'https://example.com/data');
          expect(options.headers['X-Test-Header'], 'test-value');

          return ResponseBody.fromString(
            'hello world',
            200,
            headers: {
              'content-type': ['text/plain'],
            },
          );
        },
      );

      final response = await networkService.get(
        'https://example.com/data',
        headers: {'X-Test-Header': 'test-value'},
      );

      expect(response.statusCode, 200);
      expect(response.body, 'hello world');
      expect(response.headers['content-type'], 'text/plain');
    });

    test('get() should properly handle Hitokoto API responses', () async {
      networkService.generalDioForTesting.httpClientAdapter =
          TestHttpClientAdapter(
        (options) async {
          expect(options.uri.toString(), contains('hitokoto.cn'));
          return ResponseBody.fromString(
            '{"hitokoto": "hello"}',
            200,
            headers: {
              'content-type': ['application/json'],
            },
          );
        },
      );

      final response = await networkService.get('https://v1.hitokoto.cn/');

      expect(response.statusCode, 200);
      // Dio 按 json 解码成 Map 后，一言分支必须把它重新编码回 JSON 字符串，
      // 而不是落出 Dart Map 的 toString()（单引号、无法被 json.decode 解析）
      final decoded = json.decode(response.body);
      expect(decoded, isA<Map<String, dynamic>>());
      expect((decoded as Map<String, dynamic>)['hitokoto'], 'hello');
    });

    test('get() should catch DioException and return error HttpResponse',
        () async {
      networkService.generalDioForTesting.httpClientAdapter =
          TestHttpClientAdapter(
        (options) async {
          throw DioException(
            requestOptions: options,
            message: 'Connection failed',
            response: Response(
              requestOptions: options,
              statusCode: 503,
            ),
          );
        },
      );

      final response = await networkService.get('https://example.com/fail');

      expect(response.statusCode, 503);
      expect(response.body, contains('Connection failed'));
    });

    test('post() should throw exception for non-HTTPS URLs', () async {
      expect(
        () => networkService
            .post('http://example.com/post', body: {'key': 'val'}),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('非安全URL'),
        )),
      );
    });

    test('post() should send POST request with body and return HttpResponse',
        () async {
      networkService.generalDioForTesting.httpClientAdapter =
          TestHttpClientAdapter(
        (options) async {
          expect(options.method, 'POST');
          expect(options.uri.toString(), 'https://example.com/api');
          expect(options.data, equals({'key': 'value'}));

          return ResponseBody.fromString(
            '{"status": "ok"}',
            201,
            headers: {
              'content-type': ['application/json'],
            },
          );
        },
      );

      final response = await networkService.post(
        'https://example.com/api',
        body: {'key': 'value'},
      );

      expect(response.statusCode, 201);
      expect(response.body, contains('status'));
    });

    test('post() should catch DioException and return error HttpResponse',
        () async {
      networkService.generalDioForTesting.httpClientAdapter =
          TestHttpClientAdapter(
        (options) async {
          throw DioException(
            requestOptions: options,
            message: 'Server error',
            response: Response(
              requestOptions: options,
              statusCode: 500,
            ),
          );
        },
      );

      final response = await networkService.post('https://example.com/error');

      expect(response.statusCode, 500);
      expect(response.body, contains('Server error'));
    });
  });

  group('NetworkService AI Request Data Adjustment Tests', () {
    late NetworkService networkService;

    setUp(() async {
      NetworkService.instanceForTesting = null;
      networkService = NetworkService.instance;
      await networkService.init();
    });

    test('should populate provider default model, temperature, and max_tokens',
        () async {
      final provider = AIProviderSettings(
        id: 'p1',
        name: 'Provider1',
        apiUrl: 'https://api.openai.com/v1/chat/completions',
        apiKey: 'key',
        model: 'gpt-4o',
        temperature: 0.7,
        maxTokens: 2000,
      );

      networkService.aiDioForTesting.httpClientAdapter = TestHttpClientAdapter(
        (options) async {
          expect(options.data['model'], 'gpt-4o');
          expect(options.data['temperature'], 0.7);
          expect(options.data['max_tokens'], 2000);
          return ResponseBody.fromString(
            '{"choices": [{"message": {"content": "ok"}}]}',
            200,
          );
        },
      );

      final response = await networkService.aiRequest(
        url: 'https://api.openai.com/v1/chat/completions',
        data: <String, dynamic>{'messages': []},
        provider: provider,
      );

      expect(response.statusCode, 200);
    });

    test('should preserve existing model in input data if provided', () async {
      final provider = AIProviderSettings(
        id: 'p1',
        name: 'Provider1',
        apiUrl: 'https://api.openai.com/v1/chat/completions',
        apiKey: 'key',
        model: 'gpt-4o',
      );

      networkService.aiDioForTesting.httpClientAdapter = TestHttpClientAdapter(
        (options) async {
          expect(options.data['model'], 'custom-model');
          return ResponseBody.fromString(
            '{"choices": [{"message": {"content": "ok"}}]}',
            200,
          );
        },
      );

      final response = await networkService.aiRequest(
        url: 'https://api.openai.com/v1/chat/completions',
        data: <String, dynamic>{'model': 'custom-model', 'messages': []},
        provider: provider,
      );

      expect(response.statusCode, 200);
    });

    test('should fallback to legacy settings if provider is null', () async {
      final legacy = AISettings(
        apiUrl: 'https://api.openai.com/v1/chat/completions',
        apiKey: 'key',
        model: 'gpt-3.5-turbo',
        temperature: 0.5,
        maxTokens: 1000,
      );

      networkService.aiDioForTesting.httpClientAdapter = TestHttpClientAdapter(
        (options) async {
          expect(options.data['model'], 'gpt-3.5-turbo');
          expect(options.data['temperature'], 0.5);
          expect(options.data['max_tokens'], 1000);
          return ResponseBody.fromString(
            '{"choices": [{"message": {"content": "ok"}}]}',
            200,
          );
        },
      );

      final response = await networkService.aiRequest(
        url: 'https://api.openai.com/v1/chat/completions',
        data: <String, dynamic>{'messages': []},
        legacySettings: legacy,
      );

      expect(response.statusCode, 200);
    });
  });

  group('NetworkService AI Request and Stream Request Tests', () {
    late NetworkService networkService;

    setUp(() async {
      NetworkService.instanceForTesting = null;
      networkService = NetworkService.instance;
      await networkService.init();
    });

    test('aiRequest() should send POST request with adjusted headers and data',
        () async {
      final provider = AIProviderSettings(
        id: 'p1',
        name: 'OpenAI',
        apiUrl: 'https://api.openai.com/v1/chat/completions',
        apiKey: 'sk-test',
        model: 'gpt-4o',
      );

      networkService.aiDioForTesting.httpClientAdapter = TestHttpClientAdapter(
        (options) async {
          expect(options.method, 'POST');
          expect(options.headers['Authorization'], 'Bearer sk-test');
          expect(options.data['model'], 'gpt-4o');

          return ResponseBody.fromString(
            '{"choices": [{"message": {"content": "Hello AI"}}]}',
            200,
            headers: {
              'content-type': ['application/json']
            },
          );
        },
      );

      final response = await networkService.aiRequest(
        url: 'https://api.openai.com/v1/chat/completions',
        data: {'messages': []},
        provider: provider,
      );

      expect(response.statusCode, 200);
      expect(response.data['choices'][0]['message']['content'], 'Hello AI');
    });

    test(
        'aiStreamRequest() should process OpenAI SSE stream chunks and trigger callbacks',
        () async {
      networkService.aiDioForTesting.httpClientAdapter = TestHttpClientAdapter(
        (options) async {
          final streamData = [
            'data: {"choices":[{"delta":{"content":"Hello"}}]}\n',
            'data: {"choices":[{"delta":{"content":" World"}}]}\n',
            'data: [DONE]\n',
          ].join('');

          return ResponseBody.fromString(
            streamData,
            200,
            headers: {
              'content-type': ['text/event-stream']
            },
          );
        },
      );

      final receivedChunks = <String>[];
      String? completedBuffer;

      await networkService.aiStreamRequest(
        url: 'https://api.openai.com/v1/chat/completions',
        data: {},
        onData: (chunk) => receivedChunks.add(chunk),
        onComplete: (fullText) => completedBuffer = fullText,
        onError: (err) => fail('Should not encounter error: $err'),
      );

      expect(receivedChunks, ['Hello', ' World']);
      expect(completedBuffer, 'Hello World');
    });

    test('aiStreamRequest() should process Anthropic stream chunks', () async {
      networkService.aiDioForTesting.httpClientAdapter = TestHttpClientAdapter(
        (options) async {
          final streamData = [
            'data: {"delta":{"text":"Anthropic "}}\n',
            'data: {"delta":{"text":"Response"}}\n',
            'data: [DONE]\n',
          ].join('');

          return ResponseBody.fromString(
            streamData,
            200,
            headers: {
              'content-type': ['text/event-stream']
            },
          );
        },
      );

      final receivedChunks = <String>[];
      String? completedBuffer;

      await networkService.aiStreamRequest(
        url: 'https://api.anthropic.com/v1/messages',
        data: {},
        onData: (chunk) => receivedChunks.add(chunk),
        onComplete: (fullText) => completedBuffer = fullText,
        onError: (err) => fail('Should not fail: $err'),
      );

      expect(receivedChunks, ['Anthropic ', 'Response']);
      expect(completedBuffer, 'Anthropic Response');
    });

    test(
        'aiStreamRequest() should reassemble SSE lines split across response chunks',
        () async {
      networkService.aiDioForTesting.httpClientAdapter = TestHttpClientAdapter(
        (options) async {
          // 一条 data: 行被切成三段，且第二段落在 JSON 中间
          final chunks = <Uint8List>[
            Uint8List.fromList(utf8.encode('data: {"choices":[{"delta":{"con')),
            Uint8List.fromList(utf8.encode('tent":"Hello"}}]}\nda')),
            Uint8List.fromList(utf8
                .encode('ta: {"choices":[{"delta":{"content":" World"}}]}\n')),
            Uint8List.fromList(utf8.encode('data: [DONE]\n')),
          ];

          return ResponseBody(
            Stream.fromIterable(chunks),
            200,
            headers: {
              'content-type': ['text/event-stream']
            },
          );
        },
      );

      final receivedChunks = <String>[];
      String? completedBuffer;

      await networkService.aiStreamRequest(
        url: 'https://api.openai.com/v1/chat/completions',
        data: {},
        onData: (chunk) => receivedChunks.add(chunk),
        onComplete: (fullText) => completedBuffer = fullText,
        onError: (err) => fail('Should not fail: $err'),
      );

      expect(receivedChunks, ['Hello', ' World']);
      expect(completedBuffer, 'Hello World');
    });

    test(
        'aiStreamRequest() should invoke onError callback when exception occurs',
        () async {
      networkService.aiDioForTesting.httpClientAdapter = TestHttpClientAdapter(
        (options) async {
          throw DioException(
            requestOptions: options,
            message: 'Stream connection dropped',
          );
        },
      );

      Exception? capturedError;

      await networkService.aiStreamRequest(
        url: 'https://api.openai.com/v1/chat/completions',
        data: {},
        onData: (_) {},
        onComplete: (_) {},
        onError: (err) => capturedError = err,
      );

      expect(capturedError, isNotNull);
      expect(capturedError.toString(), contains('AI流式请求失败'));
    });
  });

  group('NetworkService Security Validation Tests', () {
    late NetworkService networkService;

    setUp(() async {
      NetworkService.instanceForTesting = null;
      networkService = NetworkService.instance;
      await networkService.init();
    });

    test('aiRequest should throw exception when URL is not HTTPS', () async {
      expect(
        () => networkService.aiRequest(
          url: 'http://api.openai.com/v1/chat/completions',
          data: {},
        ),
        throwsA(isA<Exception>().having(
          (e) => e.toString(),
          'description',
          contains('非安全URL'),
        )),
      );
    });

    // 「本地明文端点要放行」不在这里断言：判据一旦放行，`aiRequest` 就会真的去连
    // http://127.0.0.1:1234，撞上重试退避直接把用例拖超时。那条规则由
    // `test/unit/utils/ai_endpoint_security_test.dart` 覆盖（纯函数，不碰网络），
    // 接线由下面这条「公网明文被拦」和设置页那条 localhost 夹具用例共同证明。

    test('aiRequest should allow uppercase HTTPS URL scheme', () async {
      var adapterReached = false;
      networkService.aiDioForTesting.httpClientAdapter = TestHttpClientAdapter(
        (options) async {
          adapterReached = true;
          return ResponseBody.fromString(
            '{"choices": [{"message": {"content": "ok"}}]}',
            200,
          );
        },
      );

      final response = await networkService.aiRequest(
        url: 'HTTPS://api.openai.com/v1/chat/completions',
        data: {},
      );

      // 大写 scheme 通过了 URL 校验并真的发到了适配器层，而不是被拦下
      expect(adapterReached, isTrue);
      expect(response.statusCode, 200);
    });

    test('aiStreamRequest should call onError when URL is not HTTPS', () async {
      Exception? capturedError;
      await networkService.aiStreamRequest(
        url: 'http://api.openai.com/v1/chat/completions',
        data: {},
        onData: (_) {},
        onComplete: (_) {},
        onError: (err) {
          capturedError = err;
        },
      );

      expect(capturedError, isNotNull);
      expect(
        capturedError.toString(),
        contains('非安全URL'),
      );
    });
  });

  group('NetworkService Per-Request Timeout, CancelToken, and Retry Bounds',
      () {
    late NetworkService networkService;

    setUp(() async {
      NetworkService.instanceForTesting = null;
      networkService = NetworkService.instance;
      await networkService.init();
    });

    test(
        'get and getCancelable propagate timeoutSeconds to connectTimeout, sendTimeout, and receiveTimeout and do not retry connectionTimeout',
        () async {
      var attempts = 0;
      Duration? observedConnectTimeout;
      Duration? observedSendTimeout;
      Duration? observedReceiveTimeout;

      networkService.generalDioForTesting.httpClientAdapter =
          TestHttpClientAdapter((options) async {
        attempts++;
        observedConnectTimeout = options.connectTimeout;
        observedSendTimeout = options.sendTimeout;
        observedReceiveTimeout = options.receiveTimeout;
        throw DioException.connectionTimeout(
          timeout: options.connectTimeout ?? const Duration(seconds: 4),
          requestOptions: options,
        );
      });

      await expectLater(
        () => networkService.get('https://example.com/weather',
            timeoutSeconds: 4),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.connectionTimeout,
          ),
        ),
      );

      expect(attempts, equals(1));
      expect(observedConnectTimeout, equals(const Duration(seconds: 4)));
      expect(observedSendTimeout, equals(const Duration(seconds: 4)));
      expect(observedReceiveTimeout, equals(const Duration(seconds: 4)));

      attempts = 0;
      observedConnectTimeout = null;
      observedSendTimeout = null;
      observedReceiveTimeout = null;

      await expectLater(
        () => networkService.getCancelable(
            'https://example.com/weather-cancelable',
            timeoutSeconds: 7),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.connectionTimeout,
          ),
        ),
      );

      expect(attempts, equals(1));
      expect(observedConnectTimeout, equals(const Duration(seconds: 7)));
      expect(observedSendTimeout, equals(const Duration(seconds: 7)));
      expect(observedReceiveTimeout, equals(const Duration(seconds: 7)));
    });

    test(
        'getCancelable aborts retry backoff immediately when cancelled mid-delay',
        () async {
      var attempts = 0;
      final cancelToken = CancelToken();

      networkService.generalDioForTesting.httpClientAdapter =
          TestHttpClientAdapter((options) async {
        attempts++;
        return ResponseBody.fromString('Service Unavailable', 503);
      });

      final stopwatch = Stopwatch()..start();
      final future = networkService.getCancelable(
        'https://example.com/backoff-cancel',
        timeoutSeconds: 5,
        cancelToken: cancelToken,
      );

      await Future<void>.delayed(const Duration(milliseconds: 20));
      cancelToken.cancel('cancelled-during-backoff');

      await expectLater(
        future,
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );
      stopwatch.stop();

      expect(attempts, equals(1));
      expect(stopwatch.elapsedMilliseconds, lessThan(500));
    });

    test(
        'RetryInterceptor.onError completes handler immediately when cancelled mid-backoff',
        () async {
      final dio = Dio();
      final interceptor = RetryInterceptor(dio: dio, retries: 1);
      final cancelToken = CancelToken();
      final requestOptions = RequestOptions(
        path: 'https://example.com/retry-handler-cancel',
        cancelToken: cancelToken,
      );
      final err = DioException(
        requestOptions: requestOptions,
        response: Response(requestOptions: requestOptions, statusCode: 503),
        type: DioExceptionType.badResponse,
      );
      final handler = _AsyncErrorInterceptorHandler();

      final stopwatch = Stopwatch()..start();
      interceptor.onError(err, handler);

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(handler.completer.isCompleted, isFalse);

      cancelToken.cancel('abort-backoff');
      final propagated = await handler.completer.future
          .timeout(const Duration(milliseconds: 200));
      stopwatch.stop();

      expect(propagated.type, equals(DioExceptionType.cancel));
      expect(stopwatch.elapsedMilliseconds, lessThan(400));
    });

    test(
        'getCancelable and postCancelable fall back to mock get/post when instanceForTesting is set',
        () async {
      final fake = _FakeCancelableFallbackNetworkService();
      NetworkService.instanceForTesting = fake;
      addTearDown(() => NetworkService.instanceForTesting = null);

      final getRes = await NetworkService.instance.getCancelable(
        'https://example.com/mock-get',
        timeoutSeconds: 6,
        cancelToken: CancelToken(),
      );
      final postRes = await NetworkService.instance.postCancelable(
        'https://example.com/mock-post',
        body: const {'k': 'v'},
        timeoutSeconds: 6,
        cancelToken: CancelToken(),
      );

      expect(getRes.body, equals('mock-get'));
      expect(fake.lastGetTimeoutSeconds, equals(6));
      expect(postRes.body, equals('mock-post'));
      expect(fake.postCalled, isTrue);
    });

    test('getCancelable forwards CancelToken and aborts without retry',
        () async {
      var attempts = 0;
      final cancelToken = CancelToken();

      networkService.generalDioForTesting.httpClientAdapter =
          TestHttpClientAdapter((options) async {
        attempts++;
        final completer = Completer<ResponseBody>();
        options.cancelToken?.whenCancel.then((err) {
          if (!completer.isCompleted) {
            completer.completeError(err);
          }
        });
        return completer.future;
      });

      final future = networkService.getCancelable(
        'https://example.com/slow',
        timeoutSeconds: 5,
        cancelToken: cancelToken,
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      cancelToken.cancel('user-cancelled');

      await expectLater(
        future,
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );
      expect(attempts, equals(1));
    });

    test('general get still retries transient 503 response once', () async {
      var attempts = 0;
      networkService.generalDioForTesting.httpClientAdapter =
          TestHttpClientAdapter((options) async {
        attempts++;
        if (attempts == 1) {
          return ResponseBody.fromString('Service Unavailable', 503);
        }
        return ResponseBody.fromString('{"ok":true}', 200);
      });

      final response = await networkService.get(
        'https://example.com/transient',
        timeoutSeconds: 4,
      );
      expect(response.statusCode, equals(200));
      expect(attempts, equals(2));
    });
  });
}

class _FakeCancelableFallbackNetworkService implements NetworkService {
  int? lastGetTimeoutSeconds;
  bool postCalled = false;

  @override
  Future<HttpResponse> get(
    String url, {
    Map<String, String>? headers,
    int? timeoutSeconds,
  }) async {
    lastGetTimeoutSeconds = timeoutSeconds;
    return HttpResponse('mock-get', 200);
  }

  @override
  Future<HttpResponse> post(
    String url, {
    Map<String, String>? headers,
    Object? body,
  }) async {
    postCalled = true;
    return HttpResponse('mock-post', 200);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AsyncErrorInterceptorHandler extends ErrorInterceptorHandler {
  final Completer<DioException> completer = Completer<DioException>();

  @override
  void next(DioException err) {
    if (!completer.isCompleted) {
      completer.complete(err);
    }
  }
}
