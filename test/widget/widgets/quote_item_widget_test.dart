import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/theme/app_semantic_colors.dart';
import 'package:thoughtecho/theme/theme_style.dart';
import 'package:thoughtecho/widgets/common/paper_rule_background.dart';
import 'package:thoughtecho/widgets/note_list/collapsed_media_thumbnail.dart';
import 'package:thoughtecho/widgets/note_list/collapsed_rich_text.dart';
import 'package:thoughtecho/widgets/quote_content_widget.dart';
import 'package:thoughtecho/widgets/quote_item_widget.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';

class _FakeSettingsService extends ChangeNotifier implements SettingsService {
  bool _prioritizeBoldContentInCollapse = false;
  bool _showExactTime = false;
  bool _showNoteEditTime = false;

  @override
  bool get prioritizeBoldContentInCollapse => _prioritizeBoldContentInCollapse;

  set prioritizeBoldContentInCollapse(bool value) {
    if (_prioritizeBoldContentInCollapse != value) {
      _prioritizeBoldContentInCollapse = value;
      notifyListeners();
    }
  }

  @override
  bool get showExactTime => _showExactTime;

  set showExactTime(bool value) {
    if (_showExactTime != value) {
      _showExactTime = value;
      notifyListeners();
    }
  }

  @override
  bool get showNoteEditTime => _showNoteEditTime;

  @override
  bool get noteListDisableCardShadows => false;

  @override
  bool get noteListDisableBackdropBlur => false;

  @override
  String get exportFormat => 'card';

  @override
  String get noteCardMediaStyle => NoteCardMediaStyle.thumbnail;

  set showNoteEditTime(bool value) {
    if (_showNoteEditTime != value) {
      _showNoteEditTime = value;
      notifyListeners();
    }
  }

  // 不需要的方法抛出未实现异常，确保测试中不会被误用。
  @override
  noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('SettingsService.${invocation.memberName} 未实现');
}

Quote _buildQuote({
  String id = 'q1',
  String content = 'This is a test note content.',
  String? deltaContent,
  String editSource = 'fullscreen',
  String? date,
  String? lastModified,
  String? sourceAuthor,
}) {
  return Quote(
    id: id,
    content: content,
    date: date ?? DateTime.now().toIso8601String(),
    deltaContent: deltaContent,
    editSource: editSource,
    dayPeriod: 'morning',
    lastModified: lastModified,
    sourceAuthor: sourceAuthor,
  );
}

const String _longContentChunk =
    '这是一个非常非常长的笔记内容，用于验证折叠逻辑是否生效，包含了足够的文字来超过默认的折叠高度。';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(QuoteItemWidget.clearExpansionCacheForTest);

  group('QuoteItemWidget', () {
    test('缓存统计包含已缓存的可展开数量', () {
      final shortQuote = _buildQuote(
        id: 'short',
        content: '短笔记',
        editSource: 'inline',
      );
      final longQuote = _buildQuote(
        id: 'long',
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
      );

      expect(QuoteItemWidget.needsExpansionFor(shortQuote), isFalse);
      expect(QuoteItemWidget.needsExpansionFor(longQuote), isTrue);

      expect(
        QuoteItemWidget.getCacheStats(),
        containsPair('expandableCount', 1),
      );
    });

    testWidgets('重复卡片头部文本测宽复用缓存', (tester) async {
      final quote = _buildQuote(
        id: 'same-header-1',
        date: DateTime(2025, 6, 21, 9, 0).toIso8601String(),
        editSource: 'inline',
      );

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
            home: Material(
              child: Column(
                children: [
                  QuoteItemWidget(
                    quote: quote,
                    tagMap: const {},
                    isExpanded: false,
                    onToggleExpanded: (_) {},
                    onEdit: () {},
                    onDelete: () {},
                    onAskAI: () {},
                  ),
                  QuoteItemWidget(
                    quote: quote.copyWith(id: 'same-header-2'),
                    tagMap: const {},
                    isExpanded: false,
                    onToggleExpanded: (_) {},
                    onEdit: () {},
                    onDelete: () {},
                    onAskAI: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      final stats = QuoteItemWidget.getHeaderTextWidthCacheStats();
      expect(stats['cacheSize'], greaterThanOrEqualTo(1));
      expect(stats['cacheMisses'], greaterThanOrEqualTo(1));
      expect(stats['cacheHits'], greaterThanOrEqualTo(1));
    });

    testWidgets('重复卡片标签文本测宽复用缓存并正确记录标签度量', (tester) async {
      final tagMap = {
        'tag-1': NoteTag(id: 'tag-1', name: '标签一'),
        'tag-2': NoteTag(id: 'tag-2', name: '标签二', iconName: '🚀'),
      };
      final quote = _buildQuote(
        id: 'same-tags-1',
        editSource: 'inline',
      ).copyWith(tagIds: const ['tag-1', 'tag-2']);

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
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('zh'),
            home: Material(
              child: Column(
                children: [
                  QuoteItemWidget(
                    quote: quote,
                    tagMap: tagMap,
                    isExpanded: false,
                    onToggleExpanded: (_) {},
                    onEdit: () {},
                    onDelete: () {},
                    onAskAI: () {},
                  ),
                  QuoteItemWidget(
                    quote: quote.copyWith(id: 'same-tags-2'),
                    tagMap: tagMap,
                    isExpanded: false,
                    onToggleExpanded: (_) {},
                    onEdit: () {},
                    onDelete: () {},
                    onAskAI: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      final tagStats = QuoteItemWidget.getTagTextWidthCacheStats();
      expect(tagStats['cacheSize'], greaterThanOrEqualTo(1));
      expect(tagStats['cacheMisses'], greaterThanOrEqualTo(1));
      expect(tagStats['cacheHits'], greaterThanOrEqualTo(1));
      expect(tagStats['workMicros'], greaterThanOrEqualTo(0));

      final allStats = QuoteItemWidget.getCacheStats();
      expect(allStats['tagMisses'], tagStats['cacheMisses']);
      expect(allStats['tagWorkMicros'], tagStats['workMicros']);
    });

    testWidgets('普通折叠卡片使用非动画外壳', (tester) async {
      final quote = _buildQuote(editSource: 'inline');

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );

      expect(find.byType(AnimatedContainer), findsNothing);
    });

    testWidgets('卡片外边距非负且首条上边距单独收紧', (tester) async {
      // 负 margin/padding 会命中 RenderSliverPadding 的 assert(isNonNegative)，
      // release 关断言看不出来，debug 与测试里 ListView 一挂载就抛异常。
      Future<EdgeInsets> pumpAndReadMargin(double? topMarginOverride) async {
        final quote = _buildQuote(editSource: 'inline');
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
              home: Material(
                child: QuoteItemWidget(
                  quote: quote,
                  tagMap: const {},
                  isExpanded: false,
                  onToggleExpanded: (_) {},
                  onEdit: () {},
                  onDelete: () {},
                  onAskAI: () {},
                  topMarginOverride: topMarginOverride,
                ),
              ),
            ),
          ),
        );

        final container = tester.widget<Container>(
          find
              .descendant(
                of: find.byType(RepaintBoundary),
                matching: find.byType(Container),
              )
              .first,
        );
        return container.margin! as EdgeInsets;
      }

      final defaultMargin = await pumpAndReadMargin(null);
      expect(defaultMargin.top, QuoteItemWidget.defaultCardMarginVertical);
      expect(defaultMargin.bottom, QuoteItemWidget.defaultCardMarginVertical);
      expect(defaultMargin.isNonNegative, isTrue);

      final firstItemMargin = await pumpAndReadMargin(
        QuoteItemWidget.firstItemTopMargin,
      );
      expect(firstItemMargin.top, QuoteItemWidget.firstItemTopMargin);
      // 不锁死具体数值——这个值按观感反复调过（6.0 → 4.0 → 2.67 → 4.0 → 12.0，
      // 中间几轮其实是列表自己补了状态栏高度）。这里只锁真正的不变量：为正、
      // 不超过两张卡片之间的间距（否则首条就比列表内部还松），
      // 且下边距和左右都不受影响。
      expect(QuoteItemWidget.firstItemTopMargin, greaterThan(0));
      expect(
        QuoteItemWidget.firstItemTopMargin,
        lessThanOrEqualTo(QuoteItemWidget.defaultCardMarginVertical * 2),
      );
      expect(
        firstItemMargin.bottom,
        QuoteItemWidget.defaultCardMarginVertical,
      );
      expect(firstItemMargin.left, defaultMargin.left);
      expect(firstItemMargin.right, defaultMargin.right);
      expect(firstItemMargin.isNonNegative, isTrue);
    });

    testWidgets('展开卡片保留动画外壳', (tester) async {
      final quote = _buildQuote(
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
      );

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: true,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );

      expect(find.byType(AnimatedContainer), findsOneWidget);
      final animatedContainerWidget =
          tester.widget<AnimatedContainer>(find.byType(AnimatedContainer));
      // AnimatedContainer 内部包含 RepaintBoundary 隔离内容，外层不再多余包裹 RepaintBoundary
      expect(animatedContainerWidget.child, isA<RepaintBoundary>());

      final cardShellBoundary = find.descendant(
        of: find.byType(QuoteItemWidget),
        matching: find.ancestor(
          of: find.byType(AnimatedContainer),
          matching: find.byType(RepaintBoundary),
        ),
      );
      expect(cardShellBoundary, findsNothing);

      // 静态展开卡片直出 RepaintBoundary，不常驻挂载 AnimatedSize 动画机件
      expect(find.byType(AnimatedSize), findsNothing);
    });

    testWidgets('选择态卡片在 AnimatedContainer 中包含 RepaintBoundary 隔离外壳且避免外层重复嵌套',
        (tester) async {
      final quote = _buildQuote(
        content: '选择态笔记内容',
        editSource: 'inline',
      );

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                selectionMode: true,
                isSelected: true,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );

      expect(find.byType(AnimatedContainer), findsOneWidget);
      final containerWidget =
          tester.widget<AnimatedContainer>(find.byType(AnimatedContainer));
      // AnimatedContainer 内部包含 RepaintBoundary 隔离内容，外层不再多余包裹 RepaintBoundary
      expect(containerWidget.child, isA<RepaintBoundary>());

      final cardShellBoundary = find.descendant(
        of: find.byType(QuoteItemWidget),
        matching: find.ancestor(
          of: find.byType(AnimatedContainer),
          matching: find.byType(RepaintBoundary),
        ),
      );
      expect(cardShellBoundary, findsNothing);
    });

    testWidgets('默认状态下展示截断内容并显示提示', (tester) async {
      final quote = _buildQuote(
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
      );

      expect(QuoteItemWidget.needsExpansionFor(quote), isTrue);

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('非常长的笔记内容'), findsOneWidget);
      expect(find.text('双击查看全文'), findsOneWidget);
    });

    // 手动换行的短行笔记：正文自身宽度远小于卡片宽度，内容区和它下面的提示行
    // 都不能跟着正文收缩。两个测试共用这一份夹具。
    Future<void> pumpShortLineCard(WidgetTester tester) async {
      final quote = _buildQuote(
        id: 'short-lines',
        content: List.filled(12, '短句').join('\n'),
        editSource: 'inline',
      );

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
            home: Material(
              child: Center(
                child: SizedBox(
                  width: 400,
                  child: QuoteItemWidget(
                    quote: quote,
                    tagMap: const {},
                    isExpanded: false,
                    onToggleExpanded: (_) {},
                    onEdit: () {},
                    onDelete: () {},
                    onAskAI: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('每行都未占满宽度时折叠提示仍贴住内容区右缘', (tester) async {
      await pumpShortLineCard(tester);

      expect(find.text('双击查看全文'), findsOneWidget);

      final cardRect = tester.getRect(find.byType(QuoteItemWidget));
      final contentRect = tester.getRect(
        find.byKey(const ValueKey('quote_item.double_tap_region')),
      );
      final hintRect = tester.getRect(find.text('双击查看全文'));

      // 正文自身只有 “短句” 两字宽，但内容区必须撑满卡片，
      // 否则提示行会跟着塌缩到文字宽度上、贴在正文右边而不是卡片右边。
      // 差值只应来自卡片内边距（约 60），而不是塌缩到文字宽度（约 33）。
      expect(contentRect.width, greaterThan(cardRect.width - 80));
      expect(hintRect.right, closeTo(contentRect.right, 8.0));
    });

    testWidgets('有来源时折叠提示并进来源行，不再自己占一行', (tester) async {
      // 提示是右对齐的一小行灰字，来源行是左对齐的一行灰字，两者从来不会争同一段
      // 横向空间。分成两行等于为几个字多撑出一整行——而这种卡片本来就是「内容多到
      // 放不下」的那类，最不该再浪费纵向空间。
      final quote = _buildQuote(
        id: 'truncated-with-source',
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
        sourceAuthor: '示例作者',
      );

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
            home: Material(
              child: Center(
                child: SizedBox(
                  width: 400,
                  child: QuoteItemWidget(
                    quote: quote,
                    tagMap: const {},
                    isExpanded: false,
                    onToggleExpanded: (_) {},
                    onEdit: () {},
                    onDelete: () {},
                    onAskAI: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final hintRect = tester.getRect(find.text('双击查看全文'));
      final sourceRect = tester.getRect(find.text('——示例作者'));

      // 同一行：两个矩形在纵向上必须相交，而不是一上一下。
      expect(hintRect.top, lessThan(sourceRect.bottom));
      expect(sourceRect.top, lessThan(hintRect.bottom));
      // 来源贴左、提示贴右，中间不重叠。
      expect(sourceRect.right, lessThan(hintRect.left));
    });

    testWidgets('窄卡片配大字号缩放时来源行不溢出', (tester) async {
      // 提示是 Row 里的非 flex 子项，会保留固有宽度：不给它封上界的话，窄卡片
      // （分屏、Windows 小窗）碰上大字号缩放时它就能挤爆整行，Expanded 分到负
      // 宽度，RenderFlex 当场溢出。这组参数实测就是临界点——去掉上界会得到
      // 「overflowed by 23 pixels on the right」。
      //
      // 缩放停在 2.0 是有意的：3.0 会另外撞上卡片自己在极端字号下的纵向溢出，
      // 那个在这次改动之前就有，不该由这条测试来盯。
      final quote = _buildQuote(
        id: 'narrow-overflow',
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
        sourceAuthor: '示例作者',
      );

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
            home: MediaQuery(
              data: const MediaQueryData(
                textScaler: TextScaler.linear(2.0),
              ),
              child: Material(
                child: Center(
                  child: SizedBox(
                    width: 180,
                    child: QuoteItemWidget(
                      quote: quote,
                      tagMap: const {},
                      isExpanded: false,
                      onToggleExpanded: (_) {},
                      onEdit: () {},
                      onDelete: () {},
                      onAskAI: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('双击查看全文'), findsOneWidget);
      expect(find.text('——示例作者'), findsOneWidget);
    });

    testWidgets('没有来源的笔记，折叠提示仍然自己占一行', (tester) async {
      // 硬凑一行空来源出来反而比提示自己占一行还高，所以这条路径要留着。
      await pumpShortLineCard(tester);

      expect(find.text('双击查看全文'), findsOneWidget);
      expect(find.textContaining('——'), findsNothing);
    });

    testWidgets('折叠提示画在正文下方，不压在正文上', (tester) async {
      // 这一条守的是这次改动的核心：提示不再是盖在正文最后一行上的浮层。
      // 只断言「不在内容区上方」是不够的——压在正文上同样满足那个条件。
      await pumpShortLineCard(tester);

      final bodyRect = tester.getRect(find.textContaining('短句').first);
      final hintRect = tester.getRect(find.text('双击查看全文'));

      expect(hintRect.top, greaterThanOrEqualTo(bodyRect.bottom - 1.0));
    });

    // 右侧缩略图按正文高度分档：短笔记用小档 72，正文排满折叠盒的长笔记放到 96，
    // 一个字都没有的纯图笔记用 132 的居中方图。三条各测一种，共用这份夹具。
    Future<CollapsedMediaThumbnail> pumpMediaCard(
      WidgetTester tester, {
      required String id,
      required String text,
    }) async {
      final delta = jsonEncode([
        if (text.isNotEmpty) {'insert': '$text\n'},
        {
          'insert': {'image': 'https://example.com/photo.png'},
        },
        {'insert': '\n'},
      ]);
      final quote = _buildQuote(
        id: id,
        content: text,
        deltaContent: delta,
        editSource: 'fullscreen',
      );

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
            home: Material(
              child: Center(
                child: SizedBox(
                  width: 400,
                  child: QuoteItemWidget(
                    quote: quote,
                    tagMap: const {},
                    isExpanded: false,
                    onToggleExpanded: (_) {},
                    onEdit: () {},
                    onDelete: () {},
                    onAskAI: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      return tester.widget<CollapsedMediaThumbnail>(
        find.byType(CollapsedMediaThumbnail),
      );
    }

    testWidgets('正文只有一行时右侧缩略图用小档，且不显示折叠提示', (tester) async {
      // 带媒体的笔记一律可展开，但正文一个字都没少——这种卡片不该有提示。
      // 图也不该反过来撑高卡片：一行字配一张大方图，上下各空一截谁也填不满。
      final thumbnail = await pumpMediaCard(
        tester,
        id: 'short-with-image',
        text: '只有一行字的笔记',
      );

      expect(thumbnail.size, CollapsedMediaThumbnail.defaultSize);
      expect(find.text('双击查看全文'), findsNothing);
    });

    testWidgets('正文排满折叠盒时缩略图用最大档，并显示折叠提示', (tester) async {
      final thumbnail = await pumpMediaCard(
        tester,
        id: 'long-with-image',
        text: List.filled(6, _longContentChunk).join(),
      );

      expect(thumbnail.size, CollapsedMediaThumbnail.tallNoteSize);
      expect(find.text('双击查看全文'), findsOneWidget);
    });

    testWidgets('正文越长缩略图越大，不会倒过来', (tester) async {
      // 这一条守的是方向本身：正文短的那张卡片，缩略图不能比正文长的那张还大。
      // 最早的版式正好相反（短笔记 96、长笔记 72），卡片列表看上去就是「越没内容
      // 的笔记占的地方越大」。
      final short = await pumpMediaCard(
        tester,
        id: 'direction-short',
        text: '只有一行字的笔记',
      );
      final long = await pumpMediaCard(
        tester,
        id: 'direction-long',
        text: List.filled(6, _longContentChunk).join(),
      );

      expect(short.size, lessThan(long.size));
    });

    testWidgets('一个字都没有的纯图笔记用更大的方图', (tester) async {
      final thumbnail = await pumpMediaCard(
        tester,
        id: 'image-only',
        text: '',
      );

      expect(thumbnail.size, CollapsedMediaThumbnail.soloMediaSize);
      expect(find.text('双击查看全文'), findsNothing);
    });

    testWidgets('宽布局下实际未溢出的边界文本不显示展开提示', (tester) async {
      final quote = _buildQuote(
        id: 'wide-boundary',
        content: List.filled(170, '界').join(),
        editSource: 'inline',
      );

      expect(QuoteItemWidget.needsExpansionFor(quote), isTrue);

      bool toggled = false;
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
            home: Material(
              child: Center(
                child: SizedBox(
                  width: 720,
                  child: QuoteItemWidget(
                    quote: quote,
                    tagMap: const {},
                    isExpanded: false,
                    onToggleExpanded: (_) {
                      toggled = true;
                    },
                    onEdit: () {},
                    onDelete: () {},
                    onAskAI: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('双击查看全文'), findsNothing);

      final contentGesture = find.byKey(
        const ValueKey('quote_item.double_tap_region'),
      );
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(contentGesture);
      await tester.pumpAndSettle();

      expect(toggled, isFalse);
    });

    testWidgets('折叠卡片不再构建模糊遮罩层', (tester) async {
      // 正文按整行截断之后盒底不留半行残字，也就没有东西需要一条模糊带去盖。
      // 每张折叠卡片一个 `BackdropFilter` 的合成开销随之消失——这一条守住它，
      // 免得遮罩哪天又被顺手加回来。
      final quote = _buildQuote(
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
      );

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('双击查看全文'), findsOneWidget);
      expect(
        find.byType(BackdropFilter, skipOffstage: false),
        findsNothing,
      );
    });

    testWidgets('折叠提示文案进入语义树', (tester) async {
      final quote = _buildQuote(
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
      );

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.ancestor(
          of: find.text('双击查看全文'),
          matching: find.byType(ExcludeSemantics),
        ),
        findsNothing,
      );
    });

    testWidgets('展开状态显示完整内容且截断提示消失', (tester) async {
      final quote = _buildQuote(
        content:
            '第一段内容很长很长很长很长很长\n第二段内容也很长很长很长很长很长\n第三段继续很长很长很长很长很长\n第四段也不短\n第五段应该被完整展示',
        editSource: 'inline',
      );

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: true,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('第五段应该被完整展示'), findsOneWidget);
      expect(find.text('双击查看全文'), findsNothing);
    });

    testWidgets('双击触发展开回调', (tester) async {
      final quote = _buildQuote(
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
      );

      bool toggled = false;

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                onToggleExpanded: (expanded) {
                  toggled = expanded;
                },
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(QuoteItemWidget.needsExpansionFor(quote), isTrue);

      // 静态展示时未激活尺寸过渡，不挂载 AnimatedSize
      expect(find.byType(AnimatedSize), findsNothing);

      final contentGesture = find.byKey(
        const ValueKey('quote_item.double_tap_region'),
      );

      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(contentGesture);
      await tester.pump();

      // 双击第一阶段：激活过渡守卫，挂载 AnimatedSize 捕获起始尺寸
      final animatedSizeDuringToggle =
          tester.widget<AnimatedSize>(find.byType(AnimatedSize));
      expect(animatedSizeDuringToggle.clipBehavior, equals(Clip.none));
      expect(animatedSizeDuringToggle.child, isA<RepaintBoundary>());

      // 进入下一帧回调，通知展开
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(toggled, isTrue);

      // 过渡结束后自动卸载 AnimatedSize
      expect(find.byType(AnimatedSize), findsNothing);
    });

    testWidgets('静态折叠与展开卡片不挂载 AnimatedSize，双击过渡期执行补间并在完成后自动卸载', (tester) async {
      final quote = _buildQuote(
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
      );

      // 1. 验证静态折叠与展开态均直出 RepaintBoundary，不常驻 AnimatedSize
      for (final isExpanded in [false, true]) {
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
              home: Material(
                child: QuoteItemWidget(
                  quote: quote,
                  tagMap: const {},
                  isExpanded: isExpanded,
                  onToggleExpanded: (_) {},
                  onEdit: () {},
                  onDelete: () {},
                  onAskAI: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 静态卡片不挂载 AnimatedSize
        expect(find.byType(AnimatedSize), findsNothing);

        if (isExpanded) {
          final animatedContainer =
              tester.widget<AnimatedContainer>(find.byType(AnimatedContainer));
          expect(animatedContainer.child, isA<RepaintBoundary>());
          final outerShellBoundary = find.descendant(
            of: find.byType(QuoteItemWidget),
            matching: find.ancestor(
              of: find.byType(AnimatedContainer),
              matching: find.byType(RepaintBoundary),
            ),
          );
          expect(outerShellBoundary, findsNothing);
        } else {
          final cardShellBoundary = find.descendant(
            of: find.byType(QuoteItemWidget),
            matching: find.ancestor(
              of: find.byType(Container),
              matching: find.byType(RepaintBoundary),
            ),
          );
          expect(cardShellBoundary, findsWidgets);
        }
      }

      // 2. 真实双击展开与收起交互：两阶段调度、尺寸过渡补间与 onEnd 自动卸载
      bool currentExpanded = false;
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
            home: Material(
              child: SingleChildScrollView(
                child: StatefulBuilder(
                  builder: (context, setState) {
                    return QuoteItemWidget(
                      quote: quote,
                      tagMap: const {},
                      isExpanded: currentExpanded,
                      onToggleExpanded: (val) {
                        setState(() {
                          currentExpanded = val;
                        });
                      },
                      onEdit: () {},
                      onDelete: () {},
                      onAskAI: () {},
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AnimatedSize), findsNothing);
      final initialHeight = tester.getSize(find.byType(QuoteItemWidget)).height;

      final contentGesture = find.byKey(
        const ValueKey('quote_item.double_tap_region'),
      );

      // 第一阶段：双击后挂载 AnimatedSize 并捕获起始尺寸（采用 16ms 真实帧步进）
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 16));

      expect(find.byType(AnimatedSize), findsOneWidget);
      final animatedSize =
          tester.widget<AnimatedSize>(find.byType(AnimatedSize));
      expect(animatedSize.clipBehavior, equals(Clip.none));
      expect(animatedSize.child, isA<RepaintBoundary>());
      final expandRenderObjectPhase1 =
          tester.renderObject(find.byType(AnimatedSize));

      // 第二阶段：展开状态生效，同一 RenderAnimatedSize 实例保持挂载并产生中间补间高度
      await tester.pump(const Duration(milliseconds: 16));
      expect(
        tester.renderObject(find.byType(AnimatedSize)),
        same(expandRenderObjectPhase1),
      );
      await tester.pump(const Duration(milliseconds: 40));
      expect(find.byType(AnimatedSize), findsOneWidget);
      final midExpandHeight =
          tester.getSize(find.byType(QuoteItemWidget)).height;
      expect(midExpandHeight, greaterThan(initialHeight));

      // 动画完成后通过 onEnd 回调自动卸载 AnimatedSize，并保留展开态 AnimatedContainer 外壳
      await tester.pumpAndSettle();
      expect(currentExpanded, isTrue);
      expect(find.byType(AnimatedSize), findsNothing);
      expect(find.byType(AnimatedContainer), findsOneWidget);
      final expandedHeight =
          tester.getSize(find.byType(QuoteItemWidget)).height;
      expect(expandedHeight, greaterThan(midExpandHeight));

      // 3. 正常双击收起交互：保持同一 RenderAnimatedSize 实例、产生中间高度并在完成后回归静态外壳
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 16));
      final collapseRenderObjectPhase1 =
          tester.renderObject(find.byType(AnimatedSize));

      await tester.pump(const Duration(milliseconds: 16));
      expect(
        tester.renderObject(find.byType(AnimatedSize)),
        same(collapseRenderObjectPhase1),
      );
      // 推进至 170ms 收起尺寸补间中段（约 64ms）验证中间高度
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.byType(AnimatedSize), findsOneWidget);
      final midCollapseHeight =
          tester.getSize(find.byType(QuoteItemWidget)).height;
      expect(midCollapseHeight, lessThan(expandedHeight));
      expect(midCollapseHeight, greaterThan(initialHeight));

      await tester.pumpAndSettle();
      expect(currentExpanded, isFalse);
      expect(find.byType(AnimatedSize), findsNothing);
      expect(find.byType(AnimatedContainer), findsNothing);
      expect(
        tester.getSize(find.byType(QuoteItemWidget)).height,
        closeTo(initialHeight, 0.5),
      );

      // 4. 快速连续双击边缘场景：过渡中反向折叠平滑过渡并在稳定后卸载
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byType(AnimatedSize), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 40));
      // 动画中途再次双击反向收回
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 16));

      await tester.pumpAndSettle();
      expect(find.byType(AnimatedSize), findsNothing);
    });

    testWidgets('带出处长文本卡片收起与连续帧状态翻转无 onEnd 时过渡守卫均能安全复位', (tester) async {
      final quoteWithSource = _buildQuote(
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
        sourceAuthor: 'MockAuthor',
      );

      bool currentExpanded = true;
      late StateSetter parentSetState;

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
            home: Material(
              child: SingleChildScrollView(
                child: StatefulBuilder(
                  builder: (context, setState) {
                    parentSetState = setState;
                    return QuoteItemWidget(
                      quote: quoteWithSource,
                      tagMap: const {},
                      isExpanded: currentExpanded,
                      onToggleExpanded: (val) {
                        setState(() {
                          currentExpanded = val;
                        });
                      },
                      onEdit: () {},
                      onDelete: () {},
                      onAskAI: () {},
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final expandedHeight =
          tester.getSize(find.byType(QuoteItemWidget)).height;
      final contentGesture = find.byKey(
        const ValueKey('quote_item.double_tap_region'),
      );

      // 1. 带出处卡片收起过渡中段产生中间高度，并在完成后自动卸载 AnimatedSize
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(contentGesture);
      for (int i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      final midHeight = tester.getSize(find.byType(QuoteItemWidget)).height;
      expect(find.byType(AnimatedSize), findsOneWidget);
      expect(midHeight, lessThan(expandedHeight));

      await tester.pumpAndSettle();
      expect(currentExpanded, isFalse);
      expect(find.byType(AnimatedSize), findsNothing);
      final collapsedHeight =
          tester.getSize(find.byType(QuoteItemWidget)).height;
      expect(collapsedHeight, lessThan(midHeight));

      // 2. 连续帧翻转状态使 RenderAnimatedSize 进入 unstable 提前停止（不触发 onEnd），兜底仍能清理守卫
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(contentGesture);
      await tester.pump(const Duration(milliseconds: 16)); // 阶段一挂载
      await tester.pump(const Duration(milliseconds: 16)); // 阶段二切为展开 (changed)
      expect(currentExpanded, isTrue);

      // 紧接着下一帧立即由外部切回折叠，连续两帧尺寸变化触发 unstable 并在稳定后 stop 而不回调 onEnd
      parentSetState(() {
        currentExpanded = false;
      });
      await tester.pump(const Duration(milliseconds: 16));

      await tester.pumpAndSettle();
      expect(currentExpanded, isFalse);
      expect(find.byType(AnimatedSize), findsNothing);
      expect(find.byType(AnimatedContainer), findsNothing);
    });

    testWidgets('外部直接变更 isExpanded 时帧后平滑高度补间并保持核心子树恒等后安全卸载', (tester) async {
      final quote = _buildQuote(
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
      );

      bool expanded = false;
      late StateSetter parentSetState;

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
            home: Material(
              child: SingleChildScrollView(
                child: StatefulBuilder(
                  builder: (context, setState) {
                    parentSetState = setState;
                    return QuoteItemWidget(
                      quote: quote,
                      tagMap: const {},
                      isExpanded: expanded,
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
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AnimatedSize), findsNothing);
      expect(find.byType(AnimatedSwitcher), findsNothing);

      final collapsedHeight =
          tester.getSize(find.byType(QuoteItemWidget)).height;
      final layoutBuilderBefore = tester.element(
        find.descendant(
          of: find.byType(QuoteItemWidget),
          matching: find.byType(LayoutBuilder),
        ),
      );
      final quoteContentBefore = tester.element(find.byType(QuoteContent));

      // 外部直接更新 isExpanded：首帧维持旧高度并按需挂载 AnimatedSize 与 AnimatedSwitcher 捕获起始状态
      parentSetState(() {
        expanded = true;
      });
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byType(AnimatedSize), findsOneWidget);
      expect(find.byType(AnimatedSwitcher), findsOneWidget);
      expect(
        identical(
            quoteContentBefore, tester.element(find.byType(QuoteContent))),
        isTrue,
      );
      expect(
        tester.getSize(find.byType(QuoteItemWidget)).height,
        closeTo(collapsedHeight, 0.5),
      );

      // 帧后提交新展开态，推进至 170ms 补间中段（约 64ms）验证产生中间过渡高度
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.byType(AnimatedSize), findsOneWidget);
      expect(find.byType(AnimatedSwitcher), findsOneWidget);
      final midHeight = tester.getSize(find.byType(QuoteItemWidget)).height;
      expect(midHeight, greaterThan(collapsedHeight));

      // 全部过渡动画结束后安全卸载 AnimatedSize 与 AnimatedSwitcher，且核心子树 Element 恒等
      await tester.pumpAndSettle();
      expect(find.byType(AnimatedSize), findsNothing);
      expect(find.byType(AnimatedSwitcher), findsNothing);
      final expandedHeight =
          tester.getSize(find.byType(QuoteItemWidget)).height;
      expect(expandedHeight, greaterThan(midHeight));

      final layoutBuilderAfter = tester.element(
        find.descendant(
          of: find.byType(QuoteItemWidget),
          matching: find.byType(LayoutBuilder),
        ),
      );
      expect(identical(layoutBuilderBefore, layoutBuilderAfter), isTrue);
      expect(find.byType(QuoteContent), findsOneWidget);
    });

    testWidgets(
      '无来源长笔记展开与收起动画中间帧高度平滑过渡且无首帧反向跳变，独立提示行不绘制纸张横线',
      (tester) async {
        final quote = _buildQuote(
          id: 'no-source-smooth-height',
          content: List.filled(8, _longContentChunk).join('\n'),
          editSource: 'inline',
        );

        bool expanded = false;
        late StateSetter parentSetState;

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
              theme: ThemeData(
                useMaterial3: true,
                extensions: [
                  AppShapeTokens.fromForm(
                    ThemeStyleForm.paper,
                    Brightness.light,
                  ),
                  AppSemanticColors.light,
                ],
              ),
              home: Material(
                child: SingleChildScrollView(
                  child: StatefulBuilder(
                    builder: (context, setState) {
                      parentSetState = setState;
                      return QuoteItemWidget(
                        quote: quote,
                        tagMap: const {},
                        isExpanded: expanded,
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
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('双击查看全文'), findsOneWidget);
        // 纸张横线只包裹正文，不包裹独立折叠提示行
        expect(
          find.ancestor(
            of: find.byType(QuoteContent),
            matching: find.byType(PaperRuleBackground),
          ),
          findsOneWidget,
        );
        expect(
          find.ancestor(
            of: find.text('双击查看全文'),
            matching: find.byType(PaperRuleBackground),
          ),
          findsNothing,
        );

        final collapsedHeight =
            tester.getSize(find.byType(QuoteItemWidget)).height;

        // 1. 展开过程：逐帧采样，验证首帧不因提示行消失而向下跳变，且中间帧单调平滑递增
        parentSetState(() {
          expanded = true;
        });
        await tester.pump(const Duration(milliseconds: 16)); // 阶段一挂载
        expect(find.byType(AnimatedSize), findsOneWidget);
        expect(
          tester.getSize(find.byType(QuoteItemWidget)).height,
          closeTo(collapsedHeight, 0.5),
        );

        final expandSamples = <double>[];
        double prevHeight = collapsedHeight;
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          final h = tester.getSize(find.byType(QuoteItemWidget)).height;
          expandSamples.add(h);
          expect(
            h,
            greaterThanOrEqualTo(prevHeight - 0.5),
            reason: '展开第 ${i + 1} 帧高度不应反向变矮（prev=$prevHeight, cur=$h）',
          );
          prevHeight = h;
        }

        await tester.pumpAndSettle();
        final expandedHeight =
            tester.getSize(find.byType(QuoteItemWidget)).height;
        expect(expandedHeight, greaterThan(collapsedHeight));
        expect(
          expandSamples.any(
            (h) => h > collapsedHeight + 1.0 && h < expandedHeight - 1.0,
          ),
          isTrue,
          reason: '展开动画应包含介于折叠与展开高度之间的平滑中间帧（samples=$expandSamples）',
        );

        // 2. 收起过程：逐帧采样，验证首帧不因提示行重新出现而向上跳变，且中间帧单调平滑递减
        parentSetState(() {
          expanded = false;
        });
        await tester.pump(const Duration(milliseconds: 16)); // 阶段一挂载
        expect(find.byType(AnimatedSize), findsOneWidget);
        expect(
          tester.getSize(find.byType(QuoteItemWidget)).height,
          closeTo(expandedHeight, 0.5),
        );

        final collapseSamples = <double>[];
        prevHeight = expandedHeight;
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          final h = tester.getSize(find.byType(QuoteItemWidget)).height;
          collapseSamples.add(h);
          expect(
            h,
            lessThanOrEqualTo(prevHeight + 0.5),
            reason: '收起第 ${i + 1} 帧高度不应反向变高（prev=$prevHeight, cur=$h）',
          );
          prevHeight = h;
        }

        await tester.pumpAndSettle();
        expect(
          tester.getSize(find.byType(QuoteItemWidget)).height,
          closeTo(collapsedHeight, 0.5),
        );
        expect(
          collapseSamples.any(
            (h) => h < expandedHeight - 1.0 && h > collapsedHeight + 1.0,
          ),
          isTrue,
          reason: '收起动画应包含介于展开与折叠高度之间的平滑中间帧（samples=$collapseSamples）',
        );
        expect(find.byType(AnimatedSize), findsNothing);
      },
    );

    testWidgets(
      '双击展开与收起富文本卡片保持核心子树 Element 恒等、三路动画播完才复位守卫且交叉切换无重复 GlobalKey',
      (tester) async {
        final richParagraph = List.filled(8, _longContentChunk).join('\n');
        final richQuote = _buildQuote(
          content: richParagraph,
          deltaContent: jsonEncode([
            {'insert': '$richParagraph\n'},
          ]),
          editSource: 'fullscreen',
        );

        bool expanded = false;
        bool selectionMode = false;
        bool isSelected = false;
        int collapseCompletedCount = 0;
        late StateSetter parentSetState;

        await tester.pumpWidget(
          ChangeNotifierProvider<SettingsService>.value(
            value: _FakeSettingsService(),
            child: MaterialApp(
              localizationsDelegates: const [
                AppLocalizations.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                quill.FlutterQuillLocalizations.delegate,
              ],
              supportedLocales: AppLocalizations.supportedLocales,
              locale: const Locale('zh'),
              home: Material(
                child: SingleChildScrollView(
                  child: StatefulBuilder(
                    builder: (context, setState) {
                      parentSetState = setState;
                      return QuoteItemWidget(
                        quote: richQuote,
                        tagMap: const {},
                        isExpanded: expanded,
                        selectionMode: selectionMode,
                        isSelected: isSelected,
                        onToggleExpanded: (next) {
                          setState(() {
                            expanded = next;
                          });
                        },
                        onCollapseCompleted: () {
                          collapseCompletedCount++;
                        },
                        onEdit: () {},
                        onDelete: () {},
                        onAskAI: () {},
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final layoutBuilderFinder = find.descendant(
          of: find.byType(QuoteItemWidget),
          matching: find.byType(LayoutBuilder),
        );
        final layoutBuilderInitial = tester.element(layoutBuilderFinder);
        final contentGesture = find.byKey(
          const ValueKey('quote_item.double_tap_region'),
        );
        expect(find.byType(AnimatedSwitcher), findsNothing);
        expect(find.byType(AnimatedSize), findsNothing);

        // 1. 双击展开富文本卡片
        await tester.tap(contentGesture);
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tap(contentGesture);
        await tester.pump(const Duration(milliseconds: 16)); // 阶段一挂载
        expect(find.byType(AnimatedSwitcher), findsOneWidget);
        expect(find.byType(AnimatedSize), findsOneWidget);
        expect(
          identical(layoutBuilderInitial, tester.element(layoutBuilderFinder)),
          isTrue,
        );

        await tester.pump(const Duration(milliseconds: 16)); // 阶段二切为展开
        expect(expanded, isTrue);
        expect(find.byType(AnimatedSwitcher), findsOneWidget);
        expect(find.byType(quill.QuillEditor), findsOneWidget);
        final quillElementDuringExpand =
            tester.element(find.byType(quill.QuillEditor));

        // 推进至 180ms（超过 170ms 尺寸动画，但早于 200ms 阴影与 240ms 双击反馈）
        await tester.pump(const Duration(milliseconds: 150));
        expect(find.byType(AnimatedSize), findsOneWidget);
        expect(find.byType(AnimatedSwitcher), findsOneWidget);
        expect(
          identical(
            quillElementDuringExpand,
            tester.element(find.byType(quill.QuillEditor)),
          ),
          isTrue,
        );

        // 等待 200ms 阴影与 240ms 双击反馈全部播完，验证自动卸载且 QuillEditor 无二次重建
        await tester.pumpAndSettle();
        expect(find.byType(AnimatedSize), findsNothing);
        expect(find.byType(AnimatedSwitcher), findsNothing);
        expect(
          identical(layoutBuilderInitial, tester.element(layoutBuilderFinder)),
          isTrue,
        );
        expect(
          identical(
            quillElementDuringExpand,
            tester.element(find.byType(quill.QuillEditor)),
          ),
          isTrue,
        );

        // 2. 展开态下进出多选模式，验证 LayoutBuilder 与 QuillEditor 均保活
        parentSetState(() {
          selectionMode = true;
          isSelected = true;
        });
        await tester.pumpAndSettle();
        expect(
          identical(layoutBuilderInitial, tester.element(layoutBuilderFinder)),
          isTrue,
        );
        expect(
          identical(
            quillElementDuringExpand,
            tester.element(find.byType(quill.QuillEditor)),
          ),
          isTrue,
        );

        parentSetState(() {
          selectionMode = false;
          isSelected = false;
        });
        await tester.pumpAndSettle();
        expect(
          identical(layoutBuilderInitial, tester.element(layoutBuilderFinder)),
          isTrue,
        );
        expect(
          identical(
            quillElementDuringExpand,
            tester.element(find.byType(quill.QuillEditor)),
          ),
          isTrue,
        );

        // 3. 双击收起：170ms 尺寸结束时触发 onCollapseCompleted，但 200ms 阴影/240ms 双击未结束前不卸壳
        await tester.tap(contentGesture);
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tap(contentGesture);
        await tester.pump(const Duration(milliseconds: 16)); // 阶段一
        await tester.pump(const Duration(milliseconds: 16)); // 阶段二收起
        expect(expanded, isFalse);

        // 推进至 186ms：AnimatedSize 已完成并通知收起对齐，但 AnimatedContainer/双击动画尚未结束
        await tester.pump(const Duration(milliseconds: 170));
        await tester.pump(const Duration(milliseconds: 16));
        expect(collapseCompletedCount, 1);
        expect(find.byType(AnimatedContainer), findsOneWidget);

        await tester.pumpAndSettle();
        expect(find.byType(AnimatedSize), findsNothing);
        expect(find.byType(AnimatedSwitcher), findsNothing);
        expect(find.byType(AnimatedContainer), findsNothing);
        expect(
          identical(layoutBuilderInitial, tester.element(layoutBuilderFinder)),
          isTrue,
        );

        // 4. 130ms 淡出窗内快速连续双击反转与多选切换交叉场景：不得抛出 Duplicate GlobalKey 异常
        await tester.tap(contentGesture);
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tap(contentGesture);
        await tester.pump(const Duration(milliseconds: 16)); // 阶段一
        await tester.pump(const Duration(milliseconds: 16)); // 阶段二展开
        expect(expanded, isTrue);
        // 在 130ms 正文淡入淡出尚未完成时立即再次双击反转收起
        await tester.tap(contentGesture);
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tap(contentGesture);
        await tester.pump(const Duration(milliseconds: 16));
        expect(expanded, isFalse);
        parentSetState(() {
          selectionMode = true;
          isSelected = true;
        });
        await tester.pump(const Duration(milliseconds: 16));
        parentSetState(() {
          selectionMode = false;
          isSelected = false;
        });
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(AnimatedSize), findsNothing);
        expect(find.byType(AnimatedSwitcher), findsNothing);
        expect(
          identical(layoutBuilderInitial, tester.element(layoutBuilderFinder)),
          isTrue,
        );
      },
    );

    testWidgets('多选模式首帧不创建勾选徽章 AnimatedSwitcher，仅单卡选中态翻转时按需启用', (tester) async {
      final shortQuote = _buildQuote(content: '短笔记无需展开', editSource: 'inline');
      bool selectionMode = false;
      bool isSelected = false;
      late StateSetter parentSetState;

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
            home: Material(
              child: StatefulBuilder(
                builder: (context, setState) {
                  parentSetState = setState;
                  return QuoteItemWidget(
                    quote: shortQuote,
                    tagMap: const {},
                    isExpanded: false,
                    selectionMode: selectionMode,
                    isSelected: isSelected,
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

      // 进入多选模式首帧：短卡片不含正文 AnimatedSwitcher，勾选徽章亦不创建 AnimatedSwitcher
      parentSetState(() {
        selectionMode = true;
        isSelected = false;
      });
      await tester.pump();
      expect(find.byType(AnimatedSwitcher), findsNothing);

      // 单卡实际翻转选中态：此时才按需挂载 AnimatedSwitcher 播放缩放淡入动效
      parentSetState(() {
        isSelected = true;
      });
      await tester.pump();
      expect(find.byType(AnimatedSwitcher), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.check_rounded), findsOneWidget);
    });

    testWidgets('双击时显示高亮反馈', (tester) async {
      final quote = _buildQuote(
        content: List.filled(6, _longContentChunk).join('\n'),
        editSource: 'inline',
      );

      expect(QuoteItemWidget.needsExpansionFor(quote), isTrue);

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final gestureDetector = find.byKey(
        const ValueKey('quote_item.double_tap_region'),
      );

      await tester.tap(gestureDetector);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(gestureDetector);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(
        find.byKey(const ValueKey('quote_item.double_tap_overlay')),
        findsOneWidget,
      );

      final transformFinder = find.byType(Transform);
      expect(transformFinder, findsWidgets);
      final repaintInTransform = find.descendant(
        of: transformFinder,
        matching: find.byType(RepaintBoundary),
      );
      expect(repaintInTransform, findsWidgets);
    });

    testWidgets('富文本默认显示 deltaContent', (tester) async {
      final delta = jsonEncode([
        {
          'insert': '粗体文本',
          'attributes': {'bold': true},
        },
        {'insert': '\n正常文本\n'},
        {
          'insert': {'image': 'https://example.com/img.png'},
        },
      ]);

      final quote = _buildQuote(
        content: 'fallback content',
        deltaContent: delta,
        editSource: 'fullscreen',
      );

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 列表卡片走 `Text.rich` 预览而不是 QuillEditor（阶段 D：折叠态彻底不跑
      // Quill）。展示的是 delta 的富文本内容，不是 content 兜底串。
      expect(find.text('fallback content'), findsNothing);
      expect(find.byType(quill.QuillEditor), findsNothing);
      expect(find.byType(CollapsedRichText), findsOneWidget);
    });

    testWidgets('列表富文本正文压平为单一摘要语义节点，且由 Text.rich 渲染', (tester) async {
      final delta = jsonEncode([
        {'insert': '第一段\n'},
        {'insert': '第二段\n'},
      ]);
      final quote = _buildQuote(
        content: '第一段\n第二段',
        deltaContent: delta,
        editSource: 'fullscreen',
      );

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final semantics = find.byKey(
        const ValueKey('quote_content.rich_text_semantics'),
      );
      expect(semantics, findsOneWidget);

      final semanticsWidget = tester.widget<Semantics>(semantics);
      expect(semanticsWidget.container, isTrue);
      expect(semanticsWidget.properties.label, quote.content);
      expect(
        find.descendant(
          of: semantics,
          matching: find.byType(ExcludeSemantics),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
            of: semantics, matching: find.byType(CollapsedRichText)),
        findsOneWidget,
      );
      expect(
        find.descendant(
            of: semantics, matching: find.byType(quill.QuillEditor)),
        findsNothing,
      );
    });

    testWidgets('开启后在时间与正文之间轻量显示编辑时间', (tester) async {
      final settings = _FakeSettingsService()..showNoteEditTime = true;
      final quote = _buildQuote(
        date: DateTime(2025, 6, 21, 9, 0).toIso8601String(),
        lastModified: DateTime(2025, 6, 22, 10, 30).toIso8601String(),
      );

      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsService>.value(
          value: settings,
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('zh'),
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('编辑于'), findsOneWidget);
      expect(find.textContaining('2025-06-22'), findsOneWidget);
    });

    testWidgets('关闭时不显示编辑时间', (tester) async {
      final settings = _FakeSettingsService()..showNoteEditTime = false;
      final quote = _buildQuote(
        date: DateTime(2025, 6, 21, 9, 0).toIso8601String(),
        lastModified: DateTime(2025, 6, 22, 10, 30).toIso8601String(),
      );

      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsService>.value(
          value: settings,
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('zh'),
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
                isExpanded: false,
                onToggleExpanded: (_) {},
                onEdit: () {},
                onDelete: () {},
                onAskAI: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('编辑于'), findsNothing);
    });

    testWidgets('编辑时间与创建时间一致或无效时不显示编辑时间', (tester) async {
      final settings = _FakeSettingsService()..showNoteEditTime = true;
      final createdAt = DateTime(2025, 6, 21, 9, 0);
      final sameTimeQuote = _buildQuote(
        id: 'q2',
        date: createdAt.toIso8601String(),
        lastModified: createdAt.toIso8601String(),
      );
      final invalidTimeQuote = _buildQuote(
        id: 'q3',
        date: createdAt.toIso8601String(),
        lastModified: 'invalid-date',
      );

      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsService>.value(
          value: settings,
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('zh'),
            home: Material(
              child: Column(
                children: [
                  QuoteItemWidget(
                    quote: sameTimeQuote,
                    tagMap: const {},
                    isExpanded: false,
                    onToggleExpanded: (_) {},
                    onEdit: () {},
                    onDelete: () {},
                    onAskAI: () {},
                  ),
                  QuoteItemWidget(
                    quote: invalidTimeQuote,
                    tagMap: const {},
                    isExpanded: false,
                    onToggleExpanded: (_) {},
                    onEdit: () {},
                    onDelete: () {},
                    onAskAI: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('编辑于'), findsNothing);
    });

    testWidgets('渲染心形按钮及紧凑型计数气泡', (tester) async {
      final quote = _buildQuote(
        id: 'q-fav',
        editSource: 'inline',
      ).copyWith(favoriteCount: 5);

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
            home: Material(
              child: QuoteItemWidget(
                quote: quote,
                tagMap: const {},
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

      // 验证心形图标已渲染
      expect(find.byIcon(Icons.favorite), findsOneWidget);

      // 验证计数文本 '5' 已渲染
      expect(find.text('5'), findsOneWidget);

      // 验证 Badge 气泡容器的约束和样式
      final containerFinder = find
          .ancestor(
            of: find.text('5'),
            matching: find.byType(Container),
          )
          .first;
      expect(containerFinder, findsOneWidget);

      final containerWidget = tester.widget<Container>(containerFinder);
      final constraints = containerWidget.constraints;
      expect(constraints?.minWidth, 14.0);
      expect(constraints?.minHeight, 14.0);

      final textWidget = tester.widget<Text>(find.text('5'));
      expect(textWidget.style?.fontSize, 9.0);
      expect(textWidget.style?.fontWeight, FontWeight.bold);
    });
    testWidgets('动作按钮的触控尺寸与改造前一致', (tester) async {
      // 心形 36、更多 48 —— 这两个数原本由 `Padding(8)+图标20` 和 `IconButton`
      // 的 48dp 触控内衬撑出来。换成轻量按钮后必须显式给回来，
      // 否则底部这一行会变矮，每张卡片的高度跟着变。
      await _pumpCard(
        tester,
        _buildQuote(id: 'q-size', editSource: 'inline'),
        onFavorite: () {},
      );

      expect(
        tester.getSize(
            _actionButtonAncestorOf(find.byIcon(Icons.favorite_border))),
        const Size(36, 36),
      );
      expect(
        tester.getSize(_actionButtonAncestorOf(find.byIcon(Icons.more_vert))),
        const Size(48, 48),
      );
    });

    testWidgets('更多按钮弹出菜单并回调对应动作', (tester) async {
      var edited = false;
      await _pumpCard(
        tester,
        _buildQuote(id: 'q-menu', editSource: 'inline'),
        onEdit: () => edited = true,
      );

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      expect(find.text(l10n.editNoteMenu), findsOneWidget);
      expect(find.text(l10n.askAIMenu), findsOneWidget);
      expect(find.text(l10n.copyTextMenu), findsOneWidget);
      expect(find.text(l10n.deleteNoteMenu), findsOneWidget);

      await tester.tap(find.text(l10n.editNoteMenu));
      await tester.pumpAndSettle();
      expect(edited, isTrue);
    });

    testWidgets('更多按钮支持快捷复制文本并回调对应动作', (tester) async {
      var copied = false;
      await _pumpCard(
        tester,
        _buildQuote(id: 'q-copy', content: '测试复制文本正文', editSource: 'inline'),
        onCopyText: () => copied = true,
      );

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      expect(find.text(l10n.copyTextMenu), findsOneWidget);

      await tester.tap(find.text(l10n.copyTextMenu));
      await tester.pumpAndSettle();
      expect(copied, isTrue);
    });

    testWidgets('纯图片笔记动态隐藏复制文本菜单项', (tester) async {
      final delta = jsonEncode([
        {
          'insert': {'image': 'content://media/external/images/1'},
        },
        {'insert': '\n'},
      ]);
      await _pumpCard(
        tester,
        _buildQuote(
          id: 'q-pure-img',
          content: '\uFFFC\n',
          deltaContent: delta,
          editSource: 'inline',
        ),
      );

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      expect(find.text(l10n.copyTextMenu), findsNothing);
      expect(find.text(l10n.editNoteMenu), findsOneWidget);
    });

    testWidgets('默认复制文本操作将格式化内容写入剪贴板并提示已复制', (tester) async {
      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map?)?['text'] as String?;
          return null;
        }
        return null;
      });

      await _pumpCard(
        tester,
        _buildQuote(
          id: 'q-default-copy',
          content: '春江潮水连海平，海上明月共潮生。',
          sourceAuthor: '张若虚',
          editSource: 'inline',
        ),
      );

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      await tester.tap(find.text(l10n.copyTextMenu));
      await tester.pumpAndSettle();

      expect(copiedText, '春江潮水连海平，海上明月共潮生。\n——张若虚');
      expect(find.text(l10n.copiedToClipboard), findsOneWidget);
    });

    testWidgets('复制文本遇到平台剪贴板异常时展示失败提示', (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'CLIPBOARD_ERROR');
        }
        return null;
      });

      await _pumpCard(
        tester,
        _buildQuote(
          id: 'q-copy-fail',
          content: '测试复制异常时的错误兜底提示',
          editSource: 'inline',
        ),
      );

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();

      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      await tester.tap(find.text(l10n.copyTextMenu));
      await tester.pumpAndSettle();

      expect(find.text(l10n.operationFailedSimple), findsOneWidget);
    });

    testWidgets('触摸端动作按钮不挂 Tooltip，无障碍名称仍在', (tester) async {
      await _pumpCard(
        tester,
        _buildQuote(id: 'q-tooltip', editSource: 'inline'),
        onFavorite: () {},
      );

      // 触摸端的 Tooltip 只能长按弹出，而长按位已被"清除收藏"占着；
      // 名称改由 Semantics 单独给，读屏不受影响。
      expect(find.byType(Tooltip), findsNothing);
      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      expect(
        find.bySemanticsLabel(l10n.actionFavorite),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel(l10n.moreOptions), findsOneWidget);
    });

    testWidgets('标签放得下时不挂滚动视图，放不下才退回', (tester) async {
      await _pumpCard(
        tester,
        _buildQuote(id: 'q-tags-short', editSource: 'inline')
            .copyWith(tagIds: const ['t1', 't2']),
        tagMap: {
          't1': NoteTag(id: 't1', name: '短'),
          't2': NoteTag(id: 't2', name: '标签'),
        },
      );
      expect(
        find.byType(SingleChildScrollView),
        findsNothing,
        reason: '两个短标签一行放得下，不该为它挂一整个 Scrollable',
      );

      await _pumpCard(
        tester,
        _buildQuote(id: 'q-tags-long', editSource: 'inline')
            .copyWith(tagIds: const ['t1', 't2', 't3', 't4', 't5', 't6']),
        tagMap: {
          for (var i = 1; i <= 6; i++)
            't$i': NoteTag(id: 't$i', name: '这是一个相当长的标签名 $i'),
        },
        width: 320,
      );
      expect(find.byType(SingleChildScrollView), findsOneWidget);
    });
  });
}

/// 轻量动作按钮的外层尺寸盒。按钮本身是私有类型，按图标往上找它的 SizedBox。
Finder _actionButtonAncestorOf(Finder icon) =>
    find.ancestor(of: icon, matching: find.byType(SizedBox)).first;

Future<void> _pumpCard(
  WidgetTester tester,
  Quote quote, {
  Map<String, NoteTag> tagMap = const {},
  VoidCallback? onFavorite,
  VoidCallback? onEdit,
  VoidCallback? onCopyText,
  double width = 800,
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
        home: Scaffold(
          body: SizedBox(
            width: width,
            child: QuoteItemWidget(
              quote: quote,
              tagMap: tagMap,
              isExpanded: false,
              onToggleExpanded: (_) {},
              onEdit: onEdit ?? () {},
              onDelete: () {},
              onAskAI: () {},
              onCopyText: onCopyText,
              onFavorite: onFavorite,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}
