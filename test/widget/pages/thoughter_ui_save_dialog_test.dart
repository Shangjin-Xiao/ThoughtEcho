import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/ai_task.dart';
import 'package:thoughtecho/models/chat_message.dart' as app_chat;
import 'package:thoughtecho/models/chat_session.dart';
import 'package:thoughtecho/models/note_proposal_artifact.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/thoughter_page.dart';
import 'package:thoughtecho/services/agent_service.dart';
import 'package:thoughtecho/services/agent_tools/propose_note_edit_tool.dart';
import 'package:thoughtecho/services/ai_service.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/unified_log_service.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/widgets/add_note_ai_menu.dart';
import 'package:thoughtecho/widgets/add_note_dialog.dart';
import 'package:thoughtecho/widgets/ai/note_proposal_card.dart';

import '../../test_harness.dart';

class _TestAIService extends ChangeNotifier implements AIService {
  @override
  bool hasValidApiKey({AITask? task}) => true;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestAgentService extends AgentService {
  _TestAgentService({required super.settingsService}) : super(tools: const []);
}

class _TestFeatureGuideService extends ChangeNotifier
    implements FeatureGuideService {
  @override
  bool hasShown(String guideId) => true;

  @override
  bool hasShownAll(List<String> guideIds) => true;

  @override
  bool hasShownAny(List<String> guideIds) => true;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestLocationService extends LocationService {}

class _TestWeatherService extends WeatherService {}

class _InMemoryChatSessionService extends ChatSessionService {
  _InMemoryChatSessionService() : super(openOwnDatabase: false);

  final Map<String, ChatSession> _sessions = <String, ChatSession>{};
  final Map<String, List<app_chat.ChatMessage>> _messages =
      <String, List<app_chat.ChatMessage>>{};

  @override
  Future<void> init() async {}

  void seed(ChatSession session, List<app_chat.ChatMessage> messages) {
    _sessions[session.id] = session;
    _messages[session.id] = List<app_chat.ChatMessage>.from(messages);
  }

  @override
  Future<bool?> sessionExists(String sessionId) async =>
      _sessions.containsKey(sessionId);

  @override
  Future<List<ChatSession>> getAllSessions({
    int limit = 50,
    int offset = 0,
  }) async =>
      _sessions.values.skip(offset).take(limit).toList();

  @override
  Future<List<ChatSession>> getAgentSessions() async =>
      _sessions.values.where((s) => s.sessionType == 'agent').toList();

  @override
  Future<Map<String, ChatSessionOverview>> getSessionOverviews(
    List<String> sessionIds,
  ) async =>
      {
        for (final id in sessionIds)
          id: ChatSessionOverview(
            messageCount: _messages[id]?.length ?? 0,
            snippet: _messages[id]?.isNotEmpty == true
                ? _messages[id]!.last.content
                : '',
          ),
      };

  @override
  Future<List<app_chat.ChatMessage>> getMessages(String sessionId) async =>
      List<app_chat.ChatMessage>.from(_messages[sessionId] ?? const []);

  @override
  Future<void> addMessage(
    String sessionId,
    app_chat.ChatMessage message,
  ) async {
    final list =
        _messages.putIfAbsent(sessionId, () => <app_chat.ChatMessage>[]);
    final idx = list.indexWhere((m) => m.id == message.id);
    if (idx >= 0) {
      list[idx] = message;
    } else {
      list.add(message);
    }
  }

  @override
  Future<bool> tryAddMessage(
    String sessionId,
    app_chat.ChatMessage message,
  ) async {
    await addMessage(sessionId, message);
    return true;
  }

  @override
  Future<bool> tryUpdateExistingMessage(
    String sessionId,
    app_chat.ChatMessage message,
  ) async {
    await addMessage(sessionId, message);
    return true;
  }
}

class _MockProposalDatabaseService extends ChangeNotifier
    implements DatabaseService {
  _MockProposalDatabaseService({
    this.existingNote,
    this.onUpdateQuote,
    this.onAddQuote,
  });

  final Quote? existingNote;
  final Future<QuoteUpdateResult> Function(Quote quote)? onUpdateQuote;
  final Future<void> Function(Quote quote)? onAddQuote;
  int updateCalls = 0;
  int addCalls = 0;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    final note = existingNote;
    return note != null && note.id == id ? note : null;
  }

  @override
  Future<List<NoteTag>> getTags() async => const [];

  @override
  Stream<List<NoteTag>> watchTags() => const Stream.empty();

  @override
  Future<NoteTag?> getTagById(String id) async => null;

  @override
  Future<QuoteUpdateResult> updateQuote(Quote quote) async {
    updateCalls++;
    if (onUpdateQuote != null) {
      return onUpdateQuote!(quote);
    }
    return QuoteUpdateResult.updated;
  }

  @override
  Future<void> addQuote(Quote quote) async {
    addCalls++;
    if (onAddQuote != null) {
      return onAddQuote!(quote);
    }
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<SettingsService> _createReadySettings({
  bool skipNonFullscreen = false,
}) async {
  final settings = await SettingsService.create();
  await settings.setDontShowAgentExperimentalNotice(true);
  await settings.setAgentMemoryNoticeShown(true);
  await settings.setThoughterOnboardingVersion(
    SettingsService.currentThoughterOnboardingVersion,
  );
  await settings.setSkipNonFullscreenEditor(skipNonFullscreen);
  await settings.setAutoAttachLocation(false);
  await settings.setAutoAttachWeather(false);
  return settings;
}

Future<void> _pumpThoughterWithProposal(
  WidgetTester tester, {
  required SettingsService settingsService,
  required NoteProposalArtifact artifact,
  required _MockProposalDatabaseService database,
  required _InMemoryChatSessionService chatSessions,
}) async {
  final session = ChatSession(
    id: 'session-proposal-save',
    sessionType: 'agent',
    title: '提案保存测试会话',
    createdAt: DateTime(2026, 12, 26, 10),
    lastActiveAt: DateTime(2026, 12, 26, 10),
  );
  chatSessions.seed(session, <app_chat.ChatMessage>[
    app_chat.ChatMessage(
      id: 'user-msg-1',
      role: 'user',
      isUser: true,
      content: '帮我整理一下这条笔记',
      timestamp: DateTime(2026, 12, 26, 10),
    ),
    app_chat.ChatMessage(
      id: 'proposal-msg-1',
      role: 'assistant',
      isUser: false,
      content: '',
      timestamp: DateTime(2026, 12, 26, 10, 1),
      metaJson: jsonEncode(<String, Object?>{
        'type': NoteProposalArtifact.typeName,
        'artifact': artifact.toJson(),
      }),
    ),
  ]);

  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(value: settingsService),
        ChangeNotifierProvider<ChatSessionService>.value(value: chatSessions),
        ChangeNotifierProvider<AgentService>.value(
          value: _TestAgentService(settingsService: settingsService),
        ),
        ChangeNotifierProvider<AIService>.value(value: _TestAIService()),
        ChangeNotifierProvider<LocationService>.value(
          value: _TestLocationService(),
        ),
        ChangeNotifierProvider<WeatherService>.value(
          value: _TestWeatherService(),
        ),
        ChangeNotifierProvider<DatabaseService>.value(value: database),
        ChangeNotifierProvider<FeatureGuideService>.value(
          value: _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ThoughterPage(session: session),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await TestHarness.initialize();
    TestWidgetsFlutterBinding
            .instance.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
  });

  tearDown(() async {
    TestWidgetsFlutterBinding.instance.platformDispatcher
        .clearAccessibilityFeaturesTestValue();
    await TestHarness.tearDown();
  });

  tearDownAll(() {
    UnifiedLogService.instance.dispose();
  });

  Quote originalNote() => Quote(
        id: 'thoughter-note-1',
        content: '原始笔记正文',
        date: '2026-12-26T08:00:00.000Z',
      );

  NoteProposalArtifact editArtifact(Quote original) => NoteProposalArtifact(
        proposalTitle: '编辑提案',
        reason: '整理笔记',
        action: NoteProposalAction.edit,
        noteId: original.id,
        originalKind: NoteDocumentKind.plain,
        resultKind: NoteDocumentKind.plain,
        content: '提案修改后的正文',
        documentOps: null,
        metadata: const <String, Object?>{},
        changes: const <NoteProposalChange>[],
        baseRevision: ProposeNoteEditTool.revisionForQuote(original),
      );

  NoteProposalArtifact createArtifact() => NoteProposalArtifact(
        proposalTitle: '新建提案',
        reason: '新建笔记',
        action: NoteProposalAction.create,
        noteId: null,
        originalKind: NoteDocumentKind.plain,
        resultKind: NoteDocumentKind.plain,
        content: '提案新建短笔记',
        documentOps: null,
        metadata: const <String, Object?>{},
        changes: const <NoteProposalChange>[],
      );

  testWidgets(
      'Thoughter saveUpdatedQuote 在 updateQuote 抛异常时捕获、弹窗保留并提示错误（AI 保存与普通保存）',
      (WidgetTester tester) async {
    final settings = await _createReadySettings();
    final note = originalNote();
    final chatSessions = _InMemoryChatSessionService();
    final db = _MockProposalDatabaseService(
      existingNote: note,
      onUpdateQuote: (_) async => throw StateError('sqlite io error'),
    );

    await _pumpThoughterWithProposal(
      tester,
      settingsService: settings,
      artifact: editArtifact(note),
      database: db,
      chatSessions: chatSessions,
    );

    final card = tester.widget<NoteProposalCard>(find.byType(NoteProposalCard));
    unawaited(card.onOpenInEditor());
    await tester.pumpAndSettle();
    expect(find.byType(AddNoteDialog), findsOneWidget);

    // 1. AI 保存路径：修改文本并走 onSaveWithResult，异常应被 saveUpdatedQuote 捕获并返回 false
    await tester.enterText(
      find.byKey(const ValueKey('add_note_content_field')),
      'AI 保存异常测试正文',
    );
    await tester.pump();
    final aiMenu = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
    unawaited(aiMenu.onOpenAiAssistant('继续润色'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存并继续'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(db.updateCalls, 1);
    expect(find.byType(AddNoteDialog), findsOneWidget);
    expect(find.text('AI 保存异常测试正文'), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.textContaining('sqlite io error'), findsOneWidget);

    // 2. 普通保存路径：点击保存按钮，同样捕获异常且不标记提案为已保存
    await tester.tap(find.byKey(const ValueKey('add_note_save_button')));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(db.updateCalls, 2);
    final messages = await chatSessions.getMessages('session-proposal-save');
    final proposalMsg = messages.singleWhere((m) => m.id == 'proposal-msg-1');
    expect(proposalMsg.parsedMeta?['saved_note_id'], isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets(
      'Thoughter saveUpdatedQuote 返回 notFound 与 skippedDeleted 时提示错误并保留弹窗',
      (WidgetTester tester) async {
    for (final failureResult in const [
      QuoteUpdateResult.notFound,
      QuoteUpdateResult.skippedDeleted,
    ]) {
      final settings = await _createReadySettings();
      final note = originalNote();
      final chatSessions = _InMemoryChatSessionService();
      final db = _MockProposalDatabaseService(
        existingNote: note,
        onUpdateQuote: (_) async => failureResult,
      );

      await _pumpThoughterWithProposal(
        tester,
        settingsService: settings,
        artifact: editArtifact(note),
        database: db,
        chatSessions: chatSessions,
      );

      final card =
          tester.widget<NoteProposalCard>(find.byType(NoteProposalCard));
      unawaited(card.onOpenInEditor());
      await tester.pumpAndSettle();
      expect(find.byType(AddNoteDialog), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('add_note_content_field')),
        '状态失败测试-${failureResult.name}',
      );
      await tester.pump();

      final aiMenu = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
      unawaited(aiMenu.onOpenAiAssistant('继续润色'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存并继续'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(AddNoteDialog), findsOneWidget);
      expect(find.text('状态失败测试-${failureResult.name}'), findsOneWidget);
      expect(find.byType(SnackBar), findsOneWidget);

      final l10n = AppLocalizations.of(
        tester.element(find.byType(AddNoteDialog)),
      );
      final expectedMsg = failureResult == QuoteUpdateResult.notFound
          ? l10n.noteNotFound
          : l10n.noteUpdateSkippedDeleted;
      expect(find.text(expectedMsg), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 600));
    }
  });

  testWidgets(
      'Thoughter 新建提案与智能结果新建入口统一接入 onSaveWithResult：addQuote 抛错时不提前赋值 savedId 且保留弹窗',
      (WidgetTester tester) async {
    // skipNonFullscreen=false 覆盖 _openNoteProposalInEditor 新建分支；
    // skipNonFullscreen=true 经 _openSmartResultAsNewNote 纯文本分支覆盖另一处 AddNoteDialog。
    for (final skipNonFullscreen in const [false, true]) {
      final settings =
          await _createReadySettings(skipNonFullscreen: skipNonFullscreen);
      final chatSessions = _InMemoryChatSessionService();
      final db = _MockProposalDatabaseService(
        onAddQuote: (_) async => throw StateError('insert failed'),
      );

      await _pumpThoughterWithProposal(
        tester,
        settingsService: settings,
        artifact: createArtifact(),
        database: db,
        chatSessions: chatSessions,
      );

      final card =
          tester.widget<NoteProposalCard>(find.byType(NoteProposalCard));
      unawaited(card.onOpenInEditor());
      await tester.pumpAndSettle();
      expect(find.byType(AddNoteDialog), findsOneWidget);

      // AI 保存路径触发 onSaveWithResult：抛错后保留弹窗并弹出错误提示
      await tester.enterText(
        find.byKey(const ValueKey('add_note_content_field')),
        '新建失败测试-$skipNonFullscreen',
      );
      await tester.pump();
      final aiMenu = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
      unawaited(aiMenu.onOpenAiAssistant('继续完善'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存并继续'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(db.addCalls, 1);
      expect(find.byType(AddNoteDialog), findsOneWidget);
      expect(find.textContaining('insert failed'), findsOneWidget);

      // 普通保存路径失败时不得提前将 savedNoteId 写回提案消息
      await tester.tap(find.byKey(const ValueKey('add_note_save_button')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(db.addCalls, 2);

      final messages = await chatSessions.getMessages('session-proposal-save');
      final proposalMsg = messages.singleWhere((m) => m.id == 'proposal-msg-1');
      expect(proposalMsg.parsedMeta?['saved_note_id'], isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 600));
    }
  });
}
