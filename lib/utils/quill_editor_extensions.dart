import 'dart:io' show File;
import 'dart:typed_data' show Uint8List;

import 'package:file_selector/file_selector.dart' as desktop_selector;
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_quill/quill_delta.dart' show Delta;
import 'package:flutter_quill_extensions/flutter_quill_extensions.dart';
import 'package:gal/gal.dart' as gal;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../gen_l10n/app_localizations.dart';
import '../theme/theme_style.dart';
import '../utils/app_logger.dart';
import '../utils/delta_media_extractor.dart';
import '../utils/optimized_image_loader.dart';
import '../utils/optimized_image_loader_base.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/media_player_widget.dart';
import '../widgets/motion_photo_preview_page.dart';

/// 全局滚动状态信号，由 NoteListView 的 NotificationListener 写入。
/// _LazyQuillImage 通过读取此信号判断列表是否仍在 ballistic（惯性）滚动阶段，
/// 从而避免松手后图片立即解码与惯性帧竞争 raster 线程导致的卡顿。
final ValueNotifier<bool> isListScrolling = ValueNotifier<bool>(false);

/// 全局拖拽手势信号：ScrollStart(带 dragDetails)→true，ScrollEnd→false。
/// [isListScrolling] 依赖"32ms 内是否有滚动更新"，手指按住但暂停移动时会误判
/// 为已停止；冷 Quill 恢复队列若在此刻物化（单帧可达 20~100ms），用户继续拖动
/// 就会撞上。恢复队列必须同时等待两个信号都为 false。
final ValueNotifier<bool> isListDragActive = ValueNotifier<bool>(false);

/// Lightweight counters for correlating rich-text image loading with list
/// scroll jank. These counters are only read by developer performance logs.
///
/// `sync` 是这里最重要的一个指标：它统计有多少张图在**首帧就同步画出来**
/// （`wasSynchronouslyLoaded`），也就是命中了 `PaintingBinding.imageCache`。
/// `sync / complete` 偏低说明图片真的在被反复重解码；偏高则说明滑回来时看到的
/// 灰框来自别处，不是解码。
class QuillImageEmbedPerfStats {
  static int _startLoadCount = 0;
  static int _syncHitCount = 0;
  static int _frameCompleteCount = 0;
  static int _errorCount = 0;

  static void recordStartLoad() => _startLoadCount++;

  static void recordSyncHit() => _syncHitCount++;

  static void recordFrameComplete() => _frameCompleteCount++;

  static void recordError() => _errorCount++;

  static Map<String, int> snapshot() => {
        'start': _startLoadCount,
        'sync': _syncHitCount,
        'complete': _frameCompleteCount,
        'error': _errorCount,
      };

  static String compact({Map<String, int>? baseline}) {
    final stats = snapshot();
    final start = stats['start']!;
    final sync = stats['sync']!;
    final complete = stats['complete']!;
    final error = stats['error']!;

    return 'start=$start,sync=$sync,complete=$complete,error=$error'
        '${baseline == null ? '' : ',Δstart+${start - (baseline['start'] ?? 0)}'}'
        '${baseline == null ? '' : ',Δsync+${sync - (baseline['sync'] ?? 0)}'}'
        '${baseline == null ? '' : ',Δcomplete+${complete - (baseline['complete'] ?? 0)}'}'
        '${baseline == null ? '' : ',Δerror+${error - (baseline['error'] ?? 0)}'}';
  }
}

/// Quill编辑器扩展配置
/// 图片使用flutter_quill_extensions官方实现，视频和音频使用自定义MediaPlayerWidget
class QuillEditorExtensions {
  /// 获取编辑器的嵌入构建器
  static List<quill.EmbedBuilder> getEmbedBuilders({
    bool optimizedImages = true,
    bool? enableEditorMenu,
  }) {
    // 获取官方的builders作为基础
    final builders = kIsWeb
        ? FlutterQuillEmbeds.editorWebBuilders()
        : FlutterQuillEmbeds.editorBuilders();

    if (!kIsWeb) {
      // 非Web平台使用自定义的视频和音频构建器
      builders.removeWhere(
        (builder) => builder.key == 'video' || builder.key == 'audio',
      );
      builders.add(_CustomVideoEmbedBuilder());
      builders.add(_CustomAudioEmbedBuilder());
    }

    if (optimizedImages) {
      builders.removeWhere((builder) => builder.key == 'image');
      builders.add(
        _OptimizedImageEmbedBuilder(enableEditorMenu: enableEditorMenu),
      );
    }

    return builders;
  }

  /// 获取工具栏的嵌入按钮构建器
  static List<quill.EmbedButtonBuilder> getToolbarBuilders() {
    return FlutterQuillEmbeds.toolbarButtons();
  }
}

/// quill 段落基准样式的**唯一**纠正入口。
///
/// `DefaultStyles.getInstance` 的 baseStyle 是从 `DefaultTextStyle` 拷的
/// （它在 `QuillEditor` 自己的 context 上取，所以颜色、字体族确实跟着主题走），
/// 但 `fontSize` 和 `height` 被硬写成 16 / 1.15。
/// 1.15 对中文正文太挤，换成衬线体之后尤其闷；16 则在衬线风格把正文放大到 17
/// （[ThemeStyleForm.readingFontScale]）之后跟纯文本笔记对不上。
///
/// 纠正的时候**不能照抄那条取法**：调用点往往在 `Material` 外面，那里的
/// `DefaultTextStyle` 是 `MaterialApp` 的报警样式。见 [paragraphStyle]。
///
/// 两个用到 `QuillEditor` 的地方——笔记卡片正文和全屏编辑器——必须按同一套令牌
/// 纠正，否则「写的时候」和「读的时候」行距不一样。规则因此放在这里一处。
class QuillThemeTypography {
  /// 标题字号，取值与 `flutter_quill` 的 `DefaultStyles` 一致。
  ///
  /// **折叠预览和展开态必须从这一处取**：同一条笔记折叠时走 `Text.rich`、展开后
  /// 走 `QuillEditor`，两边各写一份字面量的话，改了一处就会在展开的那一刻看见
  /// 标题跳一下。quill 那边是绝对值、不随主题正文字号缩放，这里照搬。
  static const double headerFontSize1 = 34.0;
  static const double headerFontSize2 = 30.0;
  static const double headerFontSize3 = 24.0;

  /// 1~3 级标题的字号；超出范围按 3 级处理。
  static double headerFontSize(int level) => switch (level) {
        1 => headerFontSize1,
        2 => headerFontSize2,
        _ => headerFontSize3,
      };

  /// [base] 是调用方已有的正文样式（卡片会传 `bodyLarge` + 笔记颜色）。
  ///
  /// 基准**一律取 `textTheme.bodyLarge`，绝不取 [DefaultTextStyle]**。后者在
  /// `Material` 之上根本不是正文样式：`MaterialApp` 会在 `Navigator` 外面铺一份
  /// 「你还没设过样式」的报警样式（红色 `0xD0FF0000`、`bold`、`monospace`、48px、
  /// 黄色双下划线），只有落进 `Material` 内部才会被换成真正的正文样式。页面级的
  /// `build(context)`（全屏编辑器就是在 `Scaffold` 外面调的）拿到的正是那一份，
  /// 于是整篇正文渲染成红色粗体等宽字——[decoration] 被清掉后连黄下划线这个
  /// 破绽都没了。规则本来也是「富文本正文 = `bodyLarge`」，直接从主题取既消掉
  /// 这个坑，也不再受调用点在树里深浅的影响。
  ///
  /// `decoration` 仍要显式清掉：[base] 自己可能带下划线。
  ///
  /// `color` 必须给全：`TextLine` 用的是 `RichText`，它不继承 `DefaultTextStyle`，
  /// 段落样式整体替换后缺 color 会在暗色模式下渲染成黑字。
  static TextStyle paragraphStyle(BuildContext context, {TextStyle? base}) {
    final theme = Theme.of(context);
    final bodyLarge = theme.textTheme.bodyLarge;
    final resolved = (bodyLarge ?? const TextStyle()).merge(base);
    return resolved.copyWith(
      fontSize: base?.fontSize ?? bodyLarge?.fontSize ?? 16,
      height: base?.height ?? bodyLarge?.height ?? 1.15,
      color: resolved.color ?? theme.colorScheme.onSurface,
      decoration: TextDecoration.none,
    );
  }

  /// 当前平台跑不跑 Android 那套黑体减重。
  ///
  /// 用 [defaultTargetPlatform] 而不是 `Platform.isAndroid`：这个文件要能在 web
  /// 上编译，`dart:io` 进不来。两者在真机上等价。
  static bool get androidWeightCompensationApplies =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// 用户在正文里标的加粗，在当前风格 + 当前平台下该用的字重。
  ///
  /// **所有渲染富文本的地方都从这里取**：折叠预览排的是 `Text.rich`、展开态走
  /// `QuillEditor`、全屏编辑器又是另一个 `QuillEditor`，三条路各写各的字面量，
  /// 同一段加粗就会在展开的那一刻变一次粗细。
  static FontWeight boldWeight(BuildContext context) =>
      AppTypographyTokens.of(context)
          .emphasisWeight(compensated: androidWeightCompensationApplies);

  /// 只替换段落样式与加粗字重、其余沿用 quill 默认的 [quill.DefaultStyles]。
  ///
  /// 卡片正文那条路还要额外处理标题降档，所以自己拼 `DefaultStyles`；
  /// 编辑器只需要这两项。
  ///
  /// [boldWeight] 传 null 表示沿用 quill 自己的 w700。**能给就给**：正文字重被
  /// 令牌抬高（衬线 w500）或压低（Android 黑体 350）之后，钉死的 w700 与正文的
  /// 差就不再是 M3 的 300 档，衬线下「标过加粗」几乎看不出来。规则见
  /// [ThemeStyleForm.emphasisWeight]。
  static quill.DefaultStyles paragraphOnly(
    TextStyle paragraphStyle, {
    FontWeight? boldWeight,
  }) {
    return quill.DefaultStyles(
      paragraph: quill.DefaultTextBlockStyle(
        paragraphStyle,
        const quill.HorizontalSpacing(0, 0),
        quill.VerticalSpacing.zero,
        quill.VerticalSpacing.zero,
        null,
      ),
      bold: boldWeight == null ? null : TextStyle(fontWeight: boldWeight),
    );
  }
}

String _extractEmbedSource(dynamic data) {
  if (data is String) {
    return data;
  }
  if (data is Map) {
    return data['source']?.toString() ??
        data['image']?.toString() ??
        data['video']?.toString() ??
        '';
  }
  return data?.toString() ?? '';
}

/// 自定义视频嵌入构建器
class _CustomVideoEmbedBuilder extends quill.EmbedBuilder {
  @override
  String get key => 'video';

  @override
  Widget build(BuildContext context, quill.EmbedContext embedContext) {
    final videoUrl = _extractEmbedSource(embedContext.node.value.data).trim();
    if (videoUrl.isEmpty) {
      return const SizedBox.shrink();
    }

    final controller = embedContext.controller;
    final node = embedContext.node;
    final onVideoTap = embedContext.readOnly
        ? () {
            final selection = resolveQuillPreviewMediaSelection(
              controller.document,
              fallbackKind: DeltaMediaKind.video,
              fallbackSource: videoUrl,
              targetDocumentOffset: node.documentOffset,
            );
            if (selection.items.isEmpty) {
              return;
            }
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => MotionPhotoPreviewPage(
                  items: selection.items,
                  initialIndex: selection.initialIndex,
                ),
              ),
            );
          }
        : null;

    return RepaintBoundary(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 8.0),
        child: MediaPlayerWidget(
          filePath: videoUrl,
          mediaType: MediaType.video,
          width: MediaQuery.of(context).size.width * 0.9,
          height: 200,
          onVideoTap: onVideoTap,
        ),
      ),
    );
  }
}

/// 自定义音频嵌入构建器
class _CustomAudioEmbedBuilder extends quill.EmbedBuilder {
  @override
  String get key => 'audio';

  @override
  Widget build(BuildContext context, quill.EmbedContext embedContext) {
    final audioUrl = embedContext.node.value.data as String;

    return RepaintBoundary(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 8.0),
        child: MediaPlayerWidget(
          filePath: audioUrl,
          mediaType: MediaType.audio,
          width: MediaQuery.of(context).size.width * 0.9,
          height: 120,
        ),
      ),
    );
  }
}

/// 从只读 Quill 文档中按出现顺序提取全部图片地址，并精确定位目标节点的初始索引。
///
/// 通过累加 op 字符偏移量匹配 [targetDocumentOffset]，即使同一条笔记插入了两张
/// 相同 URL 的图片，也能准确落到用户点击的那一张。
@visibleForTesting
({List<String> imageUrls, int initialIndex}) resolveQuillGallerySelection(
  quill.Document document, {
  required String fallbackSource,
  int? targetDocumentOffset,
}) {
  final images = <String>[];
  int? matchedByOffset;
  int offset = 0;

  for (final op in document.toDelta().toList()) {
    final ref = readDeltaMediaEmbed(op.data);
    if (ref != null && ref.kind == DeltaMediaKind.image) {
      final source = ref.source;
      if (source != null && source.isNotEmpty) {
        if (targetDocumentOffset != null && offset == targetDocumentOffset) {
          matchedByOffset = images.length;
        }
        images.add(source);
      }
    }
    offset += op.length ?? 1;
  }

  if (images.isEmpty) {
    return (
      imageUrls:
          fallbackSource.isEmpty ? const <String>[] : <String>[fallbackSource],
      initialIndex: 0,
    );
  }

  if (matchedByOffset != null) {
    return (imageUrls: images, initialIndex: matchedByOffset);
  }

  final fallbackIndex = images.indexOf(fallbackSource);
  if (fallbackIndex >= 0) {
    return (imageUrls: images, initialIndex: fallbackIndex);
  }

  return (
    imageUrls: fallbackSource.isEmpty ? images : <String>[fallbackSource],
    initialIndex: 0,
  );
}

/// 从只读 Quill 文档中按出现顺序提取全部图片与视频条目，并精确定位目标节点的初始索引。
///
/// 通过累加 op 字符偏移量匹配 [targetDocumentOffset]，即使同一条笔记插入了两个
/// 相同 URL 的媒体，也能准确落到用户点击的那一项。
@visibleForTesting
({List<PreviewMediaItem> items, int initialIndex})
    resolveQuillPreviewMediaSelection(
  quill.Document document, {
  required DeltaMediaKind fallbackKind,
  required String fallbackSource,
  int? targetDocumentOffset,
}) {
  final items = <PreviewMediaItem>[];
  int? matchedByOffset;
  int offset = 0;

  for (final op in document.toDelta().toList()) {
    final ref = readDeltaMediaEmbed(op.data);
    if (ref != null && ref.kind != DeltaMediaKind.audio) {
      final source = ref.source?.trim();
      if (source != null && source.isNotEmpty) {
        if (targetDocumentOffset != null && offset == targetDocumentOffset) {
          matchedByOffset = items.length;
        }
        items.add(PreviewMediaItem(kind: ref.kind, source: source));
      }
    }
    offset += op.length ?? 1;
  }

  final normalizedFallbackSource = fallbackSource.trim();
  final canFallback = fallbackKind != DeltaMediaKind.audio &&
      normalizedFallbackSource.isNotEmpty;

  if (items.isEmpty) {
    return (
      items: canFallback
          ? <PreviewMediaItem>[
              PreviewMediaItem(
                kind: fallbackKind,
                source: normalizedFallbackSource,
              ),
            ]
          : const <PreviewMediaItem>[],
      initialIndex: 0,
    );
  }

  if (matchedByOffset != null) {
    return (items: items, initialIndex: matchedByOffset);
  }

  if (canFallback) {
    final fallbackIndex = items.indexWhere(
      (item) =>
          item.kind == fallbackKind && item.source == normalizedFallbackSource,
    );
    if (fallbackIndex >= 0) {
      return (items: items, initialIndex: fallbackIndex);
    }
    return (
      items: <PreviewMediaItem>[
        PreviewMediaItem(kind: fallbackKind, source: normalizedFallbackSource),
      ],
      initialIndex: 0,
    );
  }

  return (items: items, initialIndex: 0);
}

class _OptimizedImageEmbedBuilder extends quill.EmbedBuilder {
  _OptimizedImageEmbedBuilder({this.enableEditorMenu});

  /// 是否启用编辑器交互操作菜单（调整大小、复制、删除、保存等）。
  ///
  /// 若为 null，则根据 [quill.EmbedContext.readOnly] 自动判定：
  /// - 编辑态（`!embedContext.readOnly`）：使用配置了优化解码器的官方图片构建器，
  ///   保留点击弹出操作菜单（调整大小、复制、删除、保存），同时享有尺寸解码上限与重绘隔离；
  /// - 只读态（`embedContext.readOnly`）：使用 [_LazyQuillImage]，
  ///   优化卡片列表滚动并支持动态照片/大图全屏预览。
  final bool? enableEditorMenu;

  @override
  String get key => 'image';

  @override
  Widget build(BuildContext context, quill.EmbedContext embedContext) {
    final bool isEditable = enableEditorMenu ?? !embedContext.readOnly;
    final dynamic data = embedContext.node.value.data;
    final String source = _extractEmbedSource(data).trim();

    if (source.isEmpty) {
      logDebug('富文本图片数据为空，跳过渲染', source: 'OptimizedImageEmbed');
      return const SizedBox.shrink();
    }

    final controller = embedContext.controller;
    final node = embedContext.node;

    if (isEditable) {
      final imageEmbedBuilder = QuillEditorImageEmbedBuilder(
        config: QuillEditorImageEmbedConfig(
          imageProviderBuilder: (context, imageUrl) {
            final mediaQuery = MediaQuery.of(context);
            final double screenWidth = mediaQuery.size.width;
            final double devicePixelRatio = mediaQuery.devicePixelRatio.clamp(
              1.0,
              _LazyQuillImageState._previewMaxPixelRatio,
            );
            final double fallbackWidth =
                (screenWidth.isFinite && screenWidth > 0)
                    ? screenWidth - 32
                    : 360.0;
            final int? targetCacheWidth = decodeSizeFor(
              fallbackWidth,
              devicePixelRatio,
            );
            final int? decodePixelBudgetHeight = decodeHeightBudget(
              targetCacheWidth,
            );
            return createOptimizedImageProvider(
              imageUrl,
              cacheWidth: targetCacheWidth,
              cacheHeight: decodePixelBudgetHeight,
            );
          },
          // 使用自定义操作菜单：保留调整大小/复制/删除/保存，同时将「缩放」
          // 统一路由至 MotionPhotoPreviewPage（高清解码 + 实况按钮 + 多图滑动）。
          onImageClicked: (_) {
            showDialog<void>(
              context: context,
              builder: (_) => _EditorImageOptionsDialog(
                hostContext: context,
                controller: controller,
                node: node,
                rawSource: source,
                readOnly: embedContext.readOnly,
              ),
            );
          },
        ),
      );

      return RepaintBoundary(
        child: imageEmbedBuilder.build(context, embedContext),
      );
    }

    final double? specifiedWidth = _readNodeDimension(
      node,
      'width',
      quill.Attribute.width,
    );
    final double? specifiedHeight = _readNodeDimension(
      node,
      'height',
      quill.Attribute.height,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8.0),
      child: _LazyQuillImage(
        source: source,
        specifiedWidth: specifiedWidth,
        specifiedHeight: specifiedHeight,
        uniqueId: node.hashCode,
        mediaGalleryResolver: () => resolveQuillPreviewMediaSelection(
          controller.document,
          fallbackKind: DeltaMediaKind.image,
          fallbackSource: source,
          targetDocumentOffset: node.documentOffset,
        ),
      ),
    );
  }
}

class _LazyQuillImage extends StatefulWidget {
  const _LazyQuillImage({
    required this.source,
    required this.uniqueId,
    this.specifiedWidth,
    this.specifiedHeight,
    this.mediaGalleryResolver,
  });

  final String source;
  final int uniqueId;
  final double? specifiedWidth;
  final double? specifiedHeight;
  final ({List<PreviewMediaItem> items, int initialIndex}) Function()?
      mediaGalleryResolver;

  @override
  State<_LazyQuillImage> createState() => _LazyQuillImageState();
}

class _LazyQuillImageState extends State<_LazyQuillImage>
    with AutomaticKeepAliveClientMixin {
  /// 笔记卡片与编辑器内预览图的解码倍率上限。
  ///
  /// 这条路径服务笔记卡片与全屏编辑器（点开的大图预览页不传解码上限，
  /// 拿全分辨率），在富文本视图中只需要满足常规查看与滚动的清晰度。
  ///
  /// 按屏幕最高精度（dpr 3）解码，单张常规照片就要 2.8MB，二十几张即可占满
  /// Flutter 默认 100MB 的图片缓存；之后每次上下滑都在淘汰和重新解码，
  /// 正是滑过图片时卡顿的来源。降到 2 倍后单张约 1.2MB，占用降到三分之一，
  /// 常规滚动不再触发淘汰。
  ///
  /// 注意这个上限只是封顶：真实倍率仍取设备的 devicePixelRatio，
  /// 低分屏机型本来就低于 2，画质按屏幕自适应这件事没有变。
  static const double _previewMaxPixelRatio = 2.0;

  bool _hasError = false;

  /// 首帧是否已记过一次统计。只用于开发者性能日志，不参与渲染，
  /// 所以不走 `setState`——每张图片一次 `setState` 就是一次滚动帧内的额外重建。
  bool _frameRecorded = false;

  /// `ImageProvider` 按 `(source, cacheWidth, cacheHeight)` 记忆化。
  ///
  /// [build] 跑在 `LayoutBuilder` 里，每帧都会执行；provider 本身的 `==` 虽然稳定
  /// （`ResizeImage` / `FileImage` 都按值比较），但没必要每帧重新分配对象再算一次
  /// 缓存键。
  ImageProvider? _provider;
  String? _providerSource;
  int? _providerCacheWidth;
  int? _providerCacheHeight;

  @override
  bool get wantKeepAlive => true;

  @override
  void didUpdateWidget(covariant _LazyQuillImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      _hasError = false;
      _frameRecorded = false;
      _provider = null;
      _providerSource = null;
      _providerCacheWidth = null;
      _providerCacheHeight = null;
    }
  }

  /// **不要**在这里重新引入"滚动时先别加载"的门控。
  ///
  /// `Image` 内部已经把 provider 包了一层 `ScrollAwareImageProvider`，它的
  /// `resolveStreamForKey` 是：
  ///
  /// ```
  /// if (stream.completer != null || imageCache.containsKey(key)) → 立即解析
  /// else if (Scrollable.recommendDeferredLoadingForContext(ctx)) → 延到下一帧
  /// else → 立即解析
  /// ```
  ///
  /// 即「快速滚动时延迟解码，但缓存命中永不延迟」这件事 Flutter 本来就做对了，
  /// 命中时在同一帧同步完成、`wasSynchronouslyLoaded == true`、零闪烁。
  ///
  /// 历史实现在 `Image` **被创建之前**加了一道 `_shouldLoad` 门控（postFrame +
  /// 80~120ms Timer），对命中和未命中一视同仁地砍掉一帧加百来毫秒——"滑回来又变灰"
  /// 大多不是真的重解码，而是这道门控自己造出来的。它还配了一个 `_loadedSources`
  /// 影子集合去猜缓存状态，和真实的 `imageCache` 会各自失效、互相说谎。
  ImageProvider? _resolveProvider(int? cacheWidth, int? cacheHeight) {
    // 命中条件**不能**带上 `_provider != null`：source 非法时
    // createOptimizedImageProvider 返回 null，带上这个条件就永远命不中，
    // 每一帧都要重新解析一次来源。已存的三个字段本身就足以标识缓存键。
    if (_providerSource == widget.source &&
        _providerCacheWidth == cacheWidth &&
        _providerCacheHeight == cacheHeight) {
      return _provider;
    }

    final provider = createOptimizedImageProvider(
      widget.source,
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
    );
    _provider = provider;
    _providerSource = widget.source;
    _providerCacheWidth = cacheWidth;
    _providerCacheHeight = cacheHeight;
    // 换了缓存键就是一次新的加载，首帧统计要重新记一次，
    // 否则布局宽度变化后的那次解析在 sync/complete 里查无此人。
    _frameRecorded = false;
    if (provider != null) {
      QuillImageEmbedPerfStats.recordStartLoad();
    }
    return provider;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final mediaQuery = MediaQuery.of(context);
        final double screenWidth = mediaQuery.size.width;

        double fallbackWidth;
        if (constraints.hasBoundedWidth &&
            constraints.maxWidth.isFinite &&
            constraints.maxWidth > 0) {
          fallbackWidth = constraints.maxWidth;
        } else if (screenWidth.isFinite && screenWidth > 0) {
          fallbackWidth = screenWidth - 32;
        } else {
          fallbackWidth = 360;
        }

        if (!fallbackWidth.isFinite || fallbackWidth <= 0) {
          fallbackWidth = 360;
        }

        if (fallbackWidth < 120) {
          fallbackWidth = screenWidth * 0.9;
        }

        final double displayWidth = _resolveWidth(fallbackWidth);

        final double devicePixelRatio = mediaQuery.devicePixelRatio.clamp(
          1.0,
          _previewMaxPixelRatio,
        );
        // 只按显示宽度封顶，**不要**再给高度单独封顶。
        // 等比缩放不是裁剪：给长图加高度上限会把解码宽度一起压下去，而卡片
        // 仍按完整宽度显示，结果是整张图（包括当前可见的那一截）被放大变糊。
        // 长图的内存占用只能靠宽度这一个维度控制。
        final int? targetCacheWidth = decodeSizeFor(
          displayWidth,
          devicePixelRatio,
        );
        // 唯一的高度约束是总像素预算这条防炸保险：只给宽度封顶时高度按原图
        // 比例展开，1080×100000 这种超长拼接图会解成上千万像素直接压垮进程。
        // 常规照片和长截图都在预算之内，不会被它改变尺寸（fit 策略只在超框时
        // 才缩放），因此不会重新引入长图变糊的问题。
        final int? decodePixelBudgetHeight = decodeHeightBudget(
          targetCacheWidth,
        );

        return RepaintBoundary(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: displayWidth),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(
                AppShapeTokens.of(context).cardRadius,
              ),
              child: _buildImageContent(
                context,
                displayWidth,
                targetCacheWidth,
                decodePixelBudgetHeight,
              ),
            ),
          ),
        );
      },
    );
  }

  double _resolveWidth(double fallbackWidth) {
    final double? specified = widget.specifiedWidth;
    if (specified != null && specified > 0) {
      return specified.clamp(80.0, fallbackWidth);
    }
    return fallbackWidth;
  }

  Widget _buildImageContent(
    BuildContext context,
    double width,
    int? cacheWidth,
    int? cacheHeight,
  ) {
    if (_hasError) {
      return _buildErrorPlaceholder(context, width);
    }

    final provider = _resolveProvider(cacheWidth, cacheHeight);

    if (provider == null) {
      logDebug(
        '图片Provider创建失败: ${widget.source}',
        source: 'OptimizedImageEmbed',
      );
      return _buildErrorPlaceholder(context, width);
    }

    return Semantics(
      button: true,
      label: AppLocalizations.of(context).viewImage,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _openImagePreview(context),
        child: Image(
          image: provider,
          width: width,
          fit: BoxFit.contain,
          // 解码尺寸已按 displayWidth × devicePixelRatio 匹配显示尺寸
          // （见 decodeDimensionFor），绘制时基本是 1:1 采样，medium 的
          // mipmap 生成属于纯浪费：多一份 GPU 内存和一趟缩略链构建，
          // 画面却和 low 没有区别。
          filterQuality: FilterQuality.low,
          isAntiAlias: true,
          gaplessPlayback: true,
          frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
            // 缓存命中：provider 在同一帧就解析完了，直接交出 child。
            // 这里**不能**插入任何过渡包装——插一层就等于把"零闪烁"重新变成
            // "闪一下"。
            if (wasSynchronouslyLoaded) {
              if (!_frameRecorded) {
                _frameRecorded = true;
                QuillImageEmbedPerfStats.recordSyncHit();
                QuillImageEmbedPerfStats.recordFrameComplete();
              }
              return child;
            }

            if (frame == null) {
              return _buildImagePlaceholder(context, width);
            }

            if (!_frameRecorded) {
              _frameRecorded = true;
              QuillImageEmbedPerfStats.recordFrameComplete();
            }

            // 冷加载才淡入，而且只淡这一次：`TweenAnimationBuilder` 在挂载时跑完
            // 0→1 就停在 1，之后 `Opacity` 的 alpha 为 255，`RenderOpacity.paint`
            // 直接透传子节点，不留常驻图层。
            return _FadeInOnce(child: child);
          },
          errorBuilder: (context, error, stackTrace) {
            logError(
              '图片加载失败: ${widget.source}',
              error: error,
              stackTrace: stackTrace,
              source: 'OptimizedImageEmbed',
            );

            if (!_hasError && mounted) {
              QuillImageEmbedPerfStats.recordError();
              // 回调是异步的，期间这张图可能已经被换掉。不校验的话，旧请求的
              // 失败会把新图永久钉在错误占位上。
              //
              // 只比 source 不够：布局宽度或 dpr 变化时 source 不变、provider 却
              // 换了新的，旧 provider 的失败照样会污染新解码。连身份一起比。
              final failedSource = widget.source;
              final failedProvider = provider;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted &&
                    widget.source == failedSource &&
                    identical(_provider, failedProvider)) {
                  setState(() {
                    _hasError = true;
                  });
                }
              });
            }

            return _buildErrorPlaceholder(context, width);
          },
        ),
      ),
    );
  }

  Future<void> _openImagePreview(BuildContext context) async {
    if (!mounted) {
      return;
    }

    final selection = widget.mediaGalleryResolver?.call();
    final items = selection != null && selection.items.isNotEmpty
        ? selection.items
        : <PreviewMediaItem>[PreviewMediaItem.image(widget.source)];
    final initialIndex = selection != null && selection.items.isNotEmpty
        ? selection.initialIndex
        : 0;

    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MotionPhotoPreviewPage(
          items: items,
          initialIndex: initialIndex,
        ),
      ),
    );
  }

  Widget _buildImagePlaceholder(BuildContext context, double width) {
    final theme = Theme.of(context);
    return Container(
      width: width,
      constraints: const BoxConstraints(minHeight: 80),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHigh.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(
          AppShapeTokens.of(context).cardRadius,
        ),
      ),
      alignment: Alignment.center,
      child: Icon(
        Icons.image_outlined,
        color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
        size: 32,
      ),
    );
  }

  Widget _buildErrorPlaceholder(BuildContext context, double width) {
    final theme = Theme.of(context);
    return Container(
      width: width,
      constraints: const BoxConstraints(minHeight: 120),
      color: theme.colorScheme.errorContainer.withValues(alpha: 0.4),
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.broken_image_outlined,
            color: theme.colorScheme.error,
            size: 28,
          ),
          const SizedBox(height: 4),
          Text(
            AppLocalizations.of(context).imageLoadFailed,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ],
      ),
    );
  }
}

/// 挂载时播一次 0→1 淡入，之后永久停在 1。
///
/// 停在 1 之后 `Opacity` 的 alpha 是 255，`RenderOpacity.paint` 会直接
/// `context.paintChild(...)` 透传，`alwaysNeedsCompositing` 也为 false，
/// 所以不会给每张图留一个常驻的 `OpacityLayer`。
class _FadeInOnce extends StatelessWidget {
  const _FadeInOnce({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      builder: (context, value, child) => Opacity(opacity: value, child: child),
      child: child,
    );
  }
}

/// 替换 Quill 图片 `style` 属性字符串中的 `width` / `height` 项，保留其余样式。
@visibleForTesting
String replaceImageStyleDimensions(
  String rawStyle, {
  required double width,
  required double height,
}) {
  final kept = <String>[];
  for (final entry in rawStyle.split(';')) {
    final trimmed = entry.trim();
    if (trimmed.isEmpty) continue;
    final colonIndex = trimmed.indexOf(':');
    if (colonIndex <= 0) {
      kept.add(trimmed);
      continue;
    }
    final key = trimmed.substring(0, colonIndex).trim().toLowerCase();
    if (key == 'width' || key == 'height') continue;
    kept.add(trimmed);
  }
  kept.add('width: ${width.round()}');
  kept.add('height: ${height.round()}');
  return '${kept.join('; ')};';
}

double? _parseStyleDimension(String rawStyle, String targetKey) {
  for (final entry in rawStyle.split(';')) {
    final parts = entry.split(':');
    if (parts.length != 2) continue;
    if (parts[0].trim().toLowerCase() == targetKey) {
      final sanitized = parts[1].replaceAll('px', '').trim();
      return double.tryParse(sanitized);
    }
  }
  return null;
}

double? _parseRawDimension(dynamic rawValue) {
  if (rawValue == null) return null;
  if (rawValue is num) return rawValue.toDouble();
  if (rawValue is String) {
    return double.tryParse(rawValue.replaceAll('px', '').trim());
  }
  return null;
}

const Duration _remoteImageSaveTimeout = Duration(seconds: 30);

@visibleForTesting
String resolveImageFileExtension({
  String? localPath,
  String? source,
  String? contentType,
}) {
  if (localPath != null && localPath.isNotEmpty) {
    final ext = p.extension(localPath).replaceFirst('.', '').toLowerCase();
    if (ext.isNotEmpty) return ext;
  }

  final mimeExt = _extensionFromMimeType(contentType);
  if (mimeExt != null) return mimeExt;

  if (source != null && source.isNotEmpty) {
    final trimmed = source.trim();
    if (isDataUrl(trimmed)) {
      final commaIdx = trimmed.indexOf(',');
      if (commaIdx > 5) {
        final mime = trimmed.substring(5, commaIdx).split(';').first;
        final dataExt = _extensionFromMimeType(mime);
        if (dataExt != null) return dataExt;
      }
    } else {
      final uri = Uri.tryParse(trimmed);
      final path = uri?.path ?? trimmed;
      final ext = p.extension(path).replaceFirst('.', '').toLowerCase();
      if (ext.isNotEmpty) return ext;
    }
  }

  return 'png';
}

String? _extensionFromMimeType(String? contentType) {
  if (contentType == null || contentType.isEmpty) return null;
  final mime = contentType.split(';').first.trim().toLowerCase();
  return switch (mime) {
    'image/jpeg' || 'image/jpg' => 'jpg',
    'image/png' => 'png',
    'image/webp' => 'webp',
    'image/gif' => 'gif',
    'image/bmp' => 'bmp',
    'image/heic' => 'heic',
    'image/heif' => 'heif',
    'image/avif' => 'avif',
    'image/svg+xml' => 'svg',
    _ => null,
  };
}

double? _readNodeDimension(
  quill.Embed node,
  String key,
  quill.Attribute attribute,
) {
  final rawStyle = node.style.attributes[quill.Attribute.style.key]?.value;
  if (rawStyle is String) {
    final styleValue = _parseStyleDimension(rawStyle, key);
    if (styleValue != null && styleValue > 0) {
      return styleValue;
    }
  }
  return _parseRawDimension(node.style.attributes[attribute.key]?.value);
}

/// 编辑态图片操作菜单：保留调整大小、复制、删除、保存能力，并将「缩放」
/// 统一跳转到 [MotionPhotoPreviewPage]（与笔记列表保持一致的清晰度与实况体验）。
class _EditorImageOptionsDialog extends StatelessWidget {
  const _EditorImageOptionsDialog({
    required this.hostContext,
    required this.controller,
    required this.node,
    required this.rawSource,
    required this.readOnly,
  });

  final BuildContext hostContext;
  final quill.QuillController controller;
  final quill.Embed node;
  final String rawSource;
  final bool readOnly;

  String _currentStyleString() {
    final value = node.style.attributes[quill.Attribute.style.key]?.value;
    return value is String ? value : '';
  }

  double? _currentDimension(String key, quill.Attribute attribute) =>
      _readNodeDimension(node, key, attribute);

  Future<void> _saveImage(
    BuildContext dialogContext,
    quill.FlutterQuillLocalizations quillLoc,
    AppLocalizations l10n,
  ) async {
    Navigator.of(dialogContext).pop();
    try {
      // 先解码内联图片（含裸 base64 与 data URI），避免裸 base64 被误判为本地文件路径。
      final inlineBytes = tryDecodeAnyImageBytes(rawSource);
      final localPath = inlineBytes == null
          ? resolveMotionPhotoLocalFilePath(rawSource)
          : null;
      final isMobile = defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS;

      if (isMobile) {
        final hasAccess = await gal.Gal.hasAccess();
        if (!hasAccess && !await gal.Gal.requestAccess()) {
          if (hostContext.mounted) {
            AppSnackBar.warning(
                hostContext, quillLoc.saveImagePermissionDenied);
          }
          return;
        }

        if (localPath != null) {
          final file = File(localPath);
          if (!await file.exists()) {
            if (hostContext.mounted) {
              AppSnackBar.error(
                hostContext,
                quillLoc.errorUnexpectedSavingImage,
              );
            }
            return;
          }
          await gal.Gal.putImage(localPath);
        } else {
          final payload = await _loadImagePayload(
            rawSource,
            predecodedInlineBytes: inlineBytes,
            resolvedLocalPath: localPath,
          );
          if (payload == null) {
            if (hostContext.mounted) {
              AppSnackBar.error(
                hostContext,
                quillLoc.errorUnexpectedSavingImage,
              );
            }
            return;
          }
          final name = 'thoughtecho_${DateTime.now().millisecondsSinceEpoch}';
          await gal.Gal.putImageBytes(payload.bytes, name: name);
        }

        if (hostContext.mounted) {
          AppSnackBar.success(hostContext, quillLoc.successImageSavedGallery);
        }
        return;
      }

      final payload = await _loadImagePayload(
        rawSource,
        predecodedInlineBytes: inlineBytes,
        resolvedLocalPath: localPath,
      );
      if (payload == null) {
        if (hostContext.mounted) {
          AppSnackBar.error(hostContext, quillLoc.errorUnexpectedSavingImage);
        }
        return;
      }

      final ext = resolveImageFileExtension(
        localPath: localPath,
        source: rawSource,
        contentType: payload.contentType,
      );
      final suggestedName =
          'thoughtecho_${DateTime.now().millisecondsSinceEpoch}.$ext';
      final saveLocation = await desktop_selector.getSaveLocation(
        suggestedName: suggestedName,
      );
      if (saveLocation == null) return;

      await File(saveLocation.path).writeAsBytes(payload.bytes, flush: true);
      if (hostContext.mounted) {
        AppSnackBar.success(hostContext, quillLoc.successImageSaved);
      }
    } catch (e, stackTrace) {
      logError(
        '保存编辑器图片失败',
        error: e,
        stackTrace: stackTrace,
        source: 'OptimizedImageEmbed',
      );
      if (hostContext.mounted) {
        AppSnackBar.error(hostContext, l10n.saveFailed(e.toString()));
      }
    }
  }

  Future<({Uint8List bytes, String? contentType})?> _loadImagePayload(
    String source, {
    Uint8List? predecodedInlineBytes,
    String? resolvedLocalPath,
  }) async {
    final inlineBytes = predecodedInlineBytes ?? tryDecodeAnyImageBytes(source);
    if (inlineBytes != null) {
      return (bytes: inlineBytes, contentType: null);
    }

    final localPath =
        resolvedLocalPath ?? resolveMotionPhotoLocalFilePath(source);
    if (localPath != null) {
      final file = File(localPath);
      if (await file.exists()) {
        return (bytes: await file.readAsBytes(), contentType: null);
      }
      return null;
    }

    final uri = Uri.tryParse(source);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      final response = await http.get(uri).timeout(_remoteImageSaveTimeout);
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return (
          bytes: response.bodyBytes,
          contentType: response.headers['content-type'],
        );
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final quillLoc = quill.FlutterQuillLocalizations.of(context)!;

    return Padding(
      padding: const EdgeInsets.fromLTRB(50, 0, 50, 0),
      child: SimpleDialog(
        title: Text(quillLoc.image),
        children: [
          if (!readOnly)
            ListTile(
              leading: const Icon(Icons.settings_outlined),
              title: Text(quillLoc.resize),
              onTap: () {
                final initialWidth = _currentDimension(
                  'width',
                  quill.Attribute.width,
                );
                final initialHeight = _currentDimension(
                  'height',
                  quill.Attribute.height,
                );
                final existingStyle = _currentStyleString();
                final embedOffset = node.documentOffset;
                Navigator.of(context).pop();
                if (!hostContext.mounted) return;
                showModalBottomSheet<void>(
                  context: hostContext,
                  backgroundColor: theme.colorScheme.surface,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.vertical(
                      top: Radius.circular(
                        AppShapeTokens.of(hostContext).dialogRadius,
                      ),
                    ),
                  ),
                  builder: (sheetContext) => _EditorImageResizeSheet(
                    initialWidth: initialWidth,
                    initialHeight: initialHeight,
                    onApply: (width, height) {
                      final roundedWidth = width.round().toString();
                      final roundedHeight = height.round().toString();
                      final updatedStyle = replaceImageStyleDimensions(
                        existingStyle,
                        width: width,
                        height: height,
                      );
                      final delta = Delta()
                        ..retain(embedOffset)
                        ..retain(1, {
                          quill.Attribute.style.key: updatedStyle,
                          quill.Attribute.width.key: roundedWidth,
                          quill.Attribute.height.key: roundedHeight,
                        });
                      controller
                        ..skipRequestKeyboard = true
                        ..compose(
                          delta,
                          controller.selection,
                          quill.ChangeSource.local,
                        );
                    },
                  ),
                );
              },
            ),
          ListTile(
            leading: const Icon(Icons.copy_all_outlined),
            title: Text(quillLoc.copy),
            onTap: () {
              controller.copiedImageUrl = quill.ImageUrl(
                rawSource,
                _currentStyleString(),
              );
              Navigator.of(context).pop();
            },
          ),
          if (!readOnly)
            ListTile(
              leading: Icon(
                Icons.delete_forever_outlined,
                color: theme.colorScheme.error,
              ),
              title: Text(quillLoc.remove),
              onTap: () {
                final offset = node.documentOffset;
                Navigator.of(context).pop();
                controller.replaceText(
                  offset,
                  1,
                  '',
                  TextSelection.collapsed(offset: offset),
                );
              },
            ),
          ListTile(
            leading: const Icon(Icons.save),
            title: Text(quillLoc.save),
            onTap: () => _saveImage(context, quillLoc, l10n),
          ),
          ListTile(
            leading: const Icon(Icons.zoom_in),
            title: Text(quillLoc.zoom),
            onTap: () {
              final selection = resolveQuillPreviewMediaSelection(
                controller.document,
                fallbackKind: DeltaMediaKind.image,
                fallbackSource: rawSource,
                targetDocumentOffset: node.documentOffset,
              );
              final items = selection.items.isNotEmpty
                  ? selection.items
                  : <PreviewMediaItem>[PreviewMediaItem.image(rawSource)];
              final initialIndex =
                  selection.items.isNotEmpty ? selection.initialIndex : 0;
              Navigator.of(context).pushReplacement(
                MaterialPageRoute<void>(
                  builder: (_) => MotionPhotoPreviewPage(
                    items: items,
                    initialIndex: initialIndex,
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _EditorImageResizeSheet extends StatefulWidget {
  const _EditorImageResizeSheet({
    required this.initialWidth,
    required this.initialHeight,
    required this.onApply,
  });

  final double? initialWidth;
  final double? initialHeight;
  final void Function(double width, double height) onApply;

  @override
  State<_EditorImageResizeSheet> createState() =>
      _EditorImageResizeSheetState();
}

class _EditorImageResizeSheetState extends State<_EditorImageResizeSheet> {
  static const double _minDimension = 48.0;

  late double _width;
  late double _height;
  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final size = MediaQuery.sizeOf(context);
    final maxWidth = size.width > _minDimension ? size.width : 360.0;
    final maxHeight = size.height > _minDimension ? size.height : 640.0;
    final defaultWidth = (maxWidth * 0.6).clamp(_minDimension, maxWidth);
    final defaultHeight = (maxHeight * 0.35).clamp(_minDimension, maxHeight);
    _width =
        (widget.initialWidth ?? defaultWidth).clamp(_minDimension, maxWidth);
    _height =
        (widget.initialHeight ?? defaultHeight).clamp(_minDimension, maxHeight);
  }

  @override
  Widget build(BuildContext context) {
    final quillLoc = quill.FlutterQuillLocalizations.of(context)!;
    final size = MediaQuery.sizeOf(context);
    final maxWidth = size.width > _minDimension ? size.width : 360.0;
    final maxHeight = size.height > _minDimension ? size.height : 640.0;
    final clampedWidth = _width.clamp(_minDimension, maxWidth);
    final clampedHeight = _height.clamp(_minDimension, maxHeight);

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${quillLoc.width}: ${clampedWidth.round()}',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            Slider(
              value: clampedWidth,
              min: _minDimension,
              max: maxWidth,
              onChanged: (value) => setState(() => _width = value),
            ),
            Text(
              '${quillLoc.height}: ${clampedHeight.round()}',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            Slider(
              value: clampedHeight,
              min: _minDimension,
              max: maxHeight,
              onChanged: (value) => setState(() => _height = value),
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: () {
                widget.onApply(clampedWidth, clampedHeight);
                Navigator.of(context).pop();
              },
              child: Text(quillLoc.apply),
            ),
          ],
        ),
      ),
    );
  }
}
