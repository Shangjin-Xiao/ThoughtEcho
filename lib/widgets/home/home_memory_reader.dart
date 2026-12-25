import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../gen_l10n/app_localizations.dart';
import '../../models/home_card_slot.dart';
import '../../models/quote_model.dart';
import '../../services/weather_service.dart';
import '../../theme/theme_style.dart';
import '../../utils/quote_text_extractor.dart';
import '../../utils/time_utils.dart';
import '../common/paper_rule_background.dart';
import '../quote_content_widget.dart';
import 'home_memory_card.dart';

/// 打开往日回忆全文阅读页。
///
/// 传入 [sourceRect]（来自 `HomeMemoryCard.onTapCard`）时，卡片外壳会从首页卡片
/// 的位置平滑展开成整页信纸，返回时原路收回；系统开启「减少动态效果」或拿不到
/// 矩形时退化为淡入。
///
/// 底栏操作回调在阅读页**仍然挂载**时触发；需要先关闭阅读页的操作（如定位到
/// 笔记列表）请在回调里自行 `Navigator.pop`。
Future<void> showHomeMemoryReader({
  required BuildContext context,
  required HomeMemoryCandidate candidate,
  Rect? sourceRect,
  required bool showFavoriteButton,
  required VoidCallback onFavoriteTap,
  required VoidCallback onFavoriteLongPress,
  required VoidCallback onEdit,
  required VoidCallback onCopy,
  required VoidCallback onLocateInNotes,
  required VoidCallback onAskThoughter,
  ValueListenable<HomeMemoryCandidate?>? liveCandidateListenable,
  ValueListenable<String?>? invalidatedNoteIdListenable,
}) {
  final reduceMotion = MediaQuery.disableAnimationsOf(context);
  final morphFrom = reduceMotion ? null : sourceRect;

  return Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      opaque: false,
      barrierDismissible: false,
      transitionDuration:
          reduceMotion ? Duration.zero : const Duration(milliseconds: 360),
      reverseTransitionDuration:
          reduceMotion ? Duration.zero : const Duration(milliseconds: 300),
      pageBuilder: (context, animation, secondaryAnimation) {
        return HomeMemoryReader(
          candidate: candidate,
          liveCandidateListenable: liveCandidateListenable,
          invalidatedNoteIdListenable: invalidatedNoteIdListenable,
          showFavoriteButton: showFavoriteButton,
          onFavoriteTap: onFavoriteTap,
          onFavoriteLongPress: onFavoriteLongPress,
          onEdit: onEdit,
          onCopy: onCopy,
          onLocateInNotes: onLocateInNotes,
          onAskThoughter: onAskThoughter,
        );
      },
      transitionsBuilder: (context, animation, secondaryAnimation, child) {
        if (morphFrom == null) {
          return FadeTransition(
            opacity: CurvedAnimation(
              parent: animation,
              curve: Curves.easeOutCubic,
              reverseCurve: Curves.easeInCubic,
            ),
            child: child,
          );
        }
        return _CardToLetterTransition(
          animation: animation,
          sourceRect: morphFrom,
          child: child,
        );
      },
    ),
  );
}

/// 卡片 → 信纸的共享外壳形变。
///
/// 阅读页始终按**整屏尺寸**布局，只用一个随动画放大的圆角矩形去裁剪它——
/// 动画途中正文不会因为宽度变化而反复换行，彻底避免中途重排的抖动。
class _CardToLetterTransition extends StatelessWidget {
  const _CardToLetterTransition({
    required this.animation,
    required this.sourceRect,
    required this.child,
  });

  final Animation<double> animation;
  final Rect sourceRect;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);
    final surfaceTokens = AppSurfaceTokens.of(context);
    final borderColor = shapeTokens.borderWidth > 0
        ? theme.colorScheme.outlineVariant
        : theme.colorScheme.outline.withValues(alpha: 0.10);
    final borderWidth =
        shapeTokens.borderWidth > 0 ? shapeTokens.borderWidth : 1.0;

    final shell = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInOutCubic,
    );
    final contentOpacity = CurvedAnimation(
      parent: animation,
      curve: const Interval(0.38, 1.0, curve: Curves.easeOut),
      reverseCurve: const Interval(0.45, 1.0, curve: Curves.easeIn),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final fullRect = Offset.zero & constraints.biggest;
        final rectTween = RectTween(begin: sourceRect, end: fullRect);

        return AnimatedBuilder(
          animation: animation,
          builder: (context, _) {
            final t = shell.value;
            final rect = rectTween.evaluate(shell) ?? fullRect;
            final radius = shapeTokens.cardRadius * (1 - t);
            final rrect =
                RRect.fromRectAndRadius(rect, Radius.circular(radius));
            final borderAlpha = (1 - t).clamp(0.0, 1.0);
            final shadows = t < 0.98
                ? [
                    for (final s in shapeTokens.raisedShadow)
                      s.copyWith(
                        color: s.color.withValues(alpha: s.color.a * (1 - t)),
                      ),
                  ]
                : const <BoxShadow>[];

            return Stack(
              children: [
                Positioned.fill(
                  child: IgnorePointer(
                    child: ColoredBox(
                      color: theme.colorScheme.scrim.withValues(
                        alpha: 0.28 * animation.value,
                      ),
                    ),
                  ),
                ),
                Positioned.fromRect(
                  rect: rect,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: surfaceTokens.card,
                        borderRadius: BorderRadius.circular(radius),
                        boxShadow: shadows,
                        border: borderAlpha > 0.01
                            ? Border.all(
                                color: borderColor.withValues(
                                  alpha: borderColor.a * borderAlpha,
                                ),
                                width: borderWidth,
                              )
                            : null,
                      ),
                    ),
                  ),
                ),
                Positioned.fill(
                  child: ClipRRect(
                    clipper: _RRectClipper(rrect),
                    child: Opacity(
                      opacity: contentOpacity.value,
                      child: child,
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _RRectClipper extends CustomClipper<RRect> {
  const _RRectClipper(this.rrect);

  final RRect rrect;

  @override
  RRect getClip(Size size) => rrect;

  @override
  bool shouldReclip(covariant _RRectClipper oldClipper) =>
      oldClipper.rrect != rrect;
}

/// 往日回忆全文阅读页。
class HomeMemoryReader extends StatefulWidget {
  const HomeMemoryReader({
    super.key,
    required this.candidate,
    required this.showFavoriteButton,
    required this.onFavoriteTap,
    required this.onFavoriteLongPress,
    required this.onEdit,
    required this.onCopy,
    required this.onLocateInNotes,
    required this.onAskThoughter,
    this.liveCandidateListenable,
    this.invalidatedNoteIdListenable,
  });

  final HomeMemoryCandidate candidate;

  /// 实时回忆数据源（通常是卡片组控制器的当前回忆）：在阅读页里点珍藏后，
  /// 心形与计数立即跟着刷新。只采纳与初始笔记同一 ID 的数据。
  final ValueListenable<HomeMemoryCandidate?>? liveCandidateListenable;

  /// 当正在阅读的回忆笔记被删除或隐藏时发出的失效 ID 通知，用于安全关闭阅读页。
  final ValueListenable<String?>? invalidatedNoteIdListenable;
  final bool showFavoriteButton;
  final VoidCallback onFavoriteTap;
  final VoidCallback onFavoriteLongPress;
  final VoidCallback onEdit;
  final VoidCallback onCopy;
  final VoidCallback onLocateInNotes;
  final VoidCallback onAskThoughter;

  @override
  State<HomeMemoryReader> createState() => _HomeMemoryReaderState();
}

class _HomeMemoryReaderState extends State<HomeMemoryReader> {
  late HomeMemoryCandidate _candidate = widget.candidate;
  double _edgeDragDistance = 0;
  bool _closingDueToInvalidation = false;

  @override
  void initState() {
    super.initState();
    widget.liveCandidateListenable?.addListener(_onLiveChanged);
    widget.invalidatedNoteIdListenable?.addListener(_onNoteInvalidated);
    _onLiveChanged();
    _onNoteInvalidated();
  }

  @override
  void didUpdateWidget(covariant HomeMemoryReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.liveCandidateListenable != widget.liveCandidateListenable) {
      oldWidget.liveCandidateListenable?.removeListener(_onLiveChanged);
      widget.liveCandidateListenable?.addListener(_onLiveChanged);
      _onLiveChanged();
    }
    if (oldWidget.invalidatedNoteIdListenable !=
        widget.invalidatedNoteIdListenable) {
      oldWidget.invalidatedNoteIdListenable?.removeListener(_onNoteInvalidated);
      widget.invalidatedNoteIdListenable?.addListener(_onNoteInvalidated);
      _onNoteInvalidated();
    }
  }

  @override
  void dispose() {
    widget.liveCandidateListenable?.removeListener(_onLiveChanged);
    widget.invalidatedNoteIdListenable?.removeListener(_onNoteInvalidated);
    super.dispose();
  }

  void _onLiveChanged() {
    final live = widget.liveCandidateListenable?.value;
    if (live == null) return;
    final initialId = widget.candidate.quote.id;
    if (initialId != null && live.quote.id != initialId) return;
    if (live == _candidate) return;
    if (!mounted) return;
    setState(() => _candidate = live);
  }

  void _onNoteInvalidated() {
    if (_closingDueToInvalidation) return;
    final invalidatedId = widget.invalidatedNoteIdListenable?.value;
    final initialId = widget.candidate.quote.id;
    if (invalidatedId == null ||
        initialId == null ||
        invalidatedId != initialId) {
      return;
    }
    _closingDueToInvalidation = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final route = ModalRoute.of(context);
      final navigator = Navigator.of(context);
      if (route == null || !route.isActive) return;
      if (route.isCurrent) {
        navigator.pop();
      } else {
        navigator.removeRoute(route);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool get _supportsEdgeSwipeBack {
    final platform = Theme.of(context).platform;
    return platform == TargetPlatform.iOS || platform == TargetPlatform.macOS;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final surfaceTokens = AppSurfaceTokens.of(context);
    final l10n = AppLocalizations.of(context);
    final quote = _candidate.quote;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final horizontalPadding = screenWidth > 600 ? 32.0 : 22.0;

    Widget page = Scaffold(
      backgroundColor: surfaceTokens.card,
      appBar: AppBar(
        backgroundColor: surfaceTokens.card,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        leading: const BackButton(),
        title: Text(
          HomeMemoryCard.reasonLabel(l10n, _candidate),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          8,
          horizontalPadding,
          40,
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _ReaderMetadata(candidate: _candidate),
                const SizedBox(height: 20),
                _ReaderContent(quote: quote),
                ..._buildSource(context, quote),
              ],
            ),
          ),
        ),
      ),
      bottomNavigationBar: _ReaderActionBar(
        favoriteCount: quote.favoriteCount,
        showFavoriteButton: widget.showFavoriteButton,
        onFavoriteTap: widget.onFavoriteTap,
        onFavoriteLongPress: widget.onFavoriteLongPress,
        onAskThoughter: widget.onAskThoughter,
        onEdit: widget.onEdit,
        onCopy: widget.onCopy,
        onLocateInNotes: widget.onLocateInNotes,
      ),
    );

    if (_supportsEdgeSwipeBack) {
      // 自定义路由不带 Cupertino 的侧滑返回：在左缘补一条轻量的返回手势。
      page = Stack(
        children: [
          page,
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 20,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onHorizontalDragStart: (_) => _edgeDragDistance = 0,
              onHorizontalDragUpdate: (details) =>
                  _edgeDragDistance += details.delta.dx,
              onHorizontalDragEnd: (details) {
                final velocity = details.primaryVelocity ?? 0;
                if (_edgeDragDistance > 72 || velocity > 480) {
                  Navigator.of(context).maybePop();
                }
                _edgeDragDistance = 0;
              },
            ),
          ),
        ],
      );
    }

    return page;
  }

  List<Widget> _buildSource(BuildContext context, Quote quote) {
    final source = QuoteTextExtractor.formatSource(quote);
    if (source == null || source.isEmpty) return const [];
    final theme = Theme.of(context);
    return [
      const SizedBox(height: 24),
      Align(
        alignment: AlignmentDirectional.centerEnd,
        child: Text(
          source,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.end,
        ),
      ),
    ];
  }
}

/// 元信息头：眉题 + 完整日期时段 + 地点 + 天气。
class _ReaderMetadata extends StatelessWidget {
  const _ReaderMetadata({required this.candidate});

  final HomeMemoryCandidate candidate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final quote = candidate.quote;
    final muted = theme.colorScheme.onSurfaceVariant;
    final style = theme.textTheme.bodySmall?.copyWith(color: muted);

    final items = <(IconData, String)>[
      (
        HomeMemoryCard.reasonIcon(candidate.reason),
        HomeMemoryCard.reasonLabel(l10n, candidate),
      ),
    ];

    final date = quote.tryParsedDate;
    if (date != null) {
      items.add((
        TimeUtils.getDayPeriodIconByKey(quote.dayPeriod),
        TimeUtils.formatQuoteDateLocalized(
          context,
          date,
          dayPeriod: quote.dayPeriod,
          showExactTime: true,
        ),
      ));
    }

    final location = _resolveLocation(quote, candidate);
    if (location != null) {
      items.add((Icons.location_on_outlined, location));
    }

    final weatherKey = quote.weather?.trim();
    if (weatherKey != null && weatherKey.isNotEmpty) {
      final label = WeatherService.getLocalizedWeatherDescription(
        l10n,
        weatherKey,
      );
      final temperature = quote.temperature?.trim();
      items.add((
        WeatherService.getWeatherIconDataByKey(weatherKey),
        temperature == null || temperature.isEmpty
            ? label
            : '$label $temperature',
      ));
    }

    return Wrap(
      spacing: 14,
      runSpacing: 6,
      children: [
        for (final (icon, text) in items)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: muted),
              const SizedBox(width: 5),
              Flexible(child: Text(text, style: style)),
            ],
          ),
      ],
    );
  }

  static String? _resolveLocation(Quote quote, HomeMemoryCandidate candidate) {
    for (final value in [
      quote.poiName,
      candidate.locationLabel,
      quote.location,
    ]) {
      final trimmed = value?.trim();
      if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    }
    return null;
  }
}

/// 正文：富文本复用 `QuoteContent` 的完整渲染（图片 / 音视频 / 排版），
/// 纯文本铺在纸张横线上并可选中复制。
class _ReaderContent extends StatelessWidget {
  const _ReaderContent({required this.quote});

  final Quote quote;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bodyStyle = theme.textTheme.bodyLarge?.copyWith(
      color: theme.colorScheme.onSurface,
    );

    if (HomeMemoryCard.isRichText(quote)) {
      return QuoteContent(
        quote: quote,
        showFullContent: true,
        style: bodyStyle,
      );
    }

    return PaperRuleBackground(
      borderRadius: BorderRadius.zero,
      child: SelectableText(quote.content, style: bodyStyle),
    );
  }
}

/// 底部安静操作栏：珍藏 / 问 Thoughter / 编辑 / 复制 / 定位到笔记。
class _ReaderActionBar extends StatelessWidget {
  const _ReaderActionBar({
    required this.favoriteCount,
    required this.showFavoriteButton,
    required this.onFavoriteTap,
    required this.onFavoriteLongPress,
    required this.onAskThoughter,
    required this.onEdit,
    required this.onCopy,
    required this.onLocateInNotes,
  });

  final int favoriteCount;
  final bool showFavoriteButton;
  final VoidCallback onFavoriteTap;
  final VoidCallback onFavoriteLongPress;
  final VoidCallback onAskThoughter;
  final VoidCallback onEdit;
  final VoidCallback onCopy;
  final VoidCallback onLocateInNotes;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);
    final l10n = AppLocalizations.of(context);

    final actions = <Widget>[
      if (showFavoriteButton)
        Expanded(
          child: Center(
            child: HomeMemoryFavoriteHeart(
              favoriteCount: favoriteCount,
              onTap: onFavoriteTap,
              onLongPress: onFavoriteLongPress,
              iconSize: 22,
              vertical: true,
            ),
          ),
        ),
      _ReaderAction(
        icon: Icons.auto_awesome_outlined,
        label: l10n.homeMemoryActionAskThoughter,
        onTap: onAskThoughter,
      ),
      _ReaderAction(
        icon: Icons.edit_outlined,
        label: l10n.homeMemoryActionEdit,
        onTap: onEdit,
      ),
      _ReaderAction(
        icon: Icons.copy_outlined,
        label: l10n.homeMemoryActionCopy,
        onTap: onCopy,
      ),
      _ReaderAction(
        icon: Icons.article_outlined,
        label: l10n.homeMemoryActionLocate,
        onTap: onLocateInNotes,
      ),
    ];

    return ColoredBox(
      color: AppSurfaceTokens.of(context).card,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Divider(
              height: math.max(1, shapeTokens.borderWidth),
              thickness: math.max(0.5, shapeTokens.borderWidth),
              color: theme.colorScheme.outlineVariant,
            ),
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  child: Row(children: actions),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReaderAction extends StatelessWidget {
  const _ReaderAction({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;

    return Expanded(
      child: Tooltip(
        message: label,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(shapeTokens.buttonRadius),
          child: Semantics(
            button: true,
            label: label,
            excludeSemantics: true,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 22, color: muted),
                  const SizedBox(height: 4),
                  Text(
                    label,
                    style: theme.textTheme.labelSmall?.copyWith(color: muted),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
