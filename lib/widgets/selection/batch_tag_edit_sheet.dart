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

  return showModalBottomSheet<BatchTagEditResult>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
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
    final maxHeight = MediaQuery.sizeOf(context).height * 0.72;

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.batchEditTagsTitle(widget.selectedNoteCount),
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 20),
                    tooltip:
                        MaterialLocalizations.of(context).closeButtonTooltip,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SegmentedButton<_BatchTagEditMode>(
                key: const ValueKey('batch_tag_mode_segment'),
                segments: [
                  ButtonSegment<_BatchTagEditMode>(
                    value: _BatchTagEditMode.add,
                    icon: const Icon(Icons.add_circle_outline, size: 18),
                    label: Text(l10n.batchTagModeAdd),
                  ),
                  ButtonSegment<_BatchTagEditMode>(
                    value: _BatchTagEditMode.remove,
                    icon: const Icon(Icons.remove_circle_outline, size: 18),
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
              const SizedBox(height: 10),
              Text(
                _mode == _BatchTagEditMode.add
                    ? l10n.batchTagAddHint
                    : l10n.batchTagRemoveHint,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              if (widget.tags.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    l10n.batchTagEmptyHint,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                Flexible(
                  child: SingleChildScrollView(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final tag in widget.tags)
                          FilterChip(
                            key: ValueKey('batch_tag_chip_${tag.id}'),
                            selected: _selectedTagIds.contains(tag.id),
                            avatar: _buildTagAvatar(tag, colorScheme),
                            label: Text(tag.localizedName(l10n)),
                            onSelected: (_) => _toggleTag(tag.id),
                            shape: RoundedRectangleBorder(
                              borderRadius:
                                  BorderRadius.circular(shape.buttonRadius),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      style: OutlinedButton.styleFrom(
                        shape: RoundedRectangleBorder(
                          borderRadius:
                              BorderRadius.circular(shape.buttonRadius),
                        ),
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
                        shape: RoundedRectangleBorder(
                          borderRadius:
                              BorderRadius.circular(shape.buttonRadius),
                        ),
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
