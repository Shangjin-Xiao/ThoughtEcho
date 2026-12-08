import 'dart:convert';
import 'dart:async';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../utils/ai_endpoint_security.dart';
import '../utils/http_response.dart';
import '../models/ai_settings.dart';
import '../models/ai_provider_settings.dart';
import '../models/multi_ai_settings.dart';
import '../utils/app_logger.dart';
import '../utils/sentry_network_tracing.dart';

/// 统一的网络服务管理器
/// 整合所有网络请求功能，提供统一的接口
class NetworkService {
  static NetworkService? _instance;
  static NetworkService get instance => _instance ??= NetworkService._();

  @visibleForTesting
  static set instanceForTesting(NetworkService? value) => _instance = value;

  NetworkService._() {
    _realNetworkServiceExpando[this] = true;
  }

  // 不同用途的Dio实例
  late final Dio _generalDio; // 通用HTTP请求
  late final Dio _aiDio; // AI服务请求

  bool _initialized = false;

  @visibleForTesting
  Dio get generalDioForTesting => _generalDio;

  /// 通用HTTP请求Dio实例
  Dio get generalDio {
    _ensureInitialized();
    return _generalDio;
  }

  @visibleForTesting
  Dio get aiDioForTesting => _aiDio;

  /// 初始化网络服务
  Future<void> init() async {
    if (_initialized) return;

    _generalDio = Dio();
    _aiDio = Dio();

    _configureGeneralDio();
    _configureAIDio();

    _initialized = true;
    logDebug('NetworkService 初始化完成');
  }

  /// 配置通用Dio实例
  void _configureGeneralDio() {
    _generalDio.options.connectTimeout = const Duration(seconds: 15);
    _generalDio.options.receiveTimeout = const Duration(seconds: 15);
    _generalDio.options.sendTimeout = const Duration(seconds: 15);

    _generalDio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final perRequestConnectTimeout = options.extra['_connectTimeout'];
          if (perRequestConnectTimeout is Duration) {
            options.connectTimeout = perRequestConnectTimeout;
          }
          handler.next(options);
        },
      ),
    );

    // 添加日志拦截器
    if (kDebugMode) {
      _generalDio.interceptors.add(
        LogInterceptor(
          requestBody: false,
          responseBody: false,
          requestHeader: false,
          responseHeader: false,
          error: true,
          logPrint: (obj) => logDebug('[HTTP] $obj'),
        ),
      );
    }

    // 添加重试拦截器
    _generalDio.interceptors.add(
      RetryInterceptor(
        dio: _generalDio,
        logPrint: (obj) => logDebug('[RETRY] $obj'),
        retries: 1,
      ),
    );
    SentryNetworkTracing.addToGeneralDioIfEnabled(_generalDio);
  }

  /// 配置AI专用Dio实例
  void _configureAIDio() {
    _aiDio.options.connectTimeout = const Duration(seconds: 30);
    _aiDio.options.receiveTimeout = const Duration(seconds: 300);
    _aiDio.options.sendTimeout = const Duration(seconds: 60);

    // AI请求的日志拦截器
    if (kDebugMode) {
      _aiDio.interceptors.add(
        LogInterceptor(
          requestBody: true,
          responseBody: false, // AI响应可能很长，不打印
          requestHeader: false, // 避免泄露API密钥
          responseHeader: false,
          error: true,
          logPrint: (obj) => logDebug('[AI] $obj'),
        ),
      );
    }
  }

  /// 通用HTTP GET请求
  Future<HttpResponse> get(
    String url, {
    Map<String, String>? headers,
    int? timeoutSeconds,
  }) {
    return _getInternal(
      url,
      headers: headers,
      timeoutSeconds: timeoutSeconds,
    );
  }

  Future<HttpResponse> _getInternal(
    String url, {
    Map<String, String>? headers,
    int? timeoutSeconds,
    CancelToken? cancelToken,
  }) async {
    _ensureInitialized();

    try {
      // 安全检查
      if (!url.startsWith('https://') && !url.contains('hitokoto.cn')) {
        logDebug('警告: 使用非HTTPS URL: $url');
      }

      final timeoutDuration =
          timeoutSeconds != null ? Duration(seconds: timeoutSeconds) : null;
      final response = await _generalDio.get(
        url,
        cancelToken: cancelToken,
        options: Options(
          headers: headers,
          sendTimeout: timeoutDuration,
          receiveTimeout: timeoutDuration,
          extra: timeoutDuration != null
              ? <String, Object>{'_connectTimeout': timeoutDuration}
              : null,
          responseType: url.contains('hitokoto.cn')
              ? ResponseType.json
              : ResponseType.plain,
        ),
      );

      return _convertDioResponseToHttpResponse(response);
    } on DioException catch (e, stack) {
      if (e.type == DioExceptionType.cancel) {
        logDebug('GET请求已取消: $url');
        rethrow;
      }
      if (e.response == null) {
        logWarning(
          'GET请求传输异常: $url (${e.type.name})',
          source: 'NetworkService',
        );
        rethrow;
      }
      AppLogger.e(
        'GET请求失败: $url',
        error: e,
        stackTrace: stack,
        source: 'NetworkService',
      );
      return HttpResponse(
        '{"error": "${e.message}"}',
        e.response!.statusCode ?? 500,
        headers: {'content-type': 'application/json'},
      );
    }
  }

  /// 通用HTTP POST请求
  Future<HttpResponse> post(
    String url, {
    Map<String, String>? headers,
    Object? body,
  }) {
    return _postInternal(
      url,
      headers: headers,
      body: body,
    );
  }

  Future<HttpResponse> _postInternal(
    String url, {
    Map<String, String>? headers,
    Object? body,
    int? timeoutSeconds,
    CancelToken? cancelToken,
  }) async {
    _ensureInitialized();

    try {
      // 检查是否为HTTPS URL
      if (!url.startsWith('https://')) {
        throw Exception('非安全URL: 所有请求必须使用HTTPS');
      }

      final timeoutDuration =
          timeoutSeconds != null ? Duration(seconds: timeoutSeconds) : null;
      final response = await _generalDio.post(
        url,
        data: body,
        cancelToken: cancelToken,
        options: Options(
          headers: headers,
          sendTimeout: timeoutDuration,
          receiveTimeout: timeoutDuration,
          extra: timeoutDuration != null
              ? <String, Object>{'_connectTimeout': timeoutDuration}
              : null,
        ),
      );

      return _convertDioResponseToHttpResponse(response);
    } on DioException catch (e, stack) {
      if (e.type == DioExceptionType.cancel) {
        logDebug('POST请求已取消: $url');
        rethrow;
      }
      if (e.response == null) {
        logWarning(
          'POST请求传输异常: $url (${e.type.name})',
          source: 'NetworkService',
        );
        rethrow;
      }
      AppLogger.e(
        'POST请求失败: $url',
        error: e,
        stackTrace: stack,
        source: 'NetworkService',
      );
      return HttpResponse(
        '{"error": "${e.message}"}',
        e.response!.statusCode ?? 500,
        headers: {'content-type': 'application/json'},
      );
    }
  }

  /// AI请求（普通）
  Future<Response> aiRequest({
    required String url,
    required Map<String, dynamic> data,
    AISettings? legacySettings,
    AIProviderSettings? provider,
    MultiAISettings? multiSettings,
    Duration? timeout,
  }) async {
    _ensureInitialized();

    try {
      // 判据见 [isSecureAiEndpoint]：公网必须 https，环回/私有网段的明文放行。
      // 一刀切 https-only 会把本地模型（Ollama / LM Studio，只监听
      // `http://127.0.0.1:<port>`）整个功能判死。
      final uri = Uri.parse(url);
      if (!isSecureAiEndpoint(uri)) {
        throw Exception('非安全URL: 公网请求必须使用 HTTPS');
      }

      final headers = _buildAIHeaders(provider, legacySettings);
      final adjustedData = _adjustAIData(data, provider, legacySettings);

      final response = await _aiDio.post(
        url,
        data: adjustedData,
        options: Options(
          headers: headers,
          responseType: ResponseType.json,
          receiveTimeout: timeout ?? const Duration(seconds: 300),
        ),
      );

      return response;
    } catch (e, stack) {
      AppLogger.e(
        'AI请求失败',
        error: e,
        stackTrace: stack,
        source: 'NetworkService',
      );
      rethrow;
    }
  }

  /// AI流式请求
  Future<void> aiStreamRequest({
    required String url,
    required Map<String, dynamic> data,
    required Function(String) onData,
    required Function(String) onComplete,
    required Function(Exception) onError,
    AISettings? legacySettings,
    AIProviderSettings? provider,
    MultiAISettings? multiSettings,
    Duration? timeout,
  }) async {
    _ensureInitialized();

    try {
      // 判据见 [isSecureAiEndpoint]：公网必须 https，环回/私有网段的明文放行。
      // 一刀切 https-only 会把本地模型（Ollama / LM Studio，只监听
      // `http://127.0.0.1:<port>`）整个功能判死。
      final uri = Uri.parse(url);
      if (!isSecureAiEndpoint(uri)) {
        throw Exception('非安全URL: 公网请求必须使用 HTTPS');
      }

      final headers = _buildAIHeaders(provider, legacySettings);
      final adjustedData = _adjustAIData(data, provider, legacySettings);
      adjustedData['stream'] = true; // 确保是流式请求

      final response = await _aiDio.post(
        url,
        data: adjustedData,
        options: Options(
          headers: headers,
          responseType: ResponseType.stream,
          receiveTimeout: timeout ?? const Duration(seconds: 300),
        ),
      );

      await _processAIStreamResponse(
        response.data.stream,
        onData,
        onComplete,
        onError,
      );
    } catch (e, stack) {
      AppLogger.e(
        'AI流式请求失败',
        error: e,
        stackTrace: stack,
        source: 'NetworkService',
      );
      onError(Exception('AI流式请求失败: $e'));
    }
  }

  /// 确保服务已初始化
  void _ensureInitialized() {
    if (!_initialized) {
      throw StateError('NetworkService 未初始化，请先调用 init()');
    }
  }

  /// 转换Dio响应为HttpResponse
  HttpResponse _convertDioResponseToHttpResponse(Response dioResponse) {
    Map<String, String> convertedHeaders = {};
    dioResponse.headers.forEach((name, values) {
      if (values.isNotEmpty) {
        convertedHeaders[name] = values.join(", ");
      }
    });

    String responseBody;
    // 特殊处理一言API的响应
    if (dioResponse.requestOptions.uri.toString().contains('hitokoto.cn')) {
      if (dioResponse.data is Map<String, dynamic>) {
        responseBody = json.encode(dioResponse.data);
      } else if (dioResponse.data is String) {
        responseBody = dioResponse.data;
      } else {
        responseBody = dioResponse.data.toString();
      }
    } else {
      responseBody = dioResponse.data is String
          ? dioResponse.data
          : dioResponse.data.toString();
    }

    return HttpResponse(
      responseBody,
      dioResponse.statusCode ?? 0,
      headers: convertedHeaders,
    );
  }

  @visibleForTesting
  Map<String, String> buildAIHeadersForTesting(
    AIProviderSettings? provider,
    AISettings? legacySettings,
  ) =>
      _buildAIHeaders(provider, legacySettings);

  /// 构建AI请求头
  Map<String, String> _buildAIHeaders(
    AIProviderSettings? provider,
    AISettings? legacySettings,
  ) {
    final headers = <String, String>{'Content-Type': 'application/json'};

    if (provider != null) {
      // 使用新版服务商配置
      if (provider.isAnthropicMessagesApi) {
        headers['anthropic-version'] = '2023-06-01';
        headers['x-api-key'] = provider.apiKey;
      } else if (provider.isOpenRouter) {
        headers['Authorization'] = 'Bearer ${provider.apiKey}';
        headers['HTTP-Referer'] = 'https://thoughtecho.app';
        headers['X-Title'] = 'ThoughtEcho App';
      } else {
        headers['Authorization'] = 'Bearer ${provider.apiKey}';
      }
    } else if (legacySettings != null) {
      // 使用旧版配置
      headers['Authorization'] = 'Bearer ${legacySettings.apiKey}';
    }

    return headers;
  }

  /// 调整AI请求数据
  Map<String, dynamic> _adjustAIData(
    Map<String, dynamic> data,
    AIProviderSettings? provider,
    AISettings? legacySettings,
  ) {
    final adjustedData = Map<String, dynamic>.from(data);

    // 确保stream参数是boolean类型
    if (adjustedData.containsKey('stream')) {
      final streamValue = adjustedData['stream'];
      if (streamValue is String) {
        adjustedData['stream'] = streamValue.toLowerCase() == 'true';
      } else if (streamValue is! bool) {
        adjustedData['stream'] = true;
      }
    }

    // 根据服务商调整数据
    if (provider != null) {
      adjustedData['model'] = adjustedData['model'] ?? provider.model;
      adjustedData['temperature'] =
          adjustedData['temperature'] ?? provider.temperature;
      adjustedData['max_tokens'] =
          adjustedData['max_tokens'] ?? provider.maxTokens;
    } else if (legacySettings != null) {
      adjustedData['model'] = adjustedData['model'] ?? legacySettings.model;
      adjustedData['temperature'] =
          adjustedData['temperature'] ?? legacySettings.temperature;
      adjustedData['max_tokens'] =
          adjustedData['max_tokens'] ?? legacySettings.maxTokens;
    }

    return adjustedData;
  }

  /// 处理AI流式响应
  Future<void> _processAIStreamResponse(
    Stream<List<int>> stream,
    Function(String) onData,
    Function(String) onComplete,
    Function(Exception) onError,
  ) async {
    final buffer = StringBuffer();
    String partialLine = '';

    try {
      await for (final data in stream) {
        final chunk = String.fromCharCodes(data);
        final text = partialLine + chunk;

        // 使用 indexOf 和 substring 手动解析代替 split 以降低频繁创建 String 对象的内存与 GC 压力
        int startIndex = 0;
        int newlineIndex;

        while ((newlineIndex = text.indexOf('\n', startIndex)) != -1) {
          final line = text.substring(startIndex, newlineIndex);
          startIndex = newlineIndex + 1;

          if (line.startsWith('data:')) {
            final jsonStr = line.substring(5).trim();
            if (jsonStr == '[DONE]') {
              onComplete(buffer.toString());
              return;
            }

            try {
              final json = jsonDecode(jsonStr);

              // 处理OpenAI格式
              final content = json['choices']?[0]?['delta']?['content'];
              if (content != null && content is String && content.isNotEmpty) {
                buffer.write(content);
                onData(content);
                continue;
              }

              // 处理Anthropic格式
              final anthropicContent = json['delta']?['text'];
              if (anthropicContent != null &&
                  anthropicContent is String &&
                  anthropicContent.isNotEmpty) {
                buffer.write(anthropicContent);
                onData(anthropicContent);
                continue;
              }
            } catch (e, stack) {
              AppLogger.e(
                '解析流式响应JSON错误',
                error: e,
                stackTrace: stack,
                source: 'NetworkService',
              );
            }
          }
        }
        partialLine = text.substring(startIndex);
      }

      onComplete(buffer.toString());
    } catch (e, stack) {
      AppLogger.e(
        '流式响应处理错误',
        error: e,
        stackTrace: stack,
        source: 'NetworkService',
      );
      onError(Exception('流式响应处理错误: $e'));
    }
  }

  /// 清理资源
  void dispose() {
    _generalDio.close();
    _aiDio.close();
    _initialized = false;
    logDebug('NetworkService 已清理');
  }
}

/// 重试拦截器
class RetryInterceptor extends Interceptor {
  final Dio dio;
  final int retries;
  final Function(Object)? logPrint;

  RetryInterceptor({required this.dio, this.retries = 1, this.logPrint});

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) async {
    final rawCount = err.requestOptions.extra['retryCount'];
    final retryCount = (rawCount is num) ? rawCount.toInt() : 0;
    err.requestOptions.extra['retryCount'] = retryCount;

    if (retryCount < retries && _shouldRetry(err)) {
      final cancelToken = err.requestOptions.cancelToken;
      if (cancelToken?.isCancelled == true) {
        handler.next(
          cancelToken!.cancelError ??
              DioException.requestCancelled(
                requestOptions: err.requestOptions,
                reason: 'Request cancelled',
              ),
        );
        return;
      }

      err.requestOptions.extra['retryCount'] = retryCount + 1;
      logPrint?.call(
        '重试请求 ${retryCount + 1}/$retries: ${err.requestOptions.uri}',
      );

      final cancelledError = await _waitBackoffOrCancel(
        Duration(seconds: retryCount + 1),
        cancelToken,
      );
      if (cancelledError != null) {
        handler.next(cancelledError);
        return;
      }

      try {
        final response = await dio.fetch(err.requestOptions);
        handler.resolve(response);
        return;
      } catch (e) {
        if (e is DioException && e.type == DioExceptionType.cancel) {
          handler.next(e);
          return;
        }
        logPrint?.call('重试请求失败: ${err.requestOptions.uri} ($e)');
        // 继续到下一个重试或交由外层统一记录一次错误日志
      }
    }

    handler.next(err);
  }

  Future<DioException?> _waitBackoffOrCancel(
    Duration delay,
    CancelToken? cancelToken,
  ) {
    if (cancelToken == null) {
      return Future<void>.delayed(delay).then((_) => null);
    }
    if (cancelToken.isCancelled) {
      return Future<DioException?>.value(cancelToken.cancelError);
    }
    final completer = Completer<DioException?>();
    late final Timer timer;
    timer = Timer(delay, () {
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    });
    cancelToken.whenCancel.then((cancelError) {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.complete(cancelError);
      }
    });
    return completer.future;
  }

  bool _shouldRetry(DioException err) {
    if (err.type == DioExceptionType.cancel ||
        err.type == DioExceptionType.connectionTimeout) {
      return false;
    }
    return err.type == DioExceptionType.receiveTimeout ||
        err.type == DioExceptionType.connectionError ||
        (err.response?.statusCode != null && err.response!.statusCode! >= 500);
  }
}

final Expando<bool> _realNetworkServiceExpando =
    Expando<bool>('realNetworkService');

extension NetworkServiceRequestControl on NetworkService {
  /// 带可选 [CancelToken] 与连接/发送/接收统一超时的 GET 请求扩展，
  /// 不破坏现有测试中 `implements NetworkService` 替身的接口签名。
  Future<HttpResponse> getCancelable(
    String url, {
    Map<String, String>? headers,
    int? timeoutSeconds,
    CancelToken? cancelToken,
  }) {
    if (_realNetworkServiceExpando[this] == true) {
      return _getInternal(
        url,
        headers: headers,
        timeoutSeconds: timeoutSeconds,
        cancelToken: cancelToken,
      );
    }
    return get(url, headers: headers, timeoutSeconds: timeoutSeconds);
  }

  /// 带可选 [CancelToken] 与连接/发送/接收统一超时的 POST 请求扩展。
  Future<HttpResponse> postCancelable(
    String url, {
    Map<String, String>? headers,
    Object? body,
    int? timeoutSeconds,
    CancelToken? cancelToken,
  }) {
    if (_realNetworkServiceExpando[this] == true) {
      return _postInternal(
        url,
        headers: headers,
        body: body,
        timeoutSeconds: timeoutSeconds,
        cancelToken: cancelToken,
      );
    }
    return post(url, headers: headers, body: body);
  }
}
