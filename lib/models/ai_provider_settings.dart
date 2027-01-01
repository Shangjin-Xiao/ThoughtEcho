import 'ai_config.dart';
import 'ai_model_metadata.dart';

/// AI服务商的具体配置实现
class AIProviderSettings implements AIConfig {
  static const Object _copyWithUnset = Object();

  @override
  final String id;
  @override
  final String name;
  @override
  final String apiKey; // 仅用于临时传递，实际API Key存储在加密存储中
  @override
  final String apiUrl;
  @override
  final String model;
  @override
  final double temperature;
  @override
  final int maxTokens;
  final String? hostOverride;
  @override
  final bool isEnabled;

  /// null: 自动推断；true: 强制开启；false: 强制关闭（保留向后兼容，优先以 [thinkingLevel] 为准）
  final bool? enableThinking;

  /// 用户在设置页选择的思考强度档位（null 时回退 [enableThinking] 或 [AIThinkingLevel.auto]）。
  final AIThinkingLevel? thinkingLevel;

  /// 三态手动覆写「是否思考模型」：`null` 自动识别、`true` 强制是、`false` 强制否。
  final bool? supportsThinkingOverride;

  /// 三态手动覆写「是否支持图片输入」：`null` 自动识别、`true` 强制支持、`false` 强制不支持。
  final bool? supportsVisionOverride;

  /// 服务商是否需要 API Key（`null` 时回退内置模板推断；`models.dev` 无密钥服务商显式持久化为 `false`）。
  final bool? requiresApiKey;

  /// 目录服务商标识（与实例唯一 `id: provider_<timestamp>` 解耦，例如 `openrouter`、`openai`）。
  final String? providerSlug;

  /// 接口协议类型，为 null 时按历史规则由 `id` / `apiUrl` 自动推断。
  final AIProtocolType? protocol;

  /// 可选的 `models.dev` 模型能力与配额元数据。
  final AIModelMetadata? modelMetadata;

  /// Claude 里**不**支持 extended thinking 的老型号。
  ///
  /// 用「排除旧的」而不是「列举新的」：Anthropic 从 3.7 起每一代都带思考，
  /// 正向白名单会在每次发新模型时悄悄失效（`claude-sonnet-4-5` 这种命名
  /// 根本匹配不上 `claude-3`）。
  static const _legacyClaudeModels = <String>[
    'claude-instant',
    'claude-1',
    'claude-2',
    'claude-3-opus',
    'claude-3-sonnet',
    'claude-3-haiku',
    'claude-3.5',
    'claude-3-5',
  ];

  // 提取为静态成员，避免每次调用 supportsThinking 和 resolveRequestUrl 时重复编译正则表达式
  static final RegExp _oSeriesRegex = RegExp(r'(^|[/\-_])(o1|o3|o4)\b');
  static final RegExp _gpt5PlusRegex = RegExp(r'gpt-?[5-9]');
  static final RegExp _gemini25PlusRegex =
      RegExp(r'gemini[-_.]?(2[-.]5|[3-9])');
  static final RegExp _geminiAlwaysOnRegex = RegExp(r'gemini[-_.]?[3-9]');
  static final RegExp _deepseekV3Regex = RegExp(r'v3[-.][1-9]|v[4-9]');
  static final RegExp _qwen3PlusRegex = RegExp(r'qwen[-_]?[3-9]');
  static final RegExp _gemma4PlusRegex = RegExp(r'gemma[-_.]?[4-9]');
  static final RegExp _glm45PlusRegex = RegExp(r'glm-?(4[-.][5-9]|[5-9])');
  static final RegExp _glmAlwaysOnRegex = RegExp(r'glm-?(5[-.][3-9]|[6-9])');
  static final RegExp _minimaxMRegex = RegExp(r'minimax[-_.]?m[1-9]');
  static final RegExp _versionPathRegex = RegExp(r'^v\d+[a-z]*$');
  static final RegExp _nonChatModelRegex = RegExp(
    r'(^|[/\-_:])(embed|embedding|text-embedding|rerank|bge|e5|whisper|tts|dall-e|imagen|moderation)\b',
  );
  static final RegExp _visionModelRegex = RegExp(
    r'(gpt-?(4o|4\.1|4\.5|[5-9])|(^|[/\-_])(o3|o4)\b|gemini|claude-?(3|4|5)|qwen[^/\s]*-vl|glm-?[4-9][^/\s]*v\b|pixtral|llava|internvl|vision|gemma[-_.]?[3-9])',
  );

  String get _normalizedSlug => (providerSlug ?? '').trim().toLowerCase();

  /// 判断模型 ID 是否明显属于嵌入/重排/语音/生图等非聊天模型，避免误判为思考或视觉对话模型。
  static bool isLikelyNonChatModel(String model) {
    final normalized = model.trim().toLowerCase();
    if (normalized.isEmpty) return false;
    return _nonChatModelRegex.hasMatch(normalized);
  }

  /// 当前生效的思考等级（统一合并新字段 [thinkingLevel] 与旧版布尔字段 [enableThinking]）。
  AIThinkingLevel get effectiveThinkingLevel {
    if (thinkingLevel != null) {
      return thinkingLevel!;
    }
    if (enableThinking == false) {
      return AIThinkingLevel.off;
    }
    if (enableThinking == true) {
      return AIThinkingLevel.medium;
    }
    return AIThinkingLevel.auto;
  }

  /// 判断当前模型是否支持思考/推理模式。
  ///
  /// 优先级（单一真相源，与选中的 [thinkingLevel] 解耦，避免切模型时循环锁死）：
  /// 1. 用户三态手动覆写 [supportsThinkingOverride]；
  /// 2. 非聊天模型（embedding/rerank 等）守卫；
  /// 3. 旧版配置仅设置 `enableThinking == true`（且无新版 `thinkingLevel`）；
  /// 4. [modelMetadata] 的 `reasoning`；
  /// 5. 模型名正则兜底推断。
  bool get supportsThinking {
    if (supportsThinkingOverride != null) {
      return supportsThinkingOverride!;
    }
    if (isLikelyNonChatModel(model)) {
      return false;
    }
    if (thinkingLevel == null && enableThinking == true) {
      return true;
    }

    final metadataReasoning = modelMetadata?.reasoning;
    if (metadataReasoning != null) {
      return metadataReasoning;
    }

    final m = model.toLowerCase();

    // 通用标记：各家普遍把推理能力直接写进模型名
    // （kimi-k2-thinking、doubao-seed-thinking、gemini-2.0-flash-thinking…）
    if (m.contains('thinking') ||
        m.contains('reasoner') ||
        m.contains('reasoning')) {
      return true;
    }

    // Anthropic：3.7 起全系支持
    if ((m.contains('claude') || m.startsWith('anthropic/')) &&
        !_legacyClaudeModels.any(m.contains)) {
      return true;
    }

    // OpenAI o 系列（允许 azure/o1、openai/o3 这类命名空间前缀）与 GPT-5 起的推理模型
    if (_oSeriesRegex.hasMatch(m)) {
      return true;
    }
    if (_gpt5PlusRegex.hasMatch(m)) {
      return true;
    }

    // Gemini：2.5 起默认带 thinking，1.5/2.0 不带
    if (m.contains('gemini') && _gemini25PlusRegex.hasMatch(m)) {
      return true;
    }

    // DeepSeek：R1 / Reasoner，以及 V3.1 起的混合推理
    if (m.contains('deepseek') &&
        (m.contains('r1') || _deepseekV3Regex.hasMatch(m))) {
      return true;
    }

    // Qwen QwQ / Qwen3 起的推理系列
    if (m.contains('qwq') || _qwen3PlusRegex.hasMatch(m)) {
      return true;
    }

    // Gemma 4 起带思考。它和上面几家不同：默认不吐 reasoning，要在请求里
    // 明确要（见 AIRequestCompiler），所以更要认出来。
    if (_gemma4PlusRegex.hasMatch(m)) {
      return true;
    }

    // 智谱 GLM-4.5 起、MiniMax M 系列
    if (_glm45PlusRegex.hasMatch(m)) {
      return true;
    }
    if (_minimaxMRegex.hasMatch(m)) {
      return true;
    }

    return false;
  }

  /// 判断当前模型是否支持图片输入（为后续笔记图片读取功能提供统一能力真源）。
  ///
  /// 优先级：用户三态手动覆写 [supportsVisionOverride] → [modelMetadata] → 保守正则兜底。
  bool get supportsVision {
    if (supportsVisionOverride != null) {
      return supportsVisionOverride!;
    }
    if (isLikelyNonChatModel(model)) {
      return false;
    }
    final metadata = modelMetadata;
    if (metadata != null && metadata.inputModalities.isNotEmpty) {
      return metadata.supportsVision;
    }
    final m = model.trim().toLowerCase();
    if (m.isEmpty) return false;
    return _visionModelRegex.hasMatch(m);
  }

  /// 是否属于不可关闭思考的常驻思考模型（避免下发 `disabled` / `none` 触发 HTTP 400）。
  bool get isAlwaysOnThinkingModel {
    if (!supportsThinking) return false;
    final metadata = modelMetadata;
    if (metadata != null &&
        metadata.reasoning != false &&
        (metadata.reasoningToggle != null ||
            metadata.reasoningEfforts.isNotEmpty)) {
      return !metadata.supportsDisablingThinking;
    }
    final m = model.trim().toLowerCase();
    return m.contains('deepseek-reasoner') ||
        _oSeriesRegex.hasMatch(m) ||
        _geminiAlwaysOnRegex.hasMatch(m) ||
        _glmAlwaysOnRegex.hasMatch(m);
  }

  /// 当前模型在设置页可选的思考档位列表（按模型实际支持自动裁剪）。
  List<AIThinkingLevel> get availableThinkingLevels {
    if (!supportsThinking) {
      return const <AIThinkingLevel>[AIThinkingLevel.auto];
    }
    final metadata = modelMetadata;
    if (supportsThinkingOverride == null &&
        metadata != null &&
        metadata.reasoning != false &&
        (metadata.reasoningEfforts.isNotEmpty ||
            metadata.reasoningToggle != null)) {
      return metadata.supportedThinkingLevels;
    }
    if (isAlwaysOnThinkingModel) {
      return const <AIThinkingLevel>[
        AIThinkingLevel.auto,
        AIThinkingLevel.low,
        AIThinkingLevel.medium,
        AIThinkingLevel.high,
        AIThinkingLevel.max,
      ];
    }
    return AIThinkingLevel.values;
  }

  const AIProviderSettings({
    required this.id,
    required this.name,
    this.apiKey = '', // 默认为空，实际API Key通过APIKeyManager管理
    required this.apiUrl,
    required this.model,
    this.temperature = 0.7,
    this.maxTokens = 32000,
    this.hostOverride,
    this.isEnabled = true,
    this.enableThinking,
    this.thinkingLevel,
    this.supportsThinkingOverride,
    this.supportsVisionOverride,
    this.requiresApiKey,
    this.providerSlug,
    this.protocol,
    this.modelMetadata,
  });

  /// 判断给定 URL 是否显式指向原生 Anthropic Messages 端点。
  ///
  /// - Anthropic 官方域名下匹配 `/messages` 或 `/v1/messages`（排除 `/chat/completions`）；
  /// - 非官方自定义域名下仅匹配精确的 `/v1/messages` 结尾，避免将
  ///   `https://gateway.example/v1/inbox/messages` 等带 `/messages` 前缀段的
  ///   OpenAI 兼容反代基地址误判为原生 Anthropic 端点。
  static bool hasAnthropicMessagesEndpoint(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return false;
    final officialHost = isAnthropicOfficialHost(trimmed);
    final uri = Uri.tryParse(trimmed);
    if (uri != null) {
      var path = uri.path.trim();
      while (path.length > 1 && path.endsWith('/')) {
        path = path.substring(0, path.length - 1);
      }
      final lowerPath = path.toLowerCase();
      if (lowerPath.endsWith('/chat/completions')) return false;
      if (officialHost) {
        return lowerPath == '/messages' || lowerPath.endsWith('/v1/messages');
      }
      return lowerPath.endsWith('/v1/messages');
    }
    final lower = trimmed.toLowerCase();
    if (lower.contains('/chat/completions')) return false;
    return lower.endsWith('/v1/messages') || lower.endsWith('/v1/messages/');
  }

  /// 判断给定 URL 的主机名是否属于 Anthropic 官方域名（`anthropic.com` 及其子域名）。
  static bool isAnthropicOfficialHost(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return false;
    final host = Uri.tryParse(trimmed)?.host.toLowerCase() ?? '';
    if (host.isEmpty) return false;
    return host == 'anthropic.com' || host.endsWith('.anthropic.com');
  }

  /// 判断给定 URL 是否为 Anthropic 官方共享的 OpenAI 兼容地址（如 `https://api.anthropic.com/v1`，且非 `/messages`）。
  static bool isSharedAnthropicOpenAIBaseUrl(String rawUrl) {
    return isAnthropicOfficialHost(rawUrl) &&
        !hasAnthropicMessagesEndpoint(rawUrl);
  }

  @override
  bool get isAnthropicMessagesApi {
    final lowerUrl = apiUrl.toLowerCase();
    if (lowerUrl.contains('/chat/completions')) {
      return false;
    }
    if (isSharedAnthropicOpenAIBaseUrl(apiUrl)) {
      return false;
    }
    if (isAnthropicOfficialHost(apiUrl) &&
        hasAnthropicMessagesEndpoint(apiUrl)) {
      return true;
    }
    if (protocol != null) {
      return protocol == AIProtocolType.anthropicMessages;
    }
    if (hasAnthropicMessagesEndpoint(apiUrl)) {
      return true;
    }
    return _normalizedSlug == 'anthropic' || id == 'anthropic';
  }

  /// 是否为 OpenRouter 服务商（优先识别 [providerSlug]，兼容旧 `id` 与域名判断）。
  bool get isOpenRouter {
    return _normalizedSlug == 'openrouter' ||
        id == 'openrouter' ||
        apiUrl.toLowerCase().contains('openrouter.ai');
  }

  /// 是否为 Ollama（云端或本地）服务商。
  bool get isOllama {
    final lowerUrl = apiUrl.toLowerCase();
    return _normalizedSlug == 'ollama' ||
        _normalizedSlug == 'ollama_local' ||
        _normalizedSlug == 'ollama_cloud' ||
        _normalizedSlug == 'ollama-cloud' ||
        id == 'ollama' ||
        id == 'ollama_local' ||
        id == 'ollama_cloud' ||
        lowerUrl.contains('ollama.com') ||
        lowerUrl.contains(':11434');
  }

  /// 是否为 Google Gemini 官方兼容服务。
  bool get isGemini {
    return _normalizedSlug == 'gemini' ||
        _normalizedSlug == 'google' ||
        id == 'gemini' ||
        apiUrl.toLowerCase().contains('generativelanguage.googleapis.com');
  }

  /// 是否为 DeepSeek 官方服务。
  bool get isDeepSeek {
    return _normalizedSlug == 'deepseek' ||
        id == 'deepseek' ||
        apiUrl.toLowerCase().contains('api.deepseek.com');
  }

  /// 是否为阿里云百炼（DashScope）兼容服务。
  bool get isDashScope {
    return _normalizedSlug == 'dashscope' ||
        _normalizedSlug == 'alibaba' ||
        _normalizedSlug == 'alibaba-cn' ||
        id == 'dashscope' ||
        apiUrl.toLowerCase().contains('dashscope');
  }

  /// 是否为智谱 GLM 服务。
  bool get isZhipu {
    return _normalizedSlug == 'zhipu' ||
        _normalizedSlug == 'zhipuai' ||
        _normalizedSlug == 'zai' ||
        id == 'zhipu' ||
        apiUrl.toLowerCase().contains('bigmodel.cn') ||
        apiUrl.toLowerCase().contains('api.z.ai');
  }

  /// 是否为本地 Ollama 服务（排除远程 ollama.com 云端服务）。
  bool get isLocalOllama {
    final lowerUrl = apiUrl.toLowerCase();
    return !lowerUrl.contains('ollama.com') &&
        (id == 'ollama' ||
            id == 'ollama_local' ||
            _normalizedSlug == 'ollama' ||
            _normalizedSlug == 'ollama_local' ||
            lowerUrl.contains(':11434'));
  }

  /// OpenAI 兼容协议族下的厂商方言分类。
  OpenAIDialect get openAIDialect {
    if (isOpenRouter) return OpenAIDialect.openRouter;
    if (isGemini) return OpenAIDialect.geminiCompat;
    if (isLocalOllama) return OpenAIDialect.ollamaLocal;
    if (isDeepSeek) return OpenAIDialect.deepseek;
    if (isDashScope) return OpenAIDialect.dashscope;
    if (isZhipu) return OpenAIDialect.zhipuGlm;
    return OpenAIDialect.standard;
  }

  /// 规范化请求 URL，兼容「base URL」与「完整 endpoint」两种输入。
  ///
  /// 服务商文档给出的多半是 base URL（`https://ollama.com/v1`），这里统一补成
  /// `/chat/completions`，用户少踩一次 404。
  String resolveRequestUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return trimmed;
    }

    Uri uri;
    try {
      uri = Uri.parse(trimmed);
    } catch (_) {
      return trimmed;
    }

    var path = uri.path.trim();
    if (path == '/') path = '';
    while (path.length > 1 && path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }

    // Anthropic 原生 Messages 端点（显式 /chat/completions 与共享 /v1 兼容层走下方 OpenAI 分支）
    final lowerPath = path.toLowerCase();
    final isNativeMessagesTarget = !lowerPath.endsWith('/chat/completions') &&
        !isSharedAnthropicOpenAIBaseUrl(trimmed) &&
        ((isAnthropicOfficialHost(trimmed) &&
                hasAnthropicMessagesEndpoint(trimmed)) ||
            (protocol == null && hasAnthropicMessagesEndpoint(trimmed)) ||
            isAnthropicMessagesApi);
    if (isNativeMessagesTarget) {
      if (path.isEmpty) {
        return uri.replace(path: '/v1/messages').toString();
      } else if (path.endsWith('/v1')) {
        return uri.replace(path: '$path/messages').toString();
      } else if (path.endsWith('/messages')) {
        return uri.replace(path: path).toString();
      }
      return uri.replace(path: '$path/v1/messages').toString();
    }

    // OpenAI 兼容：已经是完整 endpoint 就原样返回。
    if (path.endsWith('/chat/completions')) {
      return uri.replace(path: path).toString();
    }

    // 只填了域名，按 OpenAI 官方布局补全。
    if (path.isEmpty) {
      return uri.replace(path: '/v1/chat/completions').toString();
    }

    // 只填到 base URL（服务商文档里给的通常就是这个）时补上 endpoint。
    // 覆盖 `/v1`、`/api/paas/v4`、`/api/v3`、`/compatible-mode/v1`、
    // `/v1beta/openai` 等各家写法：末段是版本号或 `openai` 都算 base URL。
    if (_looksLikeOpenAIBaseUrl(path)) {
      return uri.replace(path: '$path/chat/completions').toString();
    }

    return uri.replace(path: path).toString();
  }

  /// 末段是 `v1` / `v4` / `v1beta` / `openai` 这类版本或兼容层标记时，
  /// 认为用户填的是 base URL 而不是完整 endpoint。
  static bool _looksLikeOpenAIBaseUrl(String path) {
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return false;
    final last = segments.last.toLowerCase();
    return last == 'openai' || _versionPathRegex.hasMatch(last);
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      // 'apiKey': apiKey, // API Key不存储在配置文件中，而是在加密存储中
      'apiUrl': apiUrl,
      'model': model,
      'temperature': temperature,
      'maxTokens': maxTokens,
      'hostOverride': hostOverride,
      'isEnabled': isEnabled,
      'enableThinking': enableThinking,
      if (thinkingLevel != null) 'thinkingLevel': thinkingLevel!.storageKey,
      if (supportsThinkingOverride != null)
        'supportsThinkingOverride': supportsThinkingOverride,
      if (supportsVisionOverride != null)
        'supportsVisionOverride': supportsVisionOverride,
      if (requiresApiKey != null) 'requiresApiKey': requiresApiKey,
      'providerSlug': providerSlug,
      'protocol': protocol?.storageKey,
      'modelMetadata': modelMetadata?.toJson(),
    };
  }

  factory AIProviderSettings.fromJson(Map<String, dynamic> map) {
    final rawSlug = map['providerSlug'];
    final normalizedSlug =
        rawSlug is String && rawSlug.trim().isNotEmpty ? rawSlug.trim() : null;
    final rawProtocol = map['protocol'];
    final rawMetadata = map['modelMetadata'];
    final rawThinkingLevel = map['thinkingLevel'];
    final apiUrl = (map['apiUrl'] ?? '') as String;
    final parsedProtocol = rawProtocol is String
        ? AIProtocolType.fromStorageKey(rawProtocol)
        : null;
    // 迁移曾仅凭 anthropic.com 主机名将共享 `/v1` 基地址误判为原生 Messages 协议的已保存记录
    final effectiveProtocol =
        parsedProtocol == AIProtocolType.anthropicMessages &&
                isSharedAnthropicOpenAIBaseUrl(apiUrl)
            ? AIProtocolType.openAICompatible
            : parsedProtocol;

    return AIProviderSettings(
      id: map['id'] ?? '',
      name: map['name'] ?? '',
      // apiKey: map['apiKey'] ?? '', // 不从配置文件读取，而是从加密存储读取
      apiUrl: apiUrl,
      model: map['model'] ?? '',
      temperature: map['temperature'] != null
          ? (map['temperature'] as num).toDouble()
          : 0.7,
      maxTokens:
          map['maxTokens'] != null ? (map['maxTokens'] as num).toInt() : 1000,
      hostOverride: map['hostOverride'],
      isEnabled: map['isEnabled'] ?? true,
      enableThinking:
          map['enableThinking'] is bool ? map['enableThinking'] as bool : null,
      thinkingLevel: rawThinkingLevel is String
          ? AIThinkingLevel.tryParse(rawThinkingLevel)
          : null,
      supportsThinkingOverride: map['supportsThinkingOverride'] is bool
          ? map['supportsThinkingOverride'] as bool
          : null,
      supportsVisionOverride: map['supportsVisionOverride'] is bool
          ? map['supportsVisionOverride'] as bool
          : null,
      requiresApiKey:
          map['requiresApiKey'] is bool ? map['requiresApiKey'] as bool : null,
      providerSlug: normalizedSlug,
      protocol: effectiveProtocol,
      modelMetadata: rawMetadata is Map
          ? AIModelMetadata.fromJson(Map<String, dynamic>.from(rawMetadata))
          : null,
    );
  }

  AIProviderSettings copyWith({
    String? id,
    String? name,
    String? apiKey,
    String? apiUrl,
    String? model,
    double? temperature,
    int? maxTokens,
    String? hostOverride,
    bool? isEnabled,
    Object? enableThinking = _copyWithUnset,
    Object? thinkingLevel = _copyWithUnset,
    Object? supportsThinkingOverride = _copyWithUnset,
    Object? supportsVisionOverride = _copyWithUnset,
    Object? requiresApiKey = _copyWithUnset,
    Object? providerSlug = _copyWithUnset,
    Object? protocol = _copyWithUnset,
    Object? modelMetadata = _copyWithUnset,
  }) {
    return AIProviderSettings(
      id: id ?? this.id,
      name: name ?? this.name,
      apiKey: apiKey ?? this.apiKey, // 仅用于临时传递
      apiUrl: apiUrl ?? this.apiUrl,
      model: model ?? this.model,
      temperature: temperature ?? this.temperature,
      maxTokens: maxTokens ?? this.maxTokens,
      hostOverride: hostOverride ?? this.hostOverride,
      isEnabled: isEnabled ?? this.isEnabled,
      enableThinking: identical(enableThinking, _copyWithUnset)
          ? this.enableThinking
          : enableThinking as bool?,
      thinkingLevel: identical(thinkingLevel, _copyWithUnset)
          ? this.thinkingLevel
          : thinkingLevel as AIThinkingLevel?,
      supportsThinkingOverride:
          identical(supportsThinkingOverride, _copyWithUnset)
              ? this.supportsThinkingOverride
              : supportsThinkingOverride as bool?,
      supportsVisionOverride: identical(supportsVisionOverride, _copyWithUnset)
          ? this.supportsVisionOverride
          : supportsVisionOverride as bool?,
      requiresApiKey: identical(requiresApiKey, _copyWithUnset)
          ? this.requiresApiKey
          : requiresApiKey as bool?,
      providerSlug: identical(providerSlug, _copyWithUnset)
          ? this.providerSlug
          : providerSlug as String?,
      protocol: identical(protocol, _copyWithUnset)
          ? this.protocol
          : protocol as AIProtocolType?,
      modelMetadata: identical(modelMetadata, _copyWithUnset)
          ? this.modelMetadata
          : modelMetadata as AIModelMetadata?,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is AIProviderSettings && other.id == id;
  }

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() {
    return 'AIProviderSettings{id: $id, name: $name, model: $model}';
  }

  @override
  Map<String, String> buildHeaders() {
    final headers = <String, String>{'Content-Type': 'application/json'};

    if (isAnthropicMessagesApi) {
      headers['x-api-key'] = apiKey;
      headers['anthropic-version'] = '2023-06-01';
      return headers;
    }

    headers['Authorization'] = 'Bearer $apiKey';
    if (isOpenRouter) {
      headers['HTTP-Referer'] = 'https://thoughtecho.app';
      headers['X-Title'] = 'ThoughtEcho App';
    }

    return headers;
  }

  @override
  Map<String, dynamic> adjustData(Map<String, dynamic> data) {
    final adjustedData = Map<String, dynamic>.from(data);

    // 仅在调用方未提供且provider存在非空值时，才填充model
    if (!adjustedData.containsKey('model') ||
        (adjustedData['model'] is String &&
            (adjustedData['model'] as String).isEmpty)) {
      if (model.isNotEmpty) {
        adjustedData['model'] = model;
      }
    }

    // 不强制注入temperature和max_tokens，若调用方未提供则交由服务端使用默认值
    if (adjustedData.containsKey('temperature') &&
        adjustedData['temperature'] == null) {
      adjustedData.remove('temperature');
    }
    if (adjustedData.containsKey('max_tokens') &&
        adjustedData['max_tokens'] == null) {
      adjustedData.remove('max_tokens');
    }

    // 确保stream参数是boolean类型
    if (adjustedData.containsKey('stream')) {
      adjustedData['stream'] =
          adjustedData['stream'] == true || adjustedData['stream'] == 'true';
    }

    // Anthropic 原生协议特殊处理
    if (isAnthropicMessagesApi) {
      // Anthropic API需要确保stream参数正确
      if (adjustedData.containsKey('stream') &&
          adjustedData['stream'] == true) {
        adjustedData['stream'] = true; // 确保是boolean类型
      }
    }

    return adjustedData;
  }
}
