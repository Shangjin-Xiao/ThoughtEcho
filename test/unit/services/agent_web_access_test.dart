import 'package:flutter_test/flutter_test.dart';
import 'package:openai_dart/openai_dart.dart' as openai;
import 'package:thoughtecho/models/ai_provider_settings.dart';
import 'package:thoughtecho/models/multi_ai_settings.dart';
import 'package:thoughtecho/services/agent_service.dart';
import 'package:thoughtecho/services/agent_tool.dart';
import 'package:thoughtecho/services/settings_service.dart';

import '../../test_harness.dart';

class _RecordingTool extends AgentTool {
  _RecordingTool(
    this.name, {
    this.resultContent = 'ok',
    this.isReadOnly = false,
    this.isConcurrencySafe = false,
  });

  @override
  final String name;

  @override
  final bool isReadOnly;

  @override
  final bool isConcurrencySafe;

  final String resultContent;
  int executeCount = 0;

  @override
  String get description => 'Fake tool $name';

  @override
  Map<String, Object?> get parametersSchema => const <String, Object?>{
        'type': 'object',
        'properties': <String, Object?>{},
      };

  @override
  Future<ToolResult> execute(ToolCall call) async {
    executeCount++;
    return ToolResult(toolCallId: call.id, content: resultContent);
  }
}

openai.ChatCompletion _textCompletion(String content) {
  return openai.ChatCompletion(
    object: 'chat.completion',
    model: 'test-model',
    choices: [
      openai.ChatChoice(
        message: openai.AssistantMessage(content: content),
        finishReason: openai.FinishReason.stop,
      ),
    ],
  );
}

openai.ChatCompletion _toolCallCompletion(
  String callId,
  String toolName,
) {
  return _multiToolCallCompletion([(id: callId, name: toolName)]);
}

openai.ChatCompletion _multiToolCallCompletion(
  List<({String id, String name})> calls,
) {
  return openai.ChatCompletion(
    object: 'chat.completion',
    model: 'test-model',
    choices: [
      openai.ChatChoice(
        message: openai.AssistantMessage(
          content: null,
          toolCalls: [
            for (final call in calls)
              openai.ToolCall.functionCall(
                id: call.id,
                call: openai.FunctionCall(
                  name: call.name,
                  arguments: '{}',
                ),
              ),
          ],
        ),
        finishReason: openai.FinishReason.toolCalls,
      ),
    ],
  );
}

void main() {
  late SettingsService settingsService;

  setUp(() async {
    await TestHarness.initialize();
    settingsService = await SettingsService.create();
    await settingsService.saveMultiAISettings(
      const MultiAISettings(
        providers: [
          AIProviderSettings(
            id: 'p_test',
            name: 'Test Provider',
            apiUrl: 'https://api.example.com/v1',
            model: 'test-model',
          ),
        ],
        currentProviderId: 'p_test',
      ),
    );
  });

  tearDown(() async {
    await TestHarness.tearDown();
  });

  group('SettingsService Thoughter switches', () {
    test('agentWebAccessEnabled defaults to true and persists toggles',
        () async {
      expect(settingsService.agentWebAccessEnabled, isTrue);

      await settingsService.setAgentWebAccessEnabled(false);
      expect(settingsService.agentWebAccessEnabled, isFalse);

      await settingsService.setAgentWebAccessEnabled(true);
      expect(settingsService.agentWebAccessEnabled, isTrue);
    });

    test('thoughterOnboardingVersion defaults to 0 and tracks completion',
        () async {
      expect(settingsService.thoughterOnboardingVersion, 0);
      expect(settingsService.hasCompletedThoughterOnboarding, isFalse);

      await settingsService.setThoughterOnboardingVersion(
        SettingsService.currentThoughterOnboardingVersion,
      );
      expect(
        settingsService.thoughterOnboardingVersion,
        SettingsService.currentThoughterOnboardingVersion,
      );
      expect(settingsService.hasCompletedThoughterOnboarding, isTrue);
    });
  });

  group('AgentService web access 3-layer gating', () {
    test('buildOpenAITools includes web tools when ON and strips both when OFF',
        () {
      final service = AgentService(
        settingsService: settingsService,
        tools: [
          _RecordingTool('explore_notes'),
          _RecordingTool('web_search'),
          _RecordingTool('web_fetch'),
          _RecordingTool('ask_user'),
        ],
      );

      final enabledNames = service
          .buildOpenAITools(webAccessEnabled: true)
          .map((t) => t.function.name)
          .toList();
      expect(
        enabledNames,
        containsAll(
          <String>['explore_notes', 'web_search', 'web_fetch', 'ask_user'],
        ),
      );

      final disabledNames = service
          .buildOpenAITools(webAccessEnabled: false)
          .map((t) => t.function.name)
          .toList();
      expect(disabledNames, containsAll(<String>['explore_notes', 'ask_user']));
      expect(disabledNames, isNot(contains('web_search')));
      expect(disabledNames, isNot(contains('web_fetch')));
    });

    test(
        'buildSystemPrompt adapts cleanly to ON vs OFF and saves tokens when OFF',
        () {
      final service = AgentService(
        settingsService: settingsService,
        tools: const [],
      );

      final promptOn = service.buildSystemPrompt(webAccessEnabled: true);
      expect(promptOn, contains('web_search'));
      expect(promptOn, contains('web_fetch'));
      expect(promptOn, contains('核查不确定的外部或实时信息'));
      expect(promptOn, contains('<web_content'));
      expect(
        promptOn,
        contains(
          'https://raw.githubusercontent.com/Shangjin-Xiao/ThoughtEcho/main/docs/USER_MANUAL.md',
        ),
      );

      final promptOff = service.buildSystemPrompt(webAccessEnabled: false);
      expect(promptOff, contains('联网访问当前已关闭'));
      expect(promptOff, contains('不要尝试调用联网工具'));
      expect(promptOff, contains('不要臆测实时或外部信息'));
      expect(promptOff, contains('AI 设置'));
      expect(promptOff, isNot(contains('web_search')));
      expect(promptOff, isNot(contains('web_fetch')));
      expect(promptOff, isNot(contains('<web_content')));
      expect(promptOff.length, lessThan(promptOn.length));
    });

    test(
      'runAgent() hides web tools and blocks hallucinated web_search/web_fetch calls when OFF',
      () async {
        await settingsService.setAgentWebAccessEnabled(false);

        final localTool = _RecordingTool('explore_notes');
        final webSearchTool = _RecordingTool('web_search');
        final webFetchTool = _RecordingTool('web_fetch');

        final capturedToolNames = <List<String>>[];
        final capturedToolFeedback = <String>[];
        var round = 0;
        final service = AgentService(
          settingsService: settingsService,
          tools: [localTool, webSearchTool, webFetchTool],
          apiKeyResolver: (_) async => 'test-key',
          completionRequester: ({
            required provider,
            required messages,
            required tools,
            required temperature,
            required maxTokens,
          }) async {
            round++;
            capturedToolNames.add(tools.map((t) => t.function.name).toList());
            for (final msg in messages) {
              if (msg is openai.ToolMessage) {
                capturedToolFeedback.add(msg.content);
              }
            }
            if (round == 1) {
              return _toolCallCompletion('call_web_1', 'web_search');
            }
            if (round == 2) {
              return _toolCallCompletion('call_web_2', 'web_fetch');
            }
            return _textCompletion('当前未开启联网访问，请在 AI 设置中开启。');
          },
        );

        final response = await service.runAgent(userMessage: '今天有什么新闻');
        expect(response.content, contains('未开启联网访问'));
        expect(webSearchTool.executeCount, 0);
        expect(webFetchTool.executeCount, 0);
        expect(capturedToolNames.first, ['explore_notes']);
        expect(
          capturedToolFeedback.any(
            (text) => text.contains('联网访问当前已关闭') && text.contains('AI 设置'),
          ),
          isTrue,
        );
      },
    );

    test('runAgent() exposes and executes web tools normally when ON',
        () async {
      await settingsService.setAgentWebAccessEnabled(true);

      final webSearchTool = _RecordingTool(
        'web_search',
        resultContent: 'search result',
      );
      final webFetchTool = _RecordingTool(
        'web_fetch',
        resultContent: 'fetched page',
      );

      final capturedToolNames = <List<String>>[];
      var round = 0;
      final service = AgentService(
        settingsService: settingsService,
        tools: [webSearchTool, webFetchTool],
        apiKeyResolver: (_) async => 'test-key',
        completionRequester: ({
          required provider,
          required messages,
          required tools,
          required temperature,
          required maxTokens,
        }) async {
          round++;
          capturedToolNames.add(tools.map((t) => t.function.name).toList());
          if (round == 1) {
            return _toolCallCompletion('call_web_ok', 'web_search');
          }
          return _textCompletion('已查到最新信息。');
        },
      );

      final response = await service.runAgent(userMessage: '帮我核查一下最新天气');
      expect(response.content, contains('已查到最新信息'));
      expect(webSearchTool.executeCount, 1);
      expect(
        capturedToolNames.first,
        containsAll(<String>['web_search', 'web_fetch']),
      );
    });

    test(
      'runAgent() keeps initial OFF webAccessEnabled snapshot even if toggled ON mid-run (sequential & parallel)',
      () async {
        await settingsService.setAgentWebAccessEnabled(false);

        final webSearchTool = _RecordingTool(
          'web_search',
          isReadOnly: true,
          isConcurrencySafe: true,
        );
        final webFetchTool = _RecordingTool(
          'web_fetch',
          isReadOnly: true,
          isConcurrencySafe: true,
        );

        final capturedToolFeedback = <String>[];
        var round = 0;
        final service = AgentService(
          settingsService: settingsService,
          tools: [webSearchTool, webFetchTool],
          apiKeyResolver: (_) async => 'test-key',
          completionRequester: ({
            required provider,
            required messages,
            required tools,
            required temperature,
            required maxTokens,
          }) async {
            round++;
            for (final msg in messages) {
              if (msg is openai.ToolMessage) {
                capturedToolFeedback.add(msg.content);
              }
            }
            if (round == 1) {
              // Simulate user turning web access ON mid-run before tool execution.
              await settingsService.setAgentWebAccessEnabled(true);
              return _toolCallCompletion('call_seq_web', 'web_search');
            }
            if (round == 2) {
              // Also exercise the parallel read-only execution branch.
              return _multiToolCallCompletion([
                (id: 'call_par_search', name: 'web_search'),
                (id: 'call_par_fetch', name: 'web_fetch'),
              ]);
            }
            return _textCompletion('本轮按开始时的关闭联网快照执行。');
          },
        );

        final response = await service.runAgent(userMessage: '中途开启联网测试');
        expect(response.content, contains('关闭联网快照'));
        expect(webSearchTool.executeCount, 0);
        expect(webFetchTool.executeCount, 0);
        expect(
          capturedToolFeedback
              .where((text) => text.contains('联网访问当前已关闭'))
              .length,
          greaterThanOrEqualTo(3),
        );
      },
    );
  });
}
