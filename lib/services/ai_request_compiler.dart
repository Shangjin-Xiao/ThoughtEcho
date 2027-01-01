import 'package:openai_dart/openai_dart.dart' as openai;

import '../models/ai_model_metadata.dart';
import '../models/ai_provider_settings.dart';
import '../models/ai_task.dart';

/// 统一的 OpenAI 兼容请求编译与方言参数转换器。
///
/// 由 `OpenAIStreamService`、`AgentService`、`AIService` 与 `AIConnectionTester` 共享，
/// 作为思考等级解析、厂商方言参数注入与高危 HTTP 400 防护的单一真相源。
class AIRequestCompiler {
  const AIRequestCompiler._();

  static final RegExp _openAiOfficialReasoningRegex =
      RegExp(r'(^|[/\-_])(o1|o3|o4)\b|gpt-?[5-9]');

  /// 默认就返回思考内容、在 `auto` 模式下不需要额外注入 `reasoning_effort` 的模型族。
  static bool alreadyEmitsReasoningByDefault(String model) {
    final m = model.trim().toLowerCase();
    return m.contains('gpt-oss') ||
        m.contains('minimax') ||
        m.contains('kimi-k2-thinking') ||
        m.contains('deepseek-reasoner');
  }

  /// 按「任务类型 + 用户思考等级 + 模型能力」解析本次请求最终下发的思考档位。
  ///
  /// 返回 `null` 表示**彻底省略思考参数**（安全默认，避免对非思考模型或不支持关闭的模型触发 400）。
  static AIThinkingLevel? resolveThinkingLevel({
    required AIProviderSettings provider,
    AITask? task,
    AIThinkingLevel? explicitLevel,
    bool? legacyEnableThinking,
    bool isConnectionTest = false,
  }) {
    if (!provider.supportsThinking) {
      // 兼容旧路径显式为 OpenRouter 传 false 时附带 exclude
      if (legacyEnableThinking == false &&
          provider.openAIDialect == OpenAIDialect.openRouter) {
        return AIThinkingLevel.off;
      }
      // 兼容调用方在未收录目录的自定义模型（如本地 Ollama 自定义模型名）上显式传 enableThinking: true
      if (legacyEnableThinking == true &&
          provider.supportsThinkingOverride != false &&
          provider.modelMetadata?.reasoning != false &&
          !AIProviderSettings.isLikelyNonChatModel(provider.model)) {
        return AIThinkingLevel.high;
      }
      return null;
    }

    if (isConnectionTest) {
      return _clampLevelForModel(
        provider,
        provider.isAlwaysOnThinkingModel
            ? AIThinkingLevel.low
            : AIThinkingLevel.off,
      );
    }

    // 极短后台工具任务（标题生成 / 后台记忆整理）：可关则关，常驻思考模型压低至 low
    if (task == AITask.sessionTitle || task == AITask.dreaming) {
      return _clampLevelForModel(
        provider,
        provider.isAlwaysOnThinkingModel
            ? AIThinkingLevel.low
            : AIThinkingLevel.off,
      );
    }

    if (explicitLevel != null && explicitLevel != AIThinkingLevel.auto) {
      return _clampLevelForModel(provider, explicitLevel);
    }

    if (legacyEnableThinking != null) {
      if (!legacyEnableThinking) {
        return _clampLevelForModel(provider, AIThinkingLevel.off);
      }
      final configured = provider.effectiveThinkingLevel;
      if (configured != AIThinkingLevel.auto &&
          configured != AIThinkingLevel.off) {
        return _clampLevelForModel(provider, configured);
      }
      return _clampLevelForModel(provider, AIThinkingLevel.high);
    }

    final configured = provider.effectiveThinkingLevel;
    if (configured != AIThinkingLevel.auto) {
      return _clampLevelForModel(provider, configured);
    }

    // 以下为「自动（由程序决定）」策略：
    // 1. 今日思考 / 周期洞察 / 卡片生成：思考模型自动开 low，兼顾质量与响应速度。
    if (task == AITask.dailyInsight ||
        task == AITask.periodicInsight ||
        task == AITask.cardGeneration) {
      return _clampLevelForModel(provider, AIThinkingLevel.low);
    }

    // 2. 主对话 / Agent：默认已吐推理的模型不额外注参；需要显式唤醒的模型（如 Gemma 4、
    //    Gemini 兼容层、本地 Ollama 混合模型）按中档开启，避免思考莫名消失。
    if (alreadyEmitsReasoningByDefault(provider.model)) {
      return null;
    }
    return _clampLevelForModel(provider, AIThinkingLevel.medium);
  }

  /// 将不支持的档位安全收敛到模型允许范围（绝不给常驻思考模型发 `off`，
  /// 且在目录仅声明子集档位时回退到最近可用档位；无可选项时返回 `null` 省略参数）。
  static AIThinkingLevel? _clampLevelForModel(
    AIProviderSettings provider,
    AIThinkingLevel desired,
  ) {
    final available = provider.availableThinkingLevels;
    if (desired == AIThinkingLevel.off) {
      if (provider.isAlwaysOnThinkingModel ||
          !available.contains(AIThinkingLevel.off)) {
        return null;
      }
      return AIThinkingLevel.off;
    }
    if (available.contains(desired)) {
      return desired;
    }
    final fallbackOrder = switch (desired) {
      AIThinkingLevel.low => const <AIThinkingLevel>[
          AIThinkingLevel.medium,
          AIThinkingLevel.high,
          AIThinkingLevel.max,
        ],
      AIThinkingLevel.medium => const <AIThinkingLevel>[
          AIThinkingLevel.high,
          AIThinkingLevel.low,
          AIThinkingLevel.max,
        ],
      AIThinkingLevel.high => const <AIThinkingLevel>[
          AIThinkingLevel.max,
          AIThinkingLevel.medium,
          AIThinkingLevel.low,
        ],
      AIThinkingLevel.max => const <AIThinkingLevel>[
          AIThinkingLevel.high,
          AIThinkingLevel.medium,
          AIThinkingLevel.low,
        ],
      AIThinkingLevel.auto || AIThinkingLevel.off => const <AIThinkingLevel>[],
    };
    for (final candidate in fallbackOrder) {
      if (available.contains(candidate)) {
        return candidate;
      }
    }
    return null;
  }

  /// 计算最终线协议 `effort` 字符串（无目录声明时 `max` 安全回退为 `'high'`，仅当目录声明支持 `'max'`/`'xhigh'` 才下发；
  /// 若目录显式声明了非空 effort 列表且均不匹配则返回 `null` 由调用方省略）。
  static String? resolveWireEffort(
    AIProviderSettings provider,
    AIThinkingLevel? resolvedLevel,
  ) {
    if (resolvedLevel == null || resolvedLevel == AIThinkingLevel.auto) {
      return null;
    }
    final metadata = provider.modelMetadata;
    if (metadata != null && metadata.reasoningEfforts.isNotEmpty) {
      return metadata.resolveEffortWireValue(resolvedLevel);
    }
    return _defaultEffortWire(resolvedLevel);
  }

  /// 转为 `openai_dart` 原生支持的 `ReasoningEffort`（严格使用与 [applyDialectParams] 一致的 wire 值）。
  static openai.ReasoningEffort? toOpenAIDartReasoningEffortFor(
    AIProviderSettings provider,
    AIThinkingLevel? resolvedLevel,
  ) {
    final wire = resolveWireEffort(provider, resolvedLevel);
    return switch (wire) {
      'low' => openai.ReasoningEffort.low,
      'medium' => openai.ReasoningEffort.medium,
      'high' => openai.ReasoningEffort.high,
      _ => null,
    };
  }

  /// 转为 `openai_dart` 原生支持的 `ReasoningEffort`（通用映射）。
  static openai.ReasoningEffort? toOpenAIDartReasoningEffort(
    AIThinkingLevel? level,
  ) {
    return switch (level) {
      AIThinkingLevel.low => openai.ReasoningEffort.low,
      AIThinkingLevel.medium => openai.ReasoningEffort.medium,
      AIThinkingLevel.high ||
      AIThinkingLevel.max =>
        openai.ReasoningEffort.high,
      _ => null,
    };
  }

  /// 转为 OpenRouter 的 `OpenRouterReasoning` 配置。
  static openai.OpenRouterReasoning? toOpenRouterReasoning({
    required AIProviderSettings provider,
    required AIThinkingLevel? resolvedLevel,
    bool isExplicitRequest = false,
  }) {
    if (provider.openAIDialect != OpenAIDialect.openRouter) return null;
    if (resolvedLevel == null) return null;
    if (!isExplicitRequest &&
        provider.effectiveThinkingLevel == AIThinkingLevel.auto) {
      if (resolvedLevel == AIThinkingLevel.medium) {
        return null;
      }
    }
    if (resolvedLevel == AIThinkingLevel.off) {
      return const openai.OpenRouterReasoning(
        effort: 'none',
        exclude: true,
      );
    }
    final wire = resolveWireEffort(provider, resolvedLevel);
    if (wire == null) return null;
    return openai.OpenRouterReasoning(
      effort: wire,
      exclude: false,
    );
  }

  /// 向 OpenAI 兼容请求 JSON 注入厂商方言思考参数与高危 400 防护裁剪。
  ///
  /// 返回 `true` 表示请求体相对 `openai_dart` 原生序列化发生了实质增删改，
  /// 调用方应通过自定义 HTTP JSON 请求发送。
  static bool applyDialectParams(
    Map<String, dynamic> requestBody, {
    required AIProviderSettings provider,
    required AIThinkingLevel? resolvedLevel,
    bool isExplicitRequest = false,
    bool allowGeminiOffEffort = false,
  }) {
    var needsCustomBody = false;
    final dialect = provider.openAIDialect;

    // 0. 防御性清理：禁止非标准方言残留上层误填的 reasoning_effort，防止双参数触发 400
    if (dialect != OpenAIDialect.standard &&
        requestBody.remove('reasoning_effort') != null) {
      needsCustomBody = true;
    }
    if (dialect != OpenAIDialect.openRouter &&
        requestBody.remove('reasoning') != null) {
      needsCustomBody = true;
    }

    // 1. 温度参数 400 防护：models.dev 显式标明不支持 temperature，或 OpenAI 官方 o/GPT-5 推理模型
    if (_shouldOmitTemperature(provider)) {
      if (requestBody.remove('temperature') != null) {
        needsCustomBody = true;
      }
    }

    // 2. OpenAI 官方推理模型将 max_tokens 转为 max_completion_tokens
    if (_shouldUseMaxCompletionTokens(provider) &&
        requestBody.containsKey('max_tokens')) {
      final value = requestBody.remove('max_tokens');
      if (value != null) {
        requestBody['max_completion_tokens'] = value;
        needsCustomBody = true;
      }
    }

    if (resolvedLevel == null) {
      if (dialect == OpenAIDialect.standard &&
          requestBody.remove('reasoning_effort') != null) {
        needsCustomBody = true;
      }
      return needsCustomBody;
    }

    final wireEffort = resolveWireEffort(provider, resolvedLevel);

    switch (dialect) {
      case OpenAIDialect.ollamaLocal:
        if (resolvedLevel == AIThinkingLevel.off) {
          // Ollama OpenAI 兼容端点会静默忽略 think:false，需发送 reasoning_effort:"none"
          requestBody['reasoning_effort'] = 'none';
          needsCustomBody = true;
        } else {
          requestBody['think'] = true;
          if (wireEffort != null &&
              (isExplicitRequest ||
                  provider.effectiveThinkingLevel.isExplicit)) {
            requestBody['reasoning_effort'] = wireEffort;
          }
          needsCustomBody = true;
        }
      case OpenAIDialect.geminiCompat:
        if (resolvedLevel == AIThinkingLevel.off) {
          if (!provider.isAlwaysOnThinkingModel &&
              (allowGeminiOffEffort ||
                  provider.effectiveThinkingLevel == AIThinkingLevel.off)) {
            requestBody['reasoning_effort'] = 'none';
            needsCustomBody = true;
          }
        } else {
          _injectGeminiIncludeThoughts(requestBody);
          if (wireEffort != null &&
              (isExplicitRequest ||
                  provider.effectiveThinkingLevel.isExplicit ||
                  resolvedLevel == AIThinkingLevel.low)) {
            requestBody['reasoning_effort'] = wireEffort;
          }
          needsCustomBody = true;
        }
      case OpenAIDialect.deepseek:
      case OpenAIDialect.zhipuGlm:
        if (resolvedLevel == AIThinkingLevel.off) {
          if (!provider.isAlwaysOnThinkingModel) {
            requestBody['thinking'] = const <String, dynamic>{
              'type': 'disabled',
            };
            needsCustomBody = true;
          }
        } else {
          requestBody['thinking'] = const <String, dynamic>{'type': 'enabled'};
          if (wireEffort != null &&
              (provider.modelMetadata?.reasoningEfforts.isNotEmpty ?? false)) {
            requestBody['reasoning_effort'] = wireEffort;
          }
          needsCustomBody = true;
        }
      case OpenAIDialect.dashscope:
        if (resolvedLevel == AIThinkingLevel.off) {
          requestBody['enable_thinking'] = false;
          needsCustomBody = true;
        } else {
          requestBody['enable_thinking'] = true;
          if (resolvedLevel == AIThinkingLevel.low) {
            requestBody['thinking_budget'] = 1024;
          }
          needsCustomBody = true;
        }
      case OpenAIDialect.openRouter:
        final Map<String, dynamic>? desiredReasoning;
        if (resolvedLevel == AIThinkingLevel.off) {
          desiredReasoning = const <String, dynamic>{
            'effort': 'none',
            'exclude': true,
          };
        } else if (wireEffort != null &&
            (isExplicitRequest ||
                provider.effectiveThinkingLevel.isExplicit ||
                resolvedLevel == AIThinkingLevel.low)) {
          desiredReasoning = <String, dynamic>{
            'effort': wireEffort,
            'exclude': false,
          };
        } else {
          desiredReasoning = null;
        }
        if (desiredReasoning != null) {
          final existing = requestBody['reasoning'];
          final alreadyMatches = existing is Map &&
              existing['effort'] == desiredReasoning['effort'] &&
              existing['exclude'] == desiredReasoning['exclude'];
          if (!alreadyMatches) {
            requestBody['reasoning'] = desiredReasoning;
            needsCustomBody = true;
          }
        }
      case OpenAIDialect.standard:
        if (resolvedLevel == AIThinkingLevel.off) {
          final supportsNone = provider.modelMetadata?.reasoningEfforts
                  .any((e) => e.toLowerCase() == 'none') ??
              false;
          if (supportsNone) {
            if (requestBody['reasoning_effort'] != 'none') {
              requestBody['reasoning_effort'] = 'none';
              needsCustomBody = true;
            }
          } else if (requestBody.remove('reasoning_effort') != null) {
            needsCustomBody = true;
          }
        } else if (wireEffort != null) {
          final previous = requestBody['reasoning_effort'];
          requestBody['reasoning_effort'] = wireEffort;
          if (previous != wireEffort ||
              (wireEffort != 'low' &&
                  wireEffort != 'medium' &&
                  wireEffort != 'high')) {
            needsCustomBody = true;
          }
        } else if (requestBody.remove('reasoning_effort') != null) {
          needsCustomBody = true;
        }
    }

    return needsCustomBody;
  }

  static bool _shouldOmitTemperature(AIProviderSettings provider) {
    if (provider.modelMetadata?.temperature == false) {
      return true;
    }
    final lowerUrl = provider.apiUrl.toLowerCase();
    if (lowerUrl.contains('api.openai.com') &&
        _openAiOfficialReasoningRegex.hasMatch(provider.model.toLowerCase())) {
      return true;
    }
    return false;
  }

  static bool _shouldUseMaxCompletionTokens(AIProviderSettings provider) {
    final lowerUrl = provider.apiUrl.toLowerCase();
    return lowerUrl.contains('api.openai.com') &&
        _openAiOfficialReasoningRegex.hasMatch(provider.model.toLowerCase());
  }

  static void _injectGeminiIncludeThoughts(Map<String, dynamic> requestBody) {
    final extraBody = requestBody['extra_body'] is Map<String, dynamic>
        ? Map<String, dynamic>.from(
            requestBody['extra_body'] as Map<String, dynamic>,
          )
        : <String, dynamic>{};
    final google = extraBody['google'] is Map<String, dynamic>
        ? Map<String, dynamic>.from(extraBody['google'] as Map<String, dynamic>)
        : <String, dynamic>{};
    final thinkingConfig = google['thinking_config'] is Map<String, dynamic>
        ? Map<String, dynamic>.from(
            google['thinking_config'] as Map<String, dynamic>,
          )
        : <String, dynamic>{};
    thinkingConfig['include_thoughts'] = true;
    google['thinking_config'] = thinkingConfig;
    extraBody['google'] = google;
    requestBody['extra_body'] = extraBody;
  }

  static String _defaultEffortWire(AIThinkingLevel level) {
    return switch (level) {
      AIThinkingLevel.auto => 'medium',
      AIThinkingLevel.off => 'none',
      AIThinkingLevel.low => 'low',
      AIThinkingLevel.medium => 'medium',
      AIThinkingLevel.high => 'high',
      // 未提供目录努力枚举时安全回退为 high，仅当模型目录显式支持 max/xhigh 时下发
      AIThinkingLevel.max => 'high',
    };
  }
}
