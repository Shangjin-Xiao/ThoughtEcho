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

    return Material(
      color: colorScheme.surfaceContainerHigh.withValues(alpha: 0.96),
      borderRadius: BorderRadius.circular(shape.cardRadius),
      elevation: 0,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(shape.cardRadius),
          border: Border.all(
            color: colorScheme.outlineVariant.withValues(alpha: 0.5),
            width: shape.borderWidth > 0 ? shape.borderWidth : 1.0,
          ),
          boxShadow: shape.restShadow,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                TextButton(
                  key: const ValueKey('note_selection_cancel_button'),
                  onPressed: onCancel,
                  child: Text(l10n.cancel),
                ),
                Expanded(
                  child: Text(
                    l10n.selectionModeCount(selectedCount),
                    key: const ValueKey('note_selection_count_text'),
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                TextButton(
                  key: const ValueKey('note_selection_toggle_all_button'),
                  onPressed: canSelectAll ? onToggleSelectAll : null,
                  child: Text(
                    isAllLoadedSelected
                        ? l10n.deselectAllLoaded
                        : l10n.selectAllLoaded,
                  ),
                ),
              ],
            ),
            if (quickChips.isNotEmpty) ...[
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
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
                          style: theme.textTheme.labelMedium,
                        ),
                        onPressed: chip.onPressed,
                        visualDensity: VisualDensity.compact,
                        shape: RoundedRectangleBorder(
                          borderRadius:
                              BorderRadius.circular(shape.buttonRadius),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ],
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

    return Material(
      color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.96),
      borderRadius: BorderRadius.circular(shape.cardRadius),
      elevation: 0,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(shape.cardRadius),
          border: Border.all(
            color: colorScheme.outlineVariant.withValues(alpha: 0.5),
            width: shape.borderWidth > 0 ? shape.borderWidth : 1.0,
          ),
          boxShadow: shape.raisedShadow,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: Row(
          children: [
            for (final action in actions)
              Expanded(
                child: _SelectionActionButton(
                  action: action,
                  isBusy: isBusy,
                  colorScheme: colorScheme,
                  shape: shape,
                  textTheme: theme.textTheme,
                ),
              ),
          ],
        ),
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
    final Color foregroundColor;
    if (!enabled) {
      foregroundColor = colorScheme.onSurface.withValues(alpha: 0.38);
    } else if (action.isDestructive) {
      foregroundColor = colorScheme.error;
    } else if (action.isPrimary) {
      foregroundColor = colorScheme.primary;
    } else {
      foregroundColor = colorScheme.onSurface;
    }

    return Semantics(
      button: true,
      enabled: enabled,
      label: action.label,
      child: InkWell(
        key: action.key,
        onTap: enabled ? action.onPressed : null,
        borderRadius: BorderRadius.circular(shape.buttonRadius),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(action.icon, size: 20, color: foregroundColor),
              const SizedBox(height: 4),
              Text(
                action.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall?.copyWith(color: foregroundColor),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
