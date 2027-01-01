import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/ai_provider_settings.dart';
import 'package:thoughtecho/models/ai_task.dart';
import 'package:thoughtecho/models/multi_ai_settings.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/ai_card_generation_service.dart';
import 'package:thoughtecho/services/ai_card_generation_strategies/ai_card_generation_strategy.dart';
import 'package:thoughtecho/services/ai_card_generation_strategies/card_generation_utils.dart';
import 'package:thoughtecho/services/ai_card_generation_strategies/svg_processing_isolate.dart';
import 'package:thoughtecho/services/ai_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/utils/aptabase_helper.dart';

class _FakeAIService extends Fake implements AIService {
  _FakeAIService({this.svgResponse});

  final String? svgResponse;
  String? capturedPrompt;

  @override
  Future<bool> hasValidApiKeyAsync({AITask? task}) async => svgResponse != null;

  @override
  Future<String> generateSVG(String prompt, {AITask? task}) async {
    capturedPrompt = prompt;
    return svgResponse!;
  }
}

class _FakeSettingsService extends Fake implements SettingsService {
  _FakeSettingsService({
    required this.aiCardGenerationEnabled,
    this.localeCodeValue = 'zh',
    this.aiResponseLanguageValue,
  });

  @override
  final bool aiCardGenerationEnabled;

  final String? localeCodeValue;
  final String? aiResponseLanguageValue;

  @override
  String? get localeCode => localeCodeValue;

  @override
  String? get aiResponseLanguage => aiResponseLanguageValue;

  @override
  MultiAISettings get multiAISettings => MultiAISettings(
        providers: [
          AIProviderSettings(
            id: 'test-provider',
            name: 'Test',
            apiUrl: 'https://example.com',
            apiKey: 'sk-test',
            model: 'test-model',
            isEnabled: true,
          ),
        ],
        currentProviderId: 'test-provider',
      );
}

void main() {
  group('AICardGenerationService Isolate Logic', () {
    test('processSVGTask cleans simple SVG and injects metadata', () async {
      const rawSvg =
          '```svg\n<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100"><rect /></svg>\n```';
      final data = AICardProcessingData(
        svgContent: rawSvg,
        brandName: 'TestBrand',
        date: '2023年1月1日',
        weather: '晴',
        dayPeriod: 'morning',
      );

      final result = await processSVGTask(data);

      expect(result.svg, contains('<svg'));
      expect(result.svg, isNot(contains('```')));
      expect(result.svg, contains('TestBrand'));
      expect(result.svg, contains('2023年1月1日'));
    });

    test(
        'processSVGTask keeps brandName while skipping UI-language metadata when skipMetadataInjection is true',
        () async {
      const rawSvg =
          '```svg\n<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100"><text>Dnes</text></svg>\n```';
      final data = AICardProcessingData(
        svgContent: rawSvg,
        brandName: 'TestBrand',
        date: '2023年1月1日',
        weather: 'clear',
        dayPeriod: 'morning',
        languageCode: 'zh',
        skipMetadataInjection: true,
      );

      final result = await processSVGTask(data);
      expect(result.svg, contains('<svg'));
      expect(result.svg, isNot(contains('```')));
      expect(result.svg, contains('TestBrand'));
      expect(result.svg, isNot(contains('2023年1月1日')));
      expect(result.svg, isNot(contains('晴')));
      expect(result.svg, isNot(contains('清晨')));
      expect(result.svg, isNot(contains('上午')));
    });

    test(
        'processSVGTask does not duplicate brandName when already present and skipMetadataInjection is true',
        () async {
      const rawSvg =
          '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100"><text>Dnes</text><text>TestBrand</text></svg>';
      final data = AICardProcessingData(
        svgContent: rawSvg,
        brandName: 'TestBrand',
        date: '2023年1月1日',
        weather: 'clear',
        dayPeriod: 'morning',
        languageCode: 'zh',
        skipMetadataInjection: true,
      );

      final result = await processSVGTask(data);
      expect('TestBrand'.allMatches(result.svg).length, 1);
      expect(result.svg, isNot(contains('2023年1月1日')));
    });
  });

  group('AiCardGenerationStrategy language & date handling', () {
    test(
        'formatPromptDate formats supported template languages and keeps raw ISO date for unsupported languages',
        () {
      expect(
        AiCardGenerationStrategy.formatPromptDate(
          '2026-01-22T14:30:00.000',
          supportedTemplateLanguage: 'en',
        ),
        'Jan 22, 2026',
      );
      expect(
        AiCardGenerationStrategy.formatPromptDate(
          '2026-01-22T14:30:00.000',
          supportedTemplateLanguage: 'zh',
        ),
        '2026年1月22日',
      );
      expect(
        AiCardGenerationStrategy.formatPromptDate(
          '2026-01-22T14:30:00.000',
          supportedTemplateLanguage: null,
        ),
        '2026-01-22',
      );
    });

    test(
        'generate passes raw ISO date in prompt and preserves brandName without UI-language metadata for custom/unsupported language',
        () async {
      final aiService = _FakeAIService(
        svgResponse:
            '<svg xmlns="http://www.w3.org/2000/svg" width="400" height="600"><rect width="400" height="600"/><text>Dnes je krásně</text></svg>',
      );
      final settings = _FakeSettingsService(
        aiCardGenerationEnabled: true,
        localeCodeValue: 'en',
        aiResponseLanguageValue: 'Czech',
      );
      final strategy = AiCardGenerationStrategy(aiService, settings);
      final quote = Quote(
        id: 'q1',
        content: 'Dnes je krásný den',
        date: '2026-01-22T14:30:00.000',
        weather: 'clear',
        dayPeriod: 'morning',
      );

      final card = await strategy.generate(
        note: quote,
        brandName: 'ThoughtEcho',
        languageCode: 'en',
        customStyle: 'intelligent',
      );

      expect(aiService.capturedPrompt, isNotNull);
      expect(aiService.capturedPrompt, contains('2026-01-22'));
      expect(aiService.capturedPrompt, isNot(contains('Jan 22, 2026')));
      expect(card.svgContent, contains('ThoughtEcho'));
      expect(card.svgContent, isNot(contains('Jan 22, 2026')));
      expect(card.svgContent, isNot(contains('Clear')));
      expect(card.svgContent, isNot(contains('Morning')));
    });

    test(
        'generate in automatic mode keeps neutral ISO date and skips UI-locale metadata injection while preserving brandName',
        () async {
      final aiService = _FakeAIService(
        svgResponse:
            '<svg xmlns="http://www.w3.org/2000/svg" width="400" height="600"><rect width="400" height="600"/><text>Dnes je jasno</text></svg>',
      );
      final settings = _FakeSettingsService(
        aiCardGenerationEnabled: true,
        localeCodeValue: 'en',
        aiResponseLanguageValue: null,
      );
      final strategy = AiCardGenerationStrategy(aiService, settings);
      final quote = Quote(
        id: 'q2',
        content: 'Dnes je krásný den',
        date: '2026-01-22T14:30:00.000',
        weather: 'clear',
        dayPeriod: 'morning',
      );

      final card = await strategy.generate(
        note: quote,
        brandName: 'ThoughtEcho',
        languageCode: 'en',
        customStyle: 'intelligent',
      );

      expect(aiService.capturedPrompt, isNotNull);
      expect(aiService.capturedPrompt, contains('2026-01-22'));
      expect(aiService.capturedPrompt, isNot(contains('Jan 22, 2026')));
      expect(card.svgContent, contains('ThoughtEcho'));
      expect(card.svgContent, isNot(contains('Jan 22, 2026')));
      expect(card.svgContent, isNot(contains('Clear')));
      expect(card.svgContent, isNot(contains('Morning')));
    });

    test(
        'generate with zh-Hant skips Simplified Chinese metadata injection while preserving brandName',
        () async {
      final aiService = _FakeAIService(
        svgResponse:
            '<svg xmlns="http://www.w3.org/2000/svg" width="400" height="600"><rect width="400" height="600"/><text>多雲</text></svg>',
      );
      final settings = _FakeSettingsService(
        aiCardGenerationEnabled: true,
        localeCodeValue: 'zh',
        aiResponseLanguageValue: 'zh-Hant',
      );
      final strategy = AiCardGenerationStrategy(aiService, settings);
      final quote = Quote(
        id: 'q3',
        content: '今天的天氣很舒服',
        date: '2026-01-22T14:30:00.000',
        weather: 'cloudy',
        dayPeriod: 'morning',
      );

      final card = await strategy.generate(
        note: quote,
        brandName: '心跡',
        languageCode: 'zh',
        customStyle: 'intelligent',
      );

      expect(aiService.capturedPrompt, isNotNull);
      expect(aiService.capturedPrompt, contains('2026-01-22'));
      expect(aiService.capturedPrompt, isNot(contains('2026年1月22日')));
      expect(card.svgContent, contains('心跡'));
      expect(card.svgContent, contains('多雲'));
      expect(card.svgContent, isNot(contains('多云')));
    });
  });

  group('CardGenerationUtils', () {
    test('localizeWeather works correctly', () {
      expect(
        CardGenerationUtils.localizeWeather('clear', languageCode: 'zh'),
        '晴',
      );
      expect(
        CardGenerationUtils.localizeWeather('clear', languageCode: 'en'),
        'Clear',
      );
    });
  });

  group('AICardGenerationService 埋点测试', () {
    test('isEnabled 为 true 且进行 AI 生成时触发 ai_card_generate 埋点', () async {
      final service = AICardGenerationService(
        _FakeAIService(),
        _FakeSettingsService(aiCardGenerationEnabled: true),
      );

      String? trackedEvent;
      Map<String, Object>? trackedProps;
      AptabaseHelper.onTrackEventForTesting = (eventName, props) {
        trackedEvent = eventName;
        trackedProps = props;
      };

      try {
        final quote = Quote(id: '1', content: '测试内容', date: '2023-01-01');
        try {
          await service.generateCard(brandName: 'Brand', note: quote);
        } catch (_) {}

        expect(trackedEvent, equals('feature_used'));
        expect(trackedProps, equals({'action': 'ai_card_generate'}));
      } finally {
        AptabaseHelper.onTrackEventForTesting = null;
      }
    });

    test('isEnabled 为 false（关闭 AI 生成）时不触发 ai_card_generate 埋点', () async {
      final service = AICardGenerationService(
        _FakeAIService(),
        _FakeSettingsService(aiCardGenerationEnabled: false),
      );

      var eventFired = false;
      AptabaseHelper.onTrackEventForTesting = (eventName, props) {
        eventFired = true;
      };

      try {
        final quote = Quote(id: '1', content: '测试内容', date: '2023-01-01');
        await service.generateCard(brandName: 'Brand', note: quote);

        expect(eventFired, isFalse);
      } finally {
        AptabaseHelper.onTrackEventForTesting = null;
      }
    });
  });
}
