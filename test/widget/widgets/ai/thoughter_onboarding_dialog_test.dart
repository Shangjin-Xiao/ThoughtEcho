import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/agent_memory.dart';
import 'package:thoughtecho/models/chat_session.dart';
import 'package:thoughtecho/services/agent_memory_service.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/widgets/ai/experimental_badge.dart';
import 'package:thoughtecho/widgets/ai/thoughter_onboarding_dialog.dart';

import '../../../test_harness.dart';

class _StubChatSessionService extends ChatSessionService {
  _StubChatSessionService(this._sessions);

  final List<ChatSession> _sessions;

  @override
  Future<List<ChatSession>> getAllSessions({
    int limit = 50,
    int offset = 0,
  }) async {
    return _sessions.take(limit).toList(growable: false);
  }

  @override
  Future<List<ChatSession>> getAgentSessions() async {
    return _sessions
        .where((session) => session.sessionType == 'agent')
        .toList(growable: false);
  }
}

Widget _buildOnboardingHost({
  required SettingsService settingsService,
  required ThoughterOnboardingAudience audience,
}) {
  return ChangeNotifierProvider<SettingsService>.value(
    value: settingsService,
    child: MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showThoughterOnboardingDialog(context, audience: audience);
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  late SettingsService settingsService;
  AgentMemoryService? memoryService;

  setUp(() async {
    await TestHarness.initialize();
    settingsService = await SettingsService.create();
    await settingsService.setDontShowAgentExperimentalNotice(false);
    await settingsService.setAgentMemoryNoticeShown(false);
    await settingsService.setThoughterOnboardingVersion(0);
    await settingsService.setAgentWebAccessEnabled(true);
    await settingsService.setAgentMemoryEnabled(true);
    await settingsService.setDreamingEnabled(true);
    memoryService = null;
  });

  tearDown(() async {
    memoryService?.dispose();
    await TestHarness.tearDown();
  });

  group('resolveThoughterOnboardingAudience', () {
    test('returns newUser when no legacy flags, sessions, or memories exist',
        () async {
      final audience = await resolveThoughterOnboardingAudience(
        settingsService: settingsService,
        chatSessionService: _StubChatSessionService(const []),
        agentMemoryService: memoryService,
      );
      expect(audience, ThoughterOnboardingAudience.newUser);
    });

    test('returns upgradingUser when dontShowAgentExperimentalNotice is true',
        () async {
      await settingsService.setDontShowAgentExperimentalNotice(true);
      final audience = await resolveThoughterOnboardingAudience(
        settingsService: settingsService,
        chatSessionService: _StubChatSessionService(const []),
        agentMemoryService: memoryService,
      );
      expect(audience, ThoughterOnboardingAudience.upgradingUser);
    });

    test('returns upgradingUser when agentMemoryNoticeShown is true', () async {
      await settingsService.setAgentMemoryNoticeShown(true);
      final audience = await resolveThoughterOnboardingAudience(
        settingsService: settingsService,
        chatSessionService: _StubChatSessionService(const []),
        agentMemoryService: memoryService,
      );
      expect(audience, ThoughterOnboardingAudience.upgradingUser);
    });

    test('returns newUser when only note-bound AI sessions exist', () async {
      final now = DateTime.now();
      final audience = await resolveThoughterOnboardingAudience(
        settingsService: settingsService,
        chatSessionService: _StubChatSessionService([
          ChatSession(
            id: 'note-session-1',
            sessionType: 'note',
            noteId: 'quote-1',
            title: '笔记内 AI 对话',
            createdAt: now,
            lastActiveAt: now,
          ),
        ]),
        agentMemoryService: memoryService,
      );
      expect(audience, ThoughterOnboardingAudience.newUser);
    });

    test('returns upgradingUser via DB fallback when historical sessions exist',
        () async {
      final now = DateTime.now();
      final audience = await resolveThoughterOnboardingAudience(
        settingsService: settingsService,
        chatSessionService: _StubChatSessionService([
          ChatSession(
            id: 's1',
            sessionType: 'agent',
            title: '历史会话',
            createdAt: now,
            lastActiveAt: now,
          ),
        ]),
        agentMemoryService: memoryService,
      );
      expect(audience, ThoughterOnboardingAudience.upgradingUser);
    });

    test('returns upgradingUser via DB fallback when historical memories exist',
        () async {
      memoryService = AgentMemoryService(settingsService: settingsService);
      await memoryService!.rememberProfile(
        kind: AgentMemoryKind.identity,
        directive: '称呼我为阿晋',
      );
      final audience = await resolveThoughterOnboardingAudience(
        settingsService: settingsService,
        chatSessionService: _StubChatSessionService(const []),
        agentMemoryService: memoryService,
      );
      expect(audience, ThoughterOnboardingAudience.upgradingUser);
    });
  });

  group('showThoughterOnboardingDialog', () {
    testWidgets(
      'newUser shows 4 pages, persists web/memory toggles, disables Dreaming when memory is off, and marks complete',
      (tester) async {
        await tester.pumpWidget(
          _buildOnboardingHost(
            settingsService: settingsService,
            audience: ThoughterOnboardingAudience.newUser,
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        final l10n = AppLocalizations.of(
          tester.element(find.byType(Dialog)),
        );
        final primaryBtn =
            find.byKey(const ValueKey('thoughter_onboarding.primary_button'));

        // Page 1: Welcome
        expect(find.text('1 / 4'), findsOneWidget);
        expect(find.text(l10n.thoughterOnboardingWelcomeTitle), findsOneWidget);

        // Page 2: Web Access (default ON -> toggle OFF)
        await tester.tap(primaryBtn);
        await tester.pumpAndSettle();
        expect(find.text('2 / 4'), findsOneWidget);
        expect(
            find.text(l10n.thoughterOnboardingWebPrivacyNote), findsOneWidget);
        expect(settingsService.agentWebAccessEnabled, isTrue);

        await tester.tap(
          find.byKey(const ValueKey('thoughter_onboarding.web_toggle')),
        );
        await tester.pumpAndSettle();
        expect(settingsService.agentWebAccessEnabled, isFalse);

        // Page 3: Long-Term Memory (default ON -> toggle OFF)
        await tester.tap(primaryBtn);
        await tester.pumpAndSettle();
        expect(find.text('3 / 4'), findsOneWidget);
        expect(
          find.text(l10n.thoughterOnboardingMemorySyncNote),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('thoughter_onboarding.memory_toggle')),
        );
        await tester.pumpAndSettle();
        expect(settingsService.agentMemoryEnabled, isFalse);

        // Page 4: Dreaming (ExperimentalBadge visible, switch disabled because memory is OFF)
        await tester.tap(primaryBtn);
        await tester.pumpAndSettle();
        expect(find.text('4 / 4'), findsOneWidget);
        expect(find.byType(ExperimentalBadge), findsWidgets);
        final dreamingSwitch = tester.widget<SwitchListTile>(
          find.descendant(
            of: find.byKey(
              const ValueKey('thoughter_onboarding.dreaming_toggle'),
            ),
            matching: find.byType(SwitchListTile),
          ),
        );
        expect(dreamingSwitch.onChanged, isNull);
        expect(find.text(l10n.thoughterOnboardingStart), findsOneWidget);

        // Finish
        await tester.tap(primaryBtn);
        await tester.pumpAndSettle();

        expect(find.byType(Dialog), findsNothing);
        expect(settingsService.hasCompletedThoughterOnboarding, isTrue);
        expect(settingsService.agentMemoryNoticeShown, isTrue);
      },
    );

    testWidgets(
      'upgradingUser shows 3 pages with Web Access and Dreaming toggleable when memory is ON',
      (tester) async {
        await tester.pumpWidget(
          _buildOnboardingHost(
            settingsService: settingsService,
            audience: ThoughterOnboardingAudience.upgradingUser,
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        final l10n = AppLocalizations.of(
          tester.element(find.byType(Dialog)),
        );
        final primaryBtn =
            find.byKey(const ValueKey('thoughter_onboarding.primary_button'));

        // Page 1: GA Upgrade
        expect(find.text('1 / 3'), findsOneWidget);
        expect(find.text(l10n.thoughterOnboardingUpgradeTitle), findsOneWidget);

        // Page 2: Web Access
        await tester.tap(primaryBtn);
        await tester.pumpAndSettle();
        expect(find.text('2 / 3'), findsOneWidget);
        expect(find.text(l10n.thoughterOnboardingWebTitle), findsOneWidget);

        // Page 3: Dreaming (memory is ON -> toggleable!)
        await tester.tap(primaryBtn);
        await tester.pumpAndSettle();
        expect(find.text('3 / 3'), findsOneWidget);
        expect(find.byType(ExperimentalBadge), findsWidgets);
        expect(settingsService.dreamingEnabled, isTrue);

        final dreamingSwitchFinder = find.descendant(
          of: find
              .byKey(const ValueKey('thoughter_onboarding.dreaming_toggle')),
          matching: find.byType(Switch),
        );
        await tester.ensureVisible(dreamingSwitchFinder);
        await tester.tap(dreamingSwitchFinder);
        await tester.pumpAndSettle();
        expect(settingsService.dreamingEnabled, isFalse);
        expect(find.text(l10n.thoughterOnboardingGotIt), findsOneWidget);

        await tester.tap(primaryBtn);
        await tester.pumpAndSettle();
        expect(find.byType(Dialog), findsNothing);
        expect(settingsService.hasCompletedThoughterOnboarding, isTrue);
      },
    );

    testWidgets('Skip button closes dialog immediately and persists completion',
        (tester) async {
      await tester.pumpWidget(
        _buildOnboardingHost(
          settingsService: settingsService,
          audience: ThoughterOnboardingAudience.newUser,
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey('thoughter_onboarding.skip_button')),
      );
      await tester.pumpAndSettle();

      expect(find.byType(Dialog), findsNothing);
      expect(settingsService.hasCompletedThoughterOnboarding, isTrue);
    });
  });
}
