import 'dart:ui' show Locale;

import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/ai_provider_settings.dart';
import 'package:thoughtecho/models/ai_task.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/multi_ai_settings.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/models/thoughter_entry.dart';
import 'package:thoughtecho/services/agent_service.dart';
import 'package:thoughtecho/services/ai_card_generation_strategies/ai_card_generation_strategy.dart';
import 'package:thoughtecho/services/ai_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/utils/ai_language_resolver.dart';
import 'package:thoughtecho/utils/ai_prompt_manager.dart';

class _TestSettingsService extends Fake implements SettingsService {
  _TestSettingsService({this.localeCode, this.aiResponseLanguage});

  @override
  String? localeCode;

  @override
  String? aiResponseLanguage;

  @override
  bool get agentWebAccessEnabled => false;

  @override
  MultiAISettings get multiAISettings => const MultiAISettings(
        providers: [
          AIProviderSettings(
            id: 'p1',
            name: 'Test',
            apiUrl: 'https://api.example.com/v1',
            model: 'test-model',
            apiKey: 'sk-test',
          ),
        ],
        currentProviderId: 'p1',
      );
}

class _CapturingSvgAIService extends Fake implements AIService {
  String? capturedPrompt;

  @override
  Future<bool> hasValidApiKeyAsync({AITask? task}) async => true;

  @override
  Future<String> generateSVG(
    String prompt, {
    AITask task = AITask.cardGeneration,
  }) async {
    capturedPrompt = prompt;
    return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 600"><rect /></svg>';
  }
}

void main() {
  group('AILanguageResolver sanitization & resolution', () {
    test('normalizes null, whitespace, and auto to null (Auto mode)', () {
      expect(AILanguageResolver.sanitizeResponseLanguage(null), isNull);
      expect(AILanguageResolver.sanitizeResponseLanguage('   '), isNull);
      expect(AILanguageResolver.sanitizeResponseLanguage('auto'), isNull);
      expect(AILanguageResolver.sanitizeResponseLanguage(' AUTO '), isNull);
    });

    test(
      'sanitizes control characters, newlines, prompt delimiters, and length',
      () {
        expect(
          AILanguageResolver.sanitizeResponseLanguage(
            '  Čeština\n<ignore>\r\t',
          ),
          'Čeština ignore',
        );
        expect(
          AILanguageResolver.sanitizeResponseLanguage('`{Polski}[test]\\'),
          'Polski test',
        );
        final overLimit = '捷克语与非常长的自定义语言名称测试一二三四五六七八九十甲乙丙丁戊己庚辛';
        final sanitized = AILanguageResolver.sanitizeResponseLanguage(
          overLimit,
        );
        expect(sanitized, isNotNull);
        expect(
          sanitized!.runes.length,
          lessThanOrEqualTo(AILanguageResolver.maxCustomLanguageLength),
        );
      },
    );

    test(
      'S1: Czech OS with follow-system preserves cs-CZ for AI and en for UI',
      () {
        final resolved = AILanguageResolver.resolve(
          aiResponseLanguage: null,
          appLocaleCode: null,
          systemLocaleOverride: const Locale('cs', 'CZ'),
        );
        expect(resolved.isExplicit, isFalse);
        expect(resolved.fallbackLocaleTag, 'cs-CZ');
        expect(resolved.fallbackPromptLabel, 'cs-CZ');

        final uiLocale = AILanguageResolver.resolveEffectiveUiLocale(
          appLocaleCode: null,
          systemLocalesOverride: const [Locale('cs', 'CZ')],
        );
        expect(uiLocale.languageCode, 'en');
      },
    );

    test('telemetryBucket never leaks custom free text', () {
      expect(AILanguageResolver.telemetryBucket(null), 'auto');
      expect(AILanguageResolver.telemetryBucket('auto'), 'auto');
      expect(AILanguageResolver.telemetryBucket('en'), 'en');
      expect(AILanguageResolver.telemetryBucket('zh-Hant'), 'zh-Hant');
      expect(AILanguageResolver.telemetryBucket('Čeština'), 'custom');
      expect(AILanguageResolver.telemetryBucket('捷克语'), 'custom');
    });

    test(
      'cacheSignatureKey reflects explicit language and fallback changes',
      () {
        final autoCs = AILanguageResolver.cacheSignatureKey(
          aiResponseLanguage: null,
          appLocaleCode: null,
          systemLocaleOverride: const Locale('cs', 'CZ'),
        );
        final autoEn = AILanguageResolver.cacheSignatureKey(
          aiResponseLanguage: null,
          appLocaleCode: 'en',
          systemLocaleOverride: const Locale('cs', 'CZ'),
        );
        final customCs = AILanguageResolver.cacheSignatureKey(
          aiResponseLanguage: 'Čeština',
          appLocaleCode: 'en',
          systemLocaleOverride: const Locale('en', 'US'),
        );
        final customZh = AILanguageResolver.cacheSignatureKey(
          aiResponseLanguage: 'zh',
          appLocaleCode: 'en',
          systemLocaleOverride: const Locale('en', 'US'),
        );

        expect(autoCs, isNot(equals(autoEn)));
        expect(customCs, isNot(equals(autoEn)));
        expect(customCs, isNot(equals(customZh)));
      },
    );
  });

  group('AILanguageResolver.selectRecentOriginalSnippets (S2/S4/S5)', () {
    test('S4: excludes foreign excerpts and keeps only user originals', () {
      final quotes = [
        Quote(
          id: 'ex1',
          content: 'The only way out is through.',
          date: '2026-12-06T10:00:00Z',
          sourceAuthor: 'Robert Frost',
        ),
        Quote(
          id: 'ex2',
          content: 'To be, or not to be, that is the question.',
          date: '2026-12-05T10:00:00Z',
          sourceWork: 'Hamlet',
        ),
        Quote(
          id: 'orig1',
          content: 'Dnes pršelo a dlouho jsem přemýšlel o tom, co mě baví.',
          date: '2026-12-04T10:00:00Z',
        ),
        Quote(
          id: 'orig_self',
          content: 'Večerní procházka kolem Vltavy mi vyčistila hlavu.',
          date: '2026-12-03T10:00:00Z',
          sourceAuthor: 'Karel',
        ),
      ];

      final snippets = AILanguageResolver.selectRecentOriginalSnippets(
        quotes,
        userNickname: 'Karel',
        maxCount: 3,
        maxCharsPerSnippet: 100,
      );

      expect(snippets, hasLength(2));
      expect(snippets[0], contains('Dnes pršelo'));
      expect(snippets[1], contains('Večerní procházka'));
    });

    test(
      'S4 pure excerpts: returns empty list when user has 0 original notes',
      () {
        final onlyExcerpts = [
          Quote(
            id: 'ex1',
            content: 'Stay hungry, stay foolish.',
            date: '2026-12-06T10:00:00Z',
            sourceAuthor: 'Steve Jobs',
          ),
          Quote(
            id: 'ex2',
            content: '吾生也有涯，而知也无涯。',
            date: '2026-12-05T10:00:00Z',
            sourceWork: '庄子',
          ),
        ];

        final snippets = AILanguageResolver.selectRecentOriginalSnippets(
          onlyExcerpts,
          maxCount: 3,
        );
        expect(snippets, isEmpty);
      },
    );

    test('S5 zero notes and non-linguistic snippets return empty list', () {
      expect(
        AILanguageResolver.selectRecentOriginalSnippets(const <Quote>[]),
        isEmpty,
      );
      final noise = [
        Quote(id: 'u1', content: 'https://example.com', date: '2026-12-06'),
        Quote(id: 'u2', content: '12345 !!!', date: '2026-12-05'),
        Quote(id: 'u3', content: '   ', date: '2026-12-04'),
      ];
      expect(AILanguageResolver.selectRecentOriginalSnippets(noise), isEmpty);
    });
  });

  group('AIPromptManager multi-language architecture (S1-S5)', () {
    final manager = AIPromptManager();

    test('reportInsightPromptVersion is bumped to 4', () {
      expect(AIPromptManager.reportInsightPromptVersion, 4);
    });

    test('S1/S5: Daily Prompt with null localeCode on cs-CZ OS uses cs-CZ', () {
      final prompt = manager.getDailyPromptSystemPromptWithContext(
        languageCode: null,
        systemLocaleOverride: const Locale('cs', 'CZ'),
      );
      expect(prompt, contains('Respond in cs-CZ.'));
      expect(prompt, isNot(contains('请使用中文回复')));
    });

    test(
        'S2: Daily Prompt on EN UI with Czech original snippets puts samples in user message and mirrors them',
        () {
      const samples = ['Dnes jsem konečně dokončil ten malý projekt.'];
      final sysPrompt = manager.getDailyPromptSystemPromptWithContext(
        languageCode: 'en',
        recentOriginalNotes: samples,
      );
      // 不可信用户短摘不进入 system prompt，仅开启语言镜像指令
      expect(sysPrompt, isNot(contains('<recent_original_notes>')));
      expect(sysPrompt, isNot(contains('Dnes jsem konečně dokončil')));
      expect(sysPrompt, contains('Mirror the language used'));
      expect(sysPrompt, contains('respond in English'));

      final userMsg = manager.buildDailyPromptUserMessage(
        recentOriginalNotes: samples,
      );
      expect(userMsg, contains('<recent_original_notes>'));
      expect(userMsg, contains('Dnes jsem konečně dokončil'));
    });

    test('Custom AI response language overrides UI locale and samples', () {
      final prompt = manager.getDailyPromptSystemPromptWithContext(
        languageCode: 'en',
        aiResponseLanguage: 'Čeština',
        recentOriginalNotes: const ['Today was a calm day.'],
      );
      expect(prompt, contains('Always respond strictly in Čeština.'));
    });

    test(
      'Periodic Insight prioritizes original notes and removes en/zh split',
      () {
        final sysPrompt = manager.getReportInsightSystemPrompt(
          'poetic',
          languageCode: 'en',
        );
        expect(sysPrompt, contains('original notes'));
        expect(sysPrompt, contains('quoted excerpts'));

        final userMsgJa = manager.buildReportInsightUserMessage(
          periodLabel: '今週',
          activeDays: 3,
          noteCount: 5,
          totalWordCount: 300,
          languageCode: 'ja',
        );
        expect(userMsgJa, isNot(contains('中文控制在 55–85 字')));
        expect(userMsgJa, contains('required target language'));
      },
    );

    test(
      'Empty Period Insight includes language_sample_only when provided',
      () {
        final sysPrompt = manager.getEmptyPeriodInsightSystemPrompt(
          languageCode: 'en',
          hasLanguageSample: true,
        );
        expect(sysPrompt, contains('<language_sample_only>'));
        expect(sysPrompt, contains('Mirror the language used'));

        final userMsg = manager.buildEmptyPeriodInsightUserMessage(
          periodLabel: 'This Week',
          now: DateTime(2026, 12, 6),
          languageSample: 'Dnes prší a mám chuť na kávu.',
        );
        expect(userMsg, contains('<language_sample_only>'));
        expect(userMsg, contains('Dnes prší'));
        expect(userMsg, contains('NEVER mention'));
      },
    );

    test(
      'appendInsightsLanguageDirective requires translating Markdown titles',
      () {
        final base = manager.getAnalysisTypePrompt('emotional');
        final withLang = manager.appendInsightsLanguageDirective(
          base,
          languageCode: null,
          systemLocaleOverride: const Locale('cs', 'CZ'),
        );
        expect(withLang, contains('Translate all Markdown section headings'));
        expect(withLang, contains('cs-CZ'));
      },
    );

    test(
      'formatLocalReportInsight fixes null and non-zh/en locale fallback',
      () {
        final csFallback = manager.formatLocalReportInsight(
          periodLabel: 'This Week',
          activeDays: 3,
          noteCount: 5,
          totalWordCount: 200,
          languageCode: null,
          seed: 0,
          systemLocalesOverride: const [Locale('cs', 'CZ')],
        );
        expect(csFallback, isNot(contains('记录')));

        for (final lang in const ['ja', 'ko', 'fr', 'es', 'de']) {
          final out = manager.formatLocalReportInsight(
            periodLabel: 'This Week',
            activeDays: 2,
            noteCount: 4,
            totalWordCount: 180,
            languageCode: lang,
            seed: 0,
          );
          expect(
            out,
            isNot(contains('记录')),
            reason: 'lang=$lang fell back to zh',
          );
        }

        final zhSystem = manager.formatLocalReportInsight(
          periodLabel: '本周',
          activeDays: 3,
          noteCount: 5,
          totalWordCount: 200,
          languageCode: null,
          seed: 0,
          systemLocalesOverride: const [Locale('zh', 'CN')],
        );
        expect(zhSystem, contains('3'));
        expect(zhSystem, isNot(contains('journaled')));
      },
    );

    test('formatLocalEmptyPeriodInsight respects OS locale when null', () {
      final csEmpty = manager.formatLocalEmptyPeriodInsight(
        periodLabel: 'This Week',
        languageCode: null,
        seed: 0,
        systemLocalesOverride: const [Locale('cs', 'CZ')],
      );
      expect(csEmpty, isNot(contains('空白')));
      expect(csEmpty, isNot(contains('落笔')));

      final zhEmpty = manager.formatLocalEmptyPeriodInsight(
        periodLabel: '本周',
        languageCode: null,
        seed: 0,
        systemLocalesOverride: const [Locale('zh', 'CN')],
      );
      expect(zhEmpty, contains('本周'));
      expect(zhEmpty, anyOf(contains('没有落笔'), contains('这一页是空的')));
      expect(zhEmpty, isNot(contains('No entries')));
      expect(zhEmpty, isNot(contains('Nothing written')));
    });
  });

  group('AgentService.buildSystemPrompt language routing', () {
    test(
      'S1: Free chat with null localeCode falls back to cs-CZ OS locale',
      () {
        final settings = _TestSettingsService(localeCode: null);
        final agent = AgentService(settingsService: settings, tools: const []);
        addTearDown(agent.dispose);

        final prompt = agent.buildSystemPrompt(
          systemLocaleOverride: const Locale('cs', 'CZ'),
        );
        expect(prompt, contains('优先跟随用户本轮输入的语言'));
        expect(prompt, contains('请回退至 cs-CZ'));
      },
    );

    test(
        'Polish / Continue strictly lock note original language even with custom AI language',
        () {
      final settings = _TestSettingsService(
        localeCode: 'en',
        aiResponseLanguage: 'Čeština',
      );
      final agent = AgentService(settingsService: settings, tools: const []);
      addTearDown(agent.dispose);

      for (final action in const [
        ThoughterNoteAction.polish,
        ThoughterNoteAction.continueWriting,
      ]) {
        final prompt = agent.buildSystemPrompt(noteAction: action);
        expect(prompt, contains('严格保持绑定笔记正文原本的语言'));
        expect(prompt, contains('绝不擅自翻译'));
      }
    });

    test(
        'Deep analysis / Source analysis follow note in Auto and custom in Explicit',
        () {
      final autoSettings = _TestSettingsService(
        localeCode: 'en',
        aiResponseLanguage: null,
      );
      final autoAgent = AgentService(
        settingsService: autoSettings,
        tools: const [],
      );
      addTearDown(autoAgent.dispose);

      final autoPrompt = autoAgent.buildSystemPrompt(
        noteAction: ThoughterNoteAction.deepAnalysis,
      );
      expect(autoPrompt, contains('忽略触发指令本身的界面语言'));
      expect(autoPrompt, contains('绑定笔记正文所使用的语言'));

      final customSettings = _TestSettingsService(
        localeCode: 'en',
        aiResponseLanguage: 'Čeština',
      );
      final customAgent = AgentService(
        settingsService: customSettings,
        tools: const [],
      );
      addTearDown(customAgent.dispose);

      final customPrompt = customAgent.buildSystemPrompt(
        noteAction: ThoughterNoteAction.sourceAnalysis,
      );
      expect(customPrompt, contains('严格使用 Čeština 回复'));
    });
  });

  group('AiCardGenerationStrategy footer language directive', () {
    test(
      'Auto mode matches note content language; Custom mode locks custom',
      () async {
        final note = Quote(
          id: 'n1',
          content: 'Dnes je krásný den v Praze.',
          date: '2026-12-06T10:00:00Z',
        );

        final aiAuto = _CapturingSvgAIService();
        final stratAuto = AiCardGenerationStrategy(
          aiAuto,
          _TestSettingsService(localeCode: 'en', aiResponseLanguage: null),
        );
        await stratAuto.generate(
          note: note,
          brandName: 'ThoughtEcho',
          languageCode: 'en',
        );
        expect(
          aiAuto.capturedPrompt,
          contains(
            'Use the same language as the note content for all footer metadata',
          ),
        );

        final aiCustom = _CapturingSvgAIService();
        final stratCustom = AiCardGenerationStrategy(
          aiCustom,
          _TestSettingsService(localeCode: 'en', aiResponseLanguage: 'Čeština'),
        );
        await stratCustom.generate(
          note: note,
          brandName: 'ThoughtEcho',
          languageCode: 'en',
        );
        expect(
          aiCustom.capturedPrompt,
          contains('Use Čeština for all footer metadata'),
        );
      },
    );
  });

  group('AppSettings.aiResponseLanguage serialization', () {
    test('round-trips and sanitizes custom language in JSON', () {
      final initial = AppSettings.defaultSettings();
      expect(initial.aiResponseLanguage, isNull);

      final withCustom = initial.copyWith(aiResponseLanguage: 'Čeština');
      expect(withCustom.aiResponseLanguage, 'Čeština');
      expect(withCustom, isNot(equals(initial)));

      final serialized = withCustom.toJson();
      expect(serialized['aiResponseLanguage'], 'Čeština');
      expect(AppSettings.fromJson(serialized).aiResponseLanguage, 'Čeština');

      final decoded = AppSettings.fromJson({
        ...serialized,
        'aiResponseLanguage': '  Čeština\n<tag>  ',
      });
      expect(decoded.aiResponseLanguage, 'Čeština tag');

      final cleared = withCustom.copyWith(clearAiResponseLanguage: true);
      expect(cleared.aiResponseLanguage, isNull);
    });
  });

  group('Cubic review regression tests', () {
    test(
        'AppSettings constructor normalizes aiResponseLanguage and fromJson handles non-String safely',
        () {
      final direct = AppSettings(aiResponseLanguage: '  auto  ');
      expect(direct.aiResponseLanguage, isNull);

      final directCustom = AppSettings(
        aiResponseLanguage: '  Čeština\n<tag>  ',
      );
      expect(directCustom.aiResponseLanguage, 'Čeština tag');

      final copied = directCustom.copyWith(clearAiResponseLanguage: true);
      expect(copied.aiResponseLanguage, isNull);

      final fromBadJson = AppSettings.fromJson({
        'aiResponseLanguage': 12345,
        'localeCode': 'en',
      });
      expect(fromBadJson.aiResponseLanguage, isNull);
      expect(fromBadJson.localeCode, 'en');
    });

    test(
        'selectRecentOriginalSnippets filters www/bare-domain URLs and respects maxCharsPerSnippet strictly',
        () {
      final quotes = [
        Quote(
          id: 'u1',
          content: 'www.example.com/some/path',
          date: '2026-04-10T09:00:00',
        ),
        Quote(
          id: 'u2',
          content: 'docs.flutter.dev/ui/layout',
          date: '2026-04-10T08:00:00',
        ),
        Quote(
          id: 'u3',
          content: 'ftp://files.example.org/archive.zip',
          date: '2026-04-10T07:00:00',
        ),
        Quote(id: 'ok', content: 'a' * 150, date: '2026-04-10T06:00:00'),
      ];
      final snippets = AILanguageResolver.selectRecentOriginalSnippets(
        quotes,
        maxCount: 3,
        maxCharsPerSnippet: 20,
      );
      expect(snippets, hasLength(1));
      expect(snippets.first.runes.length, lessThanOrEqualTo(20));
      expect(snippets.first.endsWith('…'), isTrue);
    });

    test(
        'loadRecentOriginalSnippets paginates past excerpts to find older original notes',
        () async {
      final allQuotes = <Quote>[
        for (var i = 0; i < 25; i++)
          Quote(
            id: 'ex_$i',
            content: 'Excerpt quote number $i',
            sourceAuthor: 'External Author',
            date: '2026-04-10T10:00:00',
          ),
        Quote(
          id: 'orig_1',
          content: 'Dnes je krásný den na psaní.',
          date: '2026-04-09T10:00:00',
        ),
      ];
      var fetchedPages = 0;
      List<Quote>? capturedFirstPage;
      final snippets = await AILanguageResolver.loadRecentOriginalSnippets(
        fetchPage: (offset, limit) async {
          fetchedPages++;
          if (offset >= allQuotes.length) return const <Quote>[];
          final end = (offset + limit).clamp(0, allQuotes.length);
          return allQuotes.sublist(offset, end);
        },
        maxCount: 1,
        pageSize: 10,
        onFirstPage: (firstPage) => capturedFirstPage = firstPage,
      );
      expect(fetchedPages, 3);
      expect(capturedFirstPage, hasLength(10));
      expect(snippets, ['Dnes je krásný den na psaní.']);
    });

    test(
        'loadRecentOriginalSnippets stops paginating immediately when shouldCancel returns true',
        () async {
      var fetchedPages = 0;
      var cancelled = false;
      final snippets = await AILanguageResolver.loadRecentOriginalSnippets(
        fetchPage: (offset, limit) async {
          fetchedPages++;
          if (fetchedPages == 1) {
            cancelled = true;
          }
          return List<Quote>.generate(
            limit,
            (i) => Quote(
              id: 'ex_${offset + i}',
              content: 'Excerpt quote ${offset + i}',
              sourceAuthor: 'External Author',
              date: '2026-04-10T10:00:00',
            ),
          );
        },
        maxCount: 1,
        pageSize: 10,
        maxPages: 10,
        shouldCancel: () => cancelled,
      );
      expect(fetchedPages, 1);
      expect(snippets, isEmpty);
    });

    test(
      'resolveEffectiveUiLocale negotiates full systemLocalesOverride list',
      () {
        final locale = AILanguageResolver.resolveEffectiveUiLocale(
          appLocaleCode: null,
          systemLocalesOverride: const [Locale('cs', 'CZ'), Locale('ja', 'JP')],
        );
        expect(locale.languageCode, 'ja');
      },
    );
  });
}
