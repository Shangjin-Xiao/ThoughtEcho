import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:openai_dart/openai_dart.dart' as openai;

import '../models/ai_model_metadata.dart';
import '../models/ai_provider_settings.dart';
import '../models/ai_task.dart';
import '../utils/ai_endpoint_security.dart';
import '../utils/app_logger.dart';
import 'ai_request_compiler.dart';

/// 当服务商配置使用了运行链路尚未支持的协议（例如原生 Anthropic `/v1/messages`）时抛出。
class UnsupportedAIProtocolError extends UnsupportedError {
  UnsupportedAIProtocolError([
    super.message =
        'Native Anthropic Messages (/v1/messages) is not supported yet. Use an OpenAI-compatible base URL (/v1 or /chat/completions) or OpenRouter instead.',
  ]);
}

/// 从正文里剥掉行内的 `<think>…</think>` 思考块。
///
/// 结构化的 `reasoning` / `reasoning_content` 字段已经由
/// [OpenAIStreamService.processStreamToText] 单独处理，但 Ollama 上的
/// qwen3 / deepseek-r1 以及一部分 OpenAI 兼容网关根本不用那两个字段，
/// 而是把思考过程当作 `content` 直接发出来。不剥的话它会原样显示成每日
/// 提示和洞察正文。
///
/// 必须按流处理：标签会被切在两个 chunk 中间（`...<thi` + `nk>...`），
/// 所以尾部凡是可能构成标签前缀的部分都要先攒着，等下一个 chunk 到了再
/// 判定，不能逐 chunk 独立匹配。
class ThinkTagFilter {
  /// 支持的标签对。不同模型用的名字不一样，都按同一套规则处理。
  static const List<List<String>> _pairs = [
    ['<think>', '</think>'],
    ['<thinking>', '</thinking>'],
    ['<thought>', '</thought>'],
  ];

  ThinkTagFilter({this.onThinking});

  /// 剥下来的思考内容往哪去。给了就转交（Thoughter 的思考面板靠它才能
  /// 显示行内标签这一路的推理），没给就直接丢弃——绝不能当正文吐出去。
  final void Function(String thinkingContent)? onThinking;

  String _pending = '';
  String? _closingTag;

  /// 处理一个 chunk，返回其中可以直接吐出去的正文（可能为空字符串）。
  String process(String chunk) {
    _pending += chunk;
    final out = StringBuffer();

    while (true) {
      if (_closingTag == null) {
        var openAt = -1;
        List<String>? hit;
        for (final pair in _pairs) {
          final index = _pending.indexOf(pair[0]);
          if (index >= 0 && (openAt < 0 || index < openAt)) {
            openAt = index;
            hit = pair;
          }
        }
        if (hit != null) {
          out.write(_pending.substring(0, openAt));
          _pending = _pending.substring(openAt + hit[0].length);
          _closingTag = hit[1];
          continue;
        }
        // 没有完整的开标签：尾巴可能是被切开的半截，留到下一个 chunk 再看。
        final keep = _partialSuffixLength(
          _pending,
          _pairs.map((pair) => pair[0]),
        );
        out.write(_pending.substring(0, _pending.length - keep));
        _pending = _pending.substring(_pending.length - keep);
        break;
      }

      final closeAt = _pending.indexOf(_closingTag!);
      if (closeAt >= 0) {
        _emitThinking(_pending.substring(0, closeAt));
        _pending = _pending.substring(closeAt + _closingTag!.length);
        _closingTag = null;
        continue;
      }
      // 还在思考块里：正文整段丢弃，只留可能是半截闭标签的尾巴。
      final keep = _partialSuffixLength(_pending, [_closingTag!]);
      _emitThinking(_pending.substring(0, _pending.length - keep));
      _pending = _pending.substring(_pending.length - keep);
      break;
    }

    return out.toString();
  }

  /// 流结束时把攒着的尾巴交出来。
  ///
  /// 如果仍停在未闭合的思考块里，说明整段思考被截断了，直接丢掉：显示半截
  /// 推理比什么都不显示更糟，调用方还有 reasoning 兜底和默认模板可退。
  String flush() {
    final tail = _closingTag == null ? _pending : '';
    _pending = '';
    _closingTag = null;
    return tail;
  }

  void _emitThinking(String text) {
    if (text.isEmpty) return;
    onThinking?.call(text);
  }

  /// [text] 末尾有多少个字符可能是 [tags] 里某个标签被切断的前缀。
  static int _partialSuffixLength(String text, Iterable<String> tags) {
    var longest = 0;
    for (final tag in tags) {
      final upper = tag.length - 1 < text.length ? tag.length - 1 : text.length;
      for (var n = upper; n > longest; n--) {
        if (tag.startsWith(text.substring(text.length - n))) {
          longest = n;
          break;
        }
      }
    }
    return longest;
  }
}

/// OpenAI 兼容服务的流式传输核心
///
/// 封装 openai_dart 的 OpenAIClient，提供：
/// - `streamChat()`: 流式聊天 → `Stream<String>`
/// - `streamChatWithThinking()`: 流式聊天带思考内容回调
/// - `chatCompletion()`: 非流式聊天 → `Future<String>`
///
/// URL 构造由 openai_dart 内部处理（客户端会自动追加
/// `/chat/completions`），不再手动拼接路径，避免 405 错误。
class OpenAIStreamService extends ChangeNotifier {
  /// 单行 SSE 缓冲区的最大字符长度约束（1 MiB），防止异常流无换行导致内存无限增长
  @visibleForTesting
  static const int maxSseLineLength = 1024 * 1024;

  /// 规范化 OpenAI 兼容的 base URL
  ///
  /// 将用户配置的各种 URL 格式统一为 openai_dart 能正确处理的格式：
  /// - `https://api.openai.com/v1/chat/completions` →
  ///   `https://api.openai.com/v1`
  /// - `http://localhost:11434/v1` → `http://localhost:11434/v1`
  /// - `http://localhost:11434` → `http://localhost:11434/v1`
  /// - `https://api.deepseek.com` → `https://api.deepseek.com/v1`
  ///
  /// openai_dart 会自动在 baseUrl 后追加 `/chat/completions`，
  /// 所以我们只需要提供不含 `/chat/completions` 的 baseUrl。
  static String normalizeOpenAIBaseUrl(String apiUrl) {
    final trimmed = apiUrl.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('无效的 API URL 格式: 空字符串');
    }

    final Uri uri;
    try {
      uri = Uri.parse(trimmed);
      if (!uri.hasScheme || (!uri.scheme.startsWith('http'))) {
        throw const FormatException('无效的 API URL 格式: 缺少 http/https 协议');
      }
    } catch (e) {
      if (e is FormatException) rethrow;
      throw FormatException('无效的 API URL 格式: "$trimmed"');
    }

    var path = uri.path;

    // 移除 /chat/completions 后缀（用户可能直接粘贴完整 endpoint）
    const chatSuffix = '/chat/completions';
    if (path.endsWith(chatSuffix)) {
      path = path.substring(0, path.length - chatSuffix.length);
      if (path.isEmpty) {
        path = '/v1';
      }
    }

    // 移除末尾斜杠
    while (path.length > 1 && path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }

    // 如果路径为空或只有 /，则添加 /v1
    if (path.isEmpty || path == '/') {
      path = '/v1';
    }

    // 如果路径不以版本段（如 /v1、/api/paas/v4、/api/v3）或 /openai 结尾且不含 /v1/，则追加 /v1。
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    final lastSegment = segments.isNotEmpty ? segments.last.toLowerCase() : '';
    final isVersionedTail = RegExp(r'^v\d+[a-z]*$').hasMatch(lastSegment);
    if (!isVersionedTail &&
        !path.contains('/v1/') &&
        !path.endsWith('/openai') &&
        path != '/v1') {
      path = '$path/v1';
    }

    // 重新构建不含 query 和 fragment 的 URL
    // 注意：Uri.replace(query: '', fragment: '') 会产生 ?# 后缀
    // 因此手动拼接以避免这个问题
    final scheme = uri.hasScheme ? '${uri.scheme}://' : '';
    final host = uri.host;
    final port = uri.hasPort && uri.port != 0 ? ':${uri.port}' : '';
    return '$scheme$host$port$path';
  }

  /// 从 AIProviderSettings 构建 OpenAIConfig
  ///
  /// 为每个请求构建独立的 client 配置，支持多 provider 切换。
  ///
  /// [timeout] 是**客户端自己的**请求超时。调用方不要用 `Future.timeout` 去截
  /// 请求——那只让等待方提前返回，底层请求继续跑，`chatCompletion` 的
  /// `client.close()` 也要等它真跑完才执行，连点几次就会攒下一批在飞的连接。
  static openai.OpenAIConfig buildOpenAIConfig(
    AIProviderSettings provider, {
    Duration timeout = const Duration(minutes: 3),
  }) {
    if (provider.isAnthropicMessagesApi) {
      throw UnsupportedAIProtocolError();
    }
    final normalizedUrl = normalizeOpenAIBaseUrl(provider.apiUrl);
    // Restored settings bypass the editor's endpoint validation.
    if (!isSecureAiEndpoint(Uri.parse(normalizedUrl))) {
      throw const FormatException('非安全URL: 公网请求必须使用 HTTPS');
    }

    // 构建请求头（排除 Content-Type，由 http 包自动处理；空密钥时不附带空 Authorization 头）
    final hasApiKey = provider.apiKey.trim().isNotEmpty;
    final headers = Map<String, String>.from(provider.buildHeaders())
      ..removeWhere(
        (key, _) =>
            key.toLowerCase() == 'content-type' ||
            (!hasApiKey && key.toLowerCase() == 'authorization'),
      );

    // OpenRouter 需要额外的头
    if (provider.isOpenRouter) {
      headers['HTTP-Referer'] ??= 'https://thoughtecho.app';
      headers['X-Title'] ??= 'ThoughtEcho App';
    }

    return openai.OpenAIConfig(
      baseUrl: normalizedUrl,
      authProvider: hasApiKey ? openai.ApiKeyProvider(provider.apiKey) : null,
      defaultHeaders: headers,
      timeout: timeout,
      retryPolicy: const openai.RetryPolicy(maxRetries: 2),
    );
  }

  /// 构建 ChatCompletionCreateRequest
  ///
  /// 根据提供商设置和请求参数构建 openai_dart 的请求对象。
  /// 注意：openai_dart 的 `ChatCompletionCreateRequest` 不含
  /// `stream` 参数——`createStream()` 方法会自动在请求体中
  /// 注入 `stream: true`。
  static openai.ChatCompletionCreateRequest buildChatRequest({
    required AIProviderSettings provider,
    required List<openai.ChatMessage> messages,
    double? temperature,
    int? maxTokens,
    bool? enableThinking,
    AITask? task,
    AIThinkingLevel? thinkingLevel,
    bool isConnectionTest = false,
  }) {
    final resolvedLevel = AIRequestCompiler.resolveThinkingLevel(
      provider: provider,
      task: task,
      explicitLevel: thinkingLevel,
      legacyEnableThinking: enableThinking,
      isConnectionTest: isConnectionTest,
    );
    final isExplicitRequest = enableThinking != null ||
        thinkingLevel != null ||
        isConnectionTest ||
        provider.effectiveThinkingLevel.isExplicit;
    final openRouterReasoning = AIRequestCompiler.toOpenRouterReasoning(
      provider: provider,
      resolvedLevel: resolvedLevel,
      isExplicitRequest: isExplicitRequest,
    );
    final standardEffort = provider.openAIDialect == OpenAIDialect.standard
        ? AIRequestCompiler.toOpenAIDartReasoningEffortFor(
            provider,
            resolvedLevel,
          )
        : null;

    return openai.ChatCompletionCreateRequest(
      model: provider.model,
      messages: messages,
      temperature: temperature ?? provider.temperature,
      maxTokens:
          maxTokens ?? (provider.maxTokens > 0 ? provider.maxTokens : null),
      reasoningEffort: standardEffort,
      openRouterReasoning: openRouterReasoning,
    );
  }

  /// 流式聊天，返回 `Stream<String>`
  ///
  /// 每个 String chunk 是增量文本（一个或多个 token）。
  /// 流在完成后自动关闭。
  Stream<String> streamChat({
    required AIProviderSettings provider,
    required List<openai.ChatMessage> messages,
    double? temperature,
    int? maxTokens,
    AITask? task,
  }) {
    return processStreamToText(
      _createStream(
        provider: provider,
        messages: messages,
        temperature: temperature,
        maxTokens: maxTokens,
        task: task,
      ),
    );
  }

  /// 流式聊天带思考内容回调
  ///
  /// [onThinking] 在收到 reasoning_content/reasoning delta 时回调。
  /// 同时仍然返回 `Stream<String>` 用于普通响应文本。
  Stream<String> streamChatWithThinking({
    required AIProviderSettings provider,
    required List<openai.ChatMessage> messages,
    double? temperature,
    int? maxTokens,
    bool? enableThinking,
    AITask? task,
    AIThinkingLevel? thinkingLevel,
    void Function(String thinkingContent)? onThinking,
  }) {
    return processStreamToText(
      _createStream(
        provider: provider,
        messages: messages,
        temperature: temperature,
        maxTokens: maxTokens,
        enableThinking: enableThinking,
        task: task,
        thinkingLevel: thinkingLevel,
      ),
      onThinking: onThinking,
    );
  }

  /// 非流式聊天完成请求
  ///
  /// 返回完整的响应文本。
  Future<String> chatCompletion({
    required AIProviderSettings provider,
    required List<openai.ChatMessage> messages,
    double? temperature,
    int? maxTokens,
    bool? enableThinking,
    AITask? task,
    AIThinkingLevel? thinkingLevel,
    bool isConnectionTest = false,
    Duration? timeout,
  }) async {
    final config = timeout != null
        ? buildOpenAIConfig(provider, timeout: timeout)
        : buildOpenAIConfig(provider);
    openai.OpenAIClient? client;

    try {
      final request = buildChatRequest(
        provider: provider,
        messages: messages,
        temperature: temperature,
        maxTokens: maxTokens,
        enableThinking: enableThinking,
        task: task,
        thinkingLevel: thinkingLevel,
        isConnectionTest: isConnectionTest,
      );

      final requestBody = request.toJson();
      final needsCustomBody = applyProviderThinkingParams(
        requestBody,
        provider: provider,
        enableThinking: enableThinking,
        task: task,
        thinkingLevel: thinkingLevel,
        isConnectionTest: isConnectionTest,
      );

      logDebug(
        '[OpenAIStreamService] chatCompletion: '
        'model=${provider.model}, baseUrl=${config.baseUrl}, '
        'needsCustomBody=$needsCustomBody',
      );

      if (needsCustomBody) {
        final completion = await _chatCompletionWithCustomBody(
          config: config,
          requestBody: requestBody,
        );
        return extractTextFromCompletion(completion);
      }

      client = openai.OpenAIClient(config: config);
      final response = await client.chat.completions.create(request);
      return extractTextFromCompletion(response);
    } catch (e, stack) {
      logError(
        'OpenAIStreamService.chatCompletion',
        error: e,
        stackTrace: stack,
      );
      rethrow;
    } finally {
      client?.close();
    }
  }

  /// 将 `Stream<ChatStreamEvent>` 转换为 `Stream<String>`
  ///
  /// 提取每个 delta 中的 content 文本，跳过空内容。
  /// 可选的 [onThinking] 回调接收 reasoning_content delta。
  ///
  /// 没有 [onThinking] 时，reasoning 只作为**整条流一个字正文都没有**的兜底
  /// （某些模型会把全部输出放在 reasoning 里），并且必须攒到流结束才判定：
  /// 推理模型的 reasoning 总是先于 content 到达，若按单个 event 判空，
  /// 思考过程会被当成正文吐出去，混进洞察正文和每日提示里。
  ///
  /// content 里行内的 `<think>…</think>` 由 [ThinkTagFilter] 剥掉——那是
  /// 不走 reasoning 字段的模型表达思考过程的方式，上面那套判空对它无效。
  /// 剥下来的内容同样交给 [onThinking]，思考面板对这一路模型才不会空着。
  /// 「有没有正文」按剥完之后算：整条流只有一个思考块时，仍然要能退回
  /// reasoning 兜底；两条路都没正文就返回空，调用方（每日提示面板等）自己
  /// 有本地兜底，总之绝不把推理当答案显示。
  static Stream<String> processStreamToText(
    Stream<openai.ChatStreamEvent> stream, {
    void Function(String thinkingContent)? onThinking,
  }) async* {
    final pendingReasoning = StringBuffer();
    final thinkFilter = ThinkTagFilter(onThinking: onThinking);
    var sawContent = false;

    await for (final event in stream) {
      final choices = event.choices;
      if (choices == null || choices.isEmpty) {
        continue;
      }

      for (final choice in choices) {
        final delta = choice.delta;

        // 提取普通文本 delta
        final content = delta.content;
        if (content != null && content.isNotEmpty) {
          final visible = thinkFilter.process(content);
          if (visible.isNotEmpty) {
            sawContent = true;
            yield visible;
          }
        }

        // 提取思考/推理内容（DeepSeek reasoning_content、
        // OpenRouter reasoning）
        final reasoningChunks = <String>[
          if (delta.reasoningContent?.isNotEmpty ?? false)
            delta.reasoningContent!,
          if (delta.reasoning?.isNotEmpty ?? false) delta.reasoning!,
        ];
        if (onThinking != null) {
          for (final reasoningChunk in reasoningChunks) {
            onThinking(reasoningChunk);
          }
        } else if (!sawContent) {
          // 先攒着。一旦出现正文就说明这是真思考过程，直接丢弃。
          for (final reasoningChunk in reasoningChunks) {
            pendingReasoning.write(reasoningChunk);
          }
        }
      }
    }

    final tail = thinkFilter.flush();
    if (tail.isNotEmpty) {
      sawContent = true;
      yield tail;
    }

    if (!sawContent && pendingReasoning.isNotEmpty) {
      yield pendingReasoning.toString();
    }
  }

  /// 从 ChatCompletion 响应中提取文本
  ///
  /// 某些模型（如 Ollama 上的 minimax-m2.7）会将全部输出放在
  /// `reasoning` / `reasoning_content` 字段中，而 `content` 为空。
  /// 此处按 content → reasoning → reasoning_content 的顺序回退，
  /// 确保非流式请求也能正确拿到模型输出。
  static String extractTextFromCompletion(openai.ChatCompletion completion) {
    if (completion.choices.isEmpty) {
      return '';
    }
    final message = completion.choices.first.message;
    final content = message.content;
    if (content != null && content.isNotEmpty) {
      // 同样要剥行内思考块。剥完只剩空串说明这条 content 整个都是思考过程，
      // 继续往下走 reasoning 兜底，别把推理当答案返回。
      final filter = ThinkTagFilter();
      final visible = (filter.process(content) + filter.flush()).trim();
      if (visible.isNotEmpty) {
        return visible;
      }
    }
    if (message.reasoning != null && message.reasoning!.isNotEmpty) {
      return message.reasoning!;
    }
    if (message.reasoningContent != null &&
        message.reasoningContent!.isNotEmpty) {
      return message.reasoningContent!;
    }
    return '';
  }

  // ========= 私有方法 =========

  /// 创建底层的 `Stream<ChatStreamEvent>`
  ///
  /// 使用 openai_dart 的 `createStream` 方法发起流式请求，
  /// 通过 `StreamController` 管理生命周期并确保 client 正确关闭。
  ///
  /// 对于 Ollama 提供商且 enableThinking=true 的情况，
  /// 需要在请求体中注入 `think: true` 参数。
  /// 由于 openai_dart 4.0.1 的 `ChatCompletionCreateRequest`
  /// 不直接支持 `think` 字段，此处使用原始 HTTP SSE 方式
  /// 发送自定义请求体。
  Stream<openai.ChatStreamEvent> _createStream({
    required AIProviderSettings provider,
    required List<openai.ChatMessage> messages,
    double? temperature,
    int? maxTokens,
    bool? enableThinking,
    AITask? task,
    AIThinkingLevel? thinkingLevel,
  }) {
    final controller = StreamController<openai.ChatStreamEvent>();

    () async {
      openai.OpenAIClient? client;
      try {
        final config = buildOpenAIConfig(provider);
        final request = buildChatRequest(
          provider: provider,
          messages: messages,
          temperature: temperature,
          maxTokens: maxTokens,
          enableThinking: enableThinking,
          task: task,
          thinkingLevel: thinkingLevel,
        );

        final requestBody = request.toJson();
        final needsCustomBody = applyProviderThinkingParams(
          requestBody,
          provider: provider,
          enableThinking: enableThinking,
          task: task,
          thinkingLevel: thinkingLevel,
        );

        logDebug(
          '[OpenAIStreamService] streamChat: '
          'model=${provider.model}, '
          'baseUrl=${config.baseUrl}, '
          'thinking=$enableThinking, '
          'providerThinkingLevel=${provider.effectiveThinkingLevel.storageKey}, '
          'needsCustomBody=$needsCustomBody',
        );

        if (needsCustomBody) {
          await _streamWithCustomBody(
            config: config,
            requestBody: requestBody,
            controller: controller,
          );
        } else {
          client = openai.OpenAIClient(config: config);
          final stream = client.chat.completions.createStream(request);

          await for (final event in stream) {
            if (controller.isClosed) break;
            controller.add(event);
          }
        }

        if (!controller.isClosed) {
          await controller.close();
        }
      } catch (e, stack) {
        logError(
          'OpenAIStreamService._createStream',
          error: e,
          stackTrace: stack,
        );
        if (!controller.isClosed) {
          controller.addError(e, stack);
          await controller.close();
        }
      } finally {
        client?.close();
      }
    }();

    return controller.stream;
  }

  /// 使用自定义 JSON body 发起非流式聊天完成请求（与 [_streamWithCustomBody] 保持同路同参）。
  Future<openai.ChatCompletion> _chatCompletionWithCustomBody({
    required openai.OpenAIConfig config,
    required Map<String, dynamic> requestBody,
    http.Client? httpClient,
  }) async {
    final body = Map<String, dynamic>.from(requestBody)..['stream'] = false;
    final baseUrl = config.baseUrl.endsWith('/')
        ? config.baseUrl.substring(0, config.baseUrl.length - 1)
        : config.baseUrl;
    final url = Uri.parse('$baseUrl/chat/completions');

    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
    };
    if (config.authProvider case final auth?) {
      headers.addAll(auth.getHeaders());
    }
    headers.addAll(config.defaultHeaders);

    final maxRetries = config.retryPolicy.maxRetries;
    var delay = config.retryPolicy.initialDelay;
    final encodedBody = jsonEncode(body);

    final client = httpClient ?? http.Client();
    try {
      for (var attempt = 0;; attempt++) {
        try {
          final response = await client
              .post(url, headers: headers, body: encodedBody)
              .timeout(config.timeout);
          if (response.statusCode == 200) {
            final decoded = jsonDecode(utf8.decode(response.bodyBytes));
            if (decoded is! Map<String, dynamic>) {
              throw const FormatException('AI 非流式响应格式无效');
            }
            return openai.ChatCompletion.fromJson(decoded);
          }

          final isRetryableStatus = response.statusCode == 429 ||
              (response.statusCode >= 500 && response.statusCode < 600);
          if (isRetryableStatus && attempt < maxRetries) {
            await Future<void>.delayed(delay);
            delay *= 2;
            continue;
          }

          final rawError =
              utf8.decode(response.bodyBytes, allowMalformed: true);
          throw Exception('AI 请求失败 (HTTP ${response.statusCode}): $rawError');
        } on TimeoutException {
          if (attempt < maxRetries) {
            await Future<void>.delayed(delay);
            delay *= 2;
            continue;
          }
          rethrow;
        }
      }
    } finally {
      if (httpClient == null) {
        client.close();
      }
    }
  }

  /// 使用自定义 JSON body 发起 SSE 流式请求
  ///
  /// 当需要在请求体中注入 openai_dart 不支持的自定义参数
  /// （如 Ollama 的 `think: true`）时，绕过 openai_dart 的
  /// `createStream`，直接使用 HTTP 请求。
  ///
  /// 此方法手动构建 SSE 请求，将响应体解析为
  /// `ChatStreamEvent` 对象。
  Future<void> _streamWithCustomBody({
    required openai.OpenAIConfig config,
    required Map<String, dynamic> requestBody,
    required StreamController<openai.ChatStreamEvent> controller,
    http.Client? httpClient,
  }) async {
    // 确保流式请求标记
    requestBody['stream'] = true;

    // 构建请求 URL: baseUrl + /chat/completions
    final baseUrl = config.baseUrl.endsWith('/')
        ? config.baseUrl.substring(0, config.baseUrl.length - 1)
        : config.baseUrl;
    final url = Uri.parse('$baseUrl/chat/completions');

    // 构建请求头
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'text/event-stream',
      'Cache-Control': 'no-cache',
    };

    // 添加认证头
    if (config.authProvider case final auth?) {
      headers.addAll(auth.getHeaders());
    }

    // 添加默认头
    headers.addAll(config.defaultHeaders);

    final jsonBody = jsonEncode(requestBody);
    logDebug(
      '[OpenAIStreamService] _streamWithCustomBody: '
      'POST $url, body length=${jsonBody.length}',
    );

    final client = httpClient ?? http.Client();
    try {
      final request = http.Request('POST', url)
        ..headers.addAll(headers)
        ..body = jsonBody;

      final response = await client.send(request).timeout(config.timeout);

      if (response.statusCode != 200) {
        final body = await response.stream.bytesToString().timeout(
              config.timeout,
            );
        throw Exception('AI 请求失败 (HTTP ${response.statusCode}): $body');
      }

      String partialLine = '';
      var done = false;

      await for (final chunk
          in response.stream.transform(utf8.decoder).timeout(config.timeout)) {
        if (controller.isClosed) break;

        final text = partialLine + chunk;
        int startIndex = 0;
        int newlineIndex;

        while ((newlineIndex = text.indexOf('\n', startIndex)) != -1) {
          final line = text.substring(startIndex, newlineIndex);
          startIndex = newlineIndex + 1;

          if (_parseSseLine(line, controller)) {
            done = true;
            break;
          }
          if (controller.isClosed) break;
        }

        if (done || controller.isClosed) break;

        partialLine = text.substring(startIndex);
        if (partialLine.length > maxSseLineLength) {
          throw Exception('AI 响应单行超过 $maxSseLineLength 字符，已中止');
        }
      }

      // 当响应流读取完成（Stream 结束）且未收到终止标记时，若 partialLine 中仍有残余文本，进行最后一次兜底解析刷新
      if (!done && !controller.isClosed && partialLine.isNotEmpty) {
        _parseSseLine(partialLine, controller);
        partialLine = '';
      }
    } finally {
      if (httpClient == null) {
        client.close();
      }
    }
  }

  /// 解析单行 SSE 数据并向控制器派发事件
  ///
  /// 收到 `[DONE]` 结束标记或内联 `error` 载荷时返回 `true`，通知读取循环立即终止。
  static bool _parseSseLine(
    String line,
    StreamController<openai.ChatStreamEvent> controller,
  ) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return false;

    if (trimmed.startsWith('data:')) {
      final data = trimmed.substring(5).trim();
      if (data.isEmpty) return false;
      if (data == '[DONE]') return true;

      try {
        final decoded = jsonDecode(data);
        if (decoded is! Map<String, dynamic>) {
          return false;
        }
        final errorPayload = decoded['error'];
        if (errorPayload != null) {
          final String message;
          if (errorPayload is Map<String, dynamic>) {
            final rawMessage = errorPayload['message']?.toString().trim();
            message = (rawMessage != null && rawMessage.isNotEmpty)
                ? rawMessage
                : jsonEncode(errorPayload);
          } else {
            message = errorPayload.toString();
          }
          if (!controller.isClosed) {
            controller.addError(Exception('AI 流式响应错误: $message'));
          }
          return true;
        }
        final event = openai.ChatStreamEvent.fromJson(decoded);
        if (!controller.isClosed) {
          controller.add(event);
        }
      } catch (e) {
        // 忽略解析错误的行（可能是不完整的 JSON）
        logDebug('[OpenAIStreamService] SSE 解析错误: $e');
      }
    }
    return false;
  }

  /// 供单元测试验证单行 SSE 解析逻辑
  @visibleForTesting
  static bool parseSseLine(
    String line,
    StreamController<openai.ChatStreamEvent> controller,
  ) =>
      _parseSseLine(line, controller);

  /// 使用自定义请求体发起 OpenAI 兼容 SSE 流式请求。
  ///
  /// 用于注入 openai_dart 不直接支持的厂商扩展字段（例如 Ollama 的 `think`
  /// 或 Gemini 的 `extra_body.google.thinking_config`）。
  Future<void> streamWithCustomBody({
    required openai.OpenAIConfig config,
    required Map<String, dynamic> requestBody,
    required StreamController<openai.ChatStreamEvent> controller,
    http.Client? httpClient,
  }) =>
      _streamWithCustomBody(
        config: config,
        requestBody: requestBody,
        controller: controller,
        httpClient: httpClient,
      );

  /// 使用自定义 JSON body 发起非流式聊天完成请求（与 [streamWithCustomBody] 保持同路同参）。
  Future<openai.ChatCompletion> chatCompletionWithCustomBody({
    required openai.OpenAIConfig config,
    required Map<String, dynamic> requestBody,
    http.Client? httpClient,
  }) =>
      _chatCompletionWithCustomBody(
        config: config,
        requestBody: requestBody,
        httpClient: httpClient,
      );

  /// 解析本次请求是否应启用思考（统一合并 [thinkingLevel]、[enableThinking] 与模型能力）。
  static bool resolveThinkingEnabled({
    required AIProviderSettings provider,
    bool? enableThinking,
    AITask? task,
    AIThinkingLevel? thinkingLevel,
    bool isConnectionTest = false,
  }) {
    final resolved = AIRequestCompiler.resolveThinkingLevel(
      provider: provider,
      task: task,
      explicitLevel: thinkingLevel,
      legacyEnableThinking: enableThinking,
      isConnectionTest: isConnectionTest,
    );
    if (resolved != null) {
      return resolved != AIThinkingLevel.off;
    }
    if (enableThinking != null) return enableThinking;
    if (provider.effectiveThinkingLevel == AIThinkingLevel.off) return false;
    return provider.supportsThinking;
  }

  /// 为需要在请求体中注入厂商方言扩展参数（或移除高危 400 参数）的提供商编译请求体。
  ///
  /// 统一委托给 [AIRequestCompiler.applyDialectParams]，覆盖本地 Ollama、Gemini 兼容层、
  /// DeepSeek、DashScope、智谱 GLM、OpenRouter 及标准 OpenAI 推理模型。
  /// 当返回 `true` 时表示请求体包含自定义扩展字段或裁剪，调用方应通过自定义 HTTP JSON 请求发送。
  static bool applyProviderThinkingParams(
    Map<String, dynamic> requestBody, {
    required AIProviderSettings provider,
    bool? enableThinking,
    AITask? task,
    AIThinkingLevel? thinkingLevel,
    bool isConnectionTest = false,
  }) {
    final resolvedLevel = AIRequestCompiler.resolveThinkingLevel(
      provider: provider,
      task: task,
      explicitLevel: thinkingLevel,
      legacyEnableThinking: enableThinking,
      isConnectionTest: isConnectionTest,
    );
    final isExplicitRequest = enableThinking != null ||
        thinkingLevel != null ||
        isConnectionTest ||
        provider.effectiveThinkingLevel.isExplicit;
    final allowGeminiOffEffort = isConnectionTest ||
        task == AITask.sessionTitle ||
        task == AITask.dreaming ||
        thinkingLevel == AIThinkingLevel.off ||
        provider.effectiveThinkingLevel == AIThinkingLevel.off;
    return AIRequestCompiler.applyDialectParams(
      requestBody,
      provider: provider,
      resolvedLevel: resolvedLevel,
      isExplicitRequest: isExplicitRequest,
      allowGeminiOffEffort: allowGeminiOffEffort,
    );
  }
}
