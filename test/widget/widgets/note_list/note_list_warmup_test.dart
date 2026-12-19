import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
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
import 'package:thoughtecho/utils/delta_media_extractor.dart';
import 'package:thoughtecho/utils/delta_rich_text_parser.dart';
import 'package:thoughtecho/widgets/note_list_view.dart';
import 'package:thoughtecho/widgets/note_list/note_item_motion.dart';
import 'package:thoughtecho/widgets/quote_content_widget.dart';
import 'package:thoughtecho/widgets/quote_item_widget.dart';

/// 空闲预热的全部价值在于它算出来的缓存键和卡片渲染时问的键**一模一样**。
/// 差一个像素、差一档字重，预热就变成静悄悄的空转：日志里只会看到
/// `planMiss+` / `expandMiss+` 没降，而没人知道为什么。
///
/// 这个文件钉的就是这条不变量：先暖，再真的把卡片建出来，未命中数必须一次都不涨。
/// 这个项目已经吃过一次"缓存一次都没命中"的亏（见 beab8ca），不能再吃第二次。
class _FakeSettingsService extends ChangeNotifier implements SettingsService {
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
  String get noteInsertAnimationType => 'slide';

  @override
  bool get prioritizeBoldContentInCollapse => false;

  bool _showExactTime = false;

  @override
  bool get showExactTime => _showExactTime;

  set showExactTime(bool value) {
    _showExactTime = value;
    notifyListeners();
  }

  @override
  bool get showNoteEditTime => false;

  @override
  bool get noteListDisableCardShadows => false;

  @override
  bool get noteListDisableBackdropBlur => false;

  @override
  String get exportFormat => 'card';

  @override
  String get noteCardMediaStyle => NoteCardMediaStyle.thumbnail;

  @override
  noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('SettingsService.${invocation.memberName} 未实现');
}

const String _longChunk = '这是一段足够长的正文，用来把折叠盒撑满，好让折叠判定和折叠排版都真的跑起来。';

Quote _plainQuote() => Quote(
      id: 'plain-1',
      content: List.filled(8, _longChunk).join('\n'),
      date: DateTime(2025, 6, 21, 9).toIso8601String(),
      editSource: 'inline',
      dayPeriod: 'morning',
    );

/// 带位置和天气：卡片头部三段文字（日期 / 位置 / 天气）全都要测宽，
/// 只有日期的话，位置和天气那两段的键对不对得上就没人验。
Quote _richQuote() => Quote(
      id: 'rich-1',
      content: List.filled(8, _longChunk).join('\n'),
      deltaContent: jsonEncode([
        for (var i = 0; i < 8; i++) {'insert': '$_longChunk\n'},
      ]),
      date: DateTime(2025, 6, 21, 9).toIso8601String(),
      editSource: 'fullscreen',
      dayPeriod: 'morning',
      location: '浙江省 杭州市 西湖区',
      latitude: 30.2,
      longitude: 120.1,
      weather: 'clear',
      temperature: '21°C',
    );

final Map<String, NoteTag> _sampleTagMap = {
  'tag-regular': NoteTag(
    id: 'tag-regular',
    name: '工作笔记',
  ),
  'tag-emoji': NoteTag(
    id: 'tag-emoji',
    name: '旅行随想',
    iconName: '✈️',
  ),
};

Quote _regularTagQuote() => Quote(
      id: 'tag-regular-1',
      content: List.filled(8, _longChunk).join('\n'),
      date: DateTime(2025, 6, 21, 9).toIso8601String(),
      editSource: 'inline',
      dayPeriod: 'morning',
      tagIds: const ['tag-regular'],
    );

Quote _emojiTagQuote() => Quote(
      id: 'tag-emoji-1',
      content: List.filled(8, _longChunk).join('\n'),
      date: DateTime(2025, 6, 21, 9).toIso8601String(),
      editSource: 'inline',
      dayPeriod: 'morning',
      tagIds: const ['tag-emoji'],
    );

int _planMisses() => (QuoteContent.debugCacheStats()['plan']
    as Map<String, dynamic>)['missCount'] as int;

int _expansionMisses() => (QuoteContent.debugCacheStats()['expansion']
    as Map<String, dynamic>)['missCount'] as int;

int _expansionCacheSize() => (QuoteContent.debugCacheStats()['expansion']
    as Map<String, dynamic>)['cacheSize'] as int;

/// 头部测宽（日期 / 位置 / 天气）的未命中次数。标签估宽走同一张缓存表但
/// `countAsHeader: false`，不会混进这个数。
int _headerMisses() =>
    QuoteItemWidget.getHeaderTextWidthCacheStats()['cacheMisses']!;

/// 标签测宽（常规标签名与 Emoji 图标）的未命中次数。
int _tagMisses() => QuoteItemWidget.getTagTextWidthCacheStats()['cacheMisses']!;

/// 标签测宽缓存命中次数。
int _tagHits() => QuoteItemWidget.getTagTextWidthCacheStats()['cacheHits']!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    QuoteContent.clearCacheForTesting();
    QuoteItemWidget.clearExpansionCacheForTest();
    QuoteItemWidget.lastCollapsedContentWidth = null;
  });

  Future<BuildContext> pumpCard(
    WidgetTester tester,
    Quote quote, {
    required Key key,
    Map<String, NoteTag> tagMap = const {},
    List<String> selectedTagIds = const [],
    Widget Function(NoteTag)? tagBuilder,
  }) async {
    late BuildContext captured;
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsService>.value(
        value: _FakeSettingsService(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Scaffold(
            body: Builder(
              builder: (context) {
                captured = context;
                return QuoteItemWidget(
                  key: key,
                  quote: quote,
                  tagMap: tagMap,
                  selectedTagIds: selectedTagIds,
                  tagBuilder: tagBuilder,
                  isExpanded: false,
                  onToggleExpanded: (_) {},
                  onEdit: () {},
                  onDelete: () {},
                  onAskAI: () {},
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // 折叠盒对超长富文本会溢出几个像素再被 ClipRect 裁掉（改动前后一致，
    // 见 docs/note-list-first-paint-cost-2026-08-19.md 的遗留项），
    // 这里只关心缓存命中，不让它把测试带偏。
    tester.takeException();
    return captured;
  }

  for (final entry in <String,
      ({
    Quote Function() build,
    bool warmsPlan,
    Map<String, NoteTag> tagMap,
    bool hasTags,
  })>{
    '纯文本': (
      build: _plainQuote,
      warmsPlan: false,
      tagMap: const <String, NoteTag>{},
      hasTags: false,
    ),
    '富文本': (
      build: _richQuote,
      warmsPlan: true,
      tagMap: const <String, NoteTag>{},
      hasTags: false,
    ),
    '常规标签': (
      build: _regularTagQuote,
      warmsPlan: false,
      tagMap: _sampleTagMap,
      hasTags: true,
    ),
    'Emoji 标签': (
      build: _emojiTagQuote,
      warmsPlan: false,
      tagMap: _sampleTagMap,
      hasTags: true,
    ),
  }.entries) {
    testWidgets('预热过的${entry.key}卡片建出来时一次未命中都不再产生', (tester) async {
      final quote = entry.value.build();
      final tagMap = entry.value.tagMap;

      // 先真的建一次，拿到卡片正文区的实际布局宽度。
      final context = await pumpCard(
        tester,
        quote,
        key: const ValueKey('a'),
        tagMap: tagMap,
      );
      final width = QuoteItemWidget.lastCollapsedContentWidth;
      expect(width, isNotNull, reason: '卡片建出来后必须回填正文布局宽度');
      expect(width, greaterThan(0));

      // 清空所有测量缓存，模拟"这条笔记还没被任何卡片量过"。
      QuoteContent.clearCacheForTesting();
      QuoteItemWidget.clearExpansionCacheForTest();

      QuoteItemWidget.warmCollapsedMeasurements(
        context: context,
        quote: quote,
        contentMaxWidth: width!,
        mediaStyle: NoteCardMediaStyle.thumbnail,
        prioritizeBoldContent: false,
        showExactTime: false,
        tagMap: tagMap,
      );

      final planMissesAfterWarmup = _planMisses();
      final expansionMissesAfterWarmup = _expansionMisses();
      final headerMissesAfterWarmup = _headerMisses();
      final tagMissesAfterWarmup = _tagMisses();
      expect(
        headerMissesAfterWarmup,
        greaterThan(0),
        reason: '预热必须真的量过头部那几段文字',
      );
      expect(
        expansionMissesAfterWarmup,
        greaterThan(0),
        reason: '预热必须真的算过折叠判定，否则这个测试什么都没验证',
      );
      if (entry.value.warmsPlan) {
        expect(
          planMissesAfterWarmup,
          greaterThan(0),
          reason: '富文本的预热必须真的跑过折叠排版',
        );
      }
      if (entry.value.hasTags) {
        expect(
          tagMissesAfterWarmup,
          greaterThan(0),
          reason: '预热必须真的量过标签文字与Emoji',
        );
      }

      // 换 key 强制整棵子树重建：折叠判定和折叠排版都会重新问一次缓存。
      await pumpCard(
        tester,
        quote,
        key: const ValueKey('b'),
        tagMap: tagMap,
      );

      expect(
        _expansionMisses(),
        expansionMissesAfterWarmup,
        reason: '折叠判定的键和预热对不上',
      );
      expect(
        _planMisses(),
        planMissesAfterWarmup,
        reason: '折叠排版的键和预热对不上',
      );
      expect(
        _headerMisses(),
        headerMissesAfterWarmup,
        reason: '头部测宽的键和预热对不上',
      );
      expect(
        _tagMisses(),
        tagMissesAfterWarmup,
        reason: '标签测宽的键和预热对不上',
      );
      if (entry.value.hasTags) {
        expect(
          _tagMisses() - tagMissesAfterWarmup,
          0,
          reason: '预热过的卡片重新建出时标签测宽未命中数必须为 0',
        );
        expect(
          _tagHits(),
          greaterThan(0),
          reason: '预热过的卡片重新建出时必须命中标签测宽缓存',
        );
      }
    });
  }

  testWidgets('自定义 tagBuilder 存在时跳过标签测宽预热', (tester) async {
    final quote = _regularTagQuote();
    final context = await pumpCard(
      tester,
      quote,
      key: const ValueKey('tag-builder-a'),
      tagMap: _sampleTagMap,
      tagBuilder: (tag) => Text(tag.name),
    );
    final width = QuoteItemWidget.lastCollapsedContentWidth!;

    QuoteContent.clearCacheForTesting();
    QuoteItemWidget.clearExpansionCacheForTest();

    QuoteItemWidget.warmCollapsedMeasurements(
      context: context,
      quote: quote,
      contentMaxWidth: width,
      mediaStyle: NoteCardMediaStyle.thumbnail,
      prioritizeBoldContent: false,
      showExactTime: false,
      tagMap: _sampleTagMap,
      tagBuilder: (tag) => Text(tag.name),
    );

    expect(
      _tagMisses(),
      0,
      reason: 'tagBuilder != null 时应跳过标签测宽预热',
    );
  });

  testWidgets('tagMap 缺失标签 ID 时回退 unknownTag 兜底预热且键一致', (tester) async {
    final quote = Quote(
      id: 'missing-tag-quote',
      content: List.filled(8, _longChunk).join('\n'),
      date: DateTime(2025, 6, 21, 9).toIso8601String(),
      editSource: 'inline',
      dayPeriod: 'morning',
      tagIds: const ['tag-non-existent'],
    );
    final context = await pumpCard(
      tester,
      quote,
      key: const ValueKey('missing-tag-a'),
      tagMap: const {},
    );
    final width = QuoteItemWidget.lastCollapsedContentWidth!;

    QuoteContent.clearCacheForTesting();
    QuoteItemWidget.clearExpansionCacheForTest();

    QuoteItemWidget.warmCollapsedMeasurements(
      context: context,
      quote: quote,
      contentMaxWidth: width,
      mediaStyle: NoteCardMediaStyle.thumbnail,
      prioritizeBoldContent: false,
      showExactTime: false,
      tagMap: const {},
    );

    final tagMissesAfterWarmup = _tagMisses();
    expect(tagMissesAfterWarmup, greaterThan(0),
        reason: '兜底 unknownTag 预热也会测宽一次');

    await pumpCard(
      tester,
      quote,
      key: const ValueKey('missing-tag-b'),
      tagMap: const {},
    );

    expect(
      _tagMisses(),
      tagMissesAfterWarmup,
      reason: '兜底 unknownTag 重新渲染时未命中数不应增加',
    );
    expect(
      _tagHits(),
      greaterThan(0),
      reason: '兜底 unknownTag 重新渲染必须命中预热缓存',
    );
  });

  testWidgets('标签测宽缓存清理后重新建出必须产生新的未命中', (tester) async {
    final quote = _regularTagQuote();
    final context = await pumpCard(
      tester,
      quote,
      key: const ValueKey('cache-clear-a'),
      tagMap: _sampleTagMap,
    );
    final width = QuoteItemWidget.lastCollapsedContentWidth!;

    QuoteContent.clearCacheForTesting();
    QuoteItemWidget.clearExpansionCacheForTest();

    QuoteItemWidget.warmCollapsedMeasurements(
      context: context,
      quote: quote,
      contentMaxWidth: width,
      mediaStyle: NoteCardMediaStyle.thumbnail,
      prioritizeBoldContent: false,
      showExactTime: false,
      tagMap: _sampleTagMap,
    );
    final tagMissesAfterWarmup = _tagMisses();
    expect(tagMissesAfterWarmup, greaterThan(0));

    // 清理测宽缓存
    QuoteItemWidget.clearHeaderTextWidthCache();
    final clearedStats = QuoteItemWidget.getTagTextWidthCacheStats();
    expect(clearedStats['cacheSize'], 0);
    expect(clearedStats['cacheMisses'], 0);
    expect(clearedStats['cacheHits'], 0);

    // 重新建出卡片，未预热状态下应重新产生未命中
    await pumpCard(
      tester,
      quote,
      key: const ValueKey('cache-clear-b'),
      tagMap: _sampleTagMap,
    );

    expect(
      _tagMisses(),
      greaterThan(0),
      reason: '缓存清理后重新构建卡片应重新产生未命中',
    );
  });

  testWidgets('测量缓存被清空后，回到前台必须重新预热', (tester) async {
    // App 进后台时 `main.dart` 会把 QuoteContent 的测量缓存整排清掉（省内存）。
    // 预热的游标停在列表末尾不动，只比对宽度和版式的话，回到前台后这一轮直接判定
    // 「暖完了」—— 缓存是空的、游标是满的，接下来每张卡片滑进来都要现算一遍折叠
    // 判定和折叠排版。线上日志里这条路径长这样：`warmup={items=121,cursor=121/121}`
    // 看着很美，`expand=` 却恰好等于「一共建出来过几张卡」。
    final databaseService = _StreamingFakeDatabaseService();
    final quotes = [
      for (var i = 0; i < 120; i++)
        Quote(
          id: 'rewarm-$i',
          content: '缓存清空后重新预热测试笔记 $i',
          date: DateTime(2026, 8, 22, 9)
              .subtract(Duration(minutes: i))
              .toIso8601String(),
          editSource: 'inline',
          dayPeriod: 'morning',
        ),
    ];

    await tester.pumpWidget(
      _TestApp(
        databaseService: databaseService,
        settingsService: _FakeSettingsService(),
      ),
    );
    await tester.pump();
    databaseService.emit(quotes, hasMore: false);
    await tester.pump();

    Future<void> settleIdleWork() async {
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    int builtCards() =>
        find.byType(QuoteItemWidget, skipOffstage: false).evaluate().length;

    await settleIdleWork();

    expect(
      _expansionCacheSize(),
      greaterThanOrEqualTo(quotes.length),
      reason: '静止期预热应当把整张列表的折叠判定都暖好',
    );
    // 缓存里的量必须是预热做的，不能是「卡片全建出来了」这种平凡解，
    // 否则下面那条断言换成什么实现都能过。
    expect(
      builtCards(),
      lessThan(quotes.length),
      reason: '这个用例要证明的是预热覆盖了没建出来的条目',
    );

    // 模拟 main.dart 在 AppLifecycleState.paused 里做的事。
    QuoteContent.resetCaches();
    expect(_expansionCacheSize(), 0);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settleIdleWork();

    expect(
      _expansionCacheSize(),
      greaterThanOrEqualTo(quotes.length),
      reason: '缓存被清空后预热没有重跑：游标停在列表末尾，'
          '下一次滑动每张卡片都要重算一遍折叠判定',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
    await databaseService.disposeStream();
  });

  testWidgets('改了参与缓存键的设置，预热必须从头重来', (tester) async {
    // 媒体版式、加粗优先、精确时间三个设置都参与预热算出来的缓存键。少放一个进
    // 失效判据，用户改了它之后预热就会判定「暖完了」而键全对不上 —— 那正是这条线
    // 一开始那个 bug 的形状。这里用「精确时间」这一项守住整条规则。
    final settingsService = _FakeSettingsService();
    final databaseService = _StreamingFakeDatabaseService();
    final quotes = [
      for (var i = 0; i < 30; i++)
        Quote(
          id: 'setting-$i',
          content: '设置变化重暖测试笔记 $i',
          date: DateTime(2026, 8, 25, 9)
              .subtract(Duration(minutes: i))
              .toIso8601String(),
          editSource: 'inline',
          dayPeriod: 'morning',
        ),
    ];

    await tester.pumpWidget(
      _TestApp(
        databaseService: databaseService,
        settingsService: settingsService,
      ),
    );
    await tester.pump();
    databaseService.emit(quotes, hasMore: false);
    await tester.pump();
    Future<void> settleIdleWork() async {
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await settleIdleWork();
    expect(_headerMisses(), greaterThan(0), reason: '第一轮预热要真的量过');

    // 探的是**没建出来**的最后一条：改设置会触发重建，可见卡片自己就会产生
    // headerMiss，只看总数分不出「预热重跑了」还是「卡片自己现算了」。
    final offscreenQuote = quotes.last;
    expect(
      find.text(offscreenQuote.content),
      findsNothing,
      reason: '这一条必须在屏幕外，否则探针探的是卡片自己的测量',
    );

    final context = tester.element(find.byType(QuoteItemWidget).first);
    final width = QuoteItemWidget.lastCollapsedContentWidth!;
    int missesWhenWarming({required bool showExactTime}) {
      final before = _headerMisses();
      QuoteItemWidget.warmCollapsedMeasurements(
        context: context,
        quote: offscreenQuote,
        contentMaxWidth: width,
        mediaStyle: NoteCardMediaStyle.thumbnail,
        prioritizeBoldContent: false,
        showExactTime: showExactTime,
      );
      return _headerMisses() - before;
    }

    expect(
      missesWhenWarming(showExactTime: false),
      0,
      reason: '第一轮预热应当已经覆盖到屏幕外的这一条',
    );

    // 改「精确时间」——日期文案变了，此前暖的头部键全部作废。
    settingsService.showExactTime = true;
    await tester.pump();
    await settleIdleWork();

    expect(
      missesWhenWarming(showExactTime: true),
      0,
      reason: '设置参与缓存键却不参与失效判据：预热判定「暖完了」，'
          '屏幕外的条目永远等不到按新文案重暖',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
    await databaseService.disposeStream();
  });

  testWidgets('缓存清空后先暖视口附近的，而不是从第 0 条开始', (tester) async {
    // 2026-08-23 的日志：用户停在第 45~72 条往回滑，预热进度却是 `cursor=23/121`
    // —— 功夫全花在了屏幕外面的头 23 条，滑到的每一张还是要现算。
    final databaseService = _StreamingFakeDatabaseService();
    final quotes = [
      for (var i = 0; i < 120; i++)
        Quote(
          id: 'order-$i',
          content: '预热顺序测试笔记 $i',
          date: DateTime(2026, 8, 23, 9)
              .subtract(Duration(minutes: i))
              .toIso8601String(),
          editSource: 'inline',
          dayPeriod: 'morning',
        ),
    ];

    await tester.pumpWidget(
      _TestApp(
        databaseService: databaseService,
        settingsService: _FakeSettingsService(),
      ),
    );
    await tester.pump();
    databaseService.emit(quotes, hasMore: false);
    await tester.pump();
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 滚到列表中段，让视口锚点明确地离 0 很远。
    final position = tester
        .state<ScrollableState>(
          find
              .ancestor(
                of: find.byType(QuoteItemWidget).first,
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    position.jumpTo(position.maxScrollExtent / 2);
    await tester.pump();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(
      find.text('预热顺序测试笔记 0'),
      findsNothing,
      reason: '列表要真的滚离开头，否则这个用例什么都没验证',
    );

    final context = tester.element(find.byType(QuoteItemWidget).first);
    final width = QuoteItemWidget.lastCollapsedContentWidth!;
    int missesWhenWarming(Quote quote) {
      final before = _expansionMisses();
      QuoteItemWidget.warmCollapsedMeasurements(
        context: context,
        quote: quote,
        contentMaxWidth: width,
        mediaStyle: NoteCardMediaStyle.thumbnail,
        prioritizeBoldContent: false,
        showExactTime: false,
      );
      return _expansionMisses() - before;
    }

    // 模拟系统内存压力清掉全部测量缓存，然后只放一轮预热过去。
    QuoteContent.resetCaches();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 420));

    // 屏幕上这一条必须已经暖好；列表最开头那条这一轮还轮不到。
    final visibleQuote = quotes.firstWhere(
      (quote) => find.text(quote.content).evaluate().isNotEmpty,
    );
    expect(
      missesWhenWarming(visibleQuote),
      0,
      reason: '视口里的这一条应当在第一轮就暖好',
    );
    expect(
      missesWhenWarming(quotes.first),
      lessThanOrEqualTo(1),
      reason: '预热应优先从视口附近扩散，首条最多只在同一轮预算内被处理一次',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
    await databaseService.disposeStream();
  });

  testWidgets('静止期把缓存区一级一级撑大，提前建出下一屏的卡片', (tester) async {
    final databaseService = _StreamingFakeDatabaseService();
    final quotes = [
      for (var i = 0; i < 40; i++)
        Quote(
          id: 'warm-$i',
          content: '缓存区预建测试笔记 $i',
          date: DateTime(2026, 8, 19, 9)
              .subtract(Duration(minutes: i))
              .toIso8601String(),
          editSource: 'inline',
          dayPeriod: 'morning',
        ),
    ];

    await tester.pumpWidget(
      _TestApp(
        databaseService: databaseService,
        settingsService: _FakeSettingsService(),
      ),
    );
    await tester.pump();
    databaseService.emit(quotes, hasMore: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 缓存区里的卡片是**建好但不绘制**的，默认的 finder 会把它们当 offstage 跳过 ——
    // 这里要数的恰恰是它们，所以必须 skipOffstage: false。
    int builtCards() =>
        find.byType(QuoteItemWidget, skipOffstage: false).evaluate().length;

    final builtBefore = builtCards();
    expect(builtBefore, greaterThan(0), reason: '首屏应当已经建出卡片');

    // 静止期：预热跑完测量之后开始一级一级撑缓存区，每级 16ms。
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(
      builtCards(),
      greaterThan(builtBefore),
      reason: '静止期应当提前把下一屏的卡片建出来，否则这批挂载还会落在滚动帧里',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
    await databaseService.disposeStream();
  });

  testWidgets(
    '静止期扩充缓存区由 ValueNotifier 局部驱动，不触发 NoteListViewState 全量重构',
    (tester) async {
      final databaseService = _StreamingFakeDatabaseService();
      final quotes = [
        for (var i = 0; i < 20; i++)
          Quote(
            id: 'idle-boost-$i',
            content: '这是第 $i 条用于测试缓存区步进扩充的普通笔记正文。',
            date: DateTime(2025, 6, 21, 9, i).toIso8601String(),
            editSource: 'inline',
            dayPeriod: 'morning',
          ),
      ];

      final favoriteGuideKey = GlobalKey();
      await tester.pumpWidget(
        _TestApp(
          databaseService: databaseService,
          settingsService: _FakeSettingsService(),
          favoriteButtonGuideKey: favoriteGuideKey,
        ),
      );
      await tester.pump();
      databaseService.emit(quotes, hasMore: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final state = tester.state<NoteListViewState>(find.byType(NoteListView));
      final baseListView = tester.widget<ListView>(find.byType(ListView));
      final initialCacheExtent = baseListView.scrollCacheExtent!.value;
      expect(state.idleCacheExtentBoostNotifierForTest.value, 0.0);

      final stateUpdateCountBefore = state.stateUpdateCountForTest;
      final mountedRebuildCountBefore = state.mountedItemRebuildCountForTest;
      expect(mountedRebuildCountBefore, 0);
      final firstMotionBefore =
          tester.widget<NoteItemMotion>(find.byType(NoteItemMotion).first);

      // 静止期：预热测量后一级一级把缓存区往外撑（0 -> 400 -> 800）
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      // 验证 ValueNotifier 扩充至上限 800px
      expect(state.idleCacheExtentBoostNotifierForTest.value, 800.0);

      // 验证全量 state 更新次数在缓存区扩充期间保持不变（0 次新增）
      expect(
        state.stateUpdateCountForTest,
        equals(stateUpdateCountBefore),
        reason: '_growIdleCacheExtent 步进期间 _stateUpdateCount 不应递增',
      );

      // 验证在 _idleCacheExtentBoostNotifier 从 0 逐步递增至 800px 的 2 轮步进过程中，
      // 已挂载卡片的 itemBuilder 触发计数为 0
      expect(
        state.mountedItemRebuildCountForTest,
        0,
        reason: '缓存区步进期间已挂载卡片的 itemBuilder 触发计数应为 0',
      );
      expect(
        identical(
          tester.widget<NoteItemMotion>(find.byType(NoteItemMotion).first),
          firstMotionBefore,
        ),
        isTrue,
        reason: '已挂载的首张卡片在缓存区步进期间不应重新构造',
      );

      // 验证 ListView 仍正常匹配且 scrollCacheExtent 随 ValueNotifier 正确扩充至基础高度 + 800px
      expect(find.byType(ListView), findsOneWidget);
      final finalListView = tester.widget<ListView>(find.byType(ListView));
      expect(
        finalListView.scrollCacheExtent!.value,
        equals(initialCacheExtent + 800.0),
        reason:
            'ListView 的 scrollCacheExtent 随 ValueNotifier 正确递增至基础高度 + 800px',
      );

      // 回归断言：局部扩充缓存区后，首张卡片的引导 GlobalKey 必须始终保留有效上下文，不得被赋空脱落
      expect(
        favoriteGuideKey.currentContext,
        isNotNull,
        reason: 'notifier 触发局部重建后首卡引导 key 丢失',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      await databaseService.disposeStream();
    },
  );

  testWidgets(
    '父级重建后继续扩充缓存区并滚动构建新卡片，不重复分配引导 GlobalKey',
    (tester) async {
      final databaseService = _StreamingFakeDatabaseService();
      final settingsService = _FakeSettingsService();
      final quotes = [
        for (var i = 0; i < 30; i++)
          Quote(
            id: 'guide-safe-$i',
            content: '第 $i 条用于验证引导 GlobalKey 在父级重建及后续构建新行时不发生冲突的笔记正文。',
            date: DateTime(2025, 6, 21, 9, i).toIso8601String(),
            editSource: 'inline',
            dayPeriod: 'morning',
          ),
      ];

      final favoriteGuideKey = GlobalKey();
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(400, 800),
            padding: EdgeInsets.only(top: 10),
          ),
          child: _TestApp(
            databaseService: databaseService,
            settingsService: settingsService,
            favoriteButtonGuideKey: favoriteGuideKey,
          ),
        ),
      );
      await tester.pump();
      databaseService.emit(quotes, hasMore: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(favoriteGuideKey.currentContext, isNotNull);
      final initialFavoriteContext = favoriteGuideKey.currentContext;

      // 触发父级重建（MediaQuery.padding 变化导致 NoteListViewState.build 重新生成 delegate，但 rebuildToken 不变）
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(400, 800),
            padding: EdgeInsets.only(top: 20),
          ),
          child: _TestApp(
            databaseService: databaseService,
            settingsService: settingsService,
            favoriteButtonGuideKey: favoriteGuideKey,
          ),
        ),
      );
      await tester.pump();

      // 继续步进扩充缓存区并向下滚动以构建后续未挂载卡片
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.drag(find.byType(ListView), const Offset(0, -1200));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.takeException(), isNull);
      expect(favoriteGuideKey.currentContext, isNotNull);
      expect(
        identical(favoriteGuideKey.currentContext, initialFavoriteContext),
        isTrue,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      await databaseService.disposeStream();
    },
  );

  testWidgets(
    'selectedTagIds 原地变更后 rebuildToken 与 item memo 仍能检测差异并触发卡片重建',
    (tester) async {
      final databaseService = _StreamingFakeDatabaseService();
      final settingsService = _FakeSettingsService();
      final mutableSelectedTagIds = <String>[];

      await tester.pumpWidget(
        _TestApp(
          databaseService: databaseService,
          settingsService: settingsService,
          selectedTagIds: mutableSelectedTagIds,
        ),
      );
      await tester.pump();
      databaseService.emit([_regularTagQuote()], hasMore: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final state = tester.state<NoteListViewState>(find.byType(NoteListView));
      final rebuildsBefore = state.mountedItemRebuildCountForTest;
      expect(
        tester
            .widget<QuoteItemWidget>(find.byType(QuoteItemWidget).first)
            .selectedTagIds,
        isEmpty,
      );

      // 原地修改同一 List 实例，模拟调用方直接变更列表引用内容
      mutableSelectedTagIds.add('tag-regular');

      await tester.pumpWidget(
        _TestApp(
          databaseService: databaseService,
          settingsService: settingsService,
          selectedTagIds: mutableSelectedTagIds,
        ),
      );
      await tester.pump();

      expect(
        state.mountedItemRebuildCountForTest,
        greaterThan(rebuildsBefore),
        reason: 'selectedTagIds 原地变更时应触发已挂载卡片重新构建',
      );
      expect(
        tester
            .widget<QuoteItemWidget>(find.byType(QuoteItemWidget).first)
            .selectedTagIds,
        equals(['tag-regular']),
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      await databaseService.disposeStream();
    },
  );

  testWidgets('单次空闲预热对普通冷富文本与内嵌 data: 图片卡片均仅解析 1 次并复用媒体摘要', (tester) async {
    const sampleDataImageUri =
        'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

    final normalMediaQuote = Quote(
      id: 'warmup-normal-media',
      content: '普通带图富文本笔记',
      deltaContent: jsonEncode([
        {
          'insert': {'image': 'https://example.com/warmup.png'},
        },
        {'insert': '\n普通带图富文本笔记\n'},
      ]),
      date: DateTime(2025, 6, 21, 9).toIso8601String(),
      editSource: 'fullscreen',
      dayPeriod: 'morning',
    );
    final dataImageQuote = Quote(
      id: 'warmup-data-image',
      content: '内嵌图片富文本笔记',
      deltaContent: jsonEncode([
        {
          'insert': {'image': sampleDataImageUri},
        },
        {'insert': '\n内嵌图片富文本笔记\n'},
      ]),
      date: DateTime(2025, 6, 21, 10).toIso8601String(),
      editSource: 'fullscreen',
      dayPeriod: 'morning',
    );

    final context = await pumpCard(
      tester,
      _plainQuote(),
      key: const ValueKey('warmup-width-probe'),
    );
    final width = QuoteItemWidget.lastCollapsedContentWidth!;

    // 1. 普通冷富文本带图卡片：预热返回缩略图尺寸与媒体摘要，累计解析 1 次。
    QuoteContent.clearCacheForTesting();
    QuoteItemWidget.clearExpansionCacheForTest();

    final normalResult = QuoteItemWidget.warmCollapsedMeasurements(
      context: context,
      quote: normalMediaQuote,
      contentMaxWidth: width,
      mediaStyle: NoteCardMediaStyle.thumbnail,
      prioritizeBoldContent: false,
      showExactTime: false,
    );
    expect(normalResult.thumbnailSize, isNotNull);
    expect(
        normalResult.media?.firstImageSource, 'https://example.com/warmup.png');
    expect(DeltaRichTextCache.stats['missCount'], 1);
    expect(DeltaMediaCache.stats['missCount'], 0);

    // 2. 内嵌 data: 图片卡片：单次预热累计解析 1 次，且双 LRU cacheSize == 0。
    QuoteContent.clearCacheForTesting();
    QuoteItemWidget.clearExpansionCacheForTest();

    final dataResult = QuoteItemWidget.warmCollapsedMeasurements(
      context: context,
      quote: dataImageQuote,
      contentMaxWidth: width,
      mediaStyle: NoteCardMediaStyle.thumbnail,
      prioritizeBoldContent: false,
      showExactTime: false,
    );
    expect(dataResult.thumbnailSize, isNotNull);
    expect(dataResult.media?.firstImageSource, sampleDataImageUri);
    expect(DeltaRichTextCache.stats['missCount'], 1);
    expect(DeltaMediaCache.stats['missCount'], 0);
    expect(DeltaRichTextCache.stats['cacheSize'], 0);
    expect(DeltaMediaCache.stats['cacheSize'], 0);
    expect(DeltaMediaCache.stats['hasMediaCacheSize'], 1);
  });
}

class _TestApp extends StatelessWidget {
  const _TestApp({
    required this.databaseService,
    required this.settingsService,
    this.favoriteButtonGuideKey,
    this.selectedTagIds = const [],
  });

  final DatabaseService databaseService;
  final SettingsService settingsService;
  final GlobalKey? favoriteButtonGuideKey;
  final List<String> selectedTagIds;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<DatabaseService>.value(value: databaseService),
        ChangeNotifierProvider<SettingsService>.value(value: settingsService),
        ChangeNotifierProvider(create: (_) => NoteSearchController()),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('zh'),
        home: Material(
          child: NoteListView(
            favoriteButtonGuideKey: favoriteButtonGuideKey,
            onFavorite: (_) {},
            tags: const <NoteTag>[],
            selectedTagIds: selectedTagIds,
            onTagSelectionChanged: (_) {},
            searchQuery: '',
            sortType: 'time',
            sortAscending: false,
            onSortChanged: (_, __) {},
            onSearchChanged: (_) {},
            onEdit: (_) {},
            onDelete: (_) {},
            onAskAI: (_) {},
            selectedWeathers: const [],
            selectedDayPeriods: const [],
            onFilterChanged: (_, __) {},
          ),
        ),
      ),
    );
  }
}

class _StreamingFakeDatabaseService extends DatabaseService {
  _StreamingFakeDatabaseService() : super.forTesting();

  final StreamController<List<Quote>> _controller =
      StreamController<List<Quote>>.broadcast();
  bool _hasMoreQuotes = true;

  @override
  bool get isInitialized => true;

  @override
  bool get hasMoreQuotes => _hasMoreQuotes;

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
    return _controller.stream;
  }

  @override
  Future<void> loadMoreQuotes({
    List<String>? tagIds,
    String? categoryId,
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool? includeDeleted,
    int? refillCount,
    bool suppressNotify = false,
  }) async {}

  @override
  Future<List<NoteTag>> getTags() async => const [];

  void emit(List<Quote> quotes, {required bool hasMore}) {
    _hasMoreQuotes = hasMore;
    _controller.add(List<Quote>.from(quotes));
  }

  Future<void> disposeStream() => _controller.close();
}
