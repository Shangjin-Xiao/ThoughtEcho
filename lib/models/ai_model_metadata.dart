import 'package:flutter/foundation.dart';

/// 思考/推理强度档位（用于模型级默认配置及内部请求编译）。
///
/// [auto] 表示交由应用与模型按场景自动决策，不在普通对话中强行注入可能触发
/// HTTP 400 的非默认参数；在今日思考/周期洞察等短洞察任务中，若为思考模型则由
/// 程序自动压低为 [low]。
enum AIThinkingLevel {
  /// 自动（程序按场景与模型能力决定）
  auto,

  /// 关闭思考
  off,

  /// 低思考强度
  low,

  /// 中思考强度
  medium,

  /// 高思考强度
  high,

  /// 极高思考强度（按模型支持映射为 `max` / `xhigh` / `high`）
  max;

  String get storageKey => name;

  bool get isExplicit => this != AIThinkingLevel.auto;

  static AIThinkingLevel? tryParse(String? raw) {
    final normalized = raw?.trim().toLowerCase();
    if (normalized == null || normalized.isEmpty) return null;
    switch (normalized) {
      case 'auto':
      case 'default':
        return AIThinkingLevel.auto;
      case 'off':
      case 'none':
      case 'disabled':
        return AIThinkingLevel.off;
      case 'low':
      case 'minimal':
        return AIThinkingLevel.low;
      case 'medium':
      case 'mid':
        return AIThinkingLevel.medium;
      case 'high':
        return AIThinkingLevel.high;
      case 'max':
      case 'xhigh':
        return AIThinkingLevel.max;
      default:
        return null;
    }
  }
}

/// OpenAI 兼容协议生态内的厂商方言分类。
///
/// 底层均走 OpenAI Chat Completions 线协议，仅在思考参数与兼容性细节上存在方言差异。
enum OpenAIDialect {
  /// 标准 OpenAI 兼容（`reasoning_effort`）
  standard,

  /// OpenRouter（`reasoning: {effort, exclude}`）
  openRouter,

  /// DeepSeek（`thinking: {type}` / `reasoning_content`）
  deepseek,

  /// 阿里云百炼 DashScope（`enable_thinking`）
  dashscope,

  /// 智谱 GLM（`thinking: {type}`）
  zhipuGlm,

  /// 本地 Ollama（`think: true` / 关闭时用 `reasoning_effort: "none"`）
  ollamaLocal,

  /// Google Gemini OpenAI 兼容层（`reasoning_effort` + `extra_body.google.thinking_config`）
  geminiCompat,
}

/// AI 服务商接口协议类型。
///
/// 支持与 `models.dev` 目录中的 `npm` SDK 标识对齐映射。
/// 当前运行时主链路聚焦 [openAICompatible]，其余枚举值为后续原生协议预留扩展位。
enum AIProtocolType {
  /// OpenAI Chat Completions 兼容协议（`@ai-sdk/openai`、`@ai-sdk/openai-compatible` 等）
  openAICompatible,

  /// Anthropic Messages 协议（`@ai-sdk/anthropic`）
  anthropicMessages,

  /// OpenAI Responses 协议（预留扩展位）
  openAIResponses,

  /// Google Gemini 原生协议（`@ai-sdk/google`，预留扩展位）
  googleGemini;

  String get storageKey => name;

  /// 当前运行时是否已直接支持该协议。
  bool get isSupportedRuntime => this == AIProtocolType.openAICompatible;

  static AIProtocolType? fromStorageKey(String? raw) {
    final normalized = raw?.trim();
    if (normalized == null || normalized.isEmpty) return null;
    switch (normalized) {
      case 'openAICompatible':
      case 'openai_compatible':
      case 'openai-compatible':
      case 'openai':
        return AIProtocolType.openAICompatible;
      case 'anthropicMessages':
      case 'anthropic_messages':
      case 'anthropic-messages':
      case 'anthropic':
        return AIProtocolType.anthropicMessages;
      case 'openAIResponses':
      case 'openai_responses':
      case 'openai-responses':
        return AIProtocolType.openAIResponses;
      case 'googleGemini':
      case 'google_gemini':
      case 'google-gemini':
      case 'gemini':
        return AIProtocolType.googleGemini;
      default:
        return null;
    }
  }

  /// 从 `models.dev` 服务商条目的 `npm` 字段解析协议类型；无法识别时返回 `null`。
  static AIProtocolType? tryFromModelsDevNpm(String? npm) {
    final normalized = npm?.trim().toLowerCase();
    if (normalized == null || normalized.isEmpty) return null;
    if (normalized == '@ai-sdk/anthropic' || normalized.contains('anthropic')) {
      return AIProtocolType.anthropicMessages;
    }
    if (normalized == '@ai-sdk/google' ||
        normalized == '@ai-sdk/google-vertex') {
      return AIProtocolType.googleGemini;
    }
    if (normalized == '@ai-sdk/openai-compatible' ||
        normalized == '@ai-sdk/openai' ||
        normalized.contains('openai') ||
        normalized.contains('openrouter')) {
      return AIProtocolType.openAICompatible;
    }
    return null;
  }

  /// 从 `models.dev` 的 `npm` 字段解析协议类型，缺省回退为 [openAICompatible]。
  static AIProtocolType fromModelsDevNpm(String? npm) {
    return tryFromModelsDevNpm(npm) ?? AIProtocolType.openAICompatible;
  }
}

/// 对齐 `models.dev` v1 (`api.json` / `models.json`) 与 v2 (`providers/{id}.json`) 的不可变模型能力元数据。
@immutable
class AIModelMetadata {
  final String? modelsDevProviderId;
  final String? modelsDevModelId;
  final String? displayName;
  final String? family;
  final bool? reasoning;
  final List<String> reasoningEfforts;
  final bool? reasoningToggle;
  final String? reasoningField;
  final bool? toolCall;
  final bool? attachment;
  final bool? temperature;
  final List<String> inputModalities;
  final List<String> outputModalities;
  final int? contextWindow;
  final int? maxOutputTokens;
  final double? inputCostPerMillion;
  final double? outputCostPerMillion;
  final double? cacheReadCostPerMillion;
  final String? status;

  const AIModelMetadata({
    this.modelsDevProviderId,
    this.modelsDevModelId,
    this.displayName,
    this.family,
    this.reasoning,
    this.reasoningEfforts = const <String>[],
    this.reasoningToggle,
    this.reasoningField,
    this.toolCall,
    this.attachment,
    this.temperature,
    List<String>? inputModalities,
    this.outputModalities = const <String>[],
    bool? supportsVision,
    this.contextWindow,
    this.maxOutputTokens,
    this.inputCostPerMillion,
    this.outputCostPerMillion,
    this.cacheReadCostPerMillion,
    this.status,
  }) : inputModalities = inputModalities ??
            (supportsVision == true
                ? const <String>['text', 'image']
                : supportsVision == false
                    ? const <String>['text']
                    : const <String>[]);

  /// 模型是否支持图像输入（兼容 v1 `'image'` 与 v2 `'image/png'` / `'image/jpeg'` 等 MIME）。
  bool get supportsVision => inputModalities.any((m) {
        final lower = m.toLowerCase();
        return lower == 'image' || lower.startsWith('image/');
      });

  /// 模型是否已被上游标记为弃用。
  bool get isDeprecated => status?.trim().toLowerCase() == 'deprecated';

  /// 模型是否允许显式关闭思考。
  ///
  /// 仅当元数据明确标明「支持推理，且不可开关（`reasoningToggle == false`），
  /// 且档位中不含 `none`/`disabled`」时返回 `false`，避免给常驻思考模型发送禁用参数触发 400。
  bool get supportsDisablingThinking {
    if (reasoning != true) return true;
    final hasExplicitOff = reasoningEfforts.any((effort) {
      final lower = effort.toLowerCase();
      return lower == 'none' || lower == 'disabled' || lower == 'off';
    });
    if (hasExplicitOff) return true;
    if (reasoningToggle == false) return false;
    return true;
  }

  /// 当前模型在设置页应展示的可选思考档位。
  List<AIThinkingLevel> get supportedThinkingLevels {
    if (reasoning == false) {
      return const <AIThinkingLevel>[AIThinkingLevel.auto];
    }

    final levels = <AIThinkingLevel>[AIThinkingLevel.auto];
    if (supportsDisablingThinking) {
      levels.add(AIThinkingLevel.off);
    }

    if (reasoningEfforts.isNotEmpty) {
      final mapped = <AIThinkingLevel>{};
      for (final raw in reasoningEfforts) {
        final parsed = AIThinkingLevel.tryParse(raw);
        if (parsed != null &&
            parsed != AIThinkingLevel.auto &&
            parsed != AIThinkingLevel.off) {
          mapped.add(parsed);
        }
      }
      if (mapped.isNotEmpty) {
        for (final candidate in const <AIThinkingLevel>[
          AIThinkingLevel.low,
          AIThinkingLevel.medium,
          AIThinkingLevel.high,
          AIThinkingLevel.max,
        ]) {
          if (mapped.contains(candidate)) {
            levels.add(candidate);
          }
        }
        return List<AIThinkingLevel>.unmodifiable(levels);
      }
    }

    levels.addAll(const <AIThinkingLevel>[
      AIThinkingLevel.low,
      AIThinkingLevel.medium,
      AIThinkingLevel.high,
      AIThinkingLevel.max,
    ]);
    return List<AIThinkingLevel>.unmodifiable(levels);
  }

  /// 将统一的 [AIThinkingLevel] 映射为模型支持的最精确线协议 `effort` 字符串。
  ///
  /// 若模型显式声明了非空的 [reasoningEfforts] 列表但均不匹配目标档位，返回 `null`
  /// 由调用方省略参数，避免下发不受支持的 effort 触发 HTTP 400。
  String? resolveEffortWireValue(AIThinkingLevel level) {
    if (level == AIThinkingLevel.auto) return null;
    final lowerEfforts =
        reasoningEfforts.map((e) => e.trim().toLowerCase()).toList();
    String? pick(List<String> preferred, String fallback) {
      if (lowerEfforts.isEmpty) return fallback;
      for (final candidate in preferred) {
        if (lowerEfforts.contains(candidate)) {
          return candidate;
        }
      }
      return null;
    }

    switch (level) {
      case AIThinkingLevel.auto:
        return null;
      case AIThinkingLevel.off:
        return pick(const ['none', 'disabled'], 'none');
      case AIThinkingLevel.low:
        return pick(const ['low', 'minimal'], 'low');
      case AIThinkingLevel.medium:
        return pick(const ['medium', 'low', 'high'], 'medium');
      case AIThinkingLevel.high:
        return pick(const ['high', 'medium'], 'high');
      case AIThinkingLevel.max:
        return pick(const ['max', 'xhigh', 'high'], 'high');
    }
  }

  static const Object _sentinel = Object();

  /// 从 `models.dev` v1 (`api.json` / `models.json`) 或 v2 (`providers/{id}.json`) 的单个模型对象解析元数据。
  factory AIModelMetadata.fromModelsDevJson(
    Map<String, dynamic> json, {
    String? providerId,
    String? modelId,
  }) {
    final modalities = _asMap(json['modalities']);
    final limit = _asMap(json['limit']);
    final cost = _asMap(json['cost']);
    final costText = _asMap(cost?['text']);
    final costTextInput = _asMap(costText?['input']);
    final costTextInputCache = _asMap(costTextInput?['cache']);
    final costTextOutput = _asMap(costText?['output']);
    final capabilities = _asMap(json['capabilities']);
    final capReasoning = capabilities?['reasoning'];
    final capReasoningMap = _asMap(capReasoning);
    final capTools = capabilities?['tools'];
    final capToolsMap = _asMap(capTools);
    final reasoningOptions = _asMap(json['reasoning_options']);
    final interleaved = _asMap(json['interleaved']);
    final apiMap = _asMap(json['api']);
    final chatCompletionsApi =
        _asMap(apiMap?['chat-completions']) ?? _asMap(apiMap?['openai']);
    final apiCompat = _asMap(chatCompletionsApi?['compatibility']);

    final parsedReasoning = _asBool(json['reasoning']) ??
        _asBool(capReasoning) ??
        _asBool(capReasoningMap?['supported']);

    final parsedReasoningEfforts = _asStringList(
      capReasoningMap?['effort'] ??
          reasoningOptions?['effort'] ??
          json['reasoningEfforts'],
    );

    final parsedReasoningToggle = _asBool(capReasoningMap?['toggle']) ??
        _asBool(reasoningOptions?['toggle']) ??
        _asBool(json['reasoningToggle']);

    final parsedReasoningField = _asNonEmptyString(
      apiCompat?['reasoning_field'] ??
          interleaved?['field'] ??
          json['reasoningField'],
    );

    final parsedToolCall = _asBool(json['tool_call']) ??
        _asBool(json['toolCall']) ??
        _asBool(capTools) ??
        _asBool(capToolsMap?['supported']);

    final parsedInputModalities = _asStringList(
      modalities?['input'] ?? json['inputModalities'],
    );

    final parsedAttachment = _asBool(json['attachment']) ??
        (parsedInputModalities.any((m) => m.toLowerCase() != 'text')
            ? true
            : null);

    final parsedTemperature =
        _asBool(json['temperature']) ?? _asBool(capabilities?['temperature']);

    final parsedInputCost = _asDouble(
      cost?['input'] ?? costTextInput?['price'] ?? json['inputCostPerMillion'],
    );
    final parsedOutputCost = _asDouble(
      cost?['output'] ??
          costTextOutput?['price'] ??
          json['outputCostPerMillion'],
    );
    final parsedCacheReadCost = _asDouble(
      cost?['cache_read'] ??
          cost?['cacheRead'] ??
          costTextInputCache?['read'] ??
          json['cacheReadCostPerMillion'],
    );

    return AIModelMetadata(
      modelsDevProviderId: _asNonEmptyString(
        providerId ??
            json['modelsDevProviderId'] ??
            json['provider_id'] ??
            json['providerId'],
      ),
      modelsDevModelId: _asNonEmptyString(
        modelId ?? json['modelsDevModelId'] ?? json['id'],
      ),
      displayName: _asNonEmptyString(json['displayName'] ?? json['name']),
      family: _asNonEmptyString(json['family']),
      reasoning: parsedReasoning,
      reasoningEfforts: List<String>.unmodifiable(parsedReasoningEfforts),
      reasoningToggle: parsedReasoningToggle,
      reasoningField: parsedReasoningField,
      toolCall: parsedToolCall,
      attachment: parsedAttachment,
      temperature: parsedTemperature,
      inputModalities: List<String>.unmodifiable(parsedInputModalities),
      outputModalities: List<String>.unmodifiable(
        _asStringList(modalities?['output'] ?? json['outputModalities']),
      ),
      contextWindow: _asInt(limit?['context'] ?? json['contextWindow']),
      maxOutputTokens: _asInt(limit?['output'] ?? json['maxOutputTokens']),
      inputCostPerMillion: parsedInputCost,
      outputCostPerMillion: parsedOutputCost,
      cacheReadCostPerMillion: parsedCacheReadCost,
      status: _asNonEmptyString(json['status']),
    );
  }

  /// 从本地持久化或备份 JSON 恢复元数据。
  factory AIModelMetadata.fromJson(Map<String, dynamic> json) {
    // 兼容直接传入 models.dev 嵌套结构（v1 或 v2）或本地扁平序列化结构
    if (json.containsKey('limit') ||
        json.containsKey('cost') ||
        json.containsKey('modalities') ||
        json.containsKey('capabilities') ||
        json.containsKey('tool_call')) {
      return AIModelMetadata.fromModelsDevJson(json);
    }

    return AIModelMetadata(
      modelsDevProviderId: _asNonEmptyString(json['modelsDevProviderId']),
      modelsDevModelId: _asNonEmptyString(json['modelsDevModelId']),
      displayName: _asNonEmptyString(json['displayName']),
      family: _asNonEmptyString(json['family']),
      reasoning: _asBool(json['reasoning']),
      reasoningEfforts: List<String>.unmodifiable(
        _asStringList(json['reasoningEfforts']),
      ),
      reasoningToggle: _asBool(json['reasoningToggle']),
      reasoningField: _asNonEmptyString(json['reasoningField']),
      toolCall: _asBool(json['toolCall']),
      attachment: _asBool(json['attachment']),
      temperature: _asBool(json['temperature']),
      inputModalities: json['inputModalities'] is List
          ? List<String>.unmodifiable(_asStringList(json['inputModalities']))
          : null,
      supportsVision: _asBool(json['supportsVision']),
      outputModalities: List<String>.unmodifiable(
        _asStringList(json['outputModalities']),
      ),
      contextWindow: _asInt(json['contextWindow']),
      maxOutputTokens: _asInt(json['maxOutputTokens']),
      inputCostPerMillion: _asDouble(json['inputCostPerMillion']),
      outputCostPerMillion: _asDouble(json['outputCostPerMillion']),
      cacheReadCostPerMillion: _asDouble(json['cacheReadCostPerMillion']),
      status: _asNonEmptyString(json['status']),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'modelsDevProviderId': modelsDevProviderId,
      'modelsDevModelId': modelsDevModelId,
      if (displayName != null) 'displayName': displayName,
      'family': family,
      'reasoning': reasoning,
      if (reasoningEfforts.isNotEmpty) 'reasoningEfforts': reasoningEfforts,
      if (reasoningToggle != null) 'reasoningToggle': reasoningToggle,
      if (reasoningField != null) 'reasoningField': reasoningField,
      'toolCall': toolCall,
      'attachment': attachment,
      'temperature': temperature,
      'inputModalities': inputModalities,
      'outputModalities': outputModalities,
      'supportsVision': supportsVision,
      'contextWindow': contextWindow,
      'maxOutputTokens': maxOutputTokens,
      'inputCostPerMillion': inputCostPerMillion,
      'outputCostPerMillion': outputCostPerMillion,
      'cacheReadCostPerMillion': cacheReadCostPerMillion,
      if (status != null) 'status': status,
    };
  }

  AIModelMetadata copyWith({
    Object? modelsDevProviderId = _sentinel,
    Object? modelsDevModelId = _sentinel,
    Object? displayName = _sentinel,
    Object? family = _sentinel,
    Object? reasoning = _sentinel,
    List<String>? reasoningEfforts,
    Object? reasoningToggle = _sentinel,
    Object? reasoningField = _sentinel,
    Object? toolCall = _sentinel,
    Object? attachment = _sentinel,
    Object? temperature = _sentinel,
    List<String>? inputModalities,
    List<String>? outputModalities,
    Object? contextWindow = _sentinel,
    Object? maxOutputTokens = _sentinel,
    Object? inputCostPerMillion = _sentinel,
    Object? outputCostPerMillion = _sentinel,
    Object? cacheReadCostPerMillion = _sentinel,
    Object? status = _sentinel,
  }) {
    return AIModelMetadata(
      modelsDevProviderId: identical(modelsDevProviderId, _sentinel)
          ? this.modelsDevProviderId
          : modelsDevProviderId as String?,
      modelsDevModelId: identical(modelsDevModelId, _sentinel)
          ? this.modelsDevModelId
          : modelsDevModelId as String?,
      displayName: identical(displayName, _sentinel)
          ? this.displayName
          : displayName as String?,
      family: identical(family, _sentinel) ? this.family : family as String?,
      reasoning:
          identical(reasoning, _sentinel) ? this.reasoning : reasoning as bool?,
      reasoningEfforts: reasoningEfforts != null
          ? List<String>.unmodifiable(reasoningEfforts)
          : this.reasoningEfforts,
      reasoningToggle: identical(reasoningToggle, _sentinel)
          ? this.reasoningToggle
          : reasoningToggle as bool?,
      reasoningField: identical(reasoningField, _sentinel)
          ? this.reasoningField
          : reasoningField as String?,
      toolCall:
          identical(toolCall, _sentinel) ? this.toolCall : toolCall as bool?,
      attachment: identical(attachment, _sentinel)
          ? this.attachment
          : attachment as bool?,
      temperature: identical(temperature, _sentinel)
          ? this.temperature
          : temperature as bool?,
      inputModalities: inputModalities != null
          ? List<String>.unmodifiable(inputModalities)
          : this.inputModalities,
      outputModalities: outputModalities != null
          ? List<String>.unmodifiable(outputModalities)
          : this.outputModalities,
      contextWindow: identical(contextWindow, _sentinel)
          ? this.contextWindow
          : contextWindow as int?,
      maxOutputTokens: identical(maxOutputTokens, _sentinel)
          ? this.maxOutputTokens
          : maxOutputTokens as int?,
      inputCostPerMillion: identical(inputCostPerMillion, _sentinel)
          ? this.inputCostPerMillion
          : inputCostPerMillion as double?,
      outputCostPerMillion: identical(outputCostPerMillion, _sentinel)
          ? this.outputCostPerMillion
          : outputCostPerMillion as double?,
      cacheReadCostPerMillion: identical(cacheReadCostPerMillion, _sentinel)
          ? this.cacheReadCostPerMillion
          : cacheReadCostPerMillion as double?,
      status: identical(status, _sentinel) ? this.status : status as String?,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is AIModelMetadata &&
        other.modelsDevProviderId == modelsDevProviderId &&
        other.modelsDevModelId == modelsDevModelId &&
        other.displayName == displayName &&
        other.family == family &&
        other.reasoning == reasoning &&
        listEquals(other.reasoningEfforts, reasoningEfforts) &&
        other.reasoningToggle == reasoningToggle &&
        other.reasoningField == reasoningField &&
        other.toolCall == toolCall &&
        other.attachment == attachment &&
        other.temperature == temperature &&
        listEquals(other.inputModalities, inputModalities) &&
        listEquals(other.outputModalities, outputModalities) &&
        other.contextWindow == contextWindow &&
        other.maxOutputTokens == maxOutputTokens &&
        other.inputCostPerMillion == inputCostPerMillion &&
        other.outputCostPerMillion == outputCostPerMillion &&
        other.cacheReadCostPerMillion == cacheReadCostPerMillion &&
        other.status == status;
  }

  @override
  int get hashCode => Object.hash(
        modelsDevProviderId,
        modelsDevModelId,
        displayName,
        family,
        reasoning,
        Object.hashAll(reasoningEfforts),
        reasoningToggle,
        reasoningField,
        toolCall,
        attachment,
        temperature,
        Object.hashAll(inputModalities),
        Object.hashAll(outputModalities),
        contextWindow,
        maxOutputTokens,
        inputCostPerMillion,
        outputCostPerMillion,
        cacheReadCostPerMillion,
        status,
      );

  static Map<String, dynamic>? _asMap(Object? value) {
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return Map<String, dynamic>.from(value);
    return null;
  }

  static String? _asNonEmptyString(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static bool? _asBool(Object? value) {
    return value is bool ? value : null;
  }

  static int? _asInt(Object? value) {
    if (value is int) return value;
    if (value is num && value.isFinite && value % 1 == 0) {
      return value.toInt();
    }
    return null;
  }

  static double? _asDouble(Object? value) {
    if (value is double && value.isFinite) return value;
    if (value is num && value.isFinite) return value.toDouble();
    return null;
  }

  static List<String> _asStringList(Object? value) {
    if (value is! List) return const <String>[];
    return value
        .whereType<String>()
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
  }
}
