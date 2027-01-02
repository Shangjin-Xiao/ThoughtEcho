import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../gen_l10n/app_localizations.dart';
import '../../models/home_card_slot.dart';
import '../../models/quote_model.dart';
import '../../theme/app_semantic_colors.dart';
import '../../theme/theme_style.dart';
import '../../utils/delta_media_extractor.dart';
import '../../utils/delta_rich_text_parser.dart';
import '../../utils/quote_text_extractor.dart';
import '../../utils/time_utils.dart';
import '../common/paper_rule_background.dart';
import '../note_list/collapsed_media_image.dart';
import '../note_list/collapsed_rich_text.dart';

/// 首页「往日回忆」卡片。
///
/// 卡片外壳与 `SlidingCard` 同一套手感：底色、圆角、描边、投影全部来自主题令牌，
/// 不判断 `ThemeStyle`。正文按卡片剩余高度**整行截断**——短笔记居中留白，
/// 长笔记一直铺到页脚上方并在最后一行半淡出，卡片内部永远没有第二层纵向滚动。
///
/// 单击（无双击识别延迟）即回调 [onTapCard]，并附上卡片在全局坐标下的矩形，
/// 供阅读页做卡片 → 信纸的共享元素展开。
class HomeMemoryCard extends StatefulWidget {
  const HomeMemoryCard({
    super.key,
    required this.candidate,
    required this.showFavoriteButton,
    required this.onTapCard,
    required this.onFavoriteTap,
    required this.onFavoriteLongPress,
    this.isActive = true,
  });

  final HomeMemoryCandidate candidate;

  /// 是否展示右下角的珍藏心形按钮（跟随笔记卡的同名设置）。
  final bool showFavoriteButton;

  /// 单击卡片：[sourceRect] 为卡片外壳在全局坐标系下的矩形（拿不到时为 null）。
  final void Function(Rect? sourceRect) onTapCard;
  final VoidCallback onFavoriteTap;
  final VoidCallback onFavoriteLongPress;

  /// 是否为卡片组最前面的那张；背景露边卡片不响应悬停与点击。
  final bool isActive;

  /// 短句（极短摘录）相对 `titleLarge`（同每日一言基准）的缩放倍率。
  static const double _editorialBodyScale = 1.05;

  /// 中短句相对 `titleLarge` 的缩放倍率（与手机端每日一言 `0.91x` 视觉对齐）。
  static const double _compactBodyScale = 0.92;

  /// 中篇回忆相对正文基准（`bodyLarge`）的缩放倍率。
  static const double _mediumBodyScale = 1.12;

  /// 短句字重下限：Material 下由 w400 抬升至 w500 赋予金句分量；
  /// 衬线风格（纸与墨 / 素笺）下 `titleLarge` 已为 w600，原样保留不致过粗。
  static const int _editorialWeightFloor = 500;

  /// 四级字阶的递进行高与字距（长篇原样继承 `bodyLarge` 以对齐纸张横线）。
  static const double _editorialLineHeight = 1.40;
  static const double _compactLineHeight = 1.48;
  static const double _mediumMinLineHeight = 1.56;

  static const double _editorialLetterSpacing = 0.25;
  static const double _compactLetterSpacing = 0.15;
  static const double _mediumLetterSpacing = 0.10;

  /// 按笔记字数与显式行数从 `textTheme` 派生由大到小的四级自适应正文样式阶梯。
  ///
  /// 与 `DailyQuoteView` 一致，短句 / 中短句均以 `titleLarge` 为基准而非
  /// `headlineSmall`：`AppTheme._applyStyleTypography` 只给 title* / body* 抬字重
  /// 下限，headline* 仅换字体族，直接用 headline 会让衬线风格下的短句掉回 w400
  /// 细横画，反而比长正文更虚。
  ///
  /// - 短句（<= 35 字且 <= 2 行、无媒体）：`titleLarge * 1.05`，字重不低于 w500（衬线保留 w600），行高 1.40，字距 0.25
  /// - 中短句（<= 75 字且 <= 4 行）：`titleLarge * 0.92`，行高 1.48，字距 0.15
  /// - 中篇（<= 140 字且 <= 6 行）：`bodyLarge * 1.12`，行高 >= 1.56，字距 0.10
  /// - 长篇：原样使用 `bodyLarge`（保留主题正文行高以精准对齐纸张横线）
  ///
  /// 所有样式均从主题 `TextTheme` 派生，保留字体族、暗亮色与 `TextScaler` 无障碍缩放。
  static List<TextStyle> adaptiveBodyStyles(
    TextTheme textTheme, {
    required Color color,
    required String plainText,
    required bool hasMedia,
  }) {
    final trimmed = plainText.trim();
    final charCount = trimmed.runes.length;
    final explicitLines = trimmed.isEmpty ? 0 : trimmed.split('\n').length;

    final baseBody = (textTheme.bodyLarge ?? const TextStyle()).copyWith(
      color: color,
    );
    final baseBodyFontSize = baseBody.fontSize;
    final mediumHeight = math.max(baseBody.height ?? 1.5, _mediumMinLineHeight);
    final mediumBody = baseBodyFontSize != null
        ? baseBody.copyWith(
            fontSize: baseBodyFontSize * _mediumBodyScale,
            height: mediumHeight,
            letterSpacing: _mediumLetterSpacing,
          )
        : (textTheme.titleMedium ?? baseBody).copyWith(
            color: color,
            height: mediumHeight,
            letterSpacing: _mediumLetterSpacing,
          );

    final titleBase = (textTheme.titleLarge ?? mediumBody).copyWith(
      color: color,
    );
    final titleBaseFontSize = titleBase.fontSize;
    final compactBody = titleBase.copyWith(
      fontSize: titleBaseFontSize != null
          ? titleBaseFontSize * _compactBodyScale
          : null,
      height: _compactLineHeight,
      letterSpacing: _compactLetterSpacing,
    );
    final editorialWeight = ThemeStyleForm.weightAtLeast(
      titleBase.fontWeight ?? FontWeight.w400,
      _editorialWeightFloor,
    );
    final editorialBody = titleBase.copyWith(
      fontSize: titleBaseFontSize != null
          ? titleBaseFontSize * _editorialBodyScale
          : null,
      fontWeight: editorialWeight,
      height: _editorialLineHeight,
      letterSpacing: _editorialLetterSpacing,
    );

    if (charCount <= 35 && explicitLines <= 2 && !hasMedia) {
      return <TextStyle>[editorialBody, compactBody, mediumBody, baseBody];
    }
    if (charCount <= 75 && explicitLines <= 4) {
      return <TextStyle>[compactBody, mediumBody, baseBody];
    }
    if (charCount <= 140 && explicitLines <= 6) {
      return <TextStyle>[mediumBody, baseBody];
    }
    return <TextStyle>[baseBody];
  }

  /// 卡片的整体内边距，与 `SlidingCard` 保持同一套按屏高分档的取值。
  static double responsivePadding(double screenHeight) {
    if (screenHeight < 550) return 12.0;
    if (screenHeight < 600) return 16.0;
    if (screenHeight < 700) return 20.0;
    return 24.0;
  }

  /// 依据命中原因返回眉题图标。
  static IconData reasonIcon(HomeMemoryReason reason) {
    switch (reason) {
      case HomeMemoryReason.yearAgoToday:
      case HomeMemoryReason.monthAgoToday:
      case HomeMemoryReason.weekAgoToday:
        return Icons.history;
      case HomeMemoryReason.sameLocation:
        return Icons.location_on_outlined;
      case HomeMemoryReason.sameWeather:
        return Icons.wb_cloudy_outlined;
      case HomeMemoryReason.sameTimeOfDay:
        return Icons.schedule;
      case HomeMemoryReason.randomMemory:
        return Icons.bookmark_border;
      case HomeMemoryReason.notificationPush:
        return Icons.notifications_none;
    }
  }

  /// 依据命中原因返回本地化眉题文案。
  static String reasonLabel(
    AppLocalizations l10n,
    HomeMemoryCandidate candidate,
  ) {
    switch (candidate.reason) {
      case HomeMemoryReason.yearAgoToday:
        final years = candidate.yearsAgo;
        if (years != null && years > 1) {
          return l10n.homeMemoryEyebrowYearsAgo(years);
        }
        return l10n.homeMemoryEyebrowYearAgo;
      case HomeMemoryReason.monthAgoToday:
        return l10n.homeMemoryEyebrowMonthAgo;
      case HomeMemoryReason.weekAgoToday:
        return l10n.homeMemoryEyebrowWeekAgo;
      case HomeMemoryReason.sameLocation:
        return l10n.homeMemoryEyebrowRevisitPlace;
      case HomeMemoryReason.sameWeather:
        return l10n.homeMemoryEyebrowSameWeather;
      case HomeMemoryReason.sameTimeOfDay:
        return l10n.homeMemoryEyebrowSameTime;
      case HomeMemoryReason.randomMemory:
        return l10n.homeMemoryEyebrowRandom;
      case HomeMemoryReason.notificationPush:
        return l10n.homeMemoryEyebrowPushed;
    }
  }

  /// 笔记是否按富文本渲染（与 `QuoteContent` 的判据一致）。
  static bool isRichText(Quote quote) {
    final delta = quote.deltaContent;
    return quote.editSource == 'fullscreen' &&
        delta != null &&
        delta.isNotEmpty;
  }

  @override
  State<HomeMemoryCard> createState() => _HomeMemoryCardState();
}

class _HomeMemoryCardState extends State<HomeMemoryCard> {
  final GlobalKey _shellKey = GlobalKey();
  bool _isPressed = false;
  bool _isHovered = false;

  @override
  void didUpdateWidget(covariant HomeMemoryCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.isActive && (_isPressed || _isHovered)) {
      _isPressed = false;
      _isHovered = false;
    }
  }

  Rect? _captureShellRect() {
    final renderObject = _shellKey.currentContext?.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) return null;
    // 用完整变换矩阵换算：卡片组拖拽/缩放时 localToGlobal + size 会算歪。
    return MatrixUtils.transformRect(
      renderObject.getTransformTo(null),
      Offset.zero & renderObject.size,
    );
  }

  void _setPressed(bool value) {
    if (_isPressed == value || !mounted) return;
    setState(() => _isPressed = value);
  }

  void _setHovered(bool value) {
    if (_isHovered == value || !mounted) return;
    setState(() => _isHovered = value);
  }

  void _handleTap() {
    _setPressed(false);
    widget.onTapCard(_captureShellRect());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final shapeTokens = AppShapeTokens.of(context);
    final surfaceTokens = AppSurfaceTokens.of(context);
    final l10n = AppLocalizations.of(context);
    final screenHeight = MediaQuery.sizeOf(context).height;
    final padding = HomeMemoryCard.responsivePadding(screenHeight);
    final radius = BorderRadius.circular(shapeTokens.cardRadius);

    final List<BoxShadow> shadow;
    if (_isPressed) {
      shadow = shapeTokens.lowShadow;
    } else if (_isHovered) {
      shadow = shapeTokens.raisedShadow;
    } else {
      shadow = shapeTokens.restShadow;
    }

    final borderColor = _isHovered
        ? colorScheme.primary.withValues(alpha: 0.12)
        : (shapeTokens.borderWidth > 0
            ? colorScheme.outlineVariant
            : colorScheme.outline.withValues(alpha: 0.10));

    final quote = widget.candidate.quote;

    Widget card = AnimatedContainer(
      key: _shellKey,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      decoration: BoxDecoration(
        color: surfaceTokens.card,
        borderRadius: radius,
        boxShadow: shadow,
        border: Border.all(
          color: borderColor,
          width: shapeTokens.borderWidth > 0 ? shapeTokens.borderWidth : 1,
        ),
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            padding,
            padding * 0.85,
            padding * 0.75,
            padding * 0.5,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.only(right: padding * 0.25),
                child: _MemoryEyebrow(candidate: widget.candidate),
              ),
              SizedBox(height: padding * 0.6),
              Expanded(
                child: _MemoryBodyAndFooter(
                  quote: quote,
                  bodyRightInset: padding * 0.25,
                  showFavoriteButton: widget.showFavoriteButton,
                  onFavoriteTap: widget.onFavoriteTap,
                  onFavoriteLongPress: widget.onFavoriteLongPress,
                ),
              ),
            ],
          ),
        ),
      ),
    );

    card = AnimatedScale(
      scale: _isPressed ? 0.988 : 1.0,
      duration: Duration(milliseconds: _isPressed ? 120 : 200),
      curve: _isPressed ? Curves.easeInOut : Curves.easeOutCubic,
      child: card,
    );

    if (!widget.isActive) {
      return ExcludeSemantics(child: IgnorePointer(child: card));
    }

    return Semantics(
      button: true,
      hint: l10n.homeMemoryTapToReadMore,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => _setHovered(true),
        onExit: (_) => _setHovered(false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => _setPressed(true),
          onTapCancel: () => _setPressed(false),
          onTap: _handleTap,
          child: card,
        ),
      ),
    );
  }
}

/// 顶部安静眉题：图标 + 命中原因 · 日期 · 地点，全部用未改动的 `bodySmall`。
class _MemoryEyebrow extends StatelessWidget {
  const _MemoryEyebrow({required this.candidate});

  final HomeMemoryCandidate candidate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final quote = candidate.quote;
    final style = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );

    final parts = <String>[HomeMemoryCard.reasonLabel(l10n, candidate)];
    final date = quote.tryParsedDate;
    if (date != null) {
      parts.add(
        TimeUtils.formatQuoteDateLocalized(
          context,
          date,
          dayPeriod: quote.dayPeriod,
        ),
      );
    }
    final location = candidate.locationLabel?.trim();
    if (location != null && location.isNotEmpty) {
      parts.add(location);
    }

    return Row(
      children: [
        Icon(
          HomeMemoryCard.reasonIcon(candidate.reason),
          size: 16,
          color: theme.colorScheme.onSurfaceVariant,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            parts.join(' · '),
            style: style,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

/// 正文 + 页脚：两者共享一次 `LayoutBuilder`，这样「是否被截断」可以同时决定
/// 正文要不要淡出、页脚要显示「轻触阅读全文」还是出处。
class _MemoryBodyAndFooter extends StatelessWidget {
  const _MemoryBodyAndFooter({
    required this.quote,
    required this.bodyRightInset,
    required this.showFavoriteButton,
    required this.onFavoriteTap,
    required this.onFavoriteLongPress,
  });

  final Quote quote;
  final double bodyRightInset;
  final bool showFavoriteButton;
  final VoidCallback onFavoriteTap;
  final VoidCallback onFavoriteLongPress;

  /// 页脚固定高度：容纳 40px 的心形点击区，保证正文可用高度可预先算出。
  static const double _footerHeight = 40;
  static const double _footerGap = 6;
  static const double _mediaGap = 12;
  static const double _maxThumbSize = 64;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final textScaler = MediaQuery.textScalerOf(context);
    final textDirection = Directionality.of(context);
    final locale = Localizations.maybeLocaleOf(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = math.max(0.0, constraints.maxWidth - bodyRightInset);
        final totalHeight = constraints.maxHeight;
        final bodyHeight = math.max(
          0.0,
          totalHeight - _footerHeight - _footerGap,
        );

        final isRich = HomeMemoryCard.isRichText(quote);
        final richBlocks = isRich
            ? DeltaRichTextCache.of(quote.deltaContent)
            : const <RichTextBlock>[];
        final visibleRichBlocks = isRich
            ? CollapsedRichText.visibleBlocks(richBlocks, showMedia: false)
            : const <RichTextBlock>[];
        final media = isRich
            ? DeltaMediaCache.of(quote.deltaContent)
            : DeltaMediaSummary.empty;
        final String plainText;
        if (visibleRichBlocks.isNotEmpty) {
          plainText = visibleRichBlocks
              .map((block) => block.plainText)
              .join('\n')
              .trim();
        } else if (isRich && richBlocks.isNotEmpty) {
          plainText = '';
        } else {
          plainText = isRich
              ? QuoteTextExtractor.extractPlainText(quote).trim()
              : quote.content.trim();
        }
        final candidateStyles = HomeMemoryCard.adaptiveBodyStyles(
          theme.textTheme,
          color: colorScheme.onSurface,
          plainText: plainText,
          hasMedia: media.hasMedia,
        );

        final thumbSize = math.min(_maxThumbSize, bodyHeight * 0.3);
        final wantsMedia = media.hasMedia && width.isFinite && thumbSize >= 36;
        late double lineHeight;
        late bool showMedia;
        late _Excerpt excerpt;
        var isBaseBodyTier = true;
        double? fallbackLineHeight;
        _Excerpt? fallbackExcerpt;
        bool? fallbackIsBaseBodyTier;

        // 从最匹配的展示字阶开始尝试；若受小屏或大号无障碍字阶限制发生截断，
        // 或带媒体卡片在更大字阶下触碰媒体空间保护门槛，自动逐级回落至 bodyLarge，
        // 优先保证短笔记不溢出且保留缩略图；仅当所有字阶均放不下媒体时才舍弃缩略图。
        for (var i = 0; i < candidateStyles.length; i++) {
          final style = candidateStyles[i];
          final candidateLineHeight = _lineHeightOf(
            style,
            textScaler,
            textDirection,
            locale,
          );
          // 空间放不下「至少三行字 + 缩略图」时舍弃缩略图，正文优先。
          final candidateShowMedia = wantsMedia &&
              bodyHeight >= candidateLineHeight * 3 + thumbSize + _mediaGap;
          final textHeight = candidateShowMedia
              ? math.max(0.0, bodyHeight - thumbSize - _mediaGap)
              : bodyHeight;
          final candidateExcerpt = _buildExcerpt(
            context: context,
            isRich: isRich,
            visibleRichBlocks: visibleRichBlocks,
            plainText: plainText,
            style: style,
            width: width,
            height: textHeight,
            lineHeight: candidateLineHeight,
            textScaler: textScaler,
            textDirection: textDirection,
            locale: locale,
          );
          final candidateIsBase = i == candidateStyles.length - 1;
          lineHeight = candidateLineHeight;
          showMedia = candidateShowMedia;
          excerpt = candidateExcerpt;
          isBaseBodyTier = candidateIsBase;
          if (!candidateExcerpt.truncated &&
              (!wantsMedia || candidateShowMedia)) {
            break;
          }
          if (wantsMedia &&
              !candidateShowMedia &&
              !candidateExcerpt.truncated &&
              fallbackExcerpt == null) {
            fallbackLineHeight = candidateLineHeight;
            fallbackExcerpt = candidateExcerpt;
            fallbackIsBaseBodyTier = candidateIsBase;
          }
          if (candidateIsBase) {
            if (!candidateShowMedia && fallbackExcerpt != null) {
              lineHeight = fallbackLineHeight!;
              showMedia = false;
              excerpt = fallbackExcerpt;
              isBaseBodyTier = fallbackIsBaseBodyTier!;
            }
            break;
          }
        }

        Widget textBlock = SizedBox(
          width: width,
          height: excerpt.height,
          child: excerpt.child,
        );
        if (isBaseBodyTier) {
          textBlock = PaperRuleBackground(
            borderRadius: BorderRadius.zero,
            isolateRepaint: false,
            child: textBlock,
          );
        }

        if (excerpt.truncated && excerpt.height > 0) {
          final fadeFraction = (lineHeight * 1.5 / excerpt.height).clamp(
            0.0,
            0.6,
          );
          textBlock = ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (rect) => LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: const [
                Color(0xFF000000),
                Color(0xFF000000),
                Colors.transparent,
              ],
              stops: [0.0, 1.0 - fadeFraction, 1.0],
            ).createShader(rect),
            child: textBlock,
          );
        }

        final mediaRow =
            showMedia ? _MediaSummaryRow(media: media, size: thumbSize) : null;

        final Widget body;
        if (excerpt.truncated) {
          // 长笔记：正文从顶部铺到页脚上方，缩略图压在最底。
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              textBlock,
              const Spacer(),
              if (mediaRow != null) mediaRow,
            ],
          );
        } else {
          // 短笔记：整块在正文区里居中，留足呼吸感，不做淡出。
          body = Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                textBlock,
                if (mediaRow != null) ...[
                  const SizedBox(height: _mediaGap),
                  mediaRow,
                ],
              ],
            ),
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: bodyHeight,
              child: Padding(
                padding: EdgeInsets.only(right: bodyRightInset),
                child: body,
              ),
            ),
            const SizedBox(height: _footerGap),
            SizedBox(
              height: _footerHeight,
              child: _MemoryFooter(
                quote: quote,
                truncated: excerpt.truncated,
                showFavoriteButton: showFavoriteButton,
                onFavoriteTap: onFavoriteTap,
                onFavoriteLongPress: onFavoriteLongPress,
              ),
            ),
          ],
        );
      },
    );
  }

  static double _lineHeightOf(
    TextStyle style,
    TextScaler scaler,
    TextDirection direction,
    Locale? locale,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: ' ', style: style),
      textDirection: direction,
      textScaler: scaler,
      locale: locale,
    );
    final height = painter.preferredLineHeight;
    painter.dispose();
    return height > 0 ? height : 24;
  }

  _Excerpt _buildExcerpt({
    required BuildContext context,
    required bool isRich,
    required List<RichTextBlock> visibleRichBlocks,
    required String plainText,
    required TextStyle style,
    required double width,
    required double height,
    required double lineHeight,
    required TextScaler textScaler,
    required TextDirection textDirection,
    required Locale? locale,
  }) {
    if (!width.isFinite || width <= 0 || height < lineHeight) {
      return const _Excerpt(
        child: SizedBox.shrink(),
        height: 0,
        truncated: true,
      );
    }

    if (isRich && visibleRichBlocks.isNotEmpty) {
      // 绝不在首页挂 QuillEditor：复用笔记列表的折叠排版计划，整行截断。
      final plan = CollapsedRichTextMetrics.plan(
        blocks: visibleRichBlocks,
        baseStyle: style,
        maxWidth: width,
        limit: height,
        showMedia: false,
        textDirection: textDirection,
        textScaler: textScaler,
        locale: locale,
        cacheContent: quote.deltaContent,
      );
      if (plan.entries.isNotEmpty) {
        return _Excerpt(
          child: CollapsedRichText(plan: plan, baseStyle: style),
          height: plan.truncated ? height : math.min(height, plan.height),
          truncated: plan.truncated,
        );
      }
    }

    final text = plainText;

    final maxLines = math.max(1, (height / lineHeight + 0.001).floor());
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: textDirection,
      textScaler: textScaler,
      locale: locale,
      maxLines: maxLines,
    )..layout(maxWidth: width);
    final truncated = painter.didExceedMaxLines;
    final measured = painter.height;
    painter.dispose();

    return _Excerpt(
      child: Text(
        text,
        style: style,
        maxLines: maxLines,
        overflow: TextOverflow.clip,
      ),
      height: truncated ? maxLines * lineHeight : math.min(height, measured),
      truncated: truncated,
    );
  }
}

class _Excerpt {
  const _Excerpt({
    required this.child,
    required this.height,
    required this.truncated,
  });

  final Widget child;
  final double height;
  final bool truncated;
}

/// 至多一张圆角缩略图 + 剩余媒体数量徽标。
class _MediaSummaryRow extends StatelessWidget {
  const _MediaSummaryRow({required this.media, required this.size});

  final DeltaMediaSummary media;
  final double size;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);
    final l10n = AppLocalizations.of(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final extra = media.totalCount - 1;
    final source = media.firstImageSource;

    final Widget thumb;
    if (source != null && source.isNotEmpty) {
      thumb = CollapsedMediaImage(
        source: source,
        cacheWidth: (size * dpr).round(),
        placeholderIconSize: 20,
      );
    } else {
      thumb = CollapsedMediaPlaceholder(
        icon: media.videoCount > 0
            ? Icons.videocam_outlined
            : Icons.audiotrack_outlined,
        iconSize: 20,
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(shapeTokens.buttonRadius),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHigh,
            ),
            child: SizedBox.square(dimension: size, child: thumb),
          ),
        ),
        if (extra > 0) ...[
          const SizedBox(width: 8),
          DecoratedBox(
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              child: Text(
                l10n.homeMemoryMediaCount(extra),
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// 页脚：左侧「轻触阅读全文 ›」或出处，右侧唯一的心形珍藏按钮。
class _MemoryFooter extends StatelessWidget {
  const _MemoryFooter({
    required this.quote,
    required this.truncated,
    required this.showFavoriteButton,
    required this.onFavoriteTap,
    required this.onFavoriteLongPress,
  });

  final Quote quote;
  final bool truncated;
  final bool showFavoriteButton;
  final VoidCallback onFavoriteTap;
  final VoidCallback onFavoriteLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final mutedColor = theme.colorScheme.onSurfaceVariant;
    final style = theme.textTheme.bodySmall?.copyWith(color: mutedColor);

    Widget left;
    if (truncated) {
      left = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              l10n.homeMemoryTapToReadMore,
              style: style,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Icon(Icons.chevron_right, size: 16, color: mutedColor),
        ],
      );
    } else {
      final source = QuoteTextExtractor.formatSource(quote);
      left = source == null || source.isEmpty
          ? const SizedBox.shrink()
          : Text(
              source,
              style: style,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            );
    }

    return Row(
      children: [
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: left,
          ),
        ),
        if (showFavoriteButton)
          HomeMemoryFavoriteHeart(
            favoriteCount: quote.favoriteCount,
            onTap: onFavoriteTap,
            onLongPress: onFavoriteLongPress,
          ),
      ],
    );
  }
}

/// 安静的角落心形按钮：轻触弹簧回弹，长按清零/管理，计数封顶 `99+`。
///
/// 阅读页底栏复用同一个组件，保证两处手感一致。
class HomeMemoryFavoriteHeart extends StatefulWidget {
  const HomeMemoryFavoriteHeart({
    super.key,
    required this.favoriteCount,
    required this.onTap,
    required this.onLongPress,
    this.iconSize = 20,
    this.vertical = false,
  });

  final int favoriteCount;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final double iconSize;

  /// 为 true 时计数排在图标下方（阅读页底栏样式）。
  final bool vertical;

  static String formatCount(int count) => count > 99 ? '99+' : '$count';

  @override
  State<HomeMemoryFavoriteHeart> createState() =>
      _HomeMemoryFavoriteHeartState();
}

class _HomeMemoryFavoriteHeartState extends State<HomeMemoryFavoriteHeart>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 360),
  );

  late final Animation<double> _scale = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(
        begin: 1.0,
        end: 1.32,
      ).chain(CurveTween(curve: Curves.easeOut)),
      weight: 38,
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: 1.32,
        end: 0.92,
      ).chain(CurveTween(curve: Curves.easeInOut)),
      weight: 32,
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: 0.92,
        end: 1.0,
      ).chain(CurveTween(curve: Curves.easeOutBack)),
      weight: 30,
    ),
  ]).animate(_pop);

  @override
  void dispose() {
    _pop.dispose();
    super.dispose();
  }

  void _handleTap() {
    if (!MediaQuery.disableAnimationsOf(context)) {
      _pop.forward(from: 0);
    }
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final count = widget.favoriteCount;
    final active = count > 0;
    final color = active
        ? AppSemanticColors.of(context).favorite
        : theme.colorScheme.onSurfaceVariant;

    final icon = ScaleTransition(
      scale: _scale,
      child: Icon(
        active ? Icons.favorite : Icons.favorite_border,
        size: widget.iconSize,
        color: color,
      ),
    );

    final countText = active
        ? Text(
            HomeMemoryFavoriteHeart.formatCount(count),
            style: theme.textTheme.labelSmall?.copyWith(color: color),
          )
        : null;

    final Widget content = widget.vertical
        ? Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              icon,
              const SizedBox(height: 4),
              countText ??
                  Text(
                    l10n.homeMemoryFavoriteSemantics,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
            ],
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              icon,
              if (countText != null) ...[const SizedBox(width: 4), countText],
            ],
          );

    return Semantics(
      button: true,
      label: l10n.homeMemoryFavoriteSemantics,
      value: active ? HomeMemoryFavoriteHeart.formatCount(count) : null,
      onTap: _handleTap,
      onLongPress: widget.onLongPress,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _handleTap,
        onLongPress: widget.onLongPress,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Center(widthFactor: 1, heightFactor: 1, child: content),
          ),
        ),
      ),
    );
  }
}
