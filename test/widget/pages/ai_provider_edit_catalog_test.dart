import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/ai_model_metadata.dart';
import 'package:thoughtecho/models/ai_provider_settings.dart';
import 'package:thoughtecho/models/multi_ai_settings.dart';
import 'package:thoughtecho/pages/ai_provider_edit_page.dart';
import 'package:thoughtecho/services/ai_model_catalog_service.dart';
import 'package:thoughtecho/services/api_key_manager.dart';
import 'package:thoughtecho/services/settings_service.dart';

import '../../test_harness.dart';

const _secureStorageChannel =
    MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

void _installSecureStorageFake() {
  final store = <String, String>{};
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_secureStorageChannel, (call) async {
    final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
    switch (call.method) {
      case 'read':
        return store[args['key'] as String];
      case 'readAll':
        return Map<String, String>.from(store);
      case 'write':
        store[args['key'] as String] = args['value'] as String;
        return null;
      case 'delete':
        store.remove(args['key'] as String);
        return null;
      case 'deleteAll':
        store.clear();
        return null;
      case 'containsKey':
        return store.containsKey(args['key'] as String);
      default:
        return null;
    }
  });
}

Widget _wrapEditPage(
  SettingsService settingsService,
  Widget page, {
  Locale locale = const Locale('en'),
}) {
  return ChangeNotifierProvider<SettingsService>.value(
    value: settingsService,
    child: MaterialApp(
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: page,
    ),
  );
}

AppLocalizations _l10n(WidgetTester tester) =>
    AppLocalizations.of(tester.element(find.byType(Scaffold).last));

Future<void> _scrollTo(WidgetTester tester, Finder target) async {
  await tester.scrollUntilVisible(
    target,
    200,
    scrollable: find
        .descendant(
          of: find.byType(AIProviderEditPage),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
}

AIModelCatalogService _createMockCatalogService(
  Map<String, Object?> shardPayloadsByProviderId,
) {
  return AIModelCatalogService(
    cacheDirProvider: () async => null,
    httpClientFactory: () => MockClient((request) async {
      final path = request.url.path;
      for (final entry in shardPayloadsByProviderId.entries) {
        if (path.endsWith('/providers/${entry.key}.json')) {
          return http.Response(jsonEncode(entry.value), 200);
        }
      }
      return http.Response('{}', 404);
    }),
  );
}

void main() {
  group('AIProviderEditPage catalog, thinking levels, overrides, and clone',
      () {
    late SettingsService settingsService;

    setUp(() async {
      await TestHarness.initialize();
      _installSecureStorageFake();
      settingsService = await SettingsService.create();
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_secureStorageChannel, null);
      await TestHarness.tearDown();
    });

    testWidgets(
        'selects thinking level chip on toggleable model and saves thinkingLevel',
        (tester) async {
      const toggleableProvider = AIProviderSettings(
        id: 'p_toggle',
        name: 'Toggleable Model',
        apiUrl: 'https://openrouter.ai/api/v1',
        model: 'anthropic/claude-sonnet-4.5',
        providerSlug: 'openrouter',
      );
      await APIKeyManager()
          .saveProviderApiKey('p_toggle', 'sk-toggle-synthetic-1234');
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [toggleableProvider],
          currentProviderId: 'p_toggle',
        ),
      );

      await tester.pumpWidget(
        _wrapEditPage(
          settingsService,
          AIProviderEditPage(
            provider: toggleableProvider,
            catalogService: _createMockCatalogService(const {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final selector = find.byKey(const ValueKey('ai_thinking_level_selector'));
      await _scrollTo(tester, selector);

      expect(
        find.byKey(const ValueKey('ai_thinking_level_auto')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_off')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_high')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_max')),
        findsOneWidget,
      );

      final highChip = find.byKey(const ValueKey('ai_thinking_level_high'));
      await tester.ensureVisible(highChip);
      await tester.pumpAndSettle();
      await tester.tap(highChip);
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      await tester.tap(find.text(l10n.save));
      await tester.pumpAndSettle();

      final savedToggle = settingsService.multiAISettings.providers.single;
      expect(savedToggle.thinkingLevel, AIThinkingLevel.high);
      expect(savedToggle.enableThinking, isTrue);
    });

    testWidgets('always-on thinking model hides Off chip and unsupported Max',
        (tester) async {
      const alwaysOnProvider = AIProviderSettings(
        id: 'p_always_on',
        name: 'DeepSeek Reasoner',
        apiUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-reasoner',
        providerSlug: 'deepseek',
        modelMetadata: AIModelMetadata(
          modelsDevProviderId: 'deepseek',
          modelsDevModelId: 'deepseek-reasoner',
          reasoning: true,
          reasoningToggle: false,
          reasoningEfforts: ['low', 'medium', 'high'],
        ),
      );
      await APIKeyManager()
          .saveProviderApiKey('p_always_on', 'sk-ds-synthetic-1234');
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [alwaysOnProvider],
          currentProviderId: 'p_always_on',
        ),
      );

      await tester.pumpWidget(
        _wrapEditPage(
          settingsService,
          AIProviderEditPage(
            provider: alwaysOnProvider,
            catalogService: _createMockCatalogService(const {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final selector = find.byKey(const ValueKey('ai_thinking_level_selector'));
      await _scrollTo(tester, selector);

      expect(
        find.byKey(const ValueKey('ai_thinking_level_auto')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_off')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_low')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_medium')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_high')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_max')),
        findsNothing,
      );
    });

    testWidgets(
        'expanding Model Capabilities & Advanced and toggling Reasoning/Vision overrides unlocks thinking levels and updates Vision badge',
        (tester) async {
      const customProvider = AIProviderSettings(
        id: 'p_custom',
        name: 'Custom Relay',
        apiUrl: 'https://relay.example.com/v1',
        model: 'acme-plain-v1',
      );
      await APIKeyManager()
          .saveProviderApiKey('p_custom', 'sk-custom-synthetic-1234');
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [customProvider],
          currentProviderId: 'p_custom',
        ),
      );

      await tester.pumpWidget(
        _wrapEditPage(
          settingsService,
          AIProviderEditPage(
            provider: customProvider,
            catalogService: _createMockCatalogService(const {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);

      // Initially acme-plain-v1 is neither thinking nor vision.
      await _scrollTo(
        tester,
        find.byKey(const ValueKey('ai_thinking_level_selector')),
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_auto')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_high')),
        findsNothing,
      );
      expect(find.text(l10n.aiCapabilityVisionBadge), findsNothing);

      // Expand Model Capabilities & Advanced.
      final advancedTile =
          find.byKey(const ValueKey('ai_capabilities_advanced_tile'));
      await _scrollTo(tester, advancedTile);
      await tester.tap(advancedTile);
      await tester.pumpAndSettle();

      // Toggle Reasoning Model override from Auto -> Yes (Supported).
      final thinkingSeg =
          find.byKey(const ValueKey('ai_thinking_override_segmented'));
      await _scrollTo(tester, thinkingSeg);
      await tester.tap(
        find.descendant(
          of: thinkingSeg,
          matching: find.text(l10n.aiOverrideSupported),
        ),
      );
      await tester.pumpAndSettle();

      // Toggle Vision override from Auto -> Yes (Supported).
      final visionSeg =
          find.byKey(const ValueKey('ai_vision_override_segmented'));
      await _scrollTo(tester, visionSeg);
      await tester.tap(
        find.descendant(
          of: visionSeg,
          matching: find.text(l10n.aiOverrideSupported),
        ),
      );
      await tester.pumpAndSettle();

      // Scroll back up to verify thinking level chips unlocked and badges updated.
      await tester.drag(
        find
            .descendant(
              of: find.byType(AIProviderEditPage),
              matching: find.byType(Scrollable),
            )
            .first,
        const Offset(0, 600),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('ai_thinking_level_off')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_low')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_medium')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_high')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_max')),
        findsOneWidget,
      );

      final badges = find.byKey(const ValueKey('ai_model_capability_badges'));
      expect(
        find.descendant(
          of: badges,
          matching: find.text(l10n.aiCapabilityThinkingBadge),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: badges,
          matching: find.text(l10n.aiCapabilityVisionBadge),
        ),
        findsOneWidget,
      );

      // Select medium thinking level and save -> verify overrides persisted.
      final mediumChip = find.byKey(const ValueKey('ai_thinking_level_medium'));
      await tester.ensureVisible(mediumChip);
      await tester.pumpAndSettle();
      await tester.tap(mediumChip);
      await tester.pumpAndSettle();

      await tester.tap(find.text(l10n.save));
      await tester.pumpAndSettle();

      final saved = settingsService.multiAISettings.providers.single;
      expect(saved.supportsThinkingOverride, isTrue);
      expect(saved.supportsVisionOverride, isTrue);
      expect(saved.supportsThinking, isTrue);
      expect(saved.supportsVision, isTrue);
      expect(saved.thinkingLevel, AIThinkingLevel.medium);
    });

    testWidgets(
        'choosing a model from AIModelCatalogPickerSheet populates model ID, capability badges, and persists modelMetadata',
        (tester) async {
      final catalogService = _createMockCatalogService({
        'openai': {
          'id': 'openai',
          'name': 'OpenAI',
          'api': 'https://api.openai.com/v1',
          'models': {
            'o4-mini': {
              'name': 'o4-mini',
              'capabilities': {
                'reasoning': {
                  'supported': true,
                  'effort': ['low', 'medium', 'high'],
                  'toggle': false,
                },
                'tools': {'supported': true},
                'temperature': false,
              },
              'modalities': {
                'input': ['text', 'image/png'],
                'output': ['text'],
              },
              'limit': {'context': 128000, 'output': 65536},
            },
          },
        },
      });

      const existing = AIProviderSettings(
        id: 'p_oai',
        name: 'My OpenAI',
        apiUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o-mini',
        providerSlug: 'openai',
      );
      await APIKeyManager()
          .saveProviderApiKey('p_oai', 'sk-oai-synthetic-1234');
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [existing],
          currentProviderId: 'p_oai',
        ),
      );

      await tester.pumpWidget(
        _wrapEditPage(
          settingsService,
          AIProviderEditPage(
            provider: existing,
            catalogService: catalogService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      final chooseBtn = find.byKey(const ValueKey('ai_choose_model_button'));
      await _scrollTo(tester, chooseBtn);
      await tester.tap(chooseBtn);
      await tester.pumpAndSettle();

      // Sheet opens and loads shard entry o4-mini.
      final modelTile = find.byKey(const ValueKey('ai_catalog_model_o4-mini'));
      expect(modelTile, findsOneWidget);
      await tester.tap(modelTile);
      await tester.pumpAndSettle();

      // Model field populated with selected model ID.
      final modelField = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, l10n.modelNameField),
      );
      expect(modelField.controller?.text, 'o4-mini');

      // Capability badges reflect catalog metadata (Thinking, Vision, Tools, 128K).
      final badges = find.byKey(const ValueKey('ai_model_capability_badges'));
      expect(
        find.descendant(
          of: badges,
          matching: find.text(l10n.aiCapabilityThinkingBadge),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: badges,
          matching: find.text(l10n.aiCapabilityVisionBadge),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: badges,
          matching: find.text(l10n.aiCapabilityToolsBadge),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: badges,
          matching: find.text(l10n.aiModelContextBadge('128K')),
        ),
        findsOneWidget,
      );

      // Always-on metadata from catalog also hides Off thinking chip.
      expect(
        find.byKey(const ValueKey('ai_thinking_level_off')),
        findsNothing,
      );

      await tester.tap(find.text(l10n.save));
      await tester.pumpAndSettle();

      final saved = settingsService.multiAISettings.providers.single;
      expect(saved.model, 'o4-mini');
      expect(saved.modelMetadata?.contextWindow, 128000);
      expect(saved.modelMetadata?.reasoning, isTrue);
      expect(saved.modelMetadata?.reasoningToggle, isFalse);
      expect(saved.modelMetadata?.supportsVision, isTrue);
    });

    testWidgets(
        'cloneFromProvider pre-fills URL and stored API key, shows clone banner, and saves as a separate provider with cloned key',
        (tester) async {
      final catalogService = _createMockCatalogService({
        'openrouter': {
          'id': 'openrouter',
          'name': 'OpenRouter',
          'api': 'https://openrouter.ai/api/v1',
          'models': {
            'google/gemini-2.5-pro': {
              'name': 'Gemini 2.5 Pro',
              'capabilities': {
                'reasoning': {'supported': true, 'toggle': true},
                'tools': {'supported': true},
              },
              'modalities': {
                'input': ['text', 'image/png'],
                'output': ['text'],
              },
              'limit': {'context': 1000000},
            },
          },
        },
      });

      const sourceProvider = AIProviderSettings(
        id: 'p_source',
        name: 'My OpenRouter',
        apiUrl: 'https://openrouter.ai/api/v1',
        model: 'openai/gpt-4o-mini',
        providerSlug: 'openrouter',
        hostOverride: 'proxy.example.internal',
      );
      await APIKeyManager()
          .saveProviderApiKey('p_source', 'sk-cloned-secret-9999');
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [sourceProvider],
          currentProviderId: 'p_source',
        ),
      );

      await tester.pumpWidget(
        _wrapEditPage(
          settingsService,
          AIProviderEditPage(
            cloneFromProvider: sourceProvider,
            catalogService: catalogService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);

      // Clone banner is displayed.
      expect(
        find.text(l10n.aiClonedFromProviderHint('My OpenRouter')),
        findsOneWidget,
      );

      // API URL and stored API key are pre-filled; name & model start empty.
      final urlField = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, l10n.apiUrlField),
      );
      final keyField = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, l10n.apiKeyField),
      );
      final nameField = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, l10n.configNameField),
      );
      final modelField = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, l10n.modelNameField),
      );
      expect(urlField.controller?.text, 'https://openrouter.ai/api/v1');
      expect(keyField.controller?.text, 'sk-cloned-secret-9999');
      expect(nameField.controller?.text, isEmpty);
      expect(modelField.controller?.text, isEmpty);

      // Picking a model from catalog auto-populates name as "Source · Model Name".
      final chooseBtn = find.byKey(const ValueKey('ai_choose_model_button'));
      await _scrollTo(tester, chooseBtn);
      await tester.tap(chooseBtn);
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey('ai_catalog_model_google/gemini-2.5-pro')),
      );
      await tester.pumpAndSettle();

      expect(nameField.controller?.text, 'My OpenRouter · Gemini 2.5 Pro');
      expect(modelField.controller?.text, 'google/gemini-2.5-pro');

      // Saving creates a second provider entry with the cloned API key stored under the new ID.
      await tester.tap(find.text(l10n.save));
      await tester.pumpAndSettle();

      final providers = settingsService.multiAISettings.providers;
      expect(providers, hasLength(2));
      expect(providers.first.id, 'p_source');
      final cloned = providers.last;
      expect(cloned.id, isNot('p_source'));
      expect(cloned.name, 'My OpenRouter · Gemini 2.5 Pro');
      expect(cloned.apiUrl, 'https://openrouter.ai/api/v1');
      expect(cloned.model, 'google/gemini-2.5-pro');
      expect(cloned.hostOverride, 'proxy.example.internal');
      expect(
        await APIKeyManager().getProviderApiKey(cloned.id),
        'sk-cloned-secret-9999',
      );
    });

    testWidgets(
        'switching from a reasoning model with high thinkingLevel to a non-reasoning model resets thinkingLevel to auto',
        (tester) async {
      const reasoner = AIProviderSettings(
        id: 'p_ds',
        name: 'DeepSeek',
        apiUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-reasoner',
        providerSlug: 'deepseek',
        thinkingLevel: AIThinkingLevel.high,
        enableThinking: true,
      );
      await APIKeyManager().saveProviderApiKey('p_ds', 'sk-ds-synthetic-5678');
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [reasoner],
          currentProviderId: 'p_ds',
        ),
      );

      await tester.pumpWidget(
        _wrapEditPage(
          settingsService,
          AIProviderEditPage(
            provider: reasoner,
            catalogService: _createMockCatalogService(const {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);

      // Initially high thinking chip is visible and selected.
      await _scrollTo(
        tester,
        find.byKey(const ValueKey('ai_thinking_level_selector')),
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_high')),
        findsOneWidget,
      );

      // Switch model text to non-reasoning deepseek-chat.
      final modelField =
          find.widgetWithText(TextFormField, l10n.modelNameField);
      await tester.enterText(modelField, 'deepseek-chat');
      await tester.pumpAndSettle();

      // Non-auto thinking chips disappear and saving clears thinkingLevel back to null (auto).
      expect(
        find.byKey(const ValueKey('ai_thinking_level_high')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('ai_thinking_level_auto')),
        findsOneWidget,
      );

      await tester.tap(find.text(l10n.save));
      await tester.pumpAndSettle();

      final saved = settingsService.multiAISettings.providers.single;
      expect(saved.model, 'deepseek-chat');
      expect(saved.thinkingLevel, isNull);
      expect(saved.enableThinking, isNull);
      expect(saved.supportsThinking, isFalse);
    });

    testWidgets(
        'disables API key input while stored key is loading so user edits cannot be overwritten',
        (tester) async {
      const existing = AIProviderSettings(
        id: 'p_delayed',
        name: 'Delayed Key Provider',
        apiUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o-mini',
      );
      final readGate = Completer<void>();
      var gateReads = false;
      final store = <String, String>{};
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_secureStorageChannel, (call) async {
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
        switch (call.method) {
          case 'read':
            if (gateReads) {
              await readGate.future;
            }
            return store[args['key'] as String];
          case 'readAll':
            return Map<String, String>.from(store);
          case 'write':
            store[args['key'] as String] = args['value'] as String;
            return null;
          case 'delete':
            store.remove(args['key'] as String);
            return null;
          default:
            return null;
        }
      });
      addTearDown(() {
        gateReads = false;
        if (!readGate.isCompleted) readGate.complete();
        _installSecureStorageFake();
      });

      await APIKeyManager().saveProviderApiKey('p_delayed', 'sk-stored-1234');
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [existing],
          currentProviderId: 'p_delayed',
        ),
      );
      gateReads = true;

      await tester.pumpWidget(
        _wrapEditPage(
          settingsService,
          AIProviderEditPage(
            provider: existing,
            catalogService: _createMockCatalogService(const {}),
          ),
        ),
      );
      await tester.pump();

      final l10n = _l10n(tester);
      final keyFieldWhileLoading = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, l10n.apiKeyField),
      );
      expect(keyFieldWhileLoading.enabled, isFalse);

      readGate.complete();
      await tester.pumpAndSettle();

      final keyFieldAfterLoad = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, l10n.apiKeyField),
      );
      expect(keyFieldAfterLoad.enabled, isTrue);
      expect(keyFieldAfterLoad.controller?.text, 'sk-stored-1234');
    });
  });
}
