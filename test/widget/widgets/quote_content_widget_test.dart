import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/utils/delta_media_extractor.dart';
import 'package:thoughtecho/utils/delta_rich_text_parser.dart';
import 'package:thoughtecho/utils/quill_editor_extensions.dart';
import 'package:thoughtecho/widgets/media_player_widget.dart';
import 'package:thoughtecho/widgets/motion_photo_preview_page.dart';
import 'package:thoughtecho/widgets/note_list/collapsed_media_banner.dart';
import 'package:thoughtecho/widgets/note_list/collapsed_media_image.dart';
import 'package:thoughtecho/widgets/note_list/collapsed_media_thumbnail.dart';
import 'package:thoughtecho/widgets/note_list/collapsed_rich_text.dart';
import 'package:thoughtecho/widgets/note_list_view.dart';
import 'package:thoughtecho/widgets/quote_content_widget.dart';
import 'package:thoughtecho/widgets/quote_item_widget.dart';
import 'package:visibility_detector/visibility_detector.dart';

class _TestSettingsService extends ChangeNotifier implements SettingsService {
  bool _prioritizeBold;
  String _mediaStyle;

  _TestSettingsService({
    bool prioritizeBold = false,
    String mediaStyle = NoteCardMediaStyle.thumbnail,
  })  : _prioritizeBold = prioritizeBold,
        _mediaStyle = mediaStyle;

  @override
  bool get prioritizeBoldContentInCollapse => _prioritizeBold;

  @override
  Future<void> setPrioritizeBoldContentInCollapse(bool enabled) async {
    _prioritizeBold = enabled;
    notifyListeners();
  }

  @override
  String get noteCardMediaStyle => _mediaStyle;

  @override
  bool get showExactTime => false;

  @override
  bool get showNoteEditTime => false;

  @override
  bool get noteListDisableCardShadows => false;

  @override
  bool get showFavoriteButton => false;

  @override
  Future<void> setNoteCardMediaStyle(String style) async {
    _mediaStyle = style;
    notifyListeners();
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() {
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
  });

  setUp(() {
    // QuoteContent 的 Document / Controller 缓存是静态的，用例之间会通过它耦合：
    // 下面几条只有版式不同、笔记完全相同，不统一清就会读到上一个版式的缓存文档，
    // 而且这种耦合会随着新增用例或调整顺序悄悄失效。
    QuoteContent.clearCacheForTesting();
    QuoteItemWidget.clearExpansionCache();
    isListScrolling.value = false;
    isListDragActive.value = false;
  });

  tearDown(() {
    isListScrolling.value = false;
    isListDragActive.value = false;
  });

  Widget buildTestApp(
    Quote quote, {
    bool prioritizeBold = false,
    bool showFullContent = false,
    bool? needsExpansionOverride,
    double? contentWidth,
    String mediaStyle = NoteCardMediaStyle.thumbnail,
  }) {
    return ChangeNotifierProvider<SettingsService>.value(
      value: _TestSettingsService(
        prioritizeBold: prioritizeBold,
        mediaStyle: mediaStyle,
      ),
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
            width: contentWidth,
            child: QuoteContent(
              quote: quote,
              style: const TextStyle(fontSize: 16, height: 1.5),
              showFullContent: showFullContent,
              needsExpansionOverride: needsExpansionOverride,
            ),
          ),
        ),
      ),
    );
  }

  Quote createPlainQuote(String content) {
    return Quote(
      id: 'plain_${content.hashCode}',
      content: content,
      date: '2025-01-01T00:00:00.000Z',
    );
  }

  Quote createDeltaQuoteWithImage() {
    final delta = jsonEncode([
      {
        'insert': {'image': 'https://example.com/image.png'},
      },
      {'insert': '\n'},
      {'insert': '配图说明'},
      {'insert': '\n'},
    ]);

    return Quote(
      id: 'rich_image',
      content: '包含图片的笔记',
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: delta,
    );
  }

  testWidgets('折叠状态下长文本会使用裁剪包装器', (tester) async {
    final quote = createPlainQuote('A' * 400);
    await tester.pumpWidget(buildTestApp(quote));

    expect(find.byKey(QuoteContent.collapsedWrapperKey), findsOneWidget);
  });

  testWidgets('折叠裁剪不会让不可见内容进行无界高度布局', (tester) async {
    final quote = createPlainQuote('A' * 400);
    await tester.pumpWidget(buildTestApp(quote));

    final collapsedWrapper = find.byKey(QuoteContent.collapsedWrapperKey);
    expect(collapsedWrapper, findsOneWidget);
    expect(
      find.descendant(of: collapsedWrapper, matching: find.byType(OverflowBox)),
      findsNothing,
    );
  });

  testWidgets('短文本不会启用折叠裁剪', (tester) async {
    final quote = createPlainQuote('简短内容');

    await tester.pumpWidget(buildTestApp(quote));

    expect(find.byKey(QuoteContent.collapsedWrapperKey), findsNothing);
  });

  testWidgets('外层布局测量可覆盖静态折叠判定', (tester) async {
    final quote = createPlainQuote('简短内容');

    await tester.pumpWidget(buildTestApp(quote, needsExpansionOverride: true));

    expect(find.byKey(QuoteContent.collapsedWrapperKey), findsOneWidget);
  });

  test('富文本图片内容需要折叠', () {
    final quote = createDeltaQuoteWithImage();

    expect(QuoteContent.exceedsCollapsedHeight(quote), isTrue);
    expect(QuoteItemWidget.needsExpansionFor(quote), isTrue);
  });

  testWidgets('thumbnail 版式：折叠卡片不建 QuillEditor，媒体走独立缩略图', (tester) async {
    final quote = createDeltaQuoteWithImage();

    await tester.pumpWidget(
      buildTestApp(quote, needsExpansionOverride: true, contentWidth: 320),
    );
    await tester.pump();

    // 这是阶段 D 的核心断言：折叠态**一个 QuillEditor 都不建**。没有编辑器就没有
    // 20~48ms 的冷首布局，也就不需要占位、每帧额度和恢复队列那一整套时序机制。
    expect(find.byType(quill.QuillEditor), findsNothing);
    expect(find.byType(CollapsedRichText), findsOneWidget);
    expect(find.byType(CollapsedMediaThumbnail), findsOneWidget);

    // 媒体摘出正文之后，正文本身不该再画任何媒体。
    final richText = tester.widget<CollapsedRichText>(
      find.byType(CollapsedRichText),
    );
    expect(richText.showMedia, isFalse);
  });

  testWidgets('inline 版式把媒体留在正文原位，且不实例化播放器', (tester) async {
    final quote = createDeltaQuoteWithImage();

    await tester.pumpWidget(
      buildTestApp(
        quote,
        needsExpansionOverride: true,
        contentWidth: 320,
        mediaStyle: NoteCardMediaStyle.inline,
      ),
    );
    await tester.pump();

    expect(find.byType(quill.QuillEditor), findsNothing);
    expect(find.byType(CollapsedMediaThumbnail), findsNothing);

    final richText = tester.widget<CollapsedRichText>(
      find.byType(CollapsedRichText),
    );
    expect(richText.showMedia, isTrue);
    // 媒体块按原位留在块序列里，正文因此是「文字段, 媒体, 文字段…」的交错。
    expect(richText.blocks.any((block) => block.isMedia), isTrue);
  });

  testWidgets('banner 版式把媒体画在卡片顶部且正文不含媒体', (tester) async {
    final quote = createDeltaQuoteWithImage();

    await tester.pumpWidget(
      buildTestApp(
        quote,
        needsExpansionOverride: true,
        contentWidth: 320,
        mediaStyle: NoteCardMediaStyle.banner,
      ),
    );
    await tester.pump();

    expect(find.byType(quill.QuillEditor), findsNothing);
    expect(find.byType(CollapsedMediaBanner), findsOneWidget);
    expect(find.byType(CollapsedMediaThumbnail), findsNothing);

    final richText = tester.widget<CollapsedRichText>(
      find.byType(CollapsedRichText),
    );
    expect(richText.showMedia, isFalse);
  });

  testWidgets('切换版式立刻改变正文渲染，不会读到上一版式的结果', (tester) async {
    final quote = createDeltaQuoteWithImage();

    await tester.pumpWidget(
      buildTestApp(
        quote,
        needsExpansionOverride: true,
        contentWidth: 320,
        mediaStyle: NoteCardMediaStyle.inline,
      ),
    );
    await tester.pump();
    expect(
      tester
          .widget<CollapsedRichText>(find.byType(CollapsedRichText))
          .showMedia,
      isTrue,
    );

    await tester.pumpWidget(
      buildTestApp(
        quote,
        needsExpansionOverride: true,
        contentWidth: 320,
        mediaStyle: NoteCardMediaStyle.thumbnail,
      ),
    );
    await tester.pump();
    expect(
      tester
          .widget<CollapsedRichText>(find.byType(CollapsedRichText))
          .showMedia,
      isFalse,
    );
    expect(find.byType(CollapsedMediaThumbnail), findsOneWidget);
  });

  testWidgets('delta 解不出来时退回纯文本，正文不能整个消失', (tester) async {
    // 损坏、导入了别家格式、同步冲突写坏了都可能出现。直接画空的话卡片正文消失，
    // 而且量出来 0 高、双击也进不去展开态，用户会以为笔记内容丢了。
    final quote = Quote(
      id: 'rich_broken_delta',
      content: '这段纯文本必须还在' * 20,
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: '{这不是合法的 delta JSON',
    );

    await tester.pumpWidget(
      buildTestApp(quote, needsExpansionOverride: true, contentWidth: 320),
    );
    await tester.pump();

    expect(find.byType(CollapsedRichText), findsNothing);
    expect(find.byType(quill.QuillEditor), findsNothing);
    expect(find.byKey(QuoteContent.collapsedWrapperKey), findsOneWidget);
    expect(find.textContaining('这段纯文本必须还在'), findsOneWidget);
  });

  test('delta 解不出来时，折叠判定也按纯文本量，长笔记仍然可展开', () {
    // 判定和渲染必须退回**同一份内容**。判定还按空 IR 量的话结果是「不需要折叠」，
    // 纯文本兜底就照着这个答案不加裁剪地铺开——整篇糊在列表里，还没有展开入口。
    final longBroken = Quote(
      id: 'rich_broken_long',
      content: '这段纯文本很长，长到必须折叠。' * 40,
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: '{这不是合法的 delta JSON',
    );
    final shortBroken = Quote(
      id: 'rich_broken_short',
      content: '短的',
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: '{这不是合法的 delta JSON',
    );

    bool decide(Quote quote) => QuoteContent.exceedsCollapsedHeightForLayout(
          quote: quote,
          style: const TextStyle(fontSize: 16, height: 1.5),
          maxWidth: 320,
          textDirection: TextDirection.ltr,
          textScaler: TextScaler.noScaling,
        );

    expect(decide(longBroken), isTrue);
    expect(decide(shortBroken), isFalse);
  });

  test('正文被整行截断的笔记仍然拿得到展开入口', () {
    // 整行截断之后，排版计划的高度**恒不超过**折叠盒（放不下的整行根本不排）。
    // 判定要是还拿高度和 160 比，就永远得到「不需要展开」——被裁掉一半的长笔记
    // 会连展开入口一起失去，正文再也放不开。判据必须是「计划有没有画全」。
    final long = Quote(
      id: 'rich_truncated_expandable',
      content: '这段正文很长，长到必须折叠。' * 40,
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: jsonEncode([
        {'insert': '${'这段正文很长，长到必须折叠。' * 40}\n'},
      ]),
    );

    expect(
      QuoteContent.exceedsCollapsedHeightForLayout(
        quote: long,
        style: const TextStyle(fontSize: 16, height: 1.5),
        maxWidth: 320,
        textDirection: TextDirection.ltr,
        textScaler: TextScaler.noScaling,
      ),
      isTrue,
    );
  });

  testWidgets('小字号正文不会在盒子没填满时被静默截断', (tester) async {
    // 行数预算按正文基准行高算的话，`small`（10px）的行只有基准的一半多，
    // 盒子还没满就把后面的内容丢了——而且量出来不到 160px，卡片连展开入口都没有。
    final delta = jsonEncode([
      {
        'insert': '${'小字正文。' * 200}\n',
        'attributes': {'size': 'small'},
      },
    ]);
    final quote = Quote(
      id: 'rich_small_font',
      content: '小字正文',
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: delta,
    );

    await tester.pumpWidget(
      buildTestApp(quote, needsExpansionOverride: true, contentWidth: 320),
    );
    await tester.pump();

    final richText = tester.widget<CollapsedRichText>(
      find.byType(CollapsedRichText),
    );
    final entry = richText.plan.entries.single;
    // 10px 字号、行高 1.5 → 15px 一行，160px 的盒子装得下 10 整行。
    // 按 24px 的基准行高算只会给 8 行，那就是静默丢内容。
    const double smallLineHeight = 15.0;
    expect(entry.maxLines, greaterThanOrEqualTo(10));
    // 排版按**整行**截断（见 CollapsedRichTextMetrics.plan），所以盒子不会被填到
    // 正好 160：排到「再放一行就超出去」为止。两条一起钉住这个契约——没超出盒子，
    // 且剩下的空间不足一行，说明确实排满了而不是提前收手。
    expect(
      richText.plan.height,
      lessThanOrEqualTo(QuoteContent.collapsedContentMaxHeight + 0.5),
    );
    expect(
      QuoteContent.collapsedContentMaxHeight - richText.plan.height,
      lessThan(smallLineHeight),
    );
    // 后面还有正文没排上，末行要收省略号。
    expect(entry.ellipsis, isTrue);
  });

  group('collapsedPlainTextWholeLines 整行预算', () {
    test('style 缺字号或行高时返回 null，调用方应退回旧的裁剪路径', () {
      expect(
        QuoteContent.collapsedPlainTextWholeLines(
          style: const TextStyle(fontSize: 16),
          textScaler: TextScaler.noScaling,
        ),
        isNull,
      );
      expect(
        QuoteContent.collapsedPlainTextWholeLines(
          style: const TextStyle(height: 1.5),
          textScaler: TextScaler.noScaling,
        ),
        isNull,
      );
    });

    test('按行高整除盒子高度，向下取整，不多算半行', () {
      // 16px 字号、1.5 倍行高 → 24px 一行，160px 的盒子装得下 6 整行（160/24≈6.67）。
      expect(
        QuoteContent.collapsedPlainTextWholeLines(
          style: const TextStyle(fontSize: 16, height: 1.5),
          textScaler: TextScaler.noScaling,
          limit: 160,
        ),
        6,
      );
    });

    test('盒子矮于一行时至少给 1 行，不会算出 0 行让正文彻底消失', () {
      expect(
        QuoteContent.collapsedPlainTextWholeLines(
          style: const TextStyle(fontSize: 16, height: 1.5),
          textScaler: TextScaler.noScaling,
          limit: 10, // 远小于一行的 24px
        ),
        1,
      );
    });

    test('字体缩放会跟着放大行高，行数按缩放后的行高重新算', () {
      // 字号（连带行高）翻倍之后，同样 160px 的盒子只装得下 3 整行。
      expect(
        QuoteContent.collapsedPlainTextWholeLines(
          style: const TextStyle(fontSize: 16, height: 1.5),
          textScaler: const TextScaler.linear(2.0),
          limit: 160,
        ),
        3,
      );
    });
  });

  testWidgets('collapsedTextTruncatedForLayout 对纯文本走的是折叠判定同一个口径', (
    tester,
  ) async {
    // 带媒体的富文本分支已经在 quote_item_widget_test.dart 里按渲染结果测过；
    // 这里单独钉纯文本分支（含 delta 解不出来的兜底）——它内部直接复用
    // exceedsCollapsedHeightForLayout，两者必须给出一致的答案。
    late BuildContext capturedContext;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('zh'),
        home: Builder(
          builder: (context) {
            capturedContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    final longQuote = createPlainQuote('这段纯文本很长，长到必须折叠。' * 40);
    final shortQuote = createPlainQuote('短笔记');

    bool truncated(Quote quote, {double maxWidth = 320}) =>
        QuoteContent.collapsedTextTruncatedForLayout(
          context: capturedContext,
          quote: quote,
          style: const TextStyle(fontSize: 16, height: 1.5),
          maxWidth: maxWidth,
          mediaStyle: NoteCardMediaStyle.thumbnail,
          prioritizeBoldContent: false,
        );

    expect(truncated(longQuote), isTrue);
    expect(truncated(shortQuote), isFalse);
    // 没有可用宽度时不能瞎断言「被截断」，否则会在还没量出结果的场合乱显示提示。
    expect(truncated(longQuote, maxWidth: 0), isFalse);
  });

  test('展开提示遮罩要给缩略图让位，且判据与是否真的画缩略图同源', () {
    final withMedia = createDeltaQuoteWithImage();
    final plainRich = Quote(
      id: 'rich_no_media',
      content: '没有媒体',
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: jsonEncode([
        {'insert': '没有媒体\n'},
      ]),
    );

    double insetFor(Quote quote, String style, double width) =>
        QuoteContent.collapsedThumbnailInset(
          quote: quote,
          mediaStyle: style,
          maxWidth: width,
        );

    expect(
      insetFor(withMedia, NoteCardMediaStyle.thumbnail, 320),
      CollapsedMediaThumbnail.reservedWidth(),
    );
    // 另外两种版式不在右侧挂缩略图，遮罩不用内缩。
    expect(insetFor(withMedia, NoteCardMediaStyle.banner, 320), 0);
    expect(insetFor(withMedia, NoteCardMediaStyle.inline, 320), 0);
    // 没有媒体就没有缩略图。
    expect(insetFor(plainRich, NoteCardMediaStyle.thumbnail, 320), 0);
    // 窄到不画缩略图时也不能内缩，否则遮罩会凭空缺一块。
    expect(insetFor(withMedia, NoteCardMediaStyle.thumbnail, 120), 0);
  });

  testWidgets('点击缩略图打开大图预览', (tester) async {
    final quote = createDeltaQuoteWithImage();

    await tester.pumpWidget(
      buildTestApp(quote, needsExpansionOverride: true, contentWidth: 320),
    );
    await tester.pump();

    await tester.tap(find.byType(CollapsedMediaThumbnail));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(MotionPhotoPreviewPage), findsOneWidget);
  });

  testWidgets('折叠态 inline 模式点击重复图片的第二张时定位到对应页而非首张', (tester) async {
    final quote = Quote(
      id: 'rich_dup_images',
      content: '重复图片',
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: jsonEncode([
        {
          'insert': {'image': 'https://example.com/dup.png'},
        },
        {'insert': '\n'},
        {
          'insert': {'image': 'https://example.com/dup.png'},
        },
        {'insert': '\n'},
        {
          'insert': {'image': 'https://example.com/third.png'},
        },
        {'insert': '\n'},
      ]),
    );

    await tester.pumpWidget(
      buildTestApp(
        quote,
        needsExpansionOverride: true,
        contentWidth: 320,
        mediaStyle: NoteCardMediaStyle.inline,
      ),
    );
    await tester.pump();

    final images = find.byType(CollapsedMediaImage);
    expect(images, findsNWidgets(2));

    await tester.tap(images.at(1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(MotionPhotoPreviewPage), findsOneWidget);
    expect(find.text('2 / 3'), findsOneWidget);
  });

  testWidgets('只有音视频时不安装点击手势，避免空操作吞掉卡片交互', (tester) async {
    final quote = Quote(
      id: 'rich_audio_only',
      content: '只有音频的笔记',
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: jsonEncode([
        {
          'insert': {
            'custom': {'audio': '/path/rec.m4a'},
          },
        },
        {'insert': '\n'},
        {'insert': '音频说明'},
        {'insert': '\n'},
      ]),
    );

    await tester.pumpWidget(
      buildTestApp(quote, needsExpansionOverride: true, contentWidth: 320),
    );
    await tester.pump();

    final thumbnail = tester.widget<CollapsedMediaThumbnail>(
      find.byType(CollapsedMediaThumbnail),
    );
    expect(thumbnail.onTap, isNull);
  });

  testWidgets('媒体被摘走后折叠盒按内容收缩，不再留一大块空白', (tester) async {
    // 带图笔记必然折叠（高度估算里一张图算 200px > 160px），但摘掉图之后正文
    // 可能只剩一两行。折叠盒若维持定高 160px，差额就是卡片里那块突兀的空白。
    final quote = createDeltaQuoteWithImage();

    await tester.pumpWidget(
      buildTestApp(quote, needsExpansionOverride: true, contentWidth: 320),
    );
    await tester.pump();

    final wrapperHeight =
        tester.getSize(find.byKey(QuoteContent.collapsedWrapperKey)).height;
    expect(
      wrapperHeight,
      lessThan(QuoteContent.collapsedContentMaxHeight),
      reason: '短正文不该被撑到折叠上限',
    );
    expect(wrapperHeight, greaterThan(0));
  });

  testWidgets('纯文本长笔记的折叠盒仍然定高，不受收缩逻辑影响', (tester) async {
    final quote = createPlainQuote('A' * 400);

    await tester.pumpWidget(buildTestApp(quote, contentWidth: 320));
    await tester.pump();

    expect(
      tester.getSize(find.byKey(QuoteContent.collapsedWrapperKey)).height,
      QuoteContent.collapsedContentMaxHeight,
    );
  });

  testWidgets('折叠缩略图与卡片同时挂载，不等富文本物化', (tester) async {
    // 这是整套改动的核心不变量：滚动中 Quill 走占位不物化，但缩略图必须已经在树里。
    // 「空白 → 灰框 → 图片」三段式的前两段就是图片被挡在富文本物化时序后面造成的。
    //
    // 冷启动场景由 setUp 里的统一清缓存保证：控制器缓存命中时按设计会跳过延迟
    // 物化（见 _buildRichTextContent 里的 contains 判断）。
    isListScrolling.value = true;
    addTearDown(() => isListScrolling.value = false);

    final quote = createDeltaQuoteWithImage();

    await tester.pumpWidget(
      buildTestApp(quote, needsExpansionOverride: true, contentWidth: 320),
    );
    await tester.pump();

    expect(find.byType(quill.QuillEditor), findsNothing);
    expect(find.byType(CollapsedMediaThumbnail), findsOneWidget);
  });

  testWidgets('展开态仍由 Quill 渲染完整图文混排', (tester) async {
    final quote = createDeltaQuoteWithImage();

    await tester.pumpWidget(
      buildTestApp(quote, showFullContent: true, contentWidth: 320),
    );
    await tester.pump();

    final editor = tester.widget<quill.QuillEditor>(
      find.byType(quill.QuillEditor),
    );
    final embedCount = editor.controller.document
        .toDelta()
        .toJson()
        .where((op) => op['insert'] is Map)
        .length;
    expect(embedCount, 1);
    expect(find.byType(CollapsedMediaThumbnail), findsNothing);
  });

  testWidgets('折叠状态下长富文本仍使用裁剪包装器', (tester) async {
    final delta = jsonEncode([
      {'insert': '这是一段很长的图片前正文。' * 80},
      {
        'insert': {'image': 'https://example.com/folded-image.png'},
      },
      {'insert': '\n'},
    ]);
    final quote = Quote(
      id: 'rich_text_then_image',
      content: '长正文后带图片的笔记',
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: delta,
    );

    await tester.pumpWidget(buildTestApp(quote));
    await tester.pump();

    expect(find.byKey(QuoteContent.collapsedWrapperKey), findsOneWidget);
  });

  testWidgets('滚动期间折叠卡片照常渲染正文，不再有占位→富文本两段式', (tester) async {
    // 阶段 D 之前，滚动中的折叠卡片显示的是 `Text(quote.content)` 轻量占位，停下
    // 才换成 Quill 文档——「停下闪一下」就是这么来的。现在正文从第一帧起就是最终
    // 形态，滚动信号对它不再有任何影响。
    final longText = '滚动期间也要看到真正的正文。' * 40;
    final quote = Quote(
      id: 'rich_no_deferral',
      content: longText,
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: jsonEncode([
        {'insert': longText},
        {'insert': '\n'},
      ]),
    );

    isListScrolling.value = true;
    isListDragActive.value = true;

    await tester.pumpWidget(
      buildTestApp(quote, needsExpansionOverride: true, contentWidth: 320),
    );
    await tester.pump();

    expect(find.byType(CollapsedRichText), findsOneWidget);
    expect(find.byType(quill.QuillEditor), findsNothing);

    // 滚动停止不改变任何东西：没有需要「恢复」的东西了。
    final duringScroll = tester.widget<CollapsedRichText>(
      find.byType(CollapsedRichText),
    );
    isListScrolling.value = false;
    isListDragActive.value = false;
    await tester.pump();
    final afterScroll = tester.widget<CollapsedRichText>(
      find.byType(CollapsedRichText),
    );
    expect(afterScroll.plan.entries.length, duringScroll.plan.entries.length);
    expect(afterScroll.plan.height, duringScroll.plan.height);
  });

  testWidgets('排版工作量有上界：超长笔记也只排折叠盒装得下的那几行', (tester) async {
    // 旧实现每加一个 op 就把已累积的全部 span 重新 layout 一次（O(n²)，单次最坏
    // 实测 14.5ms，且发生在滚动帧内）。现在改成给每个块一个行数预算，预算和正文
    // 长度无关。
    final hugeText = '这段正文非常长，长到远远超过折叠盒能显示的范围。' * 400;
    final quote = Quote(
      id: 'rich_huge',
      content: hugeText,
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: jsonEncode([
        {'insert': hugeText},
        {'insert': '\n'},
      ]),
    );

    await tester.pumpWidget(
      buildTestApp(quote, needsExpansionOverride: true, contentWidth: 320),
    );
    await tester.pump();

    final richText = tester.widget<CollapsedRichText>(
      find.byType(CollapsedRichText),
    );
    // 160px 的盒子按 16×1.5 的行高最多 11 行；预算再宽也不该到两位数以上。
    expect(richText.plan.entries, hasLength(1));
    expect(richText.plan.entries.single.maxLines, lessThanOrEqualTo(12));
    expect(richText.plan.entries.single.maxLines, greaterThan(0));
  });

  testWidgets('折叠态不会为看不见的媒体建图片组件', (tester) async {
    final longText = '这段正文足以填满折叠预览。' * 25;
    final delta = jsonEncode([
      {'insert': longText},
      {'insert': '\n'},
      {
        'insert': {'image': 'https://example.com/invisible-1.png'},
      },
      {'insert': '\n'},
      {
        'insert': {'image': 'https://example.com/invisible-2.png'},
      },
      {'insert': '\n'},
    ]);
    final quote = Quote(
      id: 'rich_invisible_images',
      content: longText,
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: delta,
    );

    await tester.pumpWidget(
      buildTestApp(
        quote,
        needsExpansionOverride: true,
        contentWidth: 320,
        mediaStyle: NoteCardMediaStyle.inline,
      ),
    );
    await tester.pump();

    // 正文已经把行数预算用完，后面两张图根本不该进 widget 树。
    expect(find.byType(CollapsedMediaImage), findsNothing);

    // 展开态仍然由 Quill 渲染完整图文混排，两张图一张不少。
    QuoteContent.clearCacheForTesting();
    await tester.pumpWidget(
      buildTestApp(
        quote,
        showFullContent: true,
        needsExpansionOverride: true,
        contentWidth: 320,
      ),
    );
    await tester.pump();

    final expandedEditor = tester.widget<quill.QuillEditor>(
      find.byType(quill.QuillEditor),
    );
    final expandedImages = expandedEditor.controller.document
        .toDelta()
        .toJson()
        .where((op) => op['insert'] is Map)
        .length;
    expect(expandedImages, 2);
  });

  testWidgets('折叠盒宽度变化会重新测量，不会沿用上一次宽度的高度', (tester) async {
    final delta = jsonEncode([
      {'insert': '中等长度的一段正文，窄一点就会多折几行。' * 6},
      {'insert': '\n'},
    ]);
    final quote = Quote(
      id: 'rich_width_sensitive',
      content: '中等长度的一段正文',
      date: '2025-01-01T00:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: delta,
    );

    Future<double> boxHeightAt(double width) async {
      QuoteContent.clearCacheForTesting();
      await tester.pumpWidget(
        buildTestApp(quote, needsExpansionOverride: true, contentWidth: width),
      );
      await tester.pump();
      return tester
          .getSize(find.byKey(QuoteContent.collapsedWrapperKey))
          .height;
    }

    final wide = await boxHeightAt(480);
    final narrow = await boxHeightAt(200);

    // 同一段正文变窄会折更多行，盒子只会更高（封顶 160）。
    expect(narrow, greaterThanOrEqualTo(wide));
    expect(narrow, lessThanOrEqualTo(QuoteContent.collapsedContentMaxHeight));
  });

  test('纯文本与富文本高度判定保持一致', () {
    final longText = '这是一段超过折叠阈值的文本' * 60;
    final plainQuote = createPlainQuote(longText);
    final deltaText = jsonEncode([
      {'insert': longText},
    ]);
    final richQuote = Quote(
      id: 'rich_text',
      content: plainQuote.content,
      date: plainQuote.date,
      editSource: 'fullscreen',
      deltaContent: deltaText,
    );

    expect(QuoteItemWidget.needsExpansionFor(plainQuote), isTrue);
    expect(QuoteItemWidget.needsExpansionFor(richQuote), isTrue);
  });

  group('单遍解析与单帧折叠布局复用', () {
    const sampleDataImageUri =
        'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

    Quote createDataImageQuote() {
      final delta = jsonEncode([
        {
          'insert': {'image': sampleDataImageUri},
        },
        {'insert': '\n'},
        {'insert': '内嵌图片说明正文'},
        {'insert': '\n'},
      ]);
      return Quote(
        id: 'rich_data_image',
        content: '内嵌图片说明正文',
        date: '2025-01-01T00:00:00.000Z',
        editSource: 'fullscreen',
        deltaContent: delta,
      );
    }

    Widget buildQuoteItemHost(
      Quote quote, {
      required Key itemKey,
      String mediaStyle = NoteCardMediaStyle.thumbnail,
    }) {
      return ChangeNotifierProvider<SettingsService>.value(
        value: _TestSettingsService(mediaStyle: mediaStyle),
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
              width: 360,
              child: QuoteItemWidget(
                key: itemKey,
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
    }

    testWidgets('普通冷富文本卡片单帧构建仅执行 1 次解析（零媒体缓存未命中）', (tester) async {
      final quote = createDeltaQuoteWithImage();

      await tester.pumpWidget(
        buildQuoteItemHost(quote, itemKey: const ValueKey('normal-cold')),
      );
      await tester.pump();

      expect(DeltaRichTextCache.stats['missCount'], 1);
      expect(DeltaMediaCache.stats['missCount'], 0);
      expect(DeltaRichTextCache.stats['cacheSize'], 1);
      expect(DeltaMediaCache.stats['cacheSize'], 1);
      expect(find.byType(CollapsedMediaThumbnail), findsOneWidget);
    });

    testWidgets('内嵌 data: 图片卡片冷构建 1 次、含保活首检 2 次、热重建 1 次且双 LRU 为 0',
        (tester) async {
      final quote = createDataImageQuote();

      // 1. 单帧冷构建（不含保活首检）：仅 1 次解析。
      await tester.pumpWidget(
        buildQuoteItemHost(quote, itemKey: const ValueKey('data-cold')),
      );
      await tester.pump();

      expect(DeltaRichTextCache.stats['missCount'], 1);
      expect(DeltaMediaCache.stats['missCount'], 0);
      expect(DeltaRichTextCache.stats['cacheSize'], 0);
      expect(DeltaMediaCache.stats['cacheSize'], 0);
      expect(DeltaMediaCache.stats['hasMediaCacheSize'], 1);

      // 2. 热重建（换 key 强制重建整张卡片，保留既有缓存）：仅增量 1 次解析。
      final richMissBeforeRebuild =
          DeltaRichTextCache.stats['missCount'] as int;
      final mediaMissBeforeRebuild = DeltaMediaCache.stats['missCount'] as int;
      await tester.pumpWidget(
        buildQuoteItemHost(quote, itemKey: const ValueKey('data-warm')),
      );
      await tester.pump();

      expect(
        (DeltaRichTextCache.stats['missCount'] as int) - richMissBeforeRebuild,
        1,
      );
      expect(
        (DeltaMediaCache.stats['missCount'] as int) - mediaMissBeforeRebuild,
        0,
      );
      expect(DeltaRichTextCache.stats['cacheSize'], 0);
      expect(DeltaMediaCache.stats['cacheSize'], 0);

      // 3. 计入 shouldKeepAliveQuoteItem 首检的冷构建：累计 2 次解析。
      QuoteContent.clearCacheForTesting();
      QuoteItemWidget.clearExpansionCache();

      expect(NoteListView.shouldKeepAliveQuoteItem(quote), isTrue);
      expect(DeltaMediaCache.stats['missCount'], 1);
      expect(DeltaMediaCache.stats['cacheSize'], 0);
      expect(DeltaMediaCache.stats['hasMediaCacheSize'], 1);

      await tester.pumpWidget(
        buildQuoteItemHost(quote, itemKey: const ValueKey('data-keepalive')),
      );
      await tester.pump();

      expect(DeltaMediaCache.stats['missCount'], 1);
      expect(DeltaRichTextCache.stats['missCount'], 1);
      expect(DeltaRichTextCache.stats['cacheSize'], 0);
      expect(DeltaMediaCache.stats['cacheSize'], 0);
    });

    testWidgets('无来源畸形图片节点与短正文不被误判为可展开或预留缩略图宽度', (tester) async {
      final quote = Quote(
        id: 'malformed_image_short',
        content: '短句',
        date: '2025-01-01T00:00:00.000Z',
        editSource: 'fullscreen',
        deltaContent: jsonEncode([
          {
            'insert': {'image': ''},
          },
          {'insert': '短句\n'},
        ]),
      );

      expect(
        QuoteContent.exceedsCollapsedHeightForLayout(
          quote: quote,
          style: const TextStyle(fontSize: 16, height: 1.5),
          maxWidth: 320,
          textDirection: TextDirection.ltr,
          textScaler: TextScaler.noScaling,
        ),
        isFalse,
      );
      expect(
        QuoteContent.collapsedThumbnailInset(
          quote: quote,
          mediaStyle: NoteCardMediaStyle.thumbnail,
          maxWidth: 320,
        ),
        0,
      );
    });

    testWidgets('QuoteContent 在 showFullContent 为真或缺少 availableWidth 时忽略预解析布局',
        (tester) async {
      final quote = createDeltaQuoteWithImage();
      CollapsedQuoteLayout? preResolved;

      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(mediaStyle: NoteCardMediaStyle.thumbnail),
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
              body: Builder(
                builder: (context) {
                  preResolved = QuoteContent.resolveCollapsedLayout(
                    context: context,
                    quote: quote,
                    style: const TextStyle(fontSize: 16, height: 1.5),
                    maxWidth: 320,
                    mediaStyle: NoteCardMediaStyle.thumbnail,
                    prioritizeBoldContent: false,
                  );
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        ),
      );
      expect(preResolved, isNotNull);

      // 1. showFullContent: true 时忽略 preResolvedLayout，走展开态 QuillEditor。
      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(mediaStyle: NoteCardMediaStyle.thumbnail),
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
                width: 320,
                child: QuoteContent(
                  quote: quote,
                  style: const TextStyle(fontSize: 16, height: 1.5),
                  showFullContent: true,
                  availableWidth: 320,
                  preResolvedLayout: preResolved,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(quill.QuillEditor), findsOneWidget);

      // 2. availableWidth 缺失时忽略 preResolvedLayout，走 LayoutBuilder 局部测量。
      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(mediaStyle: NoteCardMediaStyle.thumbnail),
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
                width: 100,
                child: QuoteContent(
                  quote: quote,
                  style: const TextStyle(fontSize: 16, height: 1.5),
                  showFullContent: false,
                  preResolvedLayout: preResolved,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      // 100px 宽度窄于缩略图最小阈值，走 LayoutBuilder 后不画缩略图，证明未误用 320px 预解析结果。
      expect(find.byType(CollapsedMediaThumbnail), findsNothing);
    });
  });

  group('展开态与折叠态媒体预览交互', () {
    testWidgets('展开态富文本控制器保持只读且点击图片直接打开预览而非编辑菜单', (tester) async {
      final quote = Quote(
        id: 'expanded_image_readonly',
        content: '图片预览',
        date: '2025-01-01T00:00:00.000Z',
        editSource: 'fullscreen',
        deltaContent: jsonEncode([
          {
            'insert': {
              'image':
                  'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=',
            },
          },
          {'insert': '\n'},
        ]),
      );

      await tester.pumpWidget(
        buildTestApp(
          quote,
          showFullContent: true,
          needsExpansionOverride: true,
          contentWidth: 320,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final editor = tester.widget<quill.QuillEditor>(
        find.byType(quill.QuillEditor),
      );
      expect(editor.controller.readOnly, isTrue);

      await tester.tap(find.byType(Image).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(SimpleDialog), findsNothing);
      expect(find.byType(MotionPhotoPreviewPage), findsOneWidget);
    });

    testWidgets('展开态点击视频卡片弹出统一预览并定位到对应视频', (tester) async {
      final quote = Quote(
        id: 'expanded_video_preview',
        content: '图视频混合',
        date: '2025-01-01T00:00:00.000Z',
        editSource: 'fullscreen',
        deltaContent: jsonEncode([
          {
            'insert': {'image': 'https://example.com/photo.jpg'},
          },
          {'insert': '\n'},
          {
            'insert': {'video': '/nonexistent/clip.mp4'},
          },
          {'insert': '\n'},
        ]),
      );

      await tester.pumpWidget(
        buildTestApp(
          quote,
          showFullContent: true,
          needsExpansionOverride: true,
          contentWidth: 320,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(MediaPlayerWidget), findsOneWidget);
      await tester.tap(find.byType(MediaPlayerWidget));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final preview = tester.widget<MotionPhotoPreviewPage>(
        find.byType(MotionPhotoPreviewPage),
      );
      expect(preview.initialIndex, 1);
      expect(preview.items, const [
        PreviewMediaItem.image('https://example.com/photo.jpg'),
        PreviewMediaItem.video('/nonexistent/clip.mp4'),
      ]);
      expect(find.text('2 / 2'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets('折叠态纯视频缩略图点击能打开视频预览', (tester) async {
      final quote = Quote(
        id: 'collapsed_video_only',
        content: '纯视频笔记',
        date: '2025-01-01T00:00:00.000Z',
        editSource: 'fullscreen',
        deltaContent: jsonEncode([
          {
            'insert': {'video': '/nonexistent/only.mp4'},
          },
          {'insert': '\n'},
          {'insert': '视频说明\n'},
        ]),
      );

      await tester.pumpWidget(
        buildTestApp(quote, needsExpansionOverride: true, contentWidth: 320),
      );
      await tester.pump();

      await tester.tap(find.byType(CollapsedMediaThumbnail));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final preview = tester.widget<MotionPhotoPreviewPage>(
        find.byType(MotionPhotoPreviewPage),
      );
      expect(preview.items, const [
        PreviewMediaItem.video('/nonexistent/only.mp4'),
      ]);
      expect(preview.initialIndex, 0);
    });

    testWidgets('折叠态 inline 视频占位点击打开统一预览并定位到视频页', (tester) async {
      final mixedQuote = Quote(
        id: 'collapsed_inline_video',
        content: 'inline 视频',
        date: '2025-01-01T00:00:00.000Z',
        editSource: 'fullscreen',
        deltaContent: jsonEncode([
          {
            'insert': {'image': 'https://example.com/a.jpg'},
          },
          {'insert': '\n'},
          {
            'insert': {'video': '/nonexistent/inline.mp4'},
          },
          {'insert': '\n'},
        ]),
      );
      await tester.pumpWidget(
        buildTestApp(
          mixedQuote,
          needsExpansionOverride: true,
          contentWidth: 320,
          mediaStyle: NoteCardMediaStyle.inline,
        ),
      );
      await tester.pump();

      await tester.tap(find.byIcon(Icons.videocam_outlined));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final mixedPreview = tester.widget<MotionPhotoPreviewPage>(
        find.byType(MotionPhotoPreviewPage),
      );
      expect(mixedPreview.initialIndex, 1);
      expect(find.text('2 / 2'), findsOneWidget);
    });
  });
}
