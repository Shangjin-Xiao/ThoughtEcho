import 'package:flutter/material.dart';

import '../../gen_l10n/app_localizations.dart';

/// 实验性功能标签组件（当前仅用于仍处于实验阶段的 Dreaming 等独立开关项）。
class ExperimentalBadge extends StatelessWidget {
  final bool compact;
  final EdgeInsetsGeometry? padding;
  final VoidCallback? onTap;

  const ExperimentalBadge({
    super.key,
    this.compact = false,
    this.padding,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final colorScheme = theme.colorScheme;

    final badgeBg = colorScheme.tertiaryContainer.withValues(alpha: 0.85);
    final badgeFg = colorScheme.onTertiaryContainer;
    final borderRadius = BorderRadius.circular(compact ? 6 : 8);

    final Widget badgeContent = Container(
      padding: padding ??
          EdgeInsets.symmetric(
            horizontal: compact ? 6 : 8,
            vertical: compact ? 2 : 3,
          ),
      decoration: BoxDecoration(
        color: badgeBg,
        borderRadius: borderRadius,
        border: Border.all(
          color: colorScheme.tertiary.withValues(alpha: 0.35),
          width: 0.8,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(
            Icons.science_outlined,
            size: compact ? 11 : 13,
            color: badgeFg,
          ),
          const SizedBox(width: 3),
          Text(
            l10n.experimentalTag,
            style: theme.textTheme.labelSmall?.copyWith(
              color: badgeFg,
              height: 1.1,
            ),
          ),
        ],
      ),
    );

    if (onTap == null) {
      return badgeContent;
    }

    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: borderRadius,
        onTap: onTap,
        child: badgeContent,
      ),
    );
  }
}
