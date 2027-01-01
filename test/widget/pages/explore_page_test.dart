import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/ai_provider_settings.dart';
import 'package:thoughtecho/models/ai_task.dart';
import 'package:thoughtecho/models/multi_ai_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/explore_page.dart';
import 'package:thoughtecho/pages/note_full_editor_page.dart';
import 'package:thoughtecho/pages/thoughter_page.dart';
import 'package:thoughtecho/models/chat_session.dart';
import 'package:thoughtecho/services/ai_service.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/insight_history_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/services/settings_service.dart';

/// 只记录定位请求，不碰通知插件和 MMKV。
class _RecordingSmartPushService extends SmartPushService {
  _RecordingSmartPushService(DatabaseService database)
      : super(databaseService: database, locationService: LocationService());

  String? requestedNoteId;

  @override
  void requestNoteLocation(String noteId) {
    requestedNoteId = noteId;
  }
}

class _EmptyPeriodDatabaseService extends DatabaseService {
  _EmptyPeriodDatabaseService() : super.forTesting();

  @override
  Future<List<Quote>> getQuotesForPeriod(
    DateTime start,
    DateTime end, {
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async {
    return const [];
  }

  @override
  Future<List<Quote>> getUserQuotes({
    List<String>? tagIds,
    String? categoryId,
    int offset = 0,
    int limit = 10,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool excludeHiddenNotes = true,
    String? dateStart,
    String? dateEnd,
    bool includeDeleted = false,
    bool includeExtAttributes = false,
  }) async {
    return const [];
  }
}

/// 返回固定一条笔记，并统计查询次数，用于验证数据库通知的合并与静默刷新。
class _CountingPeriodDatabaseService extends DatabaseService {
  _CountingPeriodDatabaseService() : super.forTesting();

  int queryCount = 0;

  @override
  Future<List<Quote>> getQuotesForPeriod(
    DateTime start,
    DateTime end, {
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async {
    queryCount++;
    return [
      Quote(
        id: 'q1',
        content: '一条测试笔记',
        date: DateTime.now().toIso8601String(),
      ),
    ];
  }

  void notifyDataChanged() => notifyListeners();
}

/// 假的会话服务：不开数据库，直接返回固定的 agent 会话。
class _FakeChatSessionService extends ChatSessionService {
  _FakeChatSessionService(this._sessions) : super(openOwnDatabase: false);

  final List<ChatSession> _sessions;

  @override
  Future<void> init() async {}

  @override
  Future<List<ChatSession>> getAgentSessions() async => _sessions;

  @override
  Future<Map<String, ChatSessionOverview>> getSessionOverviews(
    List<String> sessionIds,
  ) async {
    return {
      for (final id in sessionIds)
        id: ChatSessionOverview(messageCount: 2, snippet: '上次聊到的内容 $id'),
    };
  }
}

class _ReportSettingsService extends ChangeNotifier implements SettingsService {
  String _exploreSelectedPeriod = 'week';

  @override
  String get exploreSelectedPeriod => _exploreSelectedPeriod;

  @override
  Future<void> setExploreSelectedPeriod(String period) async {
    _exploreSelectedPeriod = period;
    notifyListeners();
  }

  @override
  bool get reportInsightsUseAI => false;

  @override
  MultiAISettings get multiAISettings => const MultiAISettings();

  String? _aiResponseLanguage;

  @override
  String get localeCode => 'zh';

  @override
  String? get aiResponseLanguage => _aiResponseLanguage;

  @override
  Future<void> setAiResponseLanguage(String? language) async {
    _aiResponseLanguage = language;
    notifyListeners();
  }

  @override
  String get userNickname => '';

  @override
  String? get defaultAuthor => null;

  @override
  String? get defaultSource => null;

  @override
  Set<String> get userAliases => const <String>{};

  @override
  bool get showExactTime => false;

  @override
  bool get showNoteEditTime => false;

  @override
  Future<String?> getCustomString(String key) async => null;

  @override
  Future<void> setCustomString(String key, String value) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('SettingsService.${invocation.memberName}');
}

class _AiSignatureSettingsService extends _ReportSettingsService {
  _AiSignatureSettingsService(
    this._multiAISettings, {
    bool reportInsightsUseAI = true,
  }) : _reportInsightsUseAI = reportInsightsUseAI;

  MultiAISettings _multiAISettings;
  bool _reportInsightsUseAI;

  @override
  bool get reportInsightsUseAI => _reportInsightsUseAI;

  @override
  Future<void> setReportInsightsUseAI(bool useAI) async {
    _reportInsightsUseAI = useAI;
    notifyListeners();
  }

  @override
  MultiAISettings get multiAISettings => _multiAISettings;

  @override
  Future<void> saveMultiAISettings(MultiAISettings settings) async {
    _multiAISettings = settings;
    notifyListeners();
  }

  @override
  Future<bool> removeCustomKey(String key) async => true;

  void notifyUnrelatedSettingsChanged() => notifyListeners();
}

class _RecordingInsightHistoryService extends InsightHistoryService {
  _RecordingInsightHistoryService({required super.settingsService});

  final Map<String, PeriodicInsight> bySignature = <String, PeriodicInsight>{};
  final List<String?> recordedSignatures = <String?>[];
  final List<PeriodicInsight> recordedInsights = <PeriodicInsight>[];

  @override
  Future<void> ensureLoaded() async {}

  @override
  PeriodicInsight? getInsightBySignature(String signature) =>
      bySignature[signature];

  @override
  Future<void> addInsight({
    required String insight,
    required String periodType,
    required String periodLabel,
    bool isAiGenerated = true,
    String? dataSignature,
  }) async {
    if (!isAiGenerated) return;
    recordedSignatures.add(dataSignature);
    final entry = PeriodicInsight(
      insight: insight,
      periodType: periodType,
      periodLabel: periodLabel,
      createdAt: DateTime.now(),
      isAiGenerated: isAiGenerated,
      dataSignature: dataSignature,
    );
    recordedInsights.add(entry);
    if (dataSignature != null) {
      bySignature[dataSignature] = entry;
    }
  }
}

class _DelayedEmptyPeriodDatabaseService extends _EmptyPeriodDatabaseService {
  int getUserQuotesCalls = 0;
  Completer<List<Quote>>? firstLookupCompleter;

  @override
  Future<List<Quote>> getUserQuotes({
    List<String>? tagIds,
    String? categoryId,
    int offset = 0,
    int limit = 10,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool excludeHiddenNotes = true,
    String? dateStart,
    String? dateEnd,
    bool includeDeleted = false,
    bool includeExtAttributes = false,
  }) async {
    getUserQuotesCalls++;
    if (getUserQuotesCalls == 1 && firstLookupCompleter != null) {
      return firstLookupCompleter!.future;
    }
    return const [];
  }
}

class _ControllableEmptyPeriodAIService extends AIService {
  _ControllableEmptyPeriodAIService({required super.settingsService});

  int emptyInsightCalls = 0;
  String? lastLanguageSample;
  final Map<String, StreamController<String>> controllersByProviderId = {};

  @override
  Stream<String> streamEmptyPeriodInsight({
    required String periodLabel,
    required DateTime now,
    DateTime? rangeStart,
    DateTime? rangeEnd,
    int? daysSinceLastNote,
    bool everWroteAnything = false,
    String? languageSample,
  }) {
    emptyInsightCalls++;
    lastLanguageSample = languageSample;
    final active = settingsService.multiAISettings.resolveProviderForTask(
      AITask.periodicInsight,
    );
    final controller = StreamController<String>();
    if (active != null) {
      controllersByProviderId[active.id] = controller;
    }
    return controller.stream;
  }
}

class _DelayedSwitchPeriodDatabaseService extends DatabaseService {
  _DelayedSwitchPeriodDatabaseService() : super.forTesting();

  int queryCount = 0;
  Completer<List<Quote>>? secondQueryCompleter;

  @override
  Future<List<Quote>> getQuotesForPeriod(
    DateTime start,
    DateTime end, {
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async {
    queryCount++;
    final note = Quote(
      id: 'q_period_$queryCount',
      content: '第 $queryCount 次周期查询笔记',
      date: DateTime.now().toIso8601String(),
    );
    if (queryCount == 2 && secondQueryCompleter != null) {
      return secondQueryCompleter!.future;
    }
    return [note];
  }
}

class _ControllableReportInsightAIService extends AIService {
  _ControllableReportInsightAIService({required super.settingsService});

  int reportInsightCalls = 0;
  final List<StreamController<String>> controllers = [];

  @override
  Stream<String> streamReportInsight({
    required String periodLabel,
    String? mostTimePeriod,
    String? mostWeather,
    String? topTag,
    required int activeDays,
    required int noteCount,
    required int totalWordCount,
    String? notesPreview,
    String? fullNotesContent,
    String? previousInsights,
    DateTime? rangeStart,
    DateTime? rangeEnd,
  }) {
    reportInsightCalls++;
    final controller = StreamController<String>();
    controllers.add(controller);
    return controller.stream;
  }
}

class _StubPeriodicInsightAIService extends AIService {
  _StubPeriodicInsightAIService({required super.settingsService});

  int reportInsightCalls = 0;

  @override
  Stream<String> streamReportInsight({
    required String periodLabel,
    String? mostTimePeriod,
    String? mostWeather,
    String? topTag,
    required int activeDays,
    required int noteCount,
    required int totalWordCount,
    String? notesPreview,
    String? fullNotesContent,
    String? previousInsights,
    DateTime? rangeStart,
    DateTime? rangeEnd,
  }) {
    reportInsightCalls++;
    final active = settingsService.multiAISettings.resolveProviderForTask(
      AITask.periodicInsight,
    );
    return Stream<String>.value(
      '来自 ${active?.name} 的周期洞察 #$reportInsightCalls',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('empty period still shows zero statistics and AI entry', (
    tester,
  ) async {
    final settings = _ReportSettingsService();
    final database = _EmptyPeriodDatabaseService();
    final insights = InsightHistoryService(settingsService: settings);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<DatabaseService>.value(value: database),
          ChangeNotifierProvider<InsightHistoryService>.value(value: insights),
          ChangeNotifierProvider<AIService>(
            create: (_) => AIService(settingsService: settings),
          ),
        ],
        child: const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ExplorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final context = tester.element(find.byType(ExplorePage));
    final l10n = AppLocalizations.of(context);
    expect(find.text(l10n.dataOverview), findsOneWidget);
    // 周期选择并进了标题行，顶部那张独立的「时间范围」卡片已经不存在
    expect(find.text(l10n.timeRange), findsNothing);
    expect(find.byType(MenuAnchor), findsOneWidget);
    // 日期范围只出现一次，不再被顶部选择器重复一遍
    final weekStart = DateTime.now().subtract(
      Duration(days: DateTime.now().weekday - 1),
    );
    final weekEnd = weekStart.add(const Duration(days: 6));
    expect(
      find.text(
        l10n.dateRange(
          l10n.formattedDate(weekStart.month, weekStart.day),
          l10n.formattedDate(weekEnd.month, weekEnd.day),
        ),
      ),
      findsOneWidget,
    );
    // 旧的独立「与 Thoughter 对话」卡片已被洞察卡下方的快捷追问取代
    expect(find.text(l10n.aiChat), findsNothing);
    expect(
      find.text(l10n.exploreSummarizeRange(l10n.thisWeek)),
      findsOneWidget,
    );
    expect(find.text(l10n.exploreFreeChat), findsOneWidget);
    // 摘要带保留，四个 0 仍然可见
    expect(find.text('0'), findsWidgets);
    // 但三个「暂无」chip 不再出现——空状态文案已经说过一次了
    expect(find.text(l10n.noDataYet), findsNothing);
    expect(find.text(l10n.noNotesInRange(l10n.thisWeek)), findsOneWidget);
  });

  // 探索页入口每次都开新会话（只有笔记入口会恢复），所以这里列出最近会话，
  // 点进去能接着上次聊。会话服务不可用时应静默降级，不影响页面其余部分。
  testWidgets('recent Thoughter sessions are listed and degrade gracefully', (
    tester,
  ) async {
    final settings = _ReportSettingsService();
    final database = _CountingPeriodDatabaseService();
    final insights = InsightHistoryService(settingsService: settings);
    final now = DateTime.now();
    final sessions = _FakeChatSessionService([
      ChatSession(
        id: 's1',
        sessionType: 'agent',
        title: '关于读书的讨论',
        createdAt: now.subtract(const Duration(days: 1)),
        lastActiveAt: now.subtract(const Duration(hours: 2)),
      ),
      ChatSession(
        id: 's2',
        sessionType: 'agent',
        title: '理一下这周的焦虑',
        createdAt: now.subtract(const Duration(days: 2)),
        lastActiveAt: now.subtract(const Duration(days: 1)),
      ),
      ChatSession(
        id: 's3',
        sessionType: 'agent',
        title: '更早的一次',
        createdAt: now.subtract(const Duration(days: 9)),
        lastActiveAt: now.subtract(const Duration(days: 9)),
      ),
    ]);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<DatabaseService>.value(value: database),
          ChangeNotifierProvider<InsightHistoryService>.value(value: insights),
          ChangeNotifierProvider<ChatSessionService>.value(value: sessions),
          ChangeNotifierProvider<AIService>(
            create: (_) => AIService(settingsService: settings),
          ),
        ],
        child: const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ExplorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final context = tester.element(find.byType(ExplorePage));
    final l10n = AppLocalizations.of(context);

    expect(find.text(l10n.exploreRecentChats), findsOneWidget);
    // 只列最近两条，第三条不出现
    expect(find.text('关于读书的讨论'), findsOneWidget);
    expect(find.text('理一下这周的焦虑'), findsOneWidget);
    expect(find.text('更早的一次'), findsNothing);
    // 「全部」通往完整的会话历史
    expect(find.text(l10n.exploreViewAllChats), findsOneWidget);
  });

  // 没有注册 ChatSessionService 时不能崩，也不该显示这一块
  testWidgets('missing session service hides recent chats without crashing', (
    tester,
  ) async {
    final settings = _ReportSettingsService();
    final database = _CountingPeriodDatabaseService();
    final insights = InsightHistoryService(settingsService: settings);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<DatabaseService>.value(value: database),
          ChangeNotifierProvider<InsightHistoryService>.value(value: insights),
          ChangeNotifierProvider<AIService>(
            create: (_) => AIService(settingsService: settings),
          ),
        ],
        child: const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ExplorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final context = tester.element(find.byType(ExplorePage));
    final l10n = AppLocalizations.of(context);
    expect(find.text(l10n.exploreRecentChats), findsNothing);
    // 页面其余部分照常渲染
    expect(find.text(l10n.dataOverview), findsOneWidget);
    expect(find.text(l10n.exploreFreeChat), findsOneWidget);
  });

  // 每条笔记预览都带一个「问 Thoughter」：带着具体笔记进对话，
  // 而不是让用户打开助手后自己描述一遍要聊哪条。
  testWidgets('each note preview carries its own Thoughter entry', (
    tester,
  ) async {
    final settings = _ReportSettingsService();
    final database = _CountingPeriodDatabaseService();
    final insights = InsightHistoryService(settingsService: settings);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<DatabaseService>.value(value: database),
          ChangeNotifierProvider<InsightHistoryService>.value(value: insights),
          ChangeNotifierProvider<AIService>(
            create: (_) => AIService(settingsService: settings),
          ),
        ],
        child: const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ExplorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final context = tester.element(find.byType(ExplorePage));
    final l10n = AppLocalizations.of(context);
    expect(find.text('一条测试笔记'), findsOneWidget);
    expect(find.text(l10n.askNote), findsOneWidget);
  });

  // 点笔记预览不再 push 全屏编辑器：记录页自己开笔记是按 editSource 分流的，
  // 探索页硬走一种跟应用其余地方对不上，而且预览只截 120 字，用户点它是想
  // 看全文。改成把定位请求交回记录页。
  testWidgets('tapping a note preview asks the note list to locate it', (
    tester,
  ) async {
    final settings = _ReportSettingsService();
    final database = _CountingPeriodDatabaseService();
    final insights = InsightHistoryService(settingsService: settings);
    final smartPush = _RecordingSmartPushService(database);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<DatabaseService>.value(value: database),
          ChangeNotifierProvider<InsightHistoryService>.value(value: insights),
          ChangeNotifierProvider<SmartPushService>.value(value: smartPush),
          ChangeNotifierProvider<AIService>(
            create: (_) => AIService(settingsService: settings),
          ),
        ],
        child: const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ExplorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 概览比测试视口高（洞察、最近会话、地图入口都在预览上面），不先滚进来
    // 点击会落在空处。这一条验证的是点击接到了 smartPush，不是预览的位置。
    final preview = find.text('一条测试笔记');
    await tester.ensureVisible(preview);
    await tester.pumpAndSettle();

    await tester.tap(preview);
    await tester.pumpAndSettle();

    expect(smartPush.requestedNoteId, 'q1');
    // 没有把用户丢进编辑器
    expect(find.byType(NoteFullEditorPage), findsNothing);
  });

  // 回归：入场动画只留一层。之前七到十个 TweenAnimationBuilder 交错到 1.4 秒，
  // 数据早就到了用户还得等动画演完。
  testWidgets('overview uses a single entrance animation', (tester) async {
    final settings = _ReportSettingsService();
    final database = _CountingPeriodDatabaseService();
    final insights = InsightHistoryService(settingsService: settings);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<DatabaseService>.value(value: database),
          ChangeNotifierProvider<InsightHistoryService>.value(value: insights),
          ChangeNotifierProvider<AIService>(
            create: (_) => AIService(settingsService: settings),
          ),
        ],
        child: const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ExplorePage(),
        ),
      ),
    );
    // 先确认异步查询已完成、概览已经渲染出来，否则下面数的是空树
    await tester.pump();
    await tester.pump();
    final context = tester.element(find.byType(ExplorePage));
    final l10n = AppLocalizations.of(context);
    expect(find.text(l10n.dataOverview), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    // 恰好一层：多了是又退回逐块交错，少了是入场动画被整个删掉
    expect(
      find.byType(TweenAnimationBuilder<double>).evaluate().length,
      equals(1),
    );

    // 入场动效进行期间（150ms）：存在 Opacity 与 Transform 且内部包裹 RepaintBoundary 隔离
    await tester.pump(const Duration(milliseconds: 150));
    final entranceBuilder = find.byType(TweenAnimationBuilder<double>);
    final entranceOpacity = find.descendant(
      of: entranceBuilder,
      matching: find.byType(Opacity),
    );
    final entranceTransform = find.descendant(
      of: entranceOpacity,
      matching: find.byType(Transform),
    );
    final entranceRepaintBoundary = find.descendant(
      of: entranceTransform,
      matching: find.ancestor(
        of: find.text(l10n.dataOverview),
        matching: find.byType(RepaintBoundary),
      ),
    );

    expect(entranceOpacity, findsOneWidget);
    expect(entranceTransform, findsOneWidget);
    expect(
      tester.widget<Transform>(entranceTransform).child,
      isA<RepaintBoundary>(),
    );
    expect(entranceRepaintBoundary, findsOneWidget);
    expect(
      find.descendant(
        of: entranceRepaintBoundary,
        matching: find.text(l10n.dataOverview),
      ),
      findsOneWidget,
    );

    // 300ms 之后必须完全落位
    await tester.pump(const Duration(milliseconds: 170));
    expect(tester.binding.hasScheduledFrame, isFalse);

    await tester.pumpAndSettle();

    // 动效落位后保持稳定的组件层级：Opacity 与 Transform 不解构移除，
    // 避免切换根节点导致子树卸载重建与内部状态丢失（RenderOpacity(1.0) 已跳过 saveLayer）；
    // RepaintBoundary 持续保护概览内容。
    expect(entranceOpacity, findsOneWidget);
    expect(tester.widget<Opacity>(entranceOpacity).opacity, equals(1.0));
    expect(entranceTransform, findsOneWidget);
    expect(
      tester.widget<Transform>(entranceTransform).transform,
      equals(Matrix4.translationValues(0, 0, 0)),
    );
    expect(entranceRepaintBoundary, findsOneWidget);
    expect(
      find.descendant(
        of: entranceRepaintBoundary,
        matching: find.text(l10n.dataOverview),
      ),
      findsOneWidget,
    );
  });

  testWidgets(
    'period selection menu opened during entrance animation stays open across animation completion',
    (tester) async {
      final settings = _ReportSettingsService();
      final database = _EmptyPeriodDatabaseService();
      final insights = InsightHistoryService(settingsService: settings);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>(
              create: (_) => AIService(settingsService: settings),
            ),
          ],
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ExplorePage(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      final context = tester.element(find.byType(ExplorePage));
      final l10n = AppLocalizations.of(context);

      // 入场动效进行中（150ms），此时用户点击周期选择菜单
      await tester.pump(const Duration(milliseconds: 150));
      final periodPickerFinder = find.byType(MenuAnchor);
      expect(periodPickerFinder, findsOneWidget);
      await tester.tap(periodPickerFinder);
      await tester.pump();

      // 菜单已展开，出现菜单选项
      expect(find.text(l10n.thisMonth), findsOneWidget);

      // 动效完成落位（超过 300ms）
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();

      // 菜单不应因动画完成而被重构卸载，仍然保持展开
      expect(find.text(l10n.thisMonth), findsOneWidget);

      // 用户可正常点击菜单项切换周期
      await tester.tap(find.text(l10n.thisMonth));
      await tester.pumpAndSettle();
      expect(settings.exploreSelectedPeriod, equals('month'));
    },
  );

  // 回归：数据库在启动/同步期间会连续 notifyListeners 多次。
  // 若每次都重查并把整页切回转圈，进入探索页时就会来回闪。
  testWidgets('database bursts are debounced and refresh silently', (
    tester,
  ) async {
    final settings = _ReportSettingsService();
    final database = _CountingPeriodDatabaseService();
    final insights = InsightHistoryService(settingsService: settings);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<DatabaseService>.value(value: database),
          ChangeNotifierProvider<InsightHistoryService>.value(value: insights),
          ChangeNotifierProvider<AIService>(
            create: (_) => AIService(settingsService: settings),
          ),
        ],
        child: const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ExplorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(database.queryCount, 1);

    // 连续 5 次通知只应触发一次重查
    for (var i = 0; i < 5; i++) {
      database.notifyDataChanged();
      await tester.pump(const Duration(milliseconds: 20));
    }

    // 防抖窗口内不应重查，也不应出现整页转圈
    expect(database.queryCount, 1);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.pump(const Duration(milliseconds: 400));
    expect(database.queryCount, 2);

    // 静默刷新：内容始终在位，不会被整页 loading 顶掉
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('initializes with saved exploreSelectedPeriod from settings', (
    tester,
  ) async {
    final settings = _ReportSettingsService();
    await settings.setExploreSelectedPeriod('month');
    final database = _EmptyPeriodDatabaseService();
    final insights = InsightHistoryService(settingsService: settings);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<DatabaseService>.value(value: database),
          ChangeNotifierProvider<InsightHistoryService>.value(value: insights),
          ChangeNotifierProvider<AIService>(
            create: (_) => AIService(settingsService: settings),
          ),
        ],
        child: const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ExplorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('本月'), findsOneWidget);
  });

  testWidgets(
    'includes provider.id in periodicInsight signature so switching same-model providers does not hit stale cache',
    (tester) async {
      const gatewayA = AIProviderSettings(
        id: 'p_gateway_a',
        name: '网关A',
        apiUrl: 'https://gateway-a.example/v1',
        model: 'gpt-4o-mini',
      );
      const gatewayB = AIProviderSettings(
        id: 'p_gateway_b',
        name: '网关B',
        apiUrl: 'https://gateway-b.example/v1',
        model: 'gpt-4o-mini',
      );

      final settings = _AiSignatureSettingsService(
        const MultiAISettings(
          providers: [gatewayA, gatewayB],
          currentProviderId: 'p_gateway_a',
        ),
      );
      final database = _CountingPeriodDatabaseService();
      final insights = _RecordingInsightHistoryService(
        settingsService: settings,
      );
      final aiService = _StubPeriodicInsightAIService(
        settingsService: settings,
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
          ],
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ExplorePage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(database.queryCount, 1);
      expect(aiService.reportInsightCalls, 1);
      expect(find.textContaining('来自 网关A 的周期洞察 #1'), findsOneWidget);
      expect(
        insights.recordedSignatures.last,
        endsWith(
            '_p_gateway_a:gpt-4o-mini@https://gateway-a.example/v1_auto:zh'),
      );

      // Unrelated SettingsService notifications do not trigger insight regeneration or DB reload
      settings.notifyUnrelatedSettingsChanged();
      await tester.pumpAndSettle();
      expect(database.queryCount, 1);
      expect(aiService.reportInsightCalls, 1);

      // Switch AITask.periodicInsight to gatewayB while ExplorePage stays mounted (as in HomePage IndexedStack)
      await settings.saveMultiAISettings(
        settings.multiAISettings.withTaskProvider(
          AITask.periodicInsight,
          'p_gateway_b',
        ),
      );
      await tester.pumpAndSettle();

      expect(database.queryCount, 1);
      expect(aiService.reportInsightCalls, 2);
      expect(find.textContaining('来自 网关B 的周期洞察 #2'), findsOneWidget);
      expect(
        insights.recordedSignatures.last,
        endsWith(
            '_p_gateway_b:gpt-4o-mini@https://gateway-b.example/v1_auto:zh'),
      );

      // Switching back to gatewayA while mounted hits gatewayA's cached signature without making a 3rd AI request
      await settings.saveMultiAISettings(
        settings.multiAISettings.withTaskProvider(
          AITask.periodicInsight,
          'p_gateway_a',
        ),
      );
      await tester.pumpAndSettle();

      expect(database.queryCount, 1);
      expect(aiService.reportInsightCalls, 2);
      expect(find.textContaining('来自 网关A 的周期洞察 #1'), findsOneWidget);
    },
  );

  testWidgets(
    'toggling reportInsightsUseAI and editing provider apiUrl refresh mounted ExplorePage without cross-mode cache bleed',
    (tester) async {
      const gatewayV1 = AIProviderSettings(
        id: 'p_gateway_a',
        name: '网关A',
        apiUrl: 'https://gateway-a.example/v1',
        model: 'gpt-4o-mini',
      );

      final settings = _AiSignatureSettingsService(
        const MultiAISettings(
          providers: [gatewayV1],
          currentProviderId: 'p_gateway_a',
        ),
        reportInsightsUseAI: false,
      );
      final database = _CountingPeriodDatabaseService();
      final insights = _RecordingInsightHistoryService(
        settingsService: settings,
      );
      final aiService = _StubPeriodicInsightAIService(
        settingsService: settings,
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
          ],
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ExplorePage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Starts in local mode: 0 AI calls
      expect(aiService.reportInsightCalls, 0);
      expect(find.textContaining('来自 网关A 的周期洞察'), findsNothing);

      // Enable AI mode -> immediately generates AI insight
      await settings.setReportInsightsUseAI(true);
      await tester.pumpAndSettle();
      expect(aiService.reportInsightCalls, 1);
      expect(find.textContaining('来自 网关A 的周期洞察 #1'), findsOneWidget);

      // Disable AI mode -> switches back to local insight instead of showing cached AI insight
      await settings.setReportInsightsUseAI(false);
      await tester.pumpAndSettle();
      expect(aiService.reportInsightCalls, 1);
      expect(find.textContaining('来自 网关A 的周期洞察'), findsNothing);

      // Re-enable AI mode -> reuses cached AI insight without extra network call
      await settings.setReportInsightsUseAI(true);
      await tester.pumpAndSettle();
      expect(aiService.reportInsightCalls, 1);
      expect(find.textContaining('来自 网关A 的周期洞察 #1'), findsOneWidget);

      // Edit provider apiUrl while keeping same provider.id and model -> invalidates signature and regenerates
      await settings.saveMultiAISettings(
        MultiAISettings(
          providers: [
            gatewayV1.copyWith(apiUrl: 'https://gateway-a-v2.example/v1'),
          ],
          currentProviderId: 'p_gateway_a',
        ),
      );
      await tester.pumpAndSettle();
      expect(aiService.reportInsightCalls, 2);
      expect(find.textContaining('来自 网关A 的周期洞察 #2'), findsOneWidget);
      expect(
        insights.recordedSignatures.last,
        endsWith(
            '_p_gateway_a:gpt-4o-mini@https://gateway-a-v2.example/v1_auto:zh'),
      );
    },
  );

  testWidgets(
    'defers periodicInsight refresh while ExplorePage is hidden in IndexedStack until tab becomes visible',
    (tester) async {
      const gatewayA = AIProviderSettings(
        id: 'p_gateway_a',
        name: '网关A',
        apiUrl: 'https://gateway-a.example/v1',
        model: 'gpt-4o-mini',
      );
      const gatewayB = AIProviderSettings(
        id: 'p_gateway_b',
        name: '网关B',
        apiUrl: 'https://gateway-b.example/v1',
        model: 'gpt-4o-mini',
      );

      final settings = _AiSignatureSettingsService(
        const MultiAISettings(
          providers: [gatewayA, gatewayB],
          currentProviderId: 'p_gateway_a',
        ),
      );
      final database = _CountingPeriodDatabaseService();
      final insights = _RecordingInsightHistoryService(
        settingsService: settings,
      );
      final aiService = _StubPeriodicInsightAIService(
        settingsService: settings,
      );
      final tabIndex = ValueNotifier<int>(1);
      addTearDown(tabIndex.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ValueListenableBuilder<int>(
              valueListenable: tabIndex,
              builder: (_, index, __) => IndexedStack(
                index: index,
                children: [
                  const SizedBox.shrink(),
                  TickerMode(enabled: index == 1, child: const ExplorePage()),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(aiService.reportInsightCalls, 1);

      // Switch away from Explore tab -> ExplorePage stays mounted in IndexedStack with TickerMode disabled
      tabIndex.value = 0;
      await tester.pumpAndSettle();

      // Change periodicInsight provider while ExplorePage is hidden -> must NOT fire background AI request
      await settings.saveMultiAISettings(
        settings.multiAISettings.withTaskProvider(
          AITask.periodicInsight,
          'p_gateway_b',
        ),
      );
      await tester.pumpAndSettle();
      expect(aiService.reportInsightCalls, 1);

      // Switch back to Explore tab -> deferred refresh runs once
      tabIndex.value = 1;
      await tester.pumpAndSettle();
      expect(aiService.reportInsightCalls, 2);
      expect(find.textContaining('来自 网关B 的周期洞察 #2'), findsOneWidget);

      // Push a route on top of ExplorePage -> changing back to uncached config while covered also defers until pop
      final navContext = tester.element(find.byType(ExplorePage));
      unawaited(
        Navigator.of(
          navContext,
        ).push<void>(MaterialPageRoute<void>(builder: (_) => const Scaffold())),
      );
      await tester.pumpAndSettle();

      await settings.saveMultiAISettings(
        MultiAISettings(
          providers: [
            gatewayA.copyWith(apiUrl: 'https://gateway-a-v3.example/v1'),
            gatewayB,
          ],
          currentProviderId: 'p_gateway_a',
        ),
      );
      await tester.pumpAndSettle();
      expect(aiService.reportInsightCalls, 2);

      Navigator.of(navContext).pop();
      await tester.pumpAndSettle();
      expect(aiService.reportInsightCalls, 3);
      expect(find.textContaining('来自 网关A 的周期洞察 #3'), findsOneWidget);
    },
  );

  testWidgets(
    'discards stale empty-period insight async lookup and stream chunks when provider switches mid-flight',
    (tester) async {
      const gatewayA = AIProviderSettings(
        id: 'p_gateway_a',
        name: '网关A',
        apiUrl: 'https://gateway-a.example/v1',
        model: 'gpt-4o-mini',
      );
      const gatewayB = AIProviderSettings(
        id: 'p_gateway_b',
        name: '网关B',
        apiUrl: 'https://gateway-b.example/v1',
        model: 'gpt-4o-mini',
      );
      const gatewayC = AIProviderSettings(
        id: 'p_gateway_c',
        name: '网关C',
        apiUrl: 'https://gateway-c.example/v1',
        model: 'gpt-4o-mini',
      );

      final settings = _AiSignatureSettingsService(
        const MultiAISettings(
          providers: [gatewayA, gatewayB, gatewayC],
          currentProviderId: 'p_gateway_a',
        ),
      );
      final database = _DelayedEmptyPeriodDatabaseService()
        ..firstLookupCompleter = Completer<List<Quote>>();
      final insights = _RecordingInsightHistoryService(
        settingsService: settings,
      );
      final aiService = _ControllableEmptyPeriodAIService(
        settingsService: settings,
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
          ],
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ExplorePage(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      // Round 1 (gatewayA) is awaiting getUserQuotes(limit: 1); switch to gatewayB before it finishes
      expect(database.getUserQuotesCalls, 1);
      expect(aiService.emptyInsightCalls, 0);

      await settings.saveMultiAISettings(
        settings.multiAISettings.withTaskProvider(
          AITask.periodicInsight,
          'p_gateway_b',
        ),
      );
      await tester.pump();
      await tester.pump();

      // Round 2 (gatewayB) has started streaming
      expect(database.getUserQuotesCalls, 2);
      expect(aiService.emptyInsightCalls, 1);
      expect(
        aiService.controllersByProviderId.containsKey('p_gateway_a'),
        isFalse,
      );
      final controllerB = aiService.controllersByProviderId['p_gateway_b']!;

      // Now complete Round 1's delayed getUserQuotes -> must be discarded by token check without starting stream A
      database.firstLookupCompleter!.complete(const []);
      await tester.pump();
      expect(aiService.emptyInsightCalls, 1);
      expect(
        aiService.controllersByProviderId.containsKey('p_gateway_a'),
        isFalse,
      );

      // Emit partial chunk on gatewayB (buffered in _insightPending before 120ms timer fires), then switch to gatewayC
      controllerB.add('旧流半截残片_');
      await tester.pump(const Duration(milliseconds: 20));

      await settings.saveMultiAISettings(
        settings.multiAISettings.withTaskProvider(
          AITask.periodicInsight,
          'p_gateway_c',
        ),
      );
      await tester.pump();
      await tester.pump();

      final controllerC = aiService.controllersByProviderId['p_gateway_c']!;
      controllerC.add('新流完整空周期问候');
      unawaited(controllerC.close());
      unawaited(controllerB.close());
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();

      expect(find.text('新流完整空周期问候'), findsOneWidget);
      expect(find.textContaining('旧流半截残片'), findsNothing);
    },
  );

  testWidgets(
    'silent database reload with unchanged period signature does not freeze in-flight insight stream',
    (tester) async {
      const gatewayA = AIProviderSettings(
        id: 'p_gateway_a',
        name: '网关A',
        apiUrl: 'https://gateway-a.example/v1',
        model: 'gpt-4o-mini',
      );
      final settings = _AiSignatureSettingsService(
        const MultiAISettings(
          providers: [gatewayA],
          currentProviderId: 'p_gateway_a',
        ),
      );
      final database = _CountingPeriodDatabaseService();
      final insights = _RecordingInsightHistoryService(
        settingsService: settings,
      );
      final aiService = _ControllableReportInsightAIService(
        settingsService: settings,
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
          ],
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ExplorePage(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(aiService.reportInsightCalls, 1);
      final controller = aiService.controllers.single;

      // Emit initial chunk and flush it
      controller.add('前半段洞察，');
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text('前半段洞察，'), findsOneWidget);

      // Trigger a silent database notification whose period data signature is unchanged
      database.notifyDataChanged();
      await tester.pump(const Duration(milliseconds: 350));
      expect(database.queryCount, 2);
      expect(aiService.reportInsightCalls, 1);

      // Subsequent chunks and completion must still flush and settle _insightLoading
      controller.add('后半段顺利收敛。');
      unawaited(controller.close());
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();

      expect(find.text('前半段洞察，后半段顺利收敛。'), findsOneWidget);
      expect(insights.recordedSignatures, hasLength(1));
    },
  );

  testWidgets(
    'database notifications while ExplorePage is hidden do not trigger AI insights until visible again',
    (tester) async {
      const gatewayA = AIProviderSettings(
        id: 'p_gateway_a',
        name: '网关A',
        apiUrl: 'https://gateway-a.example/v1',
        model: 'gpt-4o-mini',
      );
      const gatewayB = AIProviderSettings(
        id: 'p_gateway_b',
        name: '网关B',
        apiUrl: 'https://gateway-b.example/v1',
        model: 'gpt-4o-mini',
      );
      final settings = _AiSignatureSettingsService(
        const MultiAISettings(
          providers: [gatewayA, gatewayB],
          currentProviderId: 'p_gateway_a',
        ),
      );
      final database = _CountingPeriodDatabaseService();
      final insights = _RecordingInsightHistoryService(
        settingsService: settings,
      );
      final aiService = _StubPeriodicInsightAIService(
        settingsService: settings,
      );
      final tabIndex = ValueNotifier<int>(1);
      addTearDown(tabIndex.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ValueListenableBuilder<int>(
              valueListenable: tabIndex,
              builder: (_, index, __) => IndexedStack(
                index: index,
                children: [
                  const SizedBox.shrink(),
                  TickerMode(enabled: index == 1, child: const ExplorePage()),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(aiService.reportInsightCalls, 1);

      // Hide ExplorePage by switching to tab 0, change periodicInsight provider, and emit database change
      tabIndex.value = 0;
      await tester.pumpAndSettle();

      await settings.saveMultiAISettings(
        settings.multiAISettings.withTaskProvider(
          AITask.periodicInsight,
          'p_gateway_b',
        ),
      );
      database.notifyDataChanged();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();

      // While ExplorePage is hidden (TickerMode disabled), both the DB reload and AI insight stay deferred
      expect(database.queryCount, 1);
      expect(aiService.reportInsightCalls, 1);

      // Returning to Explore tab flushes the deferred DB reload and runs insight once
      tabIndex.value = 1;
      await tester.pumpAndSettle();
      expect(database.queryCount, 2);
      expect(aiService.reportInsightCalls, 2);
      expect(find.textContaining('来自 网关B 的周期洞察 #2'), findsOneWidget);
    },
  );

  testWidgets(
    'switching period cancels in-flight stream immediately so finishing during pending DB read does not save under new period',
    (tester) async {
      const gatewayA = AIProviderSettings(
        id: 'p_gateway_a',
        name: '网关A',
        apiUrl: 'https://gateway-a.example/v1',
        model: 'gpt-4o-mini',
      );
      final settings = _AiSignatureSettingsService(
        const MultiAISettings(
          providers: [gatewayA],
          currentProviderId: 'p_gateway_a',
        ),
      );
      final monthlyQueryCompleter = Completer<List<Quote>>();
      final database = _DelayedSwitchPeriodDatabaseService()
        ..secondQueryCompleter = monthlyQueryCompleter;
      final insights = _RecordingInsightHistoryService(
        settingsService: settings,
      );
      final aiService = _ControllableReportInsightAIService(
        settingsService: settings,
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
          ],
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ExplorePage(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final context = tester.element(find.byType(ExplorePage));
      final l10n = AppLocalizations.of(context);

      // Weekly insight stream is active
      expect(aiService.reportInsightCalls, 1);
      final weeklyController = aiService.controllers.single;
      weeklyController.add('旧的周度洞察内容');
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text('旧的周度洞察内容'), findsOneWidget);

      // Open period picker and switch from This Week to This Month; monthly DB read stays pending
      await tester.tap(find.text(l10n.thisWeek));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.thisMonth).last);
      await tester.pump();

      expect(database.queryCount, 2);
      expect(weeklyController.hasListener, isFalse);

      // Complete the old weekly stream while the monthly DB read is still pending
      weeklyController.add('不应写入月度历史的尾部');
      unawaited(weeklyController.close());
      await tester.pump(const Duration(milliseconds: 150));

      // Old weekly insight must NOT be persisted under either week or month
      expect(insights.recordedInsights, isEmpty);

      // Now release the monthly DB read and complete the new monthly insight stream
      monthlyQueryCompleter.complete([
        Quote(
          id: 'q_month_1',
          content: '本月新增笔记内容',
          date: DateTime.now().toIso8601String(),
        ),
      ]);
      await tester.pump();
      await tester.pump();

      expect(aiService.reportInsightCalls, 2);
      final monthlyController = aiService.controllers.last;
      monthlyController.add('新的月度洞察全文');
      unawaited(monthlyController.close());
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();

      expect(find.text('新的月度洞察全文'), findsOneWidget);
      expect(find.textContaining('旧的周度洞察内容'), findsNothing);
      expect(insights.recordedInsights, hasLength(1));
      expect(insights.recordedInsights.single.insight, '新的月度洞察全文');
      expect(insights.recordedInsights.single.periodType, 'month');
    },
  );

  testWidgets(
    'defers database reloads and cancels in-flight insight stream while inactive, resuming on reactivation',
    (tester) async {
      const gatewayA = AIProviderSettings(
        id: 'p_gateway_a',
        name: '网关A',
        apiUrl: 'https://gateway-a.example/v1',
        model: 'gpt-4o-mini',
      );
      final settings = _AiSignatureSettingsService(
        const MultiAISettings(
          providers: [gatewayA],
          currentProviderId: 'p_gateway_a',
        ),
      );
      final database = _CountingPeriodDatabaseService();
      final insights = _RecordingInsightHistoryService(
        settingsService: settings,
      );
      final aiService = _ControllableReportInsightAIService(
        settingsService: settings,
      );
      final isActive = ValueNotifier<bool>(true);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ValueListenableBuilder<bool>(
              valueListenable: isActive,
              builder: (_, active, __) => ExplorePage(isActive: active),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(database.queryCount, 1);
      expect(aiService.reportInsightCalls, 1);
      final firstController = aiService.controllers.single;
      firstController.add('第一段洞察');
      await tester.pump(const Duration(milliseconds: 150));

      // Trigger a DB change (<300ms debounce) right before switching away from Explore
      database.notifyDataChanged();
      await tester.pump(const Duration(milliseconds: 100));
      isActive.value = false;
      await tester.pump();

      // Active insight stream must be cancelled immediately when leaving Explore
      expect(firstController.hasListener, isFalse);

      // Further DB notifications while inactive must not query immediately even past debounce
      database.notifyDataChanged();
      await tester.pump(const Duration(milliseconds: 500));
      expect(database.queryCount, 1);
      expect(aiService.reportInsightCalls, 1);

      // Returning to Explore flushes the deferred reload and restarts insight generation
      isActive.value = true;
      await tester.pump();
      await tester.pump();

      expect(database.queryCount, 2);
      expect(aiService.reportInsightCalls, 2);
      final secondController = aiService.controllers.last;
      secondController.add('激活后重生成的洞察');
      unawaited(secondController.close());
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();

      expect(find.text('激活后重生成的洞察'), findsOneWidget);

      // Completed insight must not be invalidated when switching away and back
      isActive.value = false;
      await tester.pump();
      isActive.value = true;
      await tester.pump();
      expect(aiService.reportInsightCalls, 2);
      expect(find.text('激活后重生成的洞察'), findsOneWidget);
    },
  );

  testWidgets(
    'streaming report insight updates only insight card without rebuilding overview stats, favorites, recent notes, or quick asks',
    (tester) async {
      const gatewayA = AIProviderSettings(
        id: 'p_gateway_a',
        name: '网关A',
        apiUrl: 'https://gateway-a.example/v1',
        model: 'gpt-4o-mini',
      );
      final settings = _AiSignatureSettingsService(
        const MultiAISettings(
          providers: [gatewayA],
          currentProviderId: 'p_gateway_a',
        ),
      );
      final now = DateTime.now();
      final database = _RichPeriodDatabaseService([
        Quote(
          id: 'fav_1',
          content: '第一条高收藏笔记内容',
          date: now.toIso8601String(),
          favoriteCount: 5,
        ),
        Quote(
          id: 'fav_2',
          content: '第二条收藏笔记内容',
          date: now.subtract(const Duration(hours: 2)).toIso8601String(),
          favoriteCount: 3,
        ),
        Quote(
          id: 'plain_3',
          content: '第三条普通笔记内容',
          date: now.subtract(const Duration(hours: 4)).toIso8601String(),
          favoriteCount: 0,
        ),
      ]);
      final insights = _RecordingInsightHistoryService(
        settingsService: settings,
      );
      final aiService = _ControllableReportInsightAIService(
        settingsService: settings,
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
          ],
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ExplorePage(),
          ),
        ),
      );
      // 完成初始加载与 300ms 入场动画，同时保持 AI 流处于进行中
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final context = tester.element(find.byType(ExplorePage));
      final l10n = AppLocalizations.of(context);

      expect(aiService.reportInsightCalls, 1);
      final controller = aiService.controllers.single;
      expect(find.text(l10n.mostFavoritedInPeriod), findsOneWidget);
      expect(find.text(l10n.recentNotes), findsOneWidget);
      expect(find.text(l10n.exploreAskAboutInsight), findsNothing);

      // 记录流式刷新前各非洞察子树的 Widget 实例引用
      final overviewHeaderBefore = tester.widget(find.text(l10n.dataOverview));
      final summaryLabelBefore = tester.widget(find.text(l10n.totalWordCount));
      final topFavoritesHeaderBefore = tester.widget(
        find.text(l10n.mostFavoritedInPeriod),
      );
      final recentNotesHeaderBefore = tester.widget(
        find.text(l10n.recentNotes),
      );
      final quickAsksWrapBefore = tester.widget(
        find
            .ancestor(
              of: find.text(l10n.exploreFreeChat),
              matching: find.byType(Wrap),
            )
            .first,
      );

      // 模拟 12 次跨 120ms 间隔的流式片段刷新
      final buffer = StringBuffer();
      for (var i = 1; i <= 12; i++) {
        final piece = '片段$i。';
        buffer.write(piece);
        controller.add(piece);
        await tester.pump(const Duration(milliseconds: 125));

        expect(find.text(buffer.toString()), findsOneWidget);
        expect(find.text(l10n.exploreAskAboutInsight), findsNothing);

        // 概览头部、摘要带、收藏排行、最近笔记与快捷追问在流式期间重建次数严格为 0
        expect(
          identical(
            tester.widget(find.text(l10n.dataOverview)),
            overviewHeaderBefore,
          ),
          isTrue,
          reason: 'Overview header must not rebuild on flush #$i',
        );
        expect(
          identical(
            tester.widget(find.text(l10n.totalWordCount)),
            summaryLabelBefore,
          ),
          isTrue,
          reason: 'Summary band must not rebuild on flush #$i',
        );
        expect(
          identical(
            tester.widget(find.text(l10n.mostFavoritedInPeriod)),
            topFavoritesHeaderBefore,
          ),
          isTrue,
          reason: 'Top favorites section must not rebuild on flush #$i',
        );
        expect(
          identical(
            tester.widget(find.text(l10n.recentNotes)),
            recentNotesHeaderBefore,
          ),
          isTrue,
          reason: 'Recent notes section must not rebuild on flush #$i',
        );
        expect(
          identical(
            tester.widget(
              find
                  .ancestor(
                    of: find.text(l10n.exploreFreeChat),
                    matching: find.byType(Wrap),
                  )
                  .first,
            ),
            quickAsksWrapBefore,
          ),
          isTrue,
          reason: 'Thoughter quick asks must not rebuild while streaming (#$i)',
        );
      }

      // 流式结束：仅洞察卡片与 Thoughter 快捷追问更新，其余概览区域仍保持零重建
      unawaited(controller.close());
      await tester.pump();
      await tester.pumpAndSettle();

      final fullInsight = buffer.toString();
      expect(find.text(fullInsight), findsOneWidget);
      expect(find.text(l10n.exploreAskAboutInsight), findsOneWidget);

      expect(
        identical(
          tester.widget(find.text(l10n.dataOverview)),
          overviewHeaderBefore,
        ),
        isTrue,
      );
      expect(
        identical(
          tester.widget(find.text(l10n.totalWordCount)),
          summaryLabelBefore,
        ),
        isTrue,
      );
      expect(
        identical(
          tester.widget(find.text(l10n.mostFavoritedInPeriod)),
          topFavoritesHeaderBefore,
        ),
        isTrue,
      );
      expect(
        identical(
          tester.widget(find.text(l10n.recentNotes)),
          recentNotesHeaderBefore,
        ),
        isTrue,
      );

      // 点击「追问这条」应携带完整洞察作为 openingMessage 打开 ThoughterPage
      await tester.tap(find.text(l10n.exploreAskAboutInsight));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final thoughterFinder = find.byType(ThoughterPage);
      expect(thoughterFinder, findsOneWidget);
      final thoughterPage = tester.widget<ThoughterPage>(thoughterFinder);
      expect(thoughterPage.openingMessage, fullInsight);
      expect(thoughterPage.initialQuestion, l10n.exploreAskAboutInsightPrompt);
    },
  );

  testWidgets(
    'streaming empty-period insight isolates rebuilds and falls back to local template on error',
    (tester) async {
      const gatewayA = AIProviderSettings(
        id: 'p_gateway_a',
        name: '网关A',
        apiUrl: 'https://gateway-a.example/v1',
        model: 'gpt-4o-mini',
      );
      final settings = _AiSignatureSettingsService(
        const MultiAISettings(
          providers: [gatewayA],
          currentProviderId: 'p_gateway_a',
        ),
      );
      final database = _EmptyPeriodDatabaseService();
      final insights = _RecordingInsightHistoryService(
        settingsService: settings,
      );
      final aiService = _ControllableEmptyPeriodAIService(
        settingsService: settings,
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<SettingsService>.value(value: settings),
            ChangeNotifierProvider<DatabaseService>.value(value: database),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insights,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
          ],
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ExplorePage(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final context = tester.element(find.byType(ExplorePage));
      final l10n = AppLocalizations.of(context);
      final controller = aiService.controllersByProviderId['p_gateway_a']!;

      final overviewHeaderBefore = tester.widget(find.text(l10n.dataOverview));
      final summaryLabelBefore = tester.widget(find.text(l10n.totalWordCount));

      controller.add('空周期问候1，');
      await tester.pump(const Duration(milliseconds: 125));
      expect(find.text('空周期问候1，'), findsOneWidget);
      expect(
        identical(
          tester.widget(find.text(l10n.dataOverview)),
          overviewHeaderBefore,
        ),
        isTrue,
      );
      expect(
        identical(
          tester.widget(find.text(l10n.totalWordCount)),
          summaryLabelBefore,
        ),
        isTrue,
      );

      // 模拟网络异常降级到本地兜底模板
      controller.addError(Exception('network timeout'));
      unawaited(controller.close());
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.text('空周期问候1，'), findsNothing);
      expect(find.text(l10n.exploreAskAboutInsight), findsOneWidget);
      expect(
        identical(
          tester.widget(find.text(l10n.dataOverview)),
          overviewHeaderBefore,
        ),
        isTrue,
      );
      expect(
        identical(
          tester.widget(find.text(l10n.totalWordCount)),
          summaryLabelBefore,
        ),
        isTrue,
      );
    },
  );

  testWidgets('period load failure still notifies guide targets ready', (
    tester,
  ) async {
    final settings = _ReportSettingsService();
    final database = _FailingPeriodDatabaseService();
    final insights = InsightHistoryService(settingsService: settings);
    var readyCalls = 0;

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<DatabaseService>.value(value: database),
          ChangeNotifierProvider<InsightHistoryService>.value(value: insights),
          ChangeNotifierProvider<AIService>(
            create: (_) => AIService(settingsService: settings),
          ),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ExplorePage(
            isActive: true,
            onGuideTargetsReady: () => readyCalls++,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    expect(readyCalls, greaterThanOrEqualTo(1));
  });

  testWidgets('切换 AI 回复语言会触发周期洞察重新生成，且空周期仅传原创语言样本', (tester) async {
    final multi = MultiAISettings(
      providers: const [
        AIProviderSettings(
          id: 'p_insight',
          name: 'InsightProvider',
          apiUrl: 'https://api.example.com/v1',
          model: 'test-model',
          apiKey: 'sk-test',
        ),
      ],
      currentProviderId: 'p_insight',
    );
    final settings = _AiSignatureSettingsService(
      multi,
      reportInsightsUseAI: true,
    );
    final db = _EmptyWithHistoryDatabaseService([
      Quote(
        id: 'ex1',
        content: 'The unexamined life is not worth living.',
        date:
            DateTime.now().subtract(const Duration(days: 20)).toIso8601String(),
        sourceAuthor: 'Socrates',
      ),
      Quote(
        id: 'orig1',
        content: 'Minulý měsíc jsem psal česky o procházkách.',
        date:
            DateTime.now().subtract(const Duration(days: 21)).toIso8601String(),
      ),
    ]);
    final ai = _ControllableEmptyPeriodAIService(settingsService: settings);
    final insightHistory =
        _RecordingInsightHistoryService(settingsService: settings);
    final chatSessions = _FakeChatSessionService(const []);
    final smartPush = _RecordingSmartPushService(db);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<DatabaseService>.value(value: db),
          ChangeNotifierProvider<AIService>.value(value: ai),
          ChangeNotifierProvider<InsightHistoryService>.value(
            value: insightHistory,
          ),
          ChangeNotifierProvider<ChatSessionService>.value(value: chatSessions),
          ChangeNotifierProvider<SmartPushService>.value(value: smartPush),
        ],
        child: const MaterialApp(
          locale: Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ExplorePage(isActive: true),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(ai.emptyInsightCalls, 1);
    expect(ai.lastLanguageSample, contains('Minulý měsíc'));
    expect(ai.lastLanguageSample, isNot(contains('Socrates')));

    // 切换自定义 AI 回复语言后，周期洞察配置签名变化并触发重新生成
    await settings.setAiResponseLanguage('Čeština');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(ai.emptyInsightCalls, 2);
  });
}

class _EmptyWithHistoryDatabaseService extends _EmptyPeriodDatabaseService {
  _EmptyWithHistoryDatabaseService(this._historyQuotes);

  final List<Quote> _historyQuotes;

  @override
  Future<List<Quote>> getUserQuotes({
    List<String>? tagIds,
    String? categoryId,
    int offset = 0,
    int limit = 10,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool excludeHiddenNotes = true,
    String? dateStart,
    String? dateEnd,
    bool includeDeleted = false,
    bool includeExtAttributes = false,
  }) async =>
      _historyQuotes.take(limit).toList();
}

class _FailingPeriodDatabaseService extends DatabaseService {
  _FailingPeriodDatabaseService() : super.forTesting();

  @override
  Future<List<Quote>> getQuotesForPeriod(
    DateTime start,
    DateTime end, {
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async {
    throw Exception('db read failed');
  }
}

class _RichPeriodDatabaseService extends DatabaseService {
  _RichPeriodDatabaseService(this._quotes) : super.forTesting();

  final List<Quote> _quotes;

  @override
  Future<List<Quote>> getQuotesForPeriod(
    DateTime start,
    DateTime end, {
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async {
    return _quotes;
  }

  @override
  Future<List<NoteTag>> getTags() async => const [];

  @override
  Stream<List<NoteTag>> watchTags() => Stream<List<NoteTag>>.value(const []);
}
