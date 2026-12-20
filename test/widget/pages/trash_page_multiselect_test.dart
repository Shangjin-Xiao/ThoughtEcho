import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/trash_page.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/widgets/quote_item_widget.dart';
import 'package:thoughtecho/widgets/trash_quote_card.dart';

import '../../test_harness.dart';

class _DirtyDeletedAtQuote extends Quote {
  _DirtyDeletedAtQuote({
    super.id,
    required super.content,
    required super.date,
    required String? rawDeletedAt,
  })  : _rawDeletedAt = rawDeletedAt,
        super(isDeleted: true);

  final String? _rawDeletedAt;

  @override
  String? get deletedAt => _rawDeletedAt;
}

class _FakeSettingsService extends ChangeNotifier implements SettingsService {
  _FakeSettingsService({int trashRetentionDays = 30})
      : _trashRetentionDays = trashRetentionDays;

  int _trashRetentionDays;

  @override
  int get trashRetentionDays => _trashRetentionDays;

  void setRetentionDaysForTest(int days) {
    _trashRetentionDays = days;
    notifyListeners();
  }

  void notifyUnrelatedChange() {
    notifyListeners();
  }

  @override
  bool get prioritizeBoldContentInCollapse => false;

  @override
  bool get showExactTime => false;

  @override
  bool get showNoteEditTime => false;

  @override
  String get exportFormat => 'image';

  @override
  String get noteCardMediaStyle => NoteCardMediaStyle.thumbnail;

  @override
  bool get noteListDisableCardShadows => false;

  @override
  bool get noteListDisableBackdropBlur => false;

  @override
  String get noteInsertAnimationType => 'none';

  @override
  noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('SettingsService.${invocation.memberName}');
}

class _FakeBatchTrashDb extends ChangeNotifier implements DatabaseService {
  _FakeBatchTrashDb(List<Quote> initial) : _quotes = List<Quote>.from(initial);

  final List<Quote> _quotes;
  final List<List<String>> restoredBatches = [];
  final List<List<String>> permanentlyDeletedBatches = [];
  int getDeletedQuotesCalls = 0;

  void simulateExternalClear(Iterable<String> ids) {
    _quotes.removeWhere((q) => ids.contains(q.id));
  }

  @override
  Stream<List<NoteTag>> watchTags() => Stream.value(const <NoteTag>[]);

  @override
  Future<List<Quote>> getDeletedQuotes({
    int offset = 0,
    int limit = 20,
    String orderBy = 'deleted_at DESC',
  }) async {
    getDeletedQuotesCalls++;
    if (offset >= _quotes.length) return const [];
    final end = (offset + limit).clamp(0, _quotes.length);
    return _quotes.sublist(offset, end);
  }

  @override
  Future<int> getDeletedQuotesCount() async => _quotes.length;

  @override
  Future<int> batchRestoreQuotes(List<String> ids) async {
    restoredBatches.add(List<String>.from(ids));
    final before = _quotes.length;
    _quotes.removeWhere((q) => ids.contains(q.id));
    return before - _quotes.length;
  }

  @override
  Future<int> batchPermanentlyDeleteQuotes(List<String> ids) async {
    permanentlyDeletedBatches.add(List<String>.from(ids));
    final before = _quotes.length;
    _quotes.removeWhere((q) => ids.contains(q.id));
    return before - _quotes.length;
  }

  @override
  noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('DatabaseService.${invocation.memberName}');
}

Widget _wrapTrashPage({
  required DatabaseService db,
  required SettingsService settings,
  Locale locale = const Locale('zh'),
  ValueChanged<String?>? onCardBuiltForTest,
  VoidCallback? onListViewBuiltForTest,
  ValueChanged<String?>? onDateFormatEvaluatedForTest,
  DateTime Function()? nowProviderForTest,
}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<DatabaseService>.value(value: db),
      ChangeNotifierProvider<SettingsService>.value(value: settings),
    ],
    child: MaterialApp(
      locale: locale,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      home: TrashPage(
        onCardBuiltForTest: onCardBuiltForTest,
        onListViewBuiltForTest: onListViewBuiltForTest,
        onDateFormatEvaluatedForTest: onDateFormatEvaluatedForTest,
        nowProviderForTest: nowProviderForTest,
      ),
    ),
  );
}

void main() {
  setUpAll(() async {
    await TestHarness.initialize();
  });

  List<Quote> sampleQuotes() {
    final now = DateTime.now().toUtc().toIso8601String();
    return [
      Quote(
        id: 'q1',
        content: '回收站笔记一',
        date: now,
        isDeleted: true,
        deletedAt: now,
      ),
      Quote(
        id: 'q2',
        content: '回收站笔记二',
        date: now,
        isDeleted: true,
        deletedAt: now,
      ),
    ];
  }

  testWidgets(
      'enters multi-select via toolbar, toggles select all, and batch restores',
      (tester) async {
    final db = _FakeBatchTrashDb(sampleQuotes());
    final settings = _FakeSettingsService();

    await tester.pumpWidget(_wrapTrashPage(db: db, settings: settings));
    await tester.pumpAndSettle();

    // Tap select button in AppBar
    await tester.tap(find.byKey(const ValueKey('trash_select_mode_button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('trash_selection_count_text')),
        findsOneWidget);
    expect(find.text('已选 0 项'), findsOneWidget);

    // Select all loaded
    await tester
        .tap(find.byKey(const ValueKey('trash_selection_toggle_all_button')));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    // Batch restore
    await tester.tap(find.byKey(const ValueKey('trash_batch_action_restore')));
    await tester.pumpAndSettle();

    expect(db.restoredBatches, hasLength(1));
    expect(db.restoredBatches.single.toSet(), {'q1', 'q2'});
    expect(find.text('回收站为空'), findsOneWidget);
  });

  testWidgets(
      'long-press card enters multi-select and batch permanent delete requires confirmation',
      (tester) async {
    final db = _FakeBatchTrashDb(sampleQuotes());
    final settings = _FakeSettingsService();

    await tester.pumpWidget(_wrapTrashPage(db: db, settings: settings));
    await tester.pumpAndSettle();

    // Long press first card
    await tester.longPress(find.text('回收站笔记一'));
    await tester.pumpAndSettle();

    expect(find.text('已选 1 项'), findsOneWidget);

    // Tap permanently delete -> opens confirmation dialog
    await tester.tap(find.byKey(const ValueKey('trash_batch_action_delete')));
    await tester.pumpAndSettle();

    expect(find.text('永久删除 1 条笔记'), findsOneWidget);

    // Confirm
    await tester
        .tap(find.byKey(const ValueKey('trash_batch_delete_confirm_button')));
    await tester.pumpAndSettle();

    expect(db.permanentlyDeletedBatches, hasLength(1));
    expect(db.permanentlyDeletedBatches.single, ['q1']);
    expect(find.text('回收站笔记一'), findsNothing);
    expect(find.text('回收站笔记二'), findsOneWidget);
  });

  testWidgets('reloads trash list and shows info when batch restore returns 0',
      (tester) async {
    final db = _FakeBatchTrashDb(sampleQuotes());
    final settings = _FakeSettingsService();

    await tester.pumpWidget(_wrapTrashPage(db: db, settings: settings));
    await tester.pumpAndSettle();

    await tester.longPress(find.text('回收站笔记一'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    // 模拟选中条目已被后台清理或另一途径恢复
    db.simulateExternalClear(['q1']);
    final callsBefore = db.getDeletedQuotesCalls;

    await tester.tap(find.byKey(const ValueKey('trash_batch_action_restore')));
    await tester.pumpAndSettle();

    expect(db.restoredBatches, hasLength(1));
    expect(db.getDeletedQuotesCalls, greaterThan(callsBefore));
    expect(find.text('回收站笔记一'), findsNothing);
    expect(find.text('回收站笔记二'), findsOneWidget);
    expect(find.text('已恢复 0 条笔记'), findsOneWidget);
  });

  testWidgets(
      'reloads trash list and shows info when batch permanent delete returns 0',
      (tester) async {
    final db = _FakeBatchTrashDb(sampleQuotes());
    final settings = _FakeSettingsService();

    await tester.pumpWidget(_wrapTrashPage(db: db, settings: settings));
    await tester.pumpAndSettle();

    await tester.longPress(find.text('回收站笔记一'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('trash_batch_action_delete')));
    await tester.pumpAndSettle();

    // 模拟确认前条目已被后台清理
    db.simulateExternalClear(['q1']);
    final callsBefore = db.getDeletedQuotesCalls;

    await tester
        .tap(find.byKey(const ValueKey('trash_batch_delete_confirm_button')));
    await tester.pumpAndSettle();

    expect(db.permanentlyDeletedBatches, hasLength(1));
    expect(db.getDeletedQuotesCalls, greaterThan(callsBefore));
    expect(find.text('回收站笔记一'), findsNothing);
    expect(find.text('回收站笔记二'), findsOneWidget);
    expect(find.text('已永久删除 0 条笔记'), findsOneWidget);
  });

  testWidgets(
      'expanding a trash card and toggling multi-select preserves QuoteItemWidget element identity and expanded state',
      (tester) async {
    final now = DateTime.now().toUtc().toIso8601String();
    final longContent = List.filled(
      8,
      '这是一段足够长的回收站笔记正文，用于验证展开后进出多选模式不重置展开状态且保持子树恒等。',
    ).join('\n');
    final db = _FakeBatchTrashDb([
      Quote(
        id: 'long-trash-1',
        content: longContent,
        date: now,
        isDeleted: true,
        deletedAt: now,
      ),
      Quote(
        id: 'short-trash-2',
        content: '回收站短笔记二',
        date: now,
        isDeleted: true,
        deletedAt: now,
      ),
    ]);
    final settings = _FakeSettingsService();

    await tester.pumpWidget(_wrapTrashPage(db: db, settings: settings));
    await tester.pumpAndSettle();

    final firstQuoteFinder = find.byType(QuoteItemWidget).first;
    final firstLayoutBuilderFinder = find.descendant(
      of: firstQuoteFinder,
      matching: find.byType(LayoutBuilder),
    );

    // 双击展开首条长笔记卡片
    final doubleTapRegion =
        find.byKey(const ValueKey('quote_item.double_tap_region')).first;
    await tester.tap(doubleTapRegion);
    await tester.pump(const Duration(milliseconds: 40));
    await tester.tap(doubleTapRegion);
    await tester.pumpAndSettle();

    expect(tester.widget<QuoteItemWidget>(firstQuoteFinder).isExpanded, isTrue);
    final quoteElementBefore = tester.element(firstQuoteFinder);
    final layoutBuilderBefore = tester.element(firstLayoutBuilderFinder);

    // 进入多选模式
    await tester.tap(find.byKey(const ValueKey('trash_select_mode_button')));
    await tester.pumpAndSettle();

    expect(
      identical(quoteElementBefore, tester.element(firstQuoteFinder)),
      isTrue,
    );
    expect(
      identical(layoutBuilderBefore, tester.element(firstLayoutBuilderFinder)),
      isTrue,
    );
    expect(tester.widget<QuoteItemWidget>(firstQuoteFinder).isExpanded, isTrue);

    // 退出多选模式（点击关闭按钮）
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();

    expect(
      identical(quoteElementBefore, tester.element(firstQuoteFinder)),
      isTrue,
    );
    expect(
      identical(layoutBuilderBefore, tester.element(firstLayoutBuilderFinder)),
      isTrue,
    );
    expect(tester.widget<QuoteItemWidget>(firstQuoteFinder).isExpanded, isTrue);
  });

  testWidgets('mouse long-press on trash card does not enter multi-select',
      (tester) async {
    final db = _FakeBatchTrashDb(sampleQuotes());
    final settings = _FakeSettingsService();

    await tester.pumpWidget(_wrapTrashPage(db: db, settings: settings));
    await tester.pumpAndSettle();

    final center = tester.getCenter(find.text('回收站笔记一'));
    final gesture = await tester.startGesture(
      center,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 700));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('trash_selection_count_text')),
      findsNothing,
    );
  });

  testWidgets(
      'toggling a single card in multi-select only rebuilds that card and skips date reformatting',
      (tester) async {
    final now = DateTime.now().toUtc();
    final db = _FakeBatchTrashDb([
      Quote(
        id: 'q1',
        content: '回收站卡片一',
        date: now.toIso8601String(),
        isDeleted: true,
        deletedAt: now.toIso8601String(),
      ),
      Quote(
        id: 'q2',
        content: '回收站卡片二',
        date: now.toIso8601String(),
        isDeleted: true,
        deletedAt: now.subtract(const Duration(days: 3)).toIso8601String(),
      ),
      Quote(
        id: 'q3',
        content: '回收站卡片三',
        date: now.toIso8601String(),
        isDeleted: true,
        deletedAt: now.subtract(const Duration(days: 10)).toIso8601String(),
      ),
    ]);
    final settings = _FakeSettingsService();
    final cardBuildCounts = <String?, int>{};
    var listViewBuildCount = 0;
    var dateFormatEvalCount = 0;

    await tester.pumpWidget(
      _wrapTrashPage(
        db: db,
        settings: settings,
        onCardBuiltForTest: (id) {
          cardBuildCounts[id] = (cardBuildCounts[id] ?? 0) + 1;
        },
        onListViewBuiltForTest: () {
          listViewBuildCount++;
        },
        onDateFormatEvaluatedForTest: (_) {
          dateFormatEvalCount++;
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(dateFormatEvalCount, 3);

    // 进入多选模式：ListView 不重建，日期不重新格式化
    listViewBuildCount = 0;
    dateFormatEvalCount = 0;
    await tester.tap(find.byKey(const ValueKey('trash_select_mode_button')));
    await tester.pumpAndSettle();

    expect(listViewBuildCount, 0);
    expect(dateFormatEvalCount, 0);

    // 清零计数后，勾选第 1 张卡片：仅 q1 重建 1 次，q2/q3 重建 0 次，日期格式化 0 次
    cardBuildCounts.clear();
    listViewBuildCount = 0;
    dateFormatEvalCount = 0;

    await tester.tap(find.byType(TrashQuoteCard).first);
    await tester.pumpAndSettle();

    expect(find.text('已选 1 项'), findsOneWidget);
    expect(cardBuildCounts['q1'], 1);
    expect(cardBuildCounts['q2'] ?? 0, 0);
    expect(cardBuildCounts['q3'] ?? 0, 0);
    expect(listViewBuildCount, 0);
    expect(dateFormatEvalCount, 0);

    // 取消勾选第 1 张卡片：仍然仅 q1 重建 1 次
    cardBuildCounts.clear();
    await tester.tap(find.byType(TrashQuoteCard).first);
    await tester.pumpAndSettle();

    expect(find.text('已选 0 项'), findsOneWidget);
    expect(cardBuildCounts['q1'], 1);
    expect(cardBuildCounts['q2'] ?? 0, 0);
    expect(cardBuildCounts['q3'] ?? 0, 0);
    expect(listViewBuildCount, 0);
    expect(dateFormatEvalCount, 0);
  });

  testWidgets(
      'unrelated SettingsService notifications do not rebuild TrashPage list or cards, while trashRetentionDays updates remaining days',
      (tester) async {
    final now = DateTime.now().toUtc().toIso8601String();
    final db = _FakeBatchTrashDb([
      Quote(
        id: 'q1',
        content: '设置订阅测试卡片一',
        date: now,
        isDeleted: true,
        deletedAt: now,
      ),
      Quote(
        id: 'q2',
        content: '设置订阅测试卡片二',
        date: now,
        isDeleted: true,
        deletedAt: now,
      ),
    ]);
    final settings = _FakeSettingsService(trashRetentionDays: 30);
    final cardBuildCounts = <String?, int>{};
    var listViewBuildCount = 0;
    var dateFormatEvalCount = 0;

    await tester.pumpWidget(
      _wrapTrashPage(
        db: db,
        settings: settings,
        onCardBuiltForTest: (id) {
          cardBuildCounts[id] = (cardBuildCounts[id] ?? 0) + 1;
        },
        onListViewBuiltForTest: () {
          listViewBuildCount++;
        },
        onDateFormatEvaluatedForTest: (_) {
          dateFormatEvalCount++;
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('剩余 30 天'), findsNWidgets(2));

    // 无关设置通知：ListView、卡片、日期格式化均不触发
    cardBuildCounts.clear();
    listViewBuildCount = 0;
    dateFormatEvalCount = 0;

    settings.notifyUnrelatedChange();
    await tester.pumpAndSettle();

    expect(listViewBuildCount, 0);
    expect(cardBuildCounts, isEmpty);
    expect(dateFormatEvalCount, 0);

    // 实际变更 trashRetentionDays (30 -> 7)：所有可见卡片剩余天数刷新
    settings.setRetentionDaysForTest(7);
    await tester.pumpAndSettle();

    expect(find.text('剩余 7 天'), findsNWidgets(2));
    expect(find.text('剩余 30 天'), findsNothing);
    expect(dateFormatEvalCount, 2);
  });

  testWidgets(
      'entering and exiting multi-select keeps ListView intact and toggles bottom spacer height',
      (tester) async {
    final db = _FakeBatchTrashDb(sampleQuotes());
    final settings = _FakeSettingsService();
    var listViewBuildCount = 0;

    await tester.pumpWidget(
      _wrapTrashPage(
        db: db,
        settings: settings,
        onListViewBuiltForTest: () {
          listViewBuildCount++;
        },
      ),
    );
    await tester.pumpAndSettle();

    final listViewElementBefore = tester.element(find.byType(ListView));
    final spacerFinder = find.byKey(const ValueKey('trash_list_bottom_spacer'));
    expect(tester.widget<SizedBox>(spacerFinder).height, 32);

    listViewBuildCount = 0;
    await tester.tap(find.byKey(const ValueKey('trash_select_mode_button')));
    await tester.pumpAndSettle();

    expect(listViewBuildCount, 0);
    expect(
      identical(listViewElementBefore, tester.element(find.byType(ListView))),
      isTrue,
    );
    expect(tester.widget<SizedBox>(spacerFinder).height, 116);

    await tester
        .tap(find.byKey(const ValueKey('trash_selection_cancel_button')));
    await tester.pumpAndSettle();

    expect(listViewBuildCount, 0);
    expect(
      identical(listViewElementBefore, tester.element(find.byType(ListView))),
      isTrue,
    );
    expect(tester.widget<SizedBox>(spacerFinder).height, 32);
  });

  testWidgets('locale change invalidates formatted date cache', (tester) async {
    final now = DateTime.now().toUtc().toIso8601String();
    final db = _FakeBatchTrashDb([
      Quote(
        id: 'q1',
        content: '语言切换测试卡片',
        date: now,
        isDeleted: true,
        deletedAt: now,
      ),
    ]);
    final settings = _FakeSettingsService(trashRetentionDays: 30);
    var dateFormatEvalCount = 0;

    await tester.pumpWidget(
      _wrapTrashPage(
        db: db,
        settings: settings,
        locale: const Locale('zh'),
        onDateFormatEvaluatedForTest: (_) {
          dateFormatEvalCount++;
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('剩余 30 天'), findsOneWidget);
    expect(dateFormatEvalCount, 1);

    await tester.pumpWidget(
      _wrapTrashPage(
        db: db,
        settings: settings,
        locale: const Locale('en'),
        onDateFormatEvaluatedForTest: (_) {
          dateFormatEvalCount++;
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(dateFormatEvalCount, 2);
    expect(find.text('剩余 30 天'), findsNothing);
    expect(find.textContaining('30'), findsWidgets);
  });

  testWidgets(
      'handles null/empty IDs and invalid deletedAt safely across multi-select and dispose',
      (tester) async {
    final now = DateTime.now().toUtc().toIso8601String();
    final db = _FakeBatchTrashDb([
      _DirtyDeletedAtQuote(
        id: null,
        content: '空ID脏数据卡片',
        date: now,
        rawDeletedAt: 'not-a-valid-timestamp',
      ),
      _DirtyDeletedAtQuote(
        id: '',
        content: '空字符串ID脏数据卡片',
        date: now,
        rawDeletedAt: null,
      ),
      Quote(
        id: 'valid-1',
        content: '正常回收站卡片',
        date: now,
        isDeleted: true,
        deletedAt: now,
      ),
    ]);
    final settings = _FakeSettingsService(trashRetentionDays: 30);

    await tester.pumpWidget(_wrapTrashPage(db: db, settings: settings));
    await tester.pumpAndSettle();

    final context = tester.element(find.byType(TrashPage));
    final l10n = AppLocalizations.of(context);

    // 降级文案正常渲染（deletedAt '-' 与默认保留天数）
    expect(find.text(l10n.deletedAt('-')), findsNWidgets(2));
    expect(find.text(l10n.trashRemainingDays(30)), findsNWidgets(3));

    // 长按空 ID 卡片不会进入多选
    await tester.longPress(find.text('空ID脏数据卡片'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('trash_selection_count_text')),
      findsNothing,
    );

    // 通过工具栏进入多选模式
    await tester.tap(find.byKey(const ValueKey('trash_select_mode_button')));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项'), findsOneWidget);

    // 点击空 ID / 空字符串 ID 卡片不可被误勾选
    await tester.tap(find.byType(TrashQuoteCard).at(0));
    await tester.tap(find.byType(TrashQuoteCard).at(1));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项'), findsOneWidget);

    // 全选仅选中有效 ID (valid-1)
    await tester
        .tap(find.byKey(const ValueKey('trash_selection_toggle_all_button')));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    // 退出多选并卸载页面，验证无监听器泄漏或异常
    await tester
        .tap(find.byKey(const ValueKey('trash_selection_cancel_button')));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets(
      'app resume refreshes relative date and remaining days after crossing midnight without persistent timers',
      (tester) async {
    var fakeNow = DateTime(2026, 6, 10, 10, 0);
    final deletedAt = DateTime(2026, 6, 10, 9, 30).toUtc().toIso8601String();
    final db = _FakeBatchTrashDb([
      Quote(
        id: 'q-day-1',
        content: '跨日恢复测试卡片',
        date: deletedAt,
        isDeleted: true,
        deletedAt: deletedAt,
      ),
    ]);
    final settings = _FakeSettingsService(trashRetentionDays: 30);
    var listViewBuildCount = 0;
    var dateFormatEvalCount = 0;

    await tester.pumpWidget(
      _wrapTrashPage(
        db: db,
        settings: settings,
        nowProviderForTest: () => fakeNow,
        onListViewBuiltForTest: () {
          listViewBuildCount++;
        },
        onDateFormatEvaluatedForTest: (_) {
          dateFormatEvalCount++;
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('删除于 09:30'), findsOneWidget);
    expect(find.text('剩余 30 天'), findsOneWidget);

    // 同一分钟内切后台再恢复：不触发多余重建或日期重算
    listViewBuildCount = 0;
    dateFormatEvalCount = 0;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(listViewBuildCount, 0);
    expect(dateFormatEvalCount, 0);

    // 模拟跨日并超过 24 小时后回到前台：日期与剩余天数自动更新
    fakeNow = DateTime(2026, 6, 11, 10, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(find.text('删除于 09:30'), findsNothing);
    expect(find.text('删除于 昨天 09:30'), findsOneWidget);
    expect(find.text('剩余 29 天'), findsOneWidget);
    expect(dateFormatEvalCount, 1);
  });

  testWidgets(
      'scrolling after crossing midnight refreshes cached date labels while keeping same-day multi-select isolation',
      (tester) async {
    var fakeNow = DateTime(2026, 6, 10, 10, 0);
    final deletedAt = DateTime(2026, 6, 10, 9, 30).toUtc().toIso8601String();
    final quotes = List.generate(
      20,
      (i) => Quote(
        id: 'q-$i',
        content: '跨日滚动测试笔记 $i',
        date: deletedAt,
        isDeleted: true,
        deletedAt: deletedAt,
      ),
    );
    final db = _FakeBatchTrashDb(quotes);
    final settings = _FakeSettingsService(trashRetentionDays: 30);
    final cardBuildCounts = <String?, int>{};
    var listViewBuildCount = 0;
    var dateFormatEvalCount = 0;

    await tester.pumpWidget(
      _wrapTrashPage(
        db: db,
        settings: settings,
        nowProviderForTest: () => fakeNow,
        onCardBuiltForTest: (id) {
          cardBuildCounts[id] = (cardBuildCounts[id] ?? 0) + 1;
        },
        onListViewBuiltForTest: () {
          listViewBuildCount++;
        },
        onDateFormatEvaluatedForTest: (_) {
          dateFormatEvalCount++;
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('删除于 09:30'), findsWidgets);
    expect(find.text('剩余 30 天'), findsWidgets);

    // 模拟页面停留在前台直到次日，用户滚动列表触发按需日期校验刷新
    fakeNow = DateTime(2026, 6, 11, 10, 0);
    await tester.drag(find.byType(ListView), const Offset(0, -300));
    await tester.pumpAndSettle();

    expect(find.text('删除于 09:30'), findsNothing);
    expect(find.text('删除于 昨天 09:30'), findsWidgets);
    expect(find.text('剩余 29 天'), findsWidgets);

    // 跨日刷新后在同一天内进入多选并点选单张卡片：仍保持行级重建隔离与零日期重算
    await tester.tap(find.byKey(const ValueKey('trash_select_mode_button')));
    await tester.pumpAndSettle();

    cardBuildCounts.clear();
    listViewBuildCount = 0;
    dateFormatEvalCount = 0;

    final firstVisibleCard = find.byType(TrashQuoteCard).first;
    final firstVisibleId =
        tester.widget<TrashQuoteCard>(firstVisibleCard).quote.id;
    await tester.tap(firstVisibleCard);
    await tester.pumpAndSettle();

    expect(find.text('已选 1 项'), findsOneWidget);
    expect(cardBuildCounts[firstVisibleId], 1);
    expect(cardBuildCounts.length, 1);
    expect(listViewBuildCount, 0);
    expect(dateFormatEvalCount, 0);
  });
}
