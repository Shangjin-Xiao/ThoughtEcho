import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../models/note_tag.dart';
import '../theme/theme_style.dart';
import '../utils/icon_utils.dart';

/// 卡片长按进入多选仅响应触控/手写笔，避免在桌面端与鼠标拖拽滚动抢占手势竞技场。
const Set<PointerDeviceKind> quoteCardTouchLongPressDevices = {
  PointerDeviceKind.touch,
  PointerDeviceKind.stylus,
  PointerDeviceKind.invertedStylus,
  PointerDeviceKind.unknown,
};

class QuoteCardColors {
  final Color cardColor;
  final Color primaryTextColor;
  final Color secondaryTextColor;
  final Color iconColor;
  final Color baseContentColor;

  const QuoteCardColors({
    required this.cardColor,
    required this.primaryTextColor,
    required this.secondaryTextColor,
    required this.iconColor,
    required this.baseContentColor,
  });

  static double _contrastRatio(Color a, Color b) {
    final la = a.computeLuminance();
    final lb = b.computeLuminance();
    final lighter = la > lb ? la : lb;
    final darker = la > lb ? lb : la;
    return (lighter + 0.05) / (darker + 0.05);
  }

  factory QuoteCardColors.fromHex(String? colorHex, ColorScheme colorScheme) {
    Color cardColor;
    if (colorHex != null && colorHex.isNotEmpty) {
      try {
        cardColor =
            Color(int.parse(colorHex.substring(1), radix: 16) | 0xFF000000);
      } catch (_) {
        cardColor = colorScheme.surfaceContainerLowest;
      }
    } else {
      cardColor = colorScheme.surfaceContainerLowest;
    }

    final double contrastOnSurface =
        _contrastRatio(cardColor, colorScheme.onSurface);
    final double contrastOnInverse =
        _contrastRatio(cardColor, colorScheme.onInverseSurface);
    final Color base = contrastOnSurface >= contrastOnInverse
        ? colorScheme.onSurface
        : colorScheme.onInverseSurface;

    return QuoteCardColors(
      cardColor: cardColor,
      primaryTextColor: base.withValues(alpha: 0.9),
      secondaryTextColor: base.withValues(alpha: 0.7),
      iconColor: base.withValues(alpha: 0.65),
      baseContentColor: base,
    );
  }
}

class QuoteTagChip extends StatelessWidget {
  final NoteTag tag;
  final Color secondaryTextColor;
  final Color baseContentColor;
  final bool highlighted;

  const QuoteTagChip({
    super.key,
    required this.tag,
    required this.secondaryTextColor,
    required this.baseContentColor,
    this.highlighted = false,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: baseContentColor.withValues(
          alpha: highlighted ? 0.15 : 0.08,
        ),
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).buttonRadius),
        border: Border.all(
          color: baseContentColor.withValues(
            alpha: highlighted ? 0.4 : 0.15,
          ),
          width: highlighted ? 1.0 : 0.5,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (tag.iconName?.isNotEmpty == true) ...[
            if (IconUtils.isEmoji(tag.iconName!)) ...[
              Text(
                IconUtils.getDisplayIcon(tag.iconName!),
                style: const TextStyle(fontSize: 12),
              ),
              const SizedBox(width: 3),
            ] else ...[
              Icon(
                IconUtils.getIconData(tag.iconName!),
                size: 12,
                color: secondaryTextColor,
              ),
              const SizedBox(width: 3),
            ],
          ],
          Text(
            tag.name,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: secondaryTextColor, fontSize: 11),
          ),
        ],
      ),
    );
  }
}
