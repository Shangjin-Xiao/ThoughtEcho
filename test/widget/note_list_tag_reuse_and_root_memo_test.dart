import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/controllers/home_page_controller.dart';
import 'package:thoughtecho/controllers/search_controller.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/local_ai_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/theme/app_semantic_colors.dart';
import 'package:thoughtecho/theme/theme_style.dart';
import 'package:thoughtecho/widgets/note_list/note_item_motion.dart';
import 'package:thoughtecho/widgets/note_list_view.dart';
import 'package:thoughtecho/widgets/quote_content_widget.dart';
import 'package:thoughtecho/widgets/quote_item_widget.dart';

class _FakeSettingsService extends ChangeNotifier implements SettingsService {
  @override
  AppSettings get appSettings => AppSettings.defaultSettings();

  @override
  LocalAISettings get localAISettings => LocalAISettings.defaultSettings();

  @override
  bool get requireBiometricForHidden => false;

  @override
  String get noteCardMediaStyle => NoteCardMediaStyle.thumbnail;

  @override
  bool get showFavoriteButton => true;

  @override
  bool get enableFirstOpenScrollPerfMonitor => false;

  @override
  bool get noteListDisableCardShadows => false;

  @override
  bool get noteListDisableBackdropBlur => false;

  @override
  bool get showExactTime => false;

  @override
  bool get showNoteEditTime => false;

  @override
  String get exportFormat => 'image';

  @override
  bool get prioritizeBoldContentInCollapse => false;

  @override
  String get noteInsertAnimationType => 'smooth';

  @override
  noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('SettingsService.${invocation.memberName}');
}

class _StreamingFakeDatabaseService extends DatabaseService {
  _StreamingFakeDatabaseService() : super.forTesting();

  final StreamController<List<Quote>> _controller =
      StreamController<List<Quote>>.broadcast();
  bool _hasMore = true;

  @override
  bool get isInitialized => true;

  @override
  bool get hasMoreQuotes => _hasMore;

  void emit(List<Quote> quotes, {bool? hasMore}) {
    if (hasMore != null) {
      _hasMore = hasMore;
    }
    if (!_controller.isClosed) {
      _controller.add(List<Quote>.of(quotes));
    }
  }

  @override
  Stream<List<Quote>> watchQuotes({
    List<String>? tagIds,
    String? categoryId,
    int limit = 20,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool includeDeleted = false,
  }) =>
      _controller.stream;

  @override
  Future<List<NoteTag>> getTags() async => const [];

  @override
  Future<void> loadMoreQuotes({
    List<String>? tagIds,
    String? categoryId,
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    String orderBy = 'date DESC',
    bool? includeDeleted,
    int? refillCount,
    bool suppressNotify = false,
  }) async {}

  Future<void> disposeStream() async {
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}

class _TestApp extends StatelessWidget {
  const _TestApp({
    required this.databaseService,
    required this.settingsService,
    required this.tags,
  });

  final DatabaseService databaseService;
  final SettingsService settingsService;
  final List<NoteTag> tags;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<DatabaseService>.value(value: databaseService),
        ChangeNotifierProvider<SettingsService>.value(value: settingsService),
        ChangeNotifierProvider<NoteSearchController>(
          create: (_) => NoteSearchController(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('zh'),
        theme: ThemeData(
          useMaterial3: true,
          extensions: [
            AppShapeTokens.fromForm(ThemeStyleForm.material, Brightness.light),
            AppSemanticColors.light,
          ],
        ),
        home: Scaffold(
          body: NoteListView(
            tags: tags,
            selectedTagIds: const [],
            searchQuery: '',
            sortType: 'time',
            sortAscending: false,
            onTagSelectionChanged: (_) {},
            onSearchChanged: (_) {},
            onSortChanged: (_, __) {},
            onEdit: (_) {},
            onDelete: (_) {},
            onAskAI: (_) {},
            onFilterChanged: (_, __) {},
            isActive: true,
          ),
        ),
      ),
    );
  }
}

Quote _makeQuote(String id, {List<String> tagIds = const []}) {
  return Quote(
    id: id,
    content: '测试笔记 $id 正文内容',
    date: DateTime(2026, 12, 11, 8, 0).toIso8601String(),
    editSource: 'inline',
    dayPeriod: 'morning',
    tagIds: tagIds,
  );
}

KeyedSubtree _rowRootFor(WidgetTester tester, String quoteId) {
  return tester.widget<KeyedSubtree>(
    find.byKey(ValueKey<String>('note-list-row-$quoteId')),
  );
}

void main() {
  group('标签实例复用与行级根记忆化回归', () {
    testWidgets(
      '重拉等价标签列表时保持 tagMap 指针身份且行级记忆化未命中增量为零',
      (tester) async {
        final db = _StreamingFakeDatabaseService();
        final settings = _FakeSettingsService();
        final controller = HomePageController(initialPage: 1);

        await controller.loadTags(
          () async => [
            NoteTag(id: 'tag-a', name: '灵感', iconName: 'lightbulb'),
            NoteTag(id: 'tag-b', name: '阅读', iconName: 'book'),
          ],
        );

        final quotes = [
          _makeQuote('q1', tagIds: const ['tag-a']),
          _makeQuote('q2', tagIds: const ['tag-b']),
          _makeQuote('q3'),
        ];

        await tester.pumpWidget(
          _TestApp(
            databaseService: db,
            settingsService: settings,
            tags: controller.tags,
          ),
        );
        await tester.pump();
        db.emit(quotes, hasMore: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final state =
            tester.state<NoteListViewState>(find.byType(NoteListView));
        final tagMapBefore = state.tagMapForTest;
        final rowMissesBefore = state.noteListRowMemoMissesForTest;
        final itemMissesBefore = state.quoteItemMemoMissesForTest;
        final rowRootQ1Before = _rowRootFor(tester, 'q1');

        // 模拟切页/新建取消/保存后控制器重拉等价标签（全新 NoteTag 实例）
        var controllerNotifications = 0;
        controller.addListener(() => controllerNotifications++);
        await controller.loadTags(
          () async => [
            NoteTag(
              id: 'tag-a',
              name: '灵感',
              iconName: 'lightbulb',
              lastModified: '2026-12-11T09:00:00Z',
            ),
            NoteTag(
              id: 'tag-b',
              name: '阅读',
              iconName: 'book',
              lastModified: '2026-12-11T09:00:00Z',
            ),
          ],
        );
        expect(controllerNotifications, 0);

        // 即便上游直接传入全新分配的等价 NoteTag 列表，列表防御性复用仍保持同一 tagMap 引用
        await tester.pumpWidget(
          _TestApp(
            databaseService: db,
            settingsService: settings,
            tags: [
              NoteTag(id: 'tag-a', name: '灵感', iconName: 'lightbulb'),
              NoteTag(id: 'tag-b', name: '阅读', iconName: 'book'),
            ],
          ),
        );
        await tester.pump();

        expect(identical(state.tagMapForTest, tagMapBefore), isTrue);
        expect(state.noteListRowMemoMissesForTest, equals(rowMissesBefore));
        expect(state.quoteItemMemoMissesForTest, equals(itemMissesBefore));
        expect(identical(_rowRootFor(tester, 'q1'), rowRootQ1Before), isTrue);

        controller.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await db.disposeStream();
      },
    );

    testWidgets(
      '修改单个标签名称或图标时仅重建关联笔记行，未关联笔记行继续命中根级记忆化缓存',
      (tester) async {
        final db = _StreamingFakeDatabaseService();
        final settings = _FakeSettingsService();

        final tagA = NoteTag(id: 'tag-a', name: '灵感', iconName: 'lightbulb');
        final tagB = NoteTag(id: 'tag-b', name: '阅读', iconName: 'book');
        final quotes = [
          _makeQuote('q-tagged-a', tagIds: const ['tag-a']),
          _makeQuote('q-tagged-b', tagIds: const ['tag-b']),
          _makeQuote('q-plain'),
        ];

        await tester.pumpWidget(
          _TestApp(
            databaseService: db,
            settingsService: settings,
            tags: [tagA, tagB],
          ),
        );
        await tester.pump();
        db.emit(quotes, hasMore: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('灵感'), findsOneWidget);
        final state =
            tester.state<NoteListViewState>(find.byType(NoteListView));
        final rowRootABefore = _rowRootFor(tester, 'q-tagged-a');
        final rowRootBBefore = _rowRootFor(tester, 'q-tagged-b');
        final rowRootPlainBefore = _rowRootFor(tester, 'q-plain');
        final hitsBefore = state.noteListRowMemoHitsForTest;

        // 仅修改 tag-a 的名称与图标
        final renamedTagA = NoteTag(id: 'tag-a', name: '随笔', iconName: 'star');
        await tester.pumpWidget(
          _TestApp(
            databaseService: db,
            settingsService: settings,
            tags: [renamedTagA, tagB],
          ),
        );
        await tester.pump();

        expect(find.text('随笔'), findsOneWidget);
        expect(find.text('灵感'), findsNothing);
        expect(
          identical(_rowRootFor(tester, 'q-tagged-a'), rowRootABefore),
          isFalse,
          reason: '关联受影响标签的行必须失效重建',
        );
        expect(
          identical(_rowRootFor(tester, 'q-tagged-b'), rowRootBBefore),
          isTrue,
          reason: '未关联受影响标签的行应直接复用原根组件引用',
        );
        expect(
          identical(_rowRootFor(tester, 'q-plain'), rowRootPlainBefore),
          isTrue,
          reason: '无标签行应直接复用原根组件引用',
        );
        expect(
          state.noteListRowMemoHitsForTest,
          greaterThanOrEqualTo(hitsBefore + 2),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await db.disposeStream();
      },
    );

    testWidgets(
      '超百条列表分页追加及批量改标签回推时，前序未变更索引直接返回同一行级根组件实例',
      (tester) async {
        final db = _StreamingFakeDatabaseService();
        final settings = _FakeSettingsService();
        final tags = [
          NoteTag(id: 'tag-a', name: '灵感', iconName: 'lightbulb'),
          NoteTag(id: 'tag-b', name: '阅读', iconName: 'book'),
        ];

        final page1 = [
          for (var i = 0; i < 105; i++)
            _makeQuote('q-$i', tagIds: i == 1 ? const ['tag-a'] : const []),
        ];

        await tester.pumpWidget(
          _TestApp(
            databaseService: db,
            settingsService: settings,
            tags: tags,
          ),
        );
        await tester.pump();
        db.emit(page1, hasMore: true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final state =
            tester.state<NoteListViewState>(find.byType(NoteListView));
        final rowRoot0Before = _rowRootFor(tester, 'q-0');
        final rowRoot1Before = _rowRootFor(tester, 'q-1');
        final rowRoot2Before = _rowRootFor(tester, 'q-2');

        // 1. 分页追加 20 条新笔记
        final page2 = [
          ...page1,
          for (var i = 105; i < 125; i++) _makeQuote('q-$i'),
        ];
        final hitsBeforeAppend = state.noteListRowMemoHitsForTest;
        db.emit(page2, hasMore: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(identical(_rowRootFor(tester, 'q-0'), rowRoot0Before), isTrue);
        expect(identical(_rowRootFor(tester, 'q-1'), rowRoot1Before), isTrue);
        expect(identical(_rowRootFor(tester, 'q-2'), rowRoot2Before), isTrue);
        expect(
          state.noteListRowMemoHitsForTest,
          greaterThan(hitsBeforeAppend),
        );

        // 2. 批量改标签回推：仅修改 q-1 的 tagIds，其余未变行仍直接短路复用
        final mutated = List<Quote>.of(page2);
        mutated[1] = mutated[1].copyWith(tagIds: const ['tag-a', 'tag-b']);
        db.emit(mutated, hasMore: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(identical(_rowRootFor(tester, 'q-0'), rowRoot0Before), isTrue);
        expect(
          identical(_rowRootFor(tester, 'q-1'), rowRoot1Before),
          isFalse,
          reason: '批量改标签修改的 q-1 必须重建以展示新标签',
        );
        expect(identical(_rowRootFor(tester, 'q-2'), rowRoot2Before), isTrue);
        final q1Widget = tester.widget<QuoteItemWidget>(
          find.descendant(
            of: find.byKey(const ValueKey<String>('note-list-row-q-1')),
            matching: find.byType(QuoteItemWidget),
          ),
        );
        expect(q1Widget.quote.tagIds, equals(const ['tag-a', 'tag-b']));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await db.disposeStream();
      },
    );

    testWidgets(
      '单卡入场动效、删除折叠与多选单卡切换不触发整表委托重建，也不唤醒其余行多选构建器',
      (tester) async {
        final db = _StreamingFakeDatabaseService();
        final settings = _FakeSettingsService();
        final quotes = [
          _makeQuote('q1'),
          _makeQuote('q2'),
          _makeQuote('q3'),
        ];

        await tester.pumpWidget(
          _TestApp(
            databaseService: db,
            settingsService: settings,
            tags: const [],
          ),
        );
        await tester.pump();
        db.emit(quotes, hasMore: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final state =
            tester.state<NoteListViewState>(find.byType(NoteListView));
        final selectionBuildCounts = <String, int>{};
        state.debugOnSelectionRowBuild = (quoteId) {
          selectionBuildCounts[quoteId] =
              (selectionBuildCounts[quoteId] ?? 0) + 1;
        };

        final stateUpdatesBeforeMotion = state.stateUpdateCountForTest;
        final rowMissesBeforeMotion = state.noteListRowMemoMissesForTest;
        final rowRootQ2Before = _rowRootFor(tester, 'q2');
        final rowRootQ3Before = _rowRootFor(tester, 'q3');

        // 1. 触发 q1 入场动画并等待结束清理
        state.triggerInsertAnimation('q1');
        await tester.pump();
        final q1MotionDuringInsert = tester.widget<NoteItemMotion>(
          find.byKey(const ValueKey('note_item_motion_q1')),
        );
        expect(q1MotionDuringInsert.insertVersion, 1);

        // 等待动画完成与清理回调
        await tester.pump(const Duration(milliseconds: 900));
        await tester.pump();

        expect(state.stateUpdateCountForTest, equals(stateUpdatesBeforeMotion));
        expect(
            state.noteListRowMemoMissesForTest, equals(rowMissesBeforeMotion));
        expect(identical(_rowRootFor(tester, 'q2'), rowRootQ2Before), isTrue);
        expect(identical(_rowRootFor(tester, 'q3'), rowRootQ3Before), isTrue);
        expect(selectionBuildCounts, isEmpty);

        // 2. 长按 q1 进入多选模式后，逐条勾选/取消勾选 q2，仅 q2 触发多选构建闭包
        await tester.longPress(find.text('测试笔记 q1 正文内容'));
        await tester.pump();
        selectionBuildCounts.clear();
        final stateUpdatesInSelection = state.stateUpdateCountForTest;
        final rowMissesInSelection = state.noteListRowMemoMissesForTest;

        await tester
            .tap(find.byKey(const ValueKey<String>('note-list-row-q2')));
        await tester.pump();
        await tester
            .tap(find.byKey(const ValueKey<String>('note-list-row-q2')));
        await tester.pump();

        expect(
          state.stateUpdateCountForTest,
          equals(stateUpdatesInSelection),
          reason: '多选模式下切换单卡选中态不应触发整表 setState',
        );
        expect(
          state.noteListRowMemoMissesForTest,
          equals(rowMissesInSelection),
        );
        expect(selectionBuildCounts['q2'], equals(2));
        expect(selectionBuildCounts['q1'], isNull);
        expect(selectionBuildCounts['q3'], isNull);

        // 3. 退出多选后触发单卡删除折叠：删除动效启动阶段不应触发整表重建或其余行多选构建
        state.exitSelectionMode();
        await tester.pump();
        selectionBuildCounts.clear();
        final stateUpdatesBeforeDelete = state.stateUpdateCountForTest;
        final rowMissesBeforeDelete = state.noteListRowMemoMissesForTest;
        final rowRootQ3BeforeDelete = _rowRootFor(tester, 'q3');

        final q1Card = tester.widget<QuoteItemWidget>(
          find.descendant(
            of: find.byKey(const ValueKey<String>('note-list-row-q1')),
            matching: find.byType(QuoteItemWidget),
          ),
        );
        q1Card.onDelete();
        await tester.pump();
        final q1MotionDeleting = tester.widget<NoteItemMotion>(
          find.byKey(const ValueKey('note_item_motion_q1')),
        );
        expect(q1MotionDeleting.isDeleting, isTrue);
        expect(state.stateUpdateCountForTest, equals(stateUpdatesBeforeDelete));
        expect(
          state.noteListRowMemoMissesForTest,
          equals(rowMissesBeforeDelete),
        );
        expect(
          identical(_rowRootFor(tester, 'q3'), rowRootQ3BeforeDelete),
          isTrue,
        );
        expect(selectionBuildCounts, isEmpty);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await db.disposeStream();
      },
    );

    testWidgets(
      '40+ 卡片进出多选及单卡勾选全程保持 QuoteItemWidget、LayoutBuilder、QuoteContent 与已展开 QuillEditor 的 Element 恒等',
      (tester) async {
        tester.view.physicalSize = const Size(800, 1800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final db = _StreamingFakeDatabaseService();
        final settings = _FakeSettingsService();

        const longChunk =
            '这是一段用于验证列表长富文本卡片在多选切换过程中保持子树 Element 恒等的测试正文内容，包含足够字数以触发折叠与展开。';
        final richQuote = Quote(
          id: 'q0',
          content: List.filled(8, longChunk).join('\n'),
          deltaContent: jsonEncode([
            for (var i = 0; i < 8; i++) {'insert': '$longChunk\n'},
          ]),
          date: DateTime(2026, 12, 11, 9, 0).toIso8601String(),
          editSource: 'fullscreen',
          dayPeriod: 'morning',
        );
        final quotes = <Quote>[
          richQuote,
          for (var i = 1; i <= 44; i++) _makeQuote('q$i'),
        ];

        await tester.pumpWidget(
          _TestApp(
            databaseService: db,
            settingsService: settings,
            tags: const [],
          ),
        );
        await tester.pump();
        db.emit(quotes, hasMore: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // 展开首张富文本长卡，确保 QuillEditor 已挂载
        final q0DoubleTapRegion = find.descendant(
          of: find.byKey(const ValueKey<String>('note-list-row-q0')),
          matching: find.byKey(const ValueKey('quote_item.double_tap_region')),
        );
        expect(q0DoubleTapRegion, findsOneWidget);
        await tester.tap(q0DoubleTapRegion);
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tap(q0DoubleTapRegion);
        await tester.pumpAndSettle();

        expect(find.byType(quill.QuillEditor), findsOneWidget);
        final quillElementBefore =
            tester.element(find.byType(quill.QuillEditor));

        // 记录当前视口内所有已挂载卡片的 QuoteItemWidget / LayoutBuilder / QuoteContent Element
        final mountedCardElements = <String,
            ({
          Element card,
          Element layoutBuilder,
          Element content,
        })>{};
        for (final cardEl in tester.elementList(find.byType(QuoteItemWidget))) {
          final quoteId = (cardEl.widget as QuoteItemWidget).quote.id!;
          final cardFinder =
              find.byElementPredicate((e) => identical(e, cardEl));
          final lbEl = tester
              .elementList(
                find.descendant(
                  of: cardFinder,
                  matching: find.byType(LayoutBuilder),
                ),
              )
              .first;
          final contentEl = tester.element(
            find.descendant(
              of: cardFinder,
              matching: find.byType(QuoteContent),
            ),
          );
          mountedCardElements[quoteId] = (
            card: cardEl,
            layoutBuilder: lbEl,
            content: contentEl,
          );
        }
        expect(mountedCardElements.length, greaterThanOrEqualTo(3));

        void expectMountedElementsIdentical(String stage) {
          expect(
            identical(
              tester.element(find.byType(quill.QuillEditor)),
              quillElementBefore,
            ),
            isTrue,
            reason: '$stage 阶段已展开的 QuillEditor 不应重建或重挂载',
          );
          for (final entry in mountedCardElements.entries) {
            final rowFinder =
                find.byKey(ValueKey<String>('note-list-row-${entry.key}'));
            if (rowFinder.evaluate().isEmpty) continue;
            final cardFinder = find.descendant(
              of: rowFinder,
              matching: find.byType(QuoteItemWidget),
            );
            final currentCard = tester.element(cardFinder);
            final currentLb = tester
                .elementList(
                  find.descendant(
                    of: cardFinder,
                    matching: find.byType(LayoutBuilder),
                  ),
                )
                .first;
            final currentContent = tester.element(
              find.descendant(
                of: cardFinder,
                matching: find.byType(QuoteContent),
              ),
            );
            expect(
              identical(currentCard, entry.value.card),
              isTrue,
              reason:
                  '$stage 阶段卡片 ${entry.key} 的 QuoteItemWidget Element 应保持恒等',
            );
            expect(
              identical(currentLb, entry.value.layoutBuilder),
              isTrue,
              reason: '$stage 阶段卡片 ${entry.key} 的根 LayoutBuilder Element 应保持恒等',
            );
            expect(
              identical(currentContent, entry.value.content),
              isTrue,
              reason: '$stage 阶段卡片 ${entry.key} 的 QuoteContent Element 应保持恒等',
            );
          }
        }

        final state =
            tester.state<NoteListViewState>(find.byType(NoteListView));

        // 1. 长按 q1 进入多选模式：所有已挂载卡片 Element 恒等，未选中卡不启动 badge 控制器
        await tester.longPress(find.text('测试笔记 q1 正文内容'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expectMountedElementsIdentical('进入多选');

        final q2CardFinder = find.descendant(
          of: find.byKey(const ValueKey<String>('note-list-row-q2')),
          matching: find.byType(QuoteItemWidget),
        );
        if (q2CardFinder.evaluate().isNotEmpty) {
          final q2Motion = QuoteItemWidget.debugMotionStateOf(
            tester.state(q2CardFinder),
          );
          expect(
            q2Motion.isBadgeAnimating,
            isFalse,
            reason: '进入多选时未选中的卡片不应启动选中角标补间控制器',
          );

          // 2. 单卡勾选 q2 与取消勾选 q2：仅 q2 响应，所有卡片 Element 恒等
          await tester
              .tap(find.byKey(const ValueKey<String>('note-list-row-q2')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            QuoteItemWidget.debugMotionStateOf(tester.state(q2CardFinder))
                .isBadgeAnimating,
            isTrue,
          );
          expectMountedElementsIdentical('勾选单卡');

          await tester.pumpAndSettle();
          await tester
              .tap(find.byKey(const ValueKey<String>('note-list-row-q2')));
          await tester.pumpAndSettle();
          expectMountedElementsIdentical('取消勾选单卡');
        }

        // 3. 退出多选模式：所有已挂载卡片及 QuillEditor 仍保持 Element 恒等
        state.exitSelectionMode();
        await tester.pumpAndSettle();
        expectMountedElementsIdentical('退出多选');

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await db.disposeStream();
      },
    );
  });
}
