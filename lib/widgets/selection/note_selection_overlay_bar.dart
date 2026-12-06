import 'package:flutter/material.dart';

import '../../gen_l10n/app_localizations.dart';
import '../../theme/theme_style.dart';

/// 次级快捷选区动作（例如「一键选同月」「一键选同标签」）。
class NoteSelectionQuickChip {
  final Key? key;
  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  const NoteSelectionQuickChip({
    this.key,
    required this.icon,
    required this.label,
    this.onPressed,
  });
}

/// 底部批量操作栏中的单个操作项。
class NoteSelectionActionItem {
  final Key? key;
  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool isDestructive;
  final bool isPrimary;

  const NoteSelectionActionItem({
    this.key,
    required this.icon,
    required this.label,
    this.onPressed,
    this.isDestructive = false,
    this.isPrimary = false,
  });
}

/// 选择态浮层的统一外壳：实底表面 + 克制描边 + 令牌投影。
///
/// 投影画在外层 [DecoratedBox]、描边交给 [Material] 的 shape，这样
/// 墨水波纹会被同一个圆角裁切，不会溢出到描边外。纸墨 / 素笺风格下
/// 投影令牌会自动压扁，描边宽度跟随 [AppShapeTokens.borderWidth]。
class _SelectionSurface extends StatelessWidget {
  final List<BoxShadow> shadow;
  final Widget child;

  const _SelectionSurface({required this.shadow, required this.child});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final shape = AppShapeTokens.of(context);
    final radius = BorderRadius.circular(shape.cardRadius);

    return DecoratedBox(
      decoration: BoxDecoration(borderRadius: radius, boxShadow: shadow),
      child: Material(
        color: colorScheme.surfaceContainerHigh,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(
            color: colorScheme.outlineVariant.withValues(alpha: 0.6),
            width: _hairline(shape),
          ),
        ),
        child: child,
      ),
    );
  }
}

double _hairline(AppShapeTokens shape) =>
    shape.borderWidth > 0 ? shape.borderWidth : 1.0;

/// 通用顶部多选控制条（笔记主页与回收站复用）。
class NoteSelectionTopBar extends StatelessWidget {
  final int selectedCount;
  final bool isAllLoadedSelected;
  final bool canSelectAll;
  final VoidCallback onCancel;
  final VoidCallback onToggleSelectAll;
  final List<NoteSelectionQuickChip> quickChips;

  const NoteSelectionTopBar({
    super.key,
    required this.selectedCount,
    required this.isAllLoadedSelected,
    required this.canSelectAll,
    required this.onCancel,
    required this.onToggleSelectAll,
    this.quickChips = const [],
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final shape = AppShapeTokens.of(context);
    final l10n = AppLocalizations.of(context);
    final buttonShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(shape.buttonRadius),
    );

    return _SelectionSurface(
      shadow: shape.raisedShadow,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: LayoutBuilder(
              builder: (context, constraints) {
                // 两侧按钮各自封顶，长语种（德/法）在窄屏下省略号收尾，
                // 而不是把中间的计数挤没或整行溢出。
                final sideMaxWidth = constraints.maxWidth * 0.36;
                return Row(
                  children: [
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: sideMaxWidth),
                      child: TextButton(
                        key: const ValueKey('note_selection_cancel_button'),
                        onPressed: onCancel,
                        style: TextButton.styleFrom(
                          foregroundColor: colorScheme.onSurfaceVariant,
                          visualDensity: VisualDensity.compact,
                          shape: buttonShape,
                        ),
                        child: Text(
                          l10n.cancel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    Expanded(
                      child: _SelectionCountLabel(
                        count: selectedCount,
                        text: l10n.selectionModeCount(selectedCount),
                      ),
                    ),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: sideMaxWidth),
                      child: TextButton(
                        key: const ValueKey('note_selection_toggle_all_button'),
                        onPressed: canSelectAll ? onToggleSelectAll : null,
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          shape: buttonShape,
                        ),
                        child: AnimatedSwitcher(
                          duration: const Duration(milliseconds: 180),
                          child: Text(
                            isAllLoadedSelected
                                ? l10n.deselectAllLoaded
                                : l10n.selectAllLoaded,
                            key: ValueKey<bool>(isAllLoadedSelected),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
          if (quickChips.isNotEmpty) ...[
            Divider(
              height: _hairline(shape),
              thickness: _hairline(shape),
              indent: 12,
              endIndent: 12,
              color: colorScheme.outlineVariant.withValues(alpha: 0.45),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.center,
                children: [
                  for (final chip in quickChips)
                    ActionChip(
                      key: chip.key,
                      avatar: Icon(chip.icon, size: 16),
                      label: Text(
                        chip.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      labelStyle: theme.textTheme.labelMedium,
                      onPressed: chip.onPressed,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      backgroundColor: colorScheme.surfaceContainerLow,
                      side: BorderSide(
                        color: colorScheme.outlineVariant.withValues(
                          alpha: chip.onPressed == null ? 0.35 : 0.7,
                        ),
                        width: _hairline(shape),
                      ),
                      shape: buttonShape,
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 「已选 N 项」：计数变化时轻微上滑淡入，0 项时降为次要色。
class _SelectionCountLabel extends StatelessWidget {
  final int count;
  final String text;

  const _SelectionCountLabel({required this.count, required this.text});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Semantics(
      liveRegion: true,
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 200),
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        layoutBuilder: (currentChild, previousChildren) => Stack(
          alignment: Alignment.center,
          children: [
            ...previousChildren,
            if (currentChild != null) currentChild,
          ],
        ),
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.3),
              end: Offset.zero,
            ).animate(animation),
            child: child,
          ),
        ),
        child: KeyedSubtree(
          key: ValueKey<int>(count),
          child: Text(
            text,
            key: const ValueKey('note_selection_count_text'),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium?.copyWith(
              color: count > 0
                  ? colorScheme.onSurface
                  : colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

/// 通用底部批量操作栏（笔记主页与回收站复用）。
class NoteSelectionBottomBar extends StatelessWidget {
  final List<NoteSelectionActionItem> actions;
  final bool isBusy;

  const NoteSelectionBottomBar({
    super.key,
    required this.actions,
    this.isBusy = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final shape = AppShapeTokens.of(context);

    final children = <Widget>[];
    for (var i = 0; i < actions.length; i++) {
      final action = actions[i];
      // 破坏性操作与其余操作之间放一道细分隔，给「删除」留出一点安全距离。
      if (i > 0 && action.isDestructive && !actions[i - 1].isDestructive) {
        children.add(
          Container(
            width: _hairline(shape),
            height: 28,
            margin: const EdgeInsets.symmetric(horizontal: 2),
            color: colorScheme.outlineVariant.withValues(alpha: 0.6),
          ),
        );
      }
      children.add(
        Expanded(
          child: _SelectionActionButton(
            action: action,
            isBusy: isBusy,
            colorScheme: colorScheme,
            shape: shape,
            textTheme: theme.textTheme,
          ),
        ),
      );
    }

    return _SelectionSurface(
      shadow: shape.accentShadow,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(children: children),
      ),
    );
  }
}

class _SelectionActionButton extends StatelessWidget {
  final NoteSelectionActionItem action;
  final bool isBusy;
  final ColorScheme colorScheme;
  final AppShapeTokens shape;
  final TextTheme textTheme;

  const _SelectionActionButton({
    required this.action,
    required this.isBusy,
    required this.colorScheme,
    required this.shape,
    required this.textTheme,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = !isBusy && action.onPressed != null;
    final Color iconColor;
    final Color labelColor;
    final Color iconBackground;
    if (!enabled) {
      iconColor = colorScheme.onSurface.withValues(alpha: 0.38);
      labelColor = iconColor;
      iconBackground = colorScheme.onSurface.withValues(alpha: 0);
    } else if (action.isDestructive) {
      iconColor = colorScheme.error;
      labelColor = colorScheme.error;
      iconBackground = colorScheme.errorContainer.withValues(alpha: 0.55);
    } else if (action.isPrimary) {
      iconColor = colorScheme.onPrimaryContainer;
      labelColor = colorScheme.primary;
      iconBackground = colorScheme.primaryContainer.withValues(alpha: 0.8);
    } else {
      iconColor = colorScheme.onSurface;
      labelColor = colorScheme.onSurfaceVariant;
      iconBackground = colorScheme.onSurface.withValues(alpha: 0);
    }

    return Semantics(
      button: true,
      enabled: enabled,
      label: action.label,
      excludeSemantics: true,
      onTap: enabled ? action.onPressed : null,
      child: InkWell(
        key: action.key,
        onTap: enabled ? action.onPressed : null,
        borderRadius: BorderRadius.circular(shape.buttonRadius),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOut,
                width: 44,
                height: 28,
                decoration: ShapeDecoration(
                  shape: const StadiumBorder(),
                  color: iconBackground,
                ),
                child: Icon(action.icon, size: 20, color: iconColor),
              ),
              const SizedBox(height: 4),
              AnimatedDefaultTextStyle(
                duration: const Duration(milliseconds: 180),
                style: (textTheme.labelSmall ?? const TextStyle())
                    .copyWith(color: labelColor),
                child: Text(
                  action.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
