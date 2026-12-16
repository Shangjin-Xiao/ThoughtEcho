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

import '../../test_harness.dart';

class _FakeSettingsService extends ChangeNotifier implements SettingsService {
  @override
  int get trashRetentionDays => 30;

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
}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<DatabaseService>.value(value: db),
      ChangeNotifierProvider<SettingsService>.value(value: settings),
    ],
    child: const MaterialApp(
      locale: Locale('zh'),
      localizationsDelegates: [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      home: TrashPage(),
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
}
