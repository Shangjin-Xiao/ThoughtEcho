import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openai_dart/openai_dart.dart' as openai;
import 'package:thoughtecho/models/ai_message_content.dart';
import 'package:thoughtecho/models/ai_model_metadata.dart';
import 'package:thoughtecho/models/ai_provider_settings.dart';
import 'package:thoughtecho/models/ai_task.dart';
import 'package:thoughtecho/models/multi_ai_settings.dart';
import 'package:thoughtecho/services/agent_service.dart';
import 'package:thoughtecho/services/ai_request_compiler.dart';

void main() {
  group('AIProviderSettings non-circular capability & requiresApiKey contracts',
      () {
    test(
        'supportsThinking does not lock into true merely because thinkingLevel was set on a non-reasoning model',
        () {
      const nonReasoningWithHigh = AIProviderSettings(
        id: 'p_plain',
        name: 'Plain Chat',
        apiUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o-mini',
        providerSlug: 'openai',
        thinkingLevel: AIThinkingLevel.high,
        enableThinking: true,
      );

      expect(nonReasoningWithHigh.supportsThinking, isFalse);
      expect(
        nonReasoningWithHigh.availableThinkingLevels,
        [AIThinkingLevel.auto],
      );

      // Explicit manual override still unlocks thinking on custom/plain models.
      final overridden = nonReasoningWithHigh.copyWith(
        supportsThinkingOverride: true,
      );
      expect(overridden.supportsThinking, isTrue);
      expect(overridden.availableThinkingLevels, AIThinkingLevel.values);
    });

    test(
        'persists requiresApiKey on AIProviderSettings and honors it in MultiAISettings.providerRequiresApiKey',
        () {
      const keylessCatalogProvider = AIProviderSettings(
        id: 'p_keyless_cat',
        name: 'Local Gateway',
        apiUrl: 'https://gateway.example.internal/v1',
        model: 'llama-3.3',
        providerSlug: 'local-open-gw',
        requiresApiKey: false,
      );

      expect(
        MultiAISettings.providerRequiresApiKey(keylessCatalogProvider),
        isFalse,
      );

      final roundTripped = AIProviderSettings.fromJson(
        keylessCatalogProvider.toJson(),
      );
      expect(roundTripped.requiresApiKey, isFalse);
      expect(MultiAISettings.providerRequiresApiKey(roundTripped), isFalse);

      // Unknown custom provider without requiresApiKey defaults to true.
      const defaultCustom = AIProviderSettings(
        id: 'p_custom',
        name: 'Custom Cloud',
        apiUrl: 'https://api.custom.example/v1',
        model: 'model-a',
      );
      expect(MultiAISettings.providerRequiresApiKey(defaultCustom), isTrue);
    });
  });

  group('AIRequestCompiler.resolveThinkingLevel', () {
    const toggleableThinkingProvider = AIProviderSettings(
      id: 'p_toggle',
      name: 'Toggleable Reasoner',
      apiUrl: 'https://api.example.com/v1',
      model: 'qwen3-32b',
      modelMetadata: AIModelMetadata(
        reasoning: true,
        reasoningToggle: true,
        reasoningEfforts: ['none', 'low', 'medium', 'high', 'max'],
      ),
    );

    const alwaysOnThinkingProvider = AIProviderSettings(
      id: 'p_always_on',
      name: 'Always-On Reasoner',
      apiUrl: 'https://api.deepseek.com/v1',
      model: 'deepseek-reasoner',
      providerSlug: 'deepseek',
      modelMetadata: AIModelMetadata(
        reasoning: true,
        reasoningToggle: false,
        reasoningEfforts: ['low', 'medium', 'high'],
      ),
    );

    const nonReasoningProvider = AIProviderSettings(
      id: 'p_plain',
      name: 'Plain Chat',
      apiUrl: 'https://api.openai.com/v1',
      model: 'gpt-4o-mini',
      providerSlug: 'openai',
      modelMetadata: AIModelMetadata(reasoning: false),
    );

    test('resolves all 6 AIThinkingLevel values on a toggleable thinking model',
        () {
      // auto -> medium on general chat / agent
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: toggleableThinkingProvider.copyWith(
            thinkingLevel: AIThinkingLevel.auto,
          ),
          task: AITask.agent,
        ),
        AIThinkingLevel.medium,
      );

      for (final level in const [
        AIThinkingLevel.off,
        AIThinkingLevel.low,
        AIThinkingLevel.medium,
        AIThinkingLevel.high,
        AIThinkingLevel.max,
      ]) {
        expect(
          AIRequestCompiler.resolveThinkingLevel(
            provider: toggleableThinkingProvider.copyWith(thinkingLevel: level),
            task: AITask.agent,
          ),
          level,
          reason: 'Expected configured level $level to resolve directly',
        );
      }
    });

    test(
        'auto on dailyInsight, periodicInsight, and cardGeneration picks low for thinking models',
        () {
      for (final task in const [
        AITask.dailyInsight,
        AITask.periodicInsight,
        AITask.cardGeneration,
      ]) {
        expect(
          AIRequestCompiler.resolveThinkingLevel(
            provider: toggleableThinkingProvider,
            task: task,
          ),
          AIThinkingLevel.low,
          reason: 'auto on $task should pick low for toggleable thinking model',
        );
        expect(
          AIRequestCompiler.resolveThinkingLevel(
            provider: alwaysOnThinkingProvider,
            task: task,
          ),
          AIThinkingLevel.low,
          reason:
              'auto on $task should pick low even for always-on default-reasoning model',
        );
      }
    });

    test(
        'auto on agent omits parameter for alreadyEmitsReasoningByDefault models',
        () {
      for (final model in const [
        'gpt-oss:120b-cloud',
        'minimax-m2',
        'kimi-k2-thinking',
        'deepseek-reasoner',
      ]) {
        final provider = AIProviderSettings(
          id: 'p_default_emit',
          name: 'Default Emitter',
          apiUrl: 'https://api.example.com/v1',
          model: model,
        );
        expect(
          AIRequestCompiler.resolveThinkingLevel(
            provider: provider,
            task: AITask.agent,
          ),
          isNull,
          reason: '$model already emits reasoning by default in auto mode',
        );
      }
    });

    test(
        'explicit user thinkingLevel is respected on dailyInsight and periodicInsight',
        () {
      final highProvider = toggleableThinkingProvider.copyWith(
        thinkingLevel: AIThinkingLevel.high,
      );
      final offProvider = toggleableThinkingProvider.copyWith(
        thinkingLevel: AIThinkingLevel.off,
      );

      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: highProvider,
          task: AITask.dailyInsight,
        ),
        AIThinkingLevel.high,
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: highProvider,
          task: AITask.periodicInsight,
        ),
        AIThinkingLevel.high,
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: offProvider,
          task: AITask.dailyInsight,
        ),
        AIThinkingLevel.off,
      );
    });

    test(
        'always-on thinking models never receive off and clamp unsupported max',
        () {
      // Configured off -> clamped to null (omit thinking disable param)
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: alwaysOnThinkingProvider.copyWith(
            thinkingLevel: AIThinkingLevel.off,
          ),
          task: AITask.agent,
        ),
        isNull,
      );
      // Explicit off -> clamped to null
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: alwaysOnThinkingProvider,
          explicitLevel: AIThinkingLevel.off,
        ),
        isNull,
      );
      // Legacy enableThinking: false without background task -> clamped to null
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: alwaysOnThinkingProvider,
          legacyEnableThinking: false,
        ),
        isNull,
      );
      // Session title & dreaming background tasks pick low even if legacyEnableThinking=false is passed
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: alwaysOnThinkingProvider,
          task: AITask.sessionTitle,
          legacyEnableThinking: false,
        ),
        AIThinkingLevel.low,
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: alwaysOnThinkingProvider,
          task: AITask.dreaming,
          legacyEnableThinking: false,
        ),
        AIThinkingLevel.low,
      );
      // Unsupported max clamps down to highest available level (high)
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: alwaysOnThinkingProvider.copyWith(
            thinkingLevel: AIThinkingLevel.max,
          ),
          task: AITask.agent,
        ),
        AIThinkingLevel.high,
      );
    });

    test(
        'isConnectionTest uses off for toggleable, low for always-on, null for non-reasoning',
        () {
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: toggleableThinkingProvider.copyWith(
            thinkingLevel: AIThinkingLevel.high,
          ),
          isConnectionTest: true,
        ),
        AIThinkingLevel.off,
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: alwaysOnThinkingProvider,
          isConnectionTest: true,
        ),
        AIThinkingLevel.low,
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: nonReasoningProvider,
          isConnectionTest: true,
        ),
        isNull,
      );
    });

    test('non-reasoning models return null across tasks and explicit requests',
        () {
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: nonReasoningProvider,
          task: AITask.dailyInsight,
        ),
        isNull,
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: nonReasoningProvider,
          explicitLevel: AIThinkingLevel.high,
        ),
        isNull,
      );
      // Manual override false forces non-reasoning even on reasoning model name
      final overriddenOff = alwaysOnThinkingProvider.copyWith(
        supportsThinkingOverride: false,
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: overriddenOff,
          task: AITask.agent,
        ),
        isNull,
      );
      // Legacy OpenRouter compatibility: explicit legacyEnableThinking=false returns off
      const openRouterNonReasoning = AIProviderSettings(
        id: 'p_or_plain',
        name: 'OR Plain',
        apiUrl: 'https://openrouter.ai/api/v1',
        model: 'openai/gpt-4o-mini',
        providerSlug: 'openrouter',
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: openRouterNonReasoning,
          legacyEnableThinking: false,
        ),
        AIThinkingLevel.off,
      );
    });
  });

  group('AIRequestCompiler.applyDialectParams', () {
    test(
        'standard dialect falls back max to high without metadata, emits xhigh only when metadata declares it, and strips stray reasoning field',
        () {
      const standardNoMeta = AIProviderSettings(
        id: 'p_std',
        name: 'Standard',
        apiUrl: 'https://api.relay.example/v1',
        model: 'gpt-5-mini',
      );
      // Without metadata, max safely resolves to 'high' (not unguarded 'xhigh').
      expect(
        AIRequestCompiler.resolveWireEffort(
          standardNoMeta,
          AIThinkingLevel.max,
        ),
        'high',
      );

      // When SDK request already serialized matching reasoning_effort, needsCustomBody is false.
      final bodyMatching = <String, dynamic>{
        'model': 'gpt-5-mini',
        'reasoning_effort': 'high',
      };
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyMatching,
          provider: standardNoMeta,
          resolvedLevel: AIThinkingLevel.max,
        ),
        isFalse,
      );
      expect(bodyMatching['reasoning_effort'], 'high');

      // When metadata declares 'xhigh', max emits 'xhigh' and forces custom body.
      final standardWithXhigh = standardNoMeta.copyWith(
        modelMetadata: const AIModelMetadata(
          reasoning: true,
          reasoningEfforts: ['low', 'medium', 'high', 'xhigh'],
        ),
      );
      final bodyXhigh = <String, dynamic>{'model': 'gpt-5-mini'};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyXhigh,
          provider: standardWithXhigh,
          resolvedLevel: AIThinkingLevel.max,
        ),
        isTrue,
      );
      expect(bodyXhigh['reasoning_effort'], 'xhigh');

      // When metadata only supports ['low', 'medium'], high rewrites pre-filled 'high' -> 'medium' and flags custom body.
      final standardLowMed = standardNoMeta.copyWith(
        modelMetadata: const AIModelMetadata(
          reasoning: true,
          reasoningEfforts: ['low', 'medium'],
        ),
      );
      final bodyClamped = <String, dynamic>{
        'model': 'gpt-5-mini',
        'reasoning_effort': 'high',
      };
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyClamped,
          provider: standardLowMed,
          resolvedLevel: AIThinkingLevel.high,
        ),
        isTrue,
      );
      expect(bodyClamped['reasoning_effort'], 'medium');

      // off without 'none' in metadata omits/removes reasoning_effort to avoid HTTP 400
      final bodyOffSafe = <String, dynamic>{
        'model': 'gpt-5-mini',
        'reasoning_effort': 'medium',
      };
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOffSafe,
          provider: standardNoMeta,
          resolvedLevel: AIThinkingLevel.off,
        ),
        isTrue,
      );
      expect(bodyOffSafe.containsKey('reasoning_effort'), isFalse);

      // off WITH 'none' in metadata sends reasoning_effort: 'none'
      final standardSupportsNone = standardNoMeta.copyWith(
        modelMetadata: const AIModelMetadata(
          reasoning: true,
          reasoningEfforts: ['none', 'low', 'medium', 'high'],
        ),
      );
      final bodyOffExplicit = <String, dynamic>{'model': 'gpt-5-mini'};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOffExplicit,
          provider: standardSupportsNone,
          resolvedLevel: AIThinkingLevel.off,
        ),
        isTrue,
      );
      expect(bodyOffExplicit['reasoning_effort'], 'none');

      // Defensively strips stray OpenRouter 'reasoning' key on standard dialect
      final bodyStray = <String, dynamic>{
        'reasoning': {'effort': 'low', 'exclude': false},
      };
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyStray,
          provider: standardNoMeta,
          resolvedLevel: null,
        ),
        isTrue,
      );
      expect(bodyStray.containsKey('reasoning'), isFalse);
    });

    test(
        'openRouter dialect encodes reasoning {effort, exclude}, strips stray reasoning_effort, and preserves SDK path when already matching',
        () {
      const openRouter = AIProviderSettings(
        id: 'p_or',
        name: 'OpenRouter',
        apiUrl: 'https://openrouter.ai/api/v1',
        model: 'anthropic/claude-sonnet-4.5',
        providerSlug: 'openrouter',
      );
      expect(openRouter.openAIDialect, OpenAIDialect.openRouter);

      final bodyOff = <String, dynamic>{'reasoning_effort': 'medium'};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOff,
          provider: openRouter,
          resolvedLevel: AIThinkingLevel.off,
        ),
        isTrue,
      );
      expect(bodyOff.containsKey('reasoning_effort'), isFalse);
      expect(bodyOff['reasoning'], {'effort': 'none', 'exclude': true});

      // Already matching SDK-serialized OpenRouterReasoning -> returns false (keeps SDK retries)
      final bodyAlreadyMatching = <String, dynamic>{
        'reasoning': {'effort': 'low', 'exclude': false},
      };
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyAlreadyMatching,
          provider: openRouter,
          resolvedLevel: AIThinkingLevel.low,
        ),
        isFalse,
      );

      // Auto + medium does NOT override OpenRouter default and strips stray reasoning_effort
      final bodyAutoMed = <String, dynamic>{'reasoning_effort': 'medium'};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyAutoMed,
          provider: openRouter,
          resolvedLevel: AIThinkingLevel.medium,
        ),
        isTrue,
      );
      expect(bodyAutoMed.containsKey('reasoning_effort'), isFalse);
      expect(bodyAutoMed.containsKey('reasoning'), isFalse);

      // Explicit high injects reasoning
      final bodyExplicitHigh = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyExplicitHigh,
          provider: openRouter.copyWith(thinkingLevel: AIThinkingLevel.high),
          resolvedLevel: AIThinkingLevel.high,
        ),
        isTrue,
      );
      expect(
          bodyExplicitHigh['reasoning'], {'effort': 'high', 'exclude': false});
    });

    test(
        'deepseek dialect encodes thinking {type}, strips stray reasoning_effort when unsupported, and respects always-on guard',
        () {
      const deepseekNoEfforts = AIProviderSettings(
        id: 'p_ds_v32',
        name: 'DeepSeek Hybrid',
        apiUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-v3.2',
        providerSlug: 'deepseek',
      );
      expect(deepseekNoEfforts.openAIDialect, OpenAIDialect.deepseek);

      // Pre-populated reasoning_effort must be stripped so DeepSeek never gets dual params
      final bodyOnNoEfforts = <String, dynamic>{'reasoning_effort': 'medium'};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOnNoEfforts,
          provider: deepseekNoEfforts,
          resolvedLevel: AIThinkingLevel.medium,
        ),
        isTrue,
      );
      expect(bodyOnNoEfforts['thinking'], {'type': 'enabled'});
      expect(bodyOnNoEfforts.containsKey('reasoning_effort'), isFalse);

      // With metadata reasoningEfforts declared, emits both thinking and reasoning_effort
      final deepseekWithEfforts = deepseekNoEfforts.copyWith(
        modelMetadata: const AIModelMetadata(
          reasoning: true,
          reasoningToggle: true,
          reasoningEfforts: ['low', 'high'],
        ),
      );
      final bodyOn = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOn,
          provider: deepseekWithEfforts,
          resolvedLevel: AIThinkingLevel.high,
        ),
        isTrue,
      );
      expect(bodyOn['thinking'], {'type': 'enabled'});
      expect(bodyOn['reasoning_effort'], 'high');

      final bodyOff = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOff,
          provider: deepseekWithEfforts,
          resolvedLevel: AIThinkingLevel.off,
        ),
        isTrue,
      );
      expect(bodyOff['thinking'], {'type': 'disabled'});

      // Always-on deepseek-reasoner must not receive thinking: disabled
      const deepseekAlwaysOn = AIProviderSettings(
        id: 'p_ds_r',
        name: 'DeepSeek Reasoner',
        apiUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-reasoner',
        providerSlug: 'deepseek',
      );
      final bodyAlwaysOnOff = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyAlwaysOnOff,
          provider: deepseekAlwaysOn,
          resolvedLevel: AIThinkingLevel.off,
        ),
        isFalse,
      );
      expect(bodyAlwaysOnOff.containsKey('thinking'), isFalse);
    });

    test(
        'dashscope dialect encodes enable_thinking + thinking_budget for low and strips stray reasoning_effort',
        () {
      const dashscope = AIProviderSettings(
        id: 'p_dash',
        name: 'DashScope',
        apiUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
        model: 'qwen3-max',
        providerSlug: 'alibaba-cn',
      );
      expect(dashscope.openAIDialect, OpenAIDialect.dashscope);

      final bodyOff = <String, dynamic>{'reasoning_effort': 'medium'};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOff,
          provider: dashscope,
          resolvedLevel: AIThinkingLevel.off,
        ),
        isTrue,
      );
      expect(bodyOff['enable_thinking'], isFalse);
      expect(bodyOff.containsKey('reasoning_effort'), isFalse);
      expect(bodyOff.containsKey('thinking_budget'), isFalse);

      final bodyLow = <String, dynamic>{'reasoning_effort': 'low'};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyLow,
          provider: dashscope,
          resolvedLevel: AIThinkingLevel.low,
        ),
        isTrue,
      );
      expect(bodyLow['enable_thinking'], isTrue);
      expect(bodyLow['thinking_budget'], 1024);
      expect(bodyLow.containsKey('reasoning_effort'), isFalse);

      final bodyHigh = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyHigh,
          provider: dashscope,
          resolvedLevel: AIThinkingLevel.high,
        ),
        isTrue,
      );
      expect(bodyHigh['enable_thinking'], isTrue);
      expect(bodyHigh.containsKey('thinking_budget'), isFalse);
    });

    test(
        'zhipuGlm dialect encodes thinking {type}, strips stray reasoning_effort, and skips disabled on always-on GLM',
        () {
      const zhipuHybrid = AIProviderSettings(
        id: 'p_zhipu',
        name: 'Zhipu',
        apiUrl: 'https://open.bigmodel.cn/api/paas/v4',
        model: 'glm-4.5',
        providerSlug: 'zhipuai',
      );
      expect(zhipuHybrid.openAIDialect, OpenAIDialect.zhipuGlm);

      final bodyOn = <String, dynamic>{'reasoning_effort': 'medium'};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOn,
          provider: zhipuHybrid,
          resolvedLevel: AIThinkingLevel.medium,
        ),
        isTrue,
      );
      expect(bodyOn['thinking'], {'type': 'enabled'});
      expect(bodyOn.containsKey('reasoning_effort'), isFalse);

      final bodyOff = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOff,
          provider: zhipuHybrid,
          resolvedLevel: AIThinkingLevel.off,
        ),
        isTrue,
      );
      expect(bodyOff['thinking'], {'type': 'disabled'});

      const zhipuAlwaysOn = AIProviderSettings(
        id: 'p_zhipu6',
        name: 'Zhipu 6',
        apiUrl: 'https://open.bigmodel.cn/api/paas/v4',
        model: 'glm-6',
        providerSlug: 'zhipuai',
      );
      final bodyAlwaysOnOff = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyAlwaysOnOff,
          provider: zhipuAlwaysOn,
          resolvedLevel: AIThinkingLevel.off,
        ),
        isFalse,
      );
      expect(bodyAlwaysOnOff.containsKey('thinking'), isFalse);
    });

    test(
        'ollamaLocal dialect uses reasoning_effort:none for off, think:true for on, and strips stray reasoning_effort in auto mode',
        () {
      const ollama = AIProviderSettings(
        id: 'ollama_local',
        name: 'Local Ollama',
        apiUrl: 'http://localhost:11434/v1',
        model: 'qwen3:8b',
        providerSlug: 'ollama_local',
      );
      expect(ollama.openAIDialect, OpenAIDialect.ollamaLocal);

      final bodyOff = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOff,
          provider: ollama,
          resolvedLevel: AIThinkingLevel.off,
        ),
        isTrue,
      );
      expect(bodyOff['reasoning_effort'], 'none');
      expect(bodyOff.containsKey('think'), isFalse);

      // Auto mode on -> think: true only (pre-existing reasoning_effort stripped)
      final bodyAutoOn = <String, dynamic>{'reasoning_effort': 'medium'};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyAutoOn,
          provider: ollama,
          resolvedLevel: AIThinkingLevel.medium,
        ),
        isTrue,
      );
      expect(bodyAutoOn['think'], isTrue);
      expect(bodyAutoOn.containsKey('reasoning_effort'), isFalse);

      // Explicit high -> think: true + reasoning_effort: high
      final bodyExplicitHigh = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyExplicitHigh,
          provider: ollama.copyWith(thinkingLevel: AIThinkingLevel.high),
          resolvedLevel: AIThinkingLevel.high,
        ),
        isTrue,
      );
      expect(bodyExplicitHigh['think'], isTrue);
      expect(bodyExplicitHigh['reasoning_effort'], 'high');
    });

    test(
        'geminiCompat dialect injects include_thoughts, supports allowGeminiOffEffort for tests/background, and protects always-on Gemini 3',
        () {
      const gemini25 = AIProviderSettings(
        id: 'p_gem25',
        name: 'Gemini 2.5',
        apiUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
        model: 'gemini-2.5-flash',
        providerSlug: 'google',
      );
      expect(gemini25.openAIDialect, OpenAIDialect.geminiCompat);

      final bodyOn = <String, dynamic>{
        'extra_body': <String, dynamic>{
          'custom_flag': 1,
          'google': <String, dynamic>{'existing_key': 'keep'},
        },
      };
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyOn,
          provider: gemini25,
          resolvedLevel: AIThinkingLevel.low,
        ),
        isTrue,
      );
      expect(bodyOn['reasoning_effort'], 'low');
      final extra = bodyOn['extra_body'] as Map<String, dynamic>;
      expect(extra['custom_flag'], 1);
      final google = extra['google'] as Map<String, dynamic>;
      expect(google['existing_key'], 'keep');
      expect(
        (google['thinking_config'] as Map<String, dynamic>)['include_thoughts'],
        isTrue,
      );

      // allowGeminiOffEffort enables reasoning_effort: none on auto Gemini 2.5 (connection test / dreaming)
      final bodyTaskOff = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyTaskOff,
          provider: gemini25,
          resolvedLevel: AIThinkingLevel.off,
          allowGeminiOffEffort: true,
        ),
        isTrue,
      );
      expect(bodyTaskOff['reasoning_effort'], 'none');

      // Explicit off on toggleable Gemini 2.5 -> reasoning_effort: none
      final bodyExplicitOff = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyExplicitOff,
          provider: gemini25.copyWith(thinkingLevel: AIThinkingLevel.off),
          resolvedLevel: AIThinkingLevel.off,
        ),
        isTrue,
      );
      expect(bodyExplicitOff['reasoning_effort'], 'none');

      // Always-on Gemini 3.x never sends reasoning_effort: none even with allowGeminiOffEffort
      const gemini3 = AIProviderSettings(
        id: 'p_gem3',
        name: 'Gemini 3',
        apiUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
        model: 'gemini-3.8-flash',
        providerSlug: 'google',
      );
      final bodyAlwaysOnOff = <String, dynamic>{};
      expect(
        AIRequestCompiler.applyDialectParams(
          bodyAlwaysOnOff,
          provider: gemini3.copyWith(thinkingLevel: AIThinkingLevel.off),
          resolvedLevel: AIThinkingLevel.off,
          allowGeminiOffEffort: true,
        ),
        isFalse,
      );
      expect(bodyAlwaysOnOff.containsKey('reasoning_effort'), isFalse);
    });

    test(
        'omits temperature when metadata.temperature is false or OpenAI official o/GPT-5, and rewrites max_tokens to max_completion_tokens',
        () {
      // 1. Metadata temperature == false strips temperature even when resolvedLevel is null
      const noTempCustom = AIProviderSettings(
        id: 'p_notemp',
        name: 'No Temp Relay',
        apiUrl: 'https://api.relay.example/v1',
        model: 'custom-model',
        modelMetadata: AIModelMetadata(temperature: false),
      );
      final relayBody = <String, dynamic>{
        'model': 'custom-model',
        'temperature': 0.7,
        'max_tokens': 4096,
      };
      expect(
        AIRequestCompiler.applyDialectParams(
          relayBody,
          provider: noTempCustom,
          resolvedLevel: null,
        ),
        isTrue,
      );
      expect(relayBody.containsKey('temperature'), isFalse);
      // Non-OpenAI official URL keeps max_tokens unchanged
      expect(relayBody['max_tokens'], 4096);
      expect(relayBody.containsKey('max_completion_tokens'), isFalse);

      // 2. OpenAI official o3 / gpt-5 omits temperature AND rewrites max_tokens -> max_completion_tokens
      for (final model in const [
        'o1',
        'o3-mini',
        'o4-mini',
        'gpt-5',
        'gpt-5.2'
      ]) {
        final openaiProvider = AIProviderSettings(
          id: 'p_oai',
          name: 'OpenAI',
          apiUrl: 'https://api.openai.com/v1',
          model: model,
          providerSlug: 'openai',
        );
        final body = <String, dynamic>{
          'model': model,
          'temperature': 0.8,
          'max_tokens': 8192,
        };
        expect(
          AIRequestCompiler.applyDialectParams(
            body,
            provider: openaiProvider,
            resolvedLevel: AIThinkingLevel.medium,
          ),
          isTrue,
          reason: 'Expected custom body transform for OpenAI $model',
        );
        expect(body.containsKey('temperature'), isFalse);
        expect(body.containsKey('max_tokens'), isFalse);
        expect(body['max_completion_tokens'], 8192);
        expect(body['reasoning_effort'], 'medium');
      }

      // 3. OpenAI official gpt-4o keeps both temperature and max_tokens intact
      const gpt4o = AIProviderSettings(
        id: 'p_oai_4o',
        name: 'OpenAI 4o',
        apiUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o',
        providerSlug: 'openai',
      );
      final gpt4oBody = <String, dynamic>{
        'model': 'gpt-4o',
        'temperature': 0.7,
        'max_tokens': 2048,
      };
      expect(
        AIRequestCompiler.applyDialectParams(
          gpt4oBody,
          provider: gpt4o,
          resolvedLevel: null,
        ),
        isFalse,
      );
      expect(gpt4oBody['temperature'], 0.7);
      expect(gpt4oBody['max_tokens'], 2048);
    });

    test(
        'toOpenAIDartReasoningEffort, toOpenAIDartReasoningEffortFor, and toOpenRouterReasoning align with resolveWireEffort',
        () {
      expect(
        AIRequestCompiler.toOpenAIDartReasoningEffort(AIThinkingLevel.low),
        openai.ReasoningEffort.low,
      );
      expect(
        AIRequestCompiler.toOpenAIDartReasoningEffort(AIThinkingLevel.medium),
        openai.ReasoningEffort.medium,
      );
      expect(
        AIRequestCompiler.toOpenAIDartReasoningEffort(AIThinkingLevel.high),
        openai.ReasoningEffort.high,
      );
      expect(
        AIRequestCompiler.toOpenAIDartReasoningEffort(AIThinkingLevel.max),
        openai.ReasoningEffort.high,
      );
      expect(
        AIRequestCompiler.toOpenAIDartReasoningEffort(AIThinkingLevel.off),
        isNull,
      );

      const xhighProvider = AIProviderSettings(
        id: 'p_xhigh',
        name: 'XHigh Provider',
        apiUrl: 'https://api.relay.example/v1',
        model: 'gpt-5',
        modelMetadata: AIModelMetadata(
          reasoning: true,
          reasoningEfforts: ['low', 'medium', 'high', 'xhigh'],
        ),
      );
      // Non-SDK wire effort 'xhigh' returns null for openai_dart enum so custom body handles it.
      expect(
        AIRequestCompiler.toOpenAIDartReasoningEffortFor(
          xhighProvider,
          AIThinkingLevel.max,
        ),
        isNull,
      );

      const openRouter = AIProviderSettings(
        id: 'p_or',
        name: 'OpenRouter',
        apiUrl: 'https://openrouter.ai/api/v1',
        model: 'anthropic/claude-sonnet-4.5',
        providerSlug: 'openrouter',
      );
      final offCfg = AIRequestCompiler.toOpenRouterReasoning(
        provider: openRouter,
        resolvedLevel: AIThinkingLevel.off,
      );
      expect(offCfg?.effort, 'none');
      expect(offCfg?.exclude, isTrue);

      final autoMedCfg = AIRequestCompiler.toOpenRouterReasoning(
        provider: openRouter,
        resolvedLevel: AIThinkingLevel.medium,
      );
      expect(autoMedCfg, isNull);

      // Without metadata declaring xhigh/max, max safely maps to 'high'.
      final explicitMaxNoMeta = AIRequestCompiler.toOpenRouterReasoning(
        provider: openRouter.copyWith(thinkingLevel: AIThinkingLevel.max),
        resolvedLevel: AIThinkingLevel.max,
        isExplicitRequest: true,
      );
      expect(explicitMaxNoMeta?.effort, 'high');
      expect(explicitMaxNoMeta?.exclude, isFalse);

      // With metadata declaring xhigh, OpenRouter receives 'xhigh'.
      final explicitMaxWithMeta = AIRequestCompiler.toOpenRouterReasoning(
        provider: openRouter.copyWith(
          thinkingLevel: AIThinkingLevel.max,
          modelMetadata: const AIModelMetadata(
            reasoning: true,
            reasoningEfforts: ['low', 'medium', 'high', 'xhigh'],
          ),
        ),
        resolvedLevel: AIThinkingLevel.max,
        isExplicitRequest: true,
      );
      expect(explicitMaxWithMeta?.effort, 'xhigh');
      expect(explicitMaxWithMeta?.exclude, isFalse);
    });
  });

  group('AIChatMessagePayload & multimodal token safety', () {
    test(
        'toOpenAIMessageJson emits multimodal image_url when allowImages is true and downgrades cleanly when false',
        () {
      final bytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]);
      final payload = AIChatMessagePayload(
        role: 'user',
        parts: [
          const AITextPart('请帮我解读这张手写笔记'),
          AIImagePart(bytes: bytes, mimeType: 'image/png', detail: 'high'),
        ],
      );

      expect(payload.hasImages, isTrue);
      expect(payload.textContent, '请帮我解读这张手写笔记');

      final visionJson = payload.toOpenAIMessageJson(allowImages: true);
      expect(visionJson['role'], 'user');
      final parts = visionJson['content'] as List<Map<String, dynamic>>;
      expect(parts, hasLength(2));
      expect(parts[0], {'type': 'text', 'text': '请帮我解读这张手写笔记'});
      expect(parts[1]['type'], 'image_url');
      final imageUrl = parts[1]['image_url'] as Map<String, dynamic>;
      expect(imageUrl['url'], startsWith('data:image/png;base64,'));
      expect(imageUrl['detail'], 'high');

      // Non-vision downgrade strips base64 image cleanly into text placeholder
      final downgraded = payload.toOpenAIMessageJson(allowImages: false);
      expect(downgraded['role'], 'user');
      expect(downgraded['content'], isA<String>());
      final contentStr = downgraded['content'] as String;
      expect(contentStr, contains('请帮我解读这张手写笔记'));
      expect(
        contentStr,
        contains('[image omitted: model does not support vision]'),
      );
      expect(contentStr, isNot(contains('data:image/png')));
      expect(contentStr, isNot(contains('base64')));
    });

    test('text-only payload serializes as plain string content', () {
      final payload = AIChatMessagePayload.text(
        role: 'user',
        text: '纯文本消息',
      );
      expect(payload.hasImages, isFalse);
      expect(
        payload.toOpenAIMessageJson(allowImages: true),
        {'role': 'user', 'content': '纯文本消息'},
      );
    });

    test(
        'estimateOpenAIMessageTokens & estimateContentPartsTokens use fixed 1200-token image budget to prevent base64 explosion',
        () {
      // Simulate a ~150 KB image (~200,000 base64 chars)
      final hugeBytes = Uint8List.fromList(List<int>.filled(150 * 1024, 0xAB));
      final imagePart = AIImagePart(bytes: hugeBytes, mimeType: 'image/jpeg');
      final hugeDataUri = imagePart.toDataUri();
      expect(hugeDataUri.length, greaterThan(200000));

      final payloadTokens = estimateContentPartsTokens(
        [const AITextPart('Look at this photo'), imagePart],
        estimateTextTokens: AgentService.estimateTokens,
      );
      expect(
        payloadTokens,
        AgentService.estimateTokens('Look at this photo') +
            estimatedTokensPerImage,
      );
      expect(estimatedTokensPerImage, 1200);

      final multimodalMsg = openai.UserMessage(
        content: openai.UserPartsContent([
          const openai.TextContentPart(text: 'Look at this photo'),
          openai.ImageContentPart(url: hugeDataUri),
          openai.ImageContentPart(url: hugeDataUri),
        ]),
      );

      final estimated = estimateOpenAIMessageTokens(
        multimodalMsg,
        estimateTextTokens: AgentService.estimateTokens,
      );
      // 4 structural overhead + text tokens + 2 * 1200 fixed image tokens
      expect(
        estimated,
        4 +
            AgentService.estimateTokens('Look at this photo') +
            (2 * estimatedTokensPerImage),
      );
      // Vastly smaller than naive base64 string token count (>200,000 tokens)
      expect(estimated, lessThan(3000));

      // Verify AgentService.pruneMessages does NOT falsely trigger pruning on a short multimodal thread
      final messages = <openai.ChatMessage>[
        openai.ChatMessage.system('system'),
        multimodalMsg,
        openai.ChatMessage.assistant(
          toolCalls: [
            openai.ToolCall.functionCall(
              id: 'call_1',
              call: openai.FunctionCall(name: 'explore_notes', arguments: '{}'),
            ),
          ],
        ),
        openai.ChatMessage.tool(toolCallId: 'call_1', content: '短结果'),
      ];
      expect(AgentService.pruneMessages(messages), isFalse);
    });

    test(
        'clamps auto, connection test, and explicit levels when catalog only declares high or xhigh',
        () {
      const highOnlyProvider = AIProviderSettings(
        id: 'p_high_only',
        name: 'High Only',
        apiUrl: 'https://api.relay.example/v1',
        model: 'custom-reasoner',
        modelMetadata: AIModelMetadata(
          reasoning: true,
          reasoningEfforts: ['high'],
          reasoningToggle: false,
        ),
      );

      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: highOnlyProvider,
          task: AITask.dailyInsight,
        ),
        AIThinkingLevel.high,
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: highOnlyProvider,
          isConnectionTest: true,
        ),
        AIThinkingLevel.high,
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: highOnlyProvider,
          explicitLevel: AIThinkingLevel.low,
        ),
        AIThinkingLevel.high,
      );
      expect(
        AIRequestCompiler.resolveThinkingLevel(
          provider: highOnlyProvider,
          explicitLevel: AIThinkingLevel.off,
        ),
        isNull,
      );

      const xhighOnlyProvider = AIProviderSettings(
        id: 'p_xhigh_only',
        name: 'XHigh Only',
        apiUrl: 'https://api.relay.example/v1',
        model: 'custom-xhigh-reasoner',
        modelMetadata: AIModelMetadata(
          reasoning: true,
          reasoningEfforts: ['xhigh'],
          reasoningToggle: false,
        ),
      );
      final resolved = AIRequestCompiler.resolveThinkingLevel(
        provider: xhighOnlyProvider,
        task: AITask.periodicInsight,
      );
      expect(resolved, AIThinkingLevel.max);
      expect(
        AIRequestCompiler.resolveWireEffort(xhighOnlyProvider, resolved),
        'xhigh',
      );
      final body = <String, dynamic>{'model': 'custom-xhigh-reasoner'};
      expect(
        AIRequestCompiler.applyDialectParams(
          body,
          provider: xhighOnlyProvider,
          resolvedLevel: resolved,
        ),
        isTrue,
      );
      expect(body['reasoning_effort'], 'xhigh');
    });
  });
}
