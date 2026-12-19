import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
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
import 'package:thoughtecho/utils/delta_media_extractor.dart';
import 'package:thoughtecho/widgets/note_list/collapsed_media_banner.dart';
import 'package:thoughtecho/widgets/note_list_view.dart';
import 'package:thoughtecho/widgets/quote_content_widget.dart';
import 'package:thoughtecho/widgets/quote_item_widget.dart';

/// 列表卡片的 **element 预算**。
///
/// 记录页的首滑卡顿有一大块就是「第一次把这张卡片建出来」：构造 widget、建
/// element 和 RenderObject。这项成本几乎与内容无关，只与卡片这棵树有多大有关，
/// 而它以前从来没有人看着 —— 直到实测发现一张**最小**卡片有 146 个 element，
/// 其中 `PopupMenuButton` 一个人占 59、心形按钮外面那层 `Tooltip` 占 10，
/// 而正文只有 3 个。
///
/// 所以这里钉一条上限。数字不是审美偏好，是首滑掉帧的直接来源：往卡片上随手加
/// 一层 `Tooltip`、一个 `IconButton`、一个 `SingleChildScrollView`，代价要乘以
/// 首滑要建的三十多张新卡片。真的需要涨，就连同「为什么值得」一起改这里。
class _FakeSettingsService extends ChangeNotifier implements SettingsService {
  _FakeSettingsService({
    this.mediaStyle = NoteCardMediaStyle.thumbnail,
  });

  final String mediaStyle;

  @override
  bool get prioritizeBoldContentInCollapse => false;

  @override
  bool get showExactTime => false;

  @override
  bool get showNoteEditTime => false;

  @override
  bool get noteListDisableCardShadows => false;

  @override
  bool get noteListDisableBackdropBlur => false;

  @override
  String get exportFormat => 'card';

  @override
  String get noteCardMediaStyle => mediaStyle;

  @override
  AppSettings get appSettings => AppSettings.defaultSettings();

  @override
  LocalAISettings get localAISettings => LocalAISettings.defaultSettings();

  @override
  bool get requireBiometricForHidden => false;

  @override
  bool get showFavoriteButton => true;

  @override
  bool get enableFirstOpenScrollPerfMonitor => false;

  @override
  String get noteInsertAnimationType => 'none';

  @override
  noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('SettingsService.${invocation.memberName} 未实现');
}

class _FakeRowBudgetDb extends DatabaseService {
  _FakeRowBudgetDb(this._quotes) : super.forTesting();

  final List<Quote> _quotes;
  final StreamController<List<Quote>> _controller =
      StreamController<List<Quote>>.broadcast();

  @override
  bool get isInitialized => true;

  @override
  bool get hasMoreQuotes => false;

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
  }) {
    scheduleMicrotask(() {
      if (!_controller.isClosed) {
        _controller.add(List<Quote>.of(_quotes));
      }
    });
    return _controller.stream;
  }

  @override
  Future<List<NoteTag>> getTags() async => const [];

  Future<void> disposeStream() => _controller.close();
}

const String _longChunk = '这是一段足够长的正文，用来把折叠盒撑满，好让卡片进入可展开状态。';

Future<int> _pumpAndCount(
  WidgetTester tester, {
  required Quote quote,
  Map<String, NoteTag> tagMap = const {},
  ThemeStyleForm? themeStyleForm,
}) async {
  await tester.pumpWidget(
    ChangeNotifierProvider<SettingsService>.value(
      value: _FakeSettingsService(),
      child: MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('zh'),
        theme: themeStyleForm == null
            ? null
            : ThemeData(
                useMaterial3: true,
                extensions: [
                  AppShapeTokens.fromForm(themeStyleForm, Brightness.light),
                  AppSemanticColors.light,
                ],
              ),
        home: Scaffold(
          body: QuoteItemWidget(
            quote: quote,
            tagMap: tagMap,
            isExpanded: false,
            onToggleExpanded: (_) {},
            onEdit: () {},
            onDelete: () {},
            onAskAI: () {},
            onFavorite: () {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();

  var total = 0;
  void walk(Element element) {
    total++;
    element.visitChildren(walk);
  }

  walk(tester.element(find.byType(QuoteItemWidget)));
  return total;
}

Quote _quote({
  required String id,
  required String content,
  List<String> tagIds = const [],
}) =>
    Quote(
      id: id,
      content: content,
      date: DateTime(2025, 6, 21, 9).toIso8601String(),
      editSource: 'inline',
      dayPeriod: 'morning',
      tagIds: tagIds,
    );

int _countLayoutBuildersInSubtree(WidgetTester tester, Finder rootFinder) {
  var count = 0;
  void walk(Element element) {
    if (element.widget is LayoutBuilder) {
      count++;
    }
    element.visitChildren(walk);
  }

  walk(tester.element(rootFinder));
  return count;
}

Quote _richTaggedMediaQuote({required String id}) => Quote(
      id: id,
      content: List.filled(8, _longChunk).join('\n'),
      deltaContent: jsonEncode([
        for (var i = 0; i < 6; i++) {'insert': '$_longChunk\n'},
        {
          'insert': {'image': '/tmp/mock_card_image.jpg'},
        },
        {'insert': '\n'},
      ]),
      date: DateTime(2025, 6, 21, 9).toIso8601String(),
      editSource: 'fullscreen',
      dayPeriod: 'morning',
      location: '示例省·示例市',
      weather: 'clear',
      temperature: '21°C',
      tagIds: const ['t1', 't2', 't3'],
    );

final Map<String, NoteTag> _threeTagMap = {
  't1': NoteTag(id: 't1', name: '标签一'),
  't2': NoteTag(id: 't2', name: '标签二'),
  't3': NoteTag(id: 't3', name: '标签三'),
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    QuoteContent.clearCacheForTesting();
    QuoteItemWidget.clearExpansionCacheForTest();
  });

  testWidgets('最小卡片（不可展开、无标签）的 element 数不超预算', (tester) async {
    // 改造前 146；移除冗余横撑壳与内层静态 RepaintBoundary 后压降至 90 以内。
    expect(
      await _pumpAndCount(
        tester,
        quote: _quote(id: 'min', content: '短笔记'),
      ),
      lessThanOrEqualTo(90),
    );
  });

  testWidgets('可展开卡片的 element 数不超预算', (tester) async {
    // 改造前 164；按需挂载 AnimatedSize 后为 104；统一过渡守卫按需挂载 AnimatedSwitcher
    // 并收敛至单层 RepaintBoundary 后，Element 预算收紧至 95。
    final count = await _pumpAndCount(
      tester,
      quote: _quote(
        id: 'expandable',
        content: List.filled(8, _longChunk).join('\n'),
      ),
    );
    expect(count, lessThanOrEqualTo(95));
    expect(
      find.descendant(
        of: find.byType(QuoteItemWidget),
        matching: find.byType(AnimatedSwitcher),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(QuoteItemWidget),
        matching: find.byType(AnimatedSize),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(QuoteItemWidget),
        matching: find.byType(RepaintBoundary),
      ),
      findsOneWidget,
    );
  });

  for (final scenario in const [
    (label: 'material', form: ThemeStyleForm.material, maxElements: 95),
    (label: 'paper', form: ThemeStyleForm.paper, maxElements: 96),
  ]) {
    testWidgets(
      '可展开卡片静态折叠态（${scenario.label}）无 AnimatedSwitcher/AnimatedSize/常驻 Ticker 且仅 1 层 RepaintBoundary',
      (tester) async {
        final count = await _pumpAndCount(
          tester,
          quote: _quote(
            id: 'expandable-${scenario.label}',
            content: List.filled(8, _longChunk).join('\n'),
          ),
          themeStyleForm: scenario.form,
        );
        expect(
          count,
          lessThanOrEqualTo(scenario.maxElements),
          reason:
              '${scenario.label} 主题下静态折叠态可展开卡片 Element 数（实测 $count）超预算 ${scenario.maxElements}',
        );
        expect(
          find.descendant(
            of: find.byType(QuoteItemWidget),
            matching: find.byType(AnimatedSwitcher),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(QuoteItemWidget),
            matching: find.byType(AnimatedSize),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(QuoteItemWidget),
            matching: find.byType(RepaintBoundary),
          ),
          findsOneWidget,
          reason: '${scenario.label} 主题下静态折叠态卡片子树内应仅存在卡片根壳 1 层 RepaintBoundary',
        );
        // 验证卡片子树内不存在常驻动画控制器/Ticker
        expect(tester.binding.hasScheduledFrame, isFalse);
      },
    );
  }

  testWidgets('带标签卡片的 element 数不超预算', (tester) async {
    // 改造前 216。标签放得下时不该再挂一整个 Scrollable。
    expect(
      await _pumpAndCount(
        tester,
        quote: _quote(
          id: 'tagged',
          content: List.filled(8, _longChunk).join('\n'),
          tagIds: const ['t1', 't2', 't3'],
        ),
        tagMap: _threeTagMap,
      ),
      lessThanOrEqualTo(165),
    );
  });

  for (final mediaStyle in const [
    NoteCardMediaStyle.thumbnail,
    NoteCardMediaStyle.banner,
  ]) {
    testWidgets(
      '单张含标签/地点天气/富文本图片卡片（$mediaStyle，折叠态）仅实例化 1 个 LayoutBuilder',
      (tester) async {
        await tester.pumpWidget(
          ChangeNotifierProvider<SettingsService>.value(
            value: _FakeSettingsService(mediaStyle: mediaStyle),
            child: MaterialApp(
              localizationsDelegates: const [
                AppLocalizations.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
              ],
              supportedLocales: AppLocalizations.supportedLocales,
              locale: const Locale('zh'),
              home: Scaffold(
                body: QuoteItemWidget(
                  quote: _richTaggedMediaQuote(id: 'lb-$mediaStyle-collapsed'),
                  tagMap: _threeTagMap,
                  isExpanded: false,
                  onToggleExpanded: (_) {},
                  onEdit: () {},
                  onDelete: () {},
                  onAskAI: () {},
                  onFavorite: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          _countLayoutBuildersInSubtree(tester, find.byType(QuoteItemWidget)),
          1,
          reason: '$mediaStyle 版式下卡片子树内应仅存在卡片根部唯一 1 个 LayoutBuilder',
        );
      },
    );
  }

  testWidgets('展开态纯文本多标签卡片与回收站卡片均仅实例化 1 个 LayoutBuilder', (tester) async {
    for (final isTrashMode in const [false, true]) {
      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsService>.value(
          value: _FakeSettingsService(),
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('zh'),
            home: Scaffold(
              body: QuoteItemWidget(
                key: ValueKey('expanded-trash-$isTrashMode'),
                quote: Quote(
                  id: 'expanded-$isTrashMode',
                  content: List.filled(8, _longChunk).join('\n'),
                  date: DateTime(2025, 6, 21, 9).toIso8601String(),
                  editSource: 'inline',
                  dayPeriod: 'morning',
                  location: '示例省·示例市',
                  weather: 'clear',
                  temperature: '21°C',
                  tagIds: const ['t1', 't2', 't3'],
                ),
                tagMap: _threeTagMap,
                isExpanded: !isTrashMode,
                isTrashMode: isTrashMode,
                trashDeletedAtText: '2025-06-21',
                trashRemainingDaysText: '29 天',
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
                onFavorite: isTrashMode ? null : () {},
                onRestore: () {},
                onPermanentlyDelete: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        _countLayoutBuildersInSubtree(tester, find.byType(QuoteItemWidget)),
        1,
        reason: 'isTrashMode=$isTrashMode 下卡片子树内应仅实例化 1 个 LayoutBuilder',
      );
    }
  });

  testWidgets('独立挂载 QuoteContent 与 CollapsedMediaBanner 未传显式宽度时自动回退局部测量',
      (tester) async {
    final richQuote = _richTaggedMediaQuote(id: 'standalone-rich');
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsService>.value(
        value: _FakeSettingsService(mediaStyle: NoteCardMediaStyle.banner),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('zh'),
          home: Scaffold(
            body: Column(
              children: [
                QuoteContent(
                  quote: richQuote,
                  showFullContent: false,
                ),
                CollapsedMediaBanner(
                  media: const DeltaMediaSummary(
                    firstImageSource: '/tmp/mock_standalone_banner.jpg',
                    imageCount: 1,
                    videoCount: 0,
                    audioCount: 0,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      _countLayoutBuildersInSubtree(tester, find.byType(QuoteContent)),
      1,
      reason: '独立 QuoteContent 应回退单层 LayoutBuilder 且不再给内部通栏叠加第二层',
    );
    expect(
      _countLayoutBuildersInSubtree(
        tester,
        find.byType(CollapsedMediaBanner).last,
      ),
      1,
      reason: '独立 CollapsedMediaBanner 未传 availableWidth 时应回退单层 LayoutBuilder',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏、宽屏与大字号下常规卡片、回收站长文案按钮及地图面板容器均无布局溢出', (tester) async {
    final scenarios = <({
      double width,
      double textScale,
      Locale locale,
      bool isTrashMode,
      EdgeInsets hostPadding,
    })>[
      (
        width: 320,
        textScale: 1.0,
        locale: const Locale('zh'),
        isTrashMode: false,
        hostPadding: EdgeInsets.zero,
      ),
      (
        width: 320,
        textScale: 1.0,
        locale: const Locale('zh'),
        isTrashMode: true,
        hostPadding: EdgeInsets.zero,
      ),
      (
        width: 360,
        textScale: 1.4,
        locale: const Locale('zh'),
        isTrashMode: false,
        hostPadding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
      ),
      (
        width: 800,
        textScale: 1.2,
        locale: const Locale('en'),
        isTrashMode: true,
        hostPadding: EdgeInsets.zero,
      ),
    ];

    for (var i = 0; i < scenarios.length; i++) {
      final s = scenarios[i];
      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsService>.value(
          value: _FakeSettingsService(),
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            locale: s.locale,
            home: MediaQuery(
              data: MediaQueryData(
                size: Size(s.width, 800),
                textScaler: TextScaler.linear(s.textScale),
              ),
              child: Scaffold(
                body: SizedBox(
                  width: s.width,
                  child: ListView(
                    padding: s.hostPadding,
                    children: [
                      QuoteItemWidget(
                        key: ValueKey('responsive-$i'),
                        quote: Quote(
                          id: 'resp-$i',
                          content: '一段用于验证多宿主响应式布局与标签栏退避的测试笔记。',
                          date: DateTime(2025, 6, 21, 9).toIso8601String(),
                          editSource: 'inline',
                          dayPeriod: 'morning',
                          location: '示例省·示例市·示例区',
                          weather: 'clear',
                          temperature: '21°C',
                          tagIds: const ['t1', 't2', 't3'],
                        ),
                        tagMap: _threeTagMap,
                        isExpanded: false,
                        isTrashMode: s.isTrashMode,
                        trashDeletedAtText: '2025-06-21',
                        trashRemainingDaysText: '29d',
                        onToggleExpanded: (_) {},
                        onEdit: () {},
                        onDelete: () {},
                        onAskAI: () {},
                        onFavorite: s.isTrashMode ? null : () {},
                        onRestore: () {},
                        onPermanentlyDelete: () {},
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        tester.takeException(),
        isNull,
        reason: '场景 #$i (width=${s.width}, scale=${s.textScale}, '
            'locale=${s.locale}, trash=${s.isTrashMode}) 不应产生布局溢出异常',
      );
    }
  });

  testWidgets('NoteListView 非多选常态下列表行外层包装不含冗余 Stack/Semantics 且元素增量不超预算',
      (tester) async {
    final quotes = [
      _quote(id: 'row-min', content: '短笔记'),
    ];
    final db = _FakeRowBudgetDb(quotes);
    addTearDown(db.disposeStream);
    final settings = _FakeSettingsService();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<DatabaseService>.value(value: db),
          ChangeNotifierProvider<SettingsService>.value(value: settings),
          ChangeNotifierProvider<NoteSearchController>(
            create: (_) => NoteSearchController(),
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('zh'),
          theme: ThemeData(
            useMaterial3: true,
            extensions: [
              AppShapeTokens.fromForm(
                  ThemeStyleForm.material, Brightness.light),
              AppSemanticColors.light,
            ],
          ),
          home: Scaffold(
            body: NoteListView(
              tags: const [],
              selectedTagIds: const [],
              onTagSelectionChanged: (_) {},
              searchQuery: '',
              sortType: 'time',
              sortAscending: false,
              onSortChanged: (_, __) {},
              onSearchChanged: (_) {},
              onEdit: (_) {},
              onDelete: (_) {},
              onAskAI: (_) {},
              onFilterChanged: (_, __) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final rowFinder =
        find.byKey(const ValueKey<String>('note-list-row-row-min'));
    final cardFinder = find.descendant(
      of: rowFinder,
      matching: find.byType(QuoteItemWidget),
    );
    expect(rowFinder, findsOneWidget);
    expect(cardFinder, findsOneWidget);

    final rowElement = tester.element(rowFinder);
    final cardElement = tester.element(cardFinder);

    var outerElementCount = 0;
    final outerRenderObjects = <RenderObject>[];
    void walkOuter(Element element) {
      if (identical(element, cardElement)) {
        return;
      }
      outerElementCount++;
      if (element is RenderObjectElement) {
        outerRenderObjects.add(element.renderObject);
      }
      element.visitChildren(walkOuter);
    }

    walkOuter(rowElement);

    expect(
      outerRenderObjects.whereType<RenderStack>(),
      isEmpty,
      reason: '非多选常态下列表行外层不应挂载单子项 RenderStack',
    );
    expect(
      outerRenderObjects.whereType<RenderSemanticsAnnotations>(),
      isEmpty,
      reason: '非多选常态下列表行外层不应挂载空载 RenderSemanticsAnnotations',
    );
    expect(
      outerRenderObjects.whereType<RenderSemanticsGestureHandler>(),
      isEmpty,
      reason: '非多选常态下长按手势应排除语义，避免分配 RenderSemanticsGestureHandler',
    );
    // 外层行壳（KeyedSubtree/AutomaticKeepAlive/RepaintBoundary/Motion/KeepAlive/SelectionScope/GestureDetector/ValueListenableBuilder）
    // 消除 Semantics + _GestureSemantics + Stack 后，增量元素数稳定在 14 以内。
    expect(
      outerElementCount,
      lessThanOrEqualTo(14),
      reason: '非多选常态下列表行外层包装元素增量（实测 $outerElementCount）超过预算 14',
    );

    final listState =
        tester.state<NoteListViewState>(find.byType(NoteListView));
    final statsText = listState.debugQuoteMixStatsText();
    expect(statsText, contains('keepAlive=1'));
    expect(statsText, contains('plainKeepAlive=1'));
    expect(statsText, contains('tieredKeepAlive=0'));
    expect(statsText, contains('pinnedKeepAlive=0'));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });
}
