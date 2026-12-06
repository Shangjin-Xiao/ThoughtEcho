import 'package:flutter/material.dart';

import '../../extensions/note_tag_localization_extension.dart';
import '../../gen_l10n/app_localizations.dart';
import '../../models/note_tag.dart';
import '../../services/database_service.dart';
import '../../theme/theme_style.dart';
import '../../utils/icon_utils.dart';
import '../app_snackbar.dart';

/// 批量修改标签的结果。
class BatchTagEditResult {
  final List<String> addTagIds;
  final List<String> removeTagIds;

  const BatchTagEditResult({
    this.addTagIds = const [],
    this.removeTagIds = const [],
  });

  bool get isEmpty => addTagIds.isEmpty && removeTagIds.isEmpty;
}

enum _BatchTagEditMode { add, remove }

/// 打开批量修改标签底部弹窗（仅支持增量添加或移除，不覆盖原有标签，且自动排除隐藏标签）。
Future<BatchTagEditResult?> showBatchTagEditSheet({
  required BuildContext context,
  required List<NoteTag> tags,
  required int selectedNoteCount,
}) {
  final visibleTags = tags
      .where((tag) => tag.id != DatabaseService.hiddenTagId)
      .toList(growable: false);
  final colorScheme = Theme.of(context).colorScheme;

  return showModalBottomSheet<BatchTagEditResult>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: colorScheme.surfaceContainerLow,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(AppShapeTokens.of(context).dialogRadius),
      ),
    ),
    builder: (sheetContext) => _BatchTagEditSheet(
      tags: visibleTags,
      selectedNoteCount: selectedNoteCount,
    ),
  );
}

class _BatchTagEditSheet extends StatefulWidget {
  final List<NoteTag> tags;
  final int selectedNoteCount;

  const _BatchTagEditSheet({
    required this.tags,
    required this.selectedNoteCount,
  });

  @override
  State<_BatchTagEditSheet> createState() => _BatchTagEditSheetState();
}

class _BatchTagEditSheetState extends State<_BatchTagEditSheet> {
  _BatchTagEditMode _mode = _BatchTagEditMode.add;
  final Set<String> _selectedTagIds = <String>{};

  void _toggleTag(String tagId) {
    setState(() {
      if (!_selectedTagIds.remove(tagId)) {
        _selectedTagIds.add(tagId);
      }
    });
  }

  void _submit() {
    final l10n = AppLocalizations.of(context);
    if (_selectedTagIds.isEmpty) {
      AppSnackBar.warning(context, l10n.batchTagSelectAtLeastOne);
      return;
    }
    final ids = _selectedTagIds.toList(growable: false);
    Navigator.of(context).pop(
      _mode == _BatchTagEditMode.add
          ? BatchTagEditResult(addTagIds: ids)
          : BatchTagEditResult(removeTagIds: ids),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final shape = AppShapeTokens.of(context);
    final viewportHeight = MediaQuery.sizeOf(context).height;
    final maxHeight =
        viewportHeight < 520 ? viewportHeight * 0.88 : viewportHeight * 0.72;
    final isRemove = _mode == _BatchTagEditMode.remove;
    final hairline = shape.borderWidth > 0 ? shape.borderWidth : 1.0;
    final buttonShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(shape.buttonRadius),
    );
    // 「移除」模式整体换成危险色调：选中的标签、提示条与确认按钮一起变色，
    // 用户不必再读一遍文字就知道这一步是在做减法。
    final accent = isRemove ? colorScheme.error : colorScheme.primary;
    final accentContainer =
        isRemove ? colorScheme.errorContainer : colorScheme.secondaryContainer;
    final onAccentContainer = isRemove
        ? colorScheme.onErrorContainer
        : colorScheme.onSecondaryContainer;

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Padding(
          // 顶部留白交给系统拖拽指示条，这里只补左右与底部呼吸。
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: colorScheme.primaryContainer,
                    ),
                    child: Icon(
                      Icons.sell_outlined,
                      size: 18,
                      color: colorScheme.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      l10n.batchEditTagsTitle(widget.selectedNoteCount),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 20),
                    color: colorScheme.onSurfaceVariant,
                    visualDensity: VisualDensity.compact,
                    tooltip:
                        MaterialLocalizations.of(context).closeButtonTooltip,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SegmentedButton<_BatchTagEditMode>(
                        key: const ValueKey('batch_tag_mode_segment'),
                        showSelectedIcon: false,
                        style: SegmentedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          selectedBackgroundColor: accentContainer,
                          selectedForegroundColor: onAccentContainer,
                          side: BorderSide(
                            color: colorScheme.outlineVariant,
                            width: hairline,
                          ),
                          shape: buttonShape,
                        ),
                        segments: [
                          ButtonSegment<_BatchTagEditMode>(
                            value: _BatchTagEditMode.add,
                            icon:
                                const Icon(Icons.add_circle_outline, size: 18),
                            label: Text(l10n.batchTagModeAdd),
                          ),
                          ButtonSegment<_BatchTagEditMode>(
                            value: _BatchTagEditMode.remove,
                            icon: const Icon(
                              Icons.remove_circle_outline,
                              size: 18,
                            ),
                            label: Text(l10n.batchTagModeRemove),
                          ),
                        ],
                        selected: {_mode},
                        onSelectionChanged: (selection) {
                          if (selection.isEmpty) return;
                          setState(() {
                            _mode = selection.first;
                          });
                        },
                      ),
                      const SizedBox(height: 12),
                      AnimatedSwitcher(
                        duration: const Duration(milliseconds: 180),
                        child: Row(
                          key: ValueKey<_BatchTagEditMode>(_mode),
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: Icon(
                                isRemove
                                    ? Icons.remove_circle_outline
                                    : Icons.info_outline,
                                size: 16,
                                color: isRemove
                                    ? colorScheme.error
                                    : colorScheme.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                isRemove
                                    ? l10n.batchTagRemoveHint
                                    : l10n.batchTagAddHint,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),
                      if (widget.tags.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 28),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.label_off_outlined,
                                size: 32,
                                color: colorScheme.onSurfaceVariant
                                    .withValues(alpha: 0.6),
                              ),
                              const SizedBox(height: 10),
                              Text(
                                l10n.batchTagEmptyHint,
                                textAlign: TextAlign.center,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        )
                      else
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final tag in widget.tags)
                              _buildTagChip(
                                tag: tag,
                                l10n: l10n,
                                colorScheme: colorScheme,
                                textTheme: theme.textTheme,
                                selected: _selectedTagIds.contains(tag.id),
                                accent: accent,
                                accentContainer: accentContainer,
                                onAccentContainer: onAccentContainer,
                                hairline: hairline,
                                buttonShape: buttonShape,
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: colorScheme.onSurfaceVariant,
                        side: BorderSide(
                          color: colorScheme.outlineVariant,
                          width: hairline,
                        ),
                        shape: buttonShape,
                      ),
                      child: Text(l10n.cancel),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('batch_tag_apply_button'),
                      onPressed: _selectedTagIds.isEmpty ? null : _submit,
                      style: FilledButton.styleFrom(
                        backgroundColor: accent,
                        foregroundColor: isRemove
                            ? colorScheme.onError
                            : colorScheme.onPrimary,
                        shape: buttonShape,
                      ),
                      child: Text(l10n.batchTagApplyButton),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTagChip({
    required NoteTag tag,
    required AppLocalizations l10n,
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required bool selected,
    required Color accent,
    required Color accentContainer,
    required Color onAccentContainer,
    required double hairline,
    required OutlinedBorder buttonShape,
  }) {
    return FilterChip(
      key: ValueKey('batch_tag_chip_${tag.id}'),
      selected: selected,
      // 选中态用实心对勾替换标签图标，避免图标与对勾叠在一起错位。
      showCheckmark: false,
      avatar: selected
          ? Icon(Icons.check_circle, size: 18, color: accent)
          : _buildTagAvatar(tag, colorScheme),
      label: Text(tag.localizedName(l10n)),
      labelStyle: textTheme.labelLarge?.copyWith(
        color: selected ? onAccentContainer : colorScheme.onSurface,
      ),
      onSelected: (_) => _toggleTag(tag.id),
      backgroundColor: colorScheme.surface,
      selectedColor: accentContainer,
      side: BorderSide(
        color: selected
            ? accent.withValues(alpha: 0.5)
            : colorScheme.outlineVariant,
        width: hairline,
      ),
      shape: buttonShape,
    );
  }

  Widget? _buildTagAvatar(NoteTag tag, ColorScheme colorScheme) {
    final iconName = tag.iconName;
    if (iconName == null || iconName.isEmpty) {
      return Icon(
        Icons.label_outline,
        size: 16,
        color: colorScheme.onSurfaceVariant,
      );
    }
    if (IconUtils.isEmoji(iconName)) {
      return Text(IconUtils.getDisplayIcon(iconName));
    }
    return Icon(
      IconUtils.getIconData(iconName),
      size: 16,
      color: colorScheme.onSurfaceVariant,
    );
  }
}
