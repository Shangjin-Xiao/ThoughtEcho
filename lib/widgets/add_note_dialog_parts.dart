import 'package:flutter/material.dart';

import '../extensions/note_tag_localization_extension.dart';
import '../gen_l10n/app_localizations.dart';
import '../models/note_tag.dart';
import '../services/database_service.dart';
import '../theme/theme_style.dart';
import '../utils/app_scroll_behavior.dart';
import '../utils/icon_utils.dart';

/// 只让外层边距响应键盘 inset，避免键盘动画驱动整个弹窗内容重建。
///
/// 退场期间（路由动画走 reverse）改用最后一次的 inset：弹窗下滑和键盘收起是两段
/// 各自独立的动画，而键盘在不少机型上是一帧收完的。底部内边距跟着塌掉的话，
/// 弹窗会先瞬间掉下去一个键盘的高度，剩下那点位移根本看不出是动画。
class KeyboardInsetPadding extends StatefulWidget {
  final Widget child;
  final ValueChanged<double>? onInsetBuild;

  const KeyboardInsetPadding(
      {super.key, required this.child, this.onInsetBuild});

  @override
  State<KeyboardInsetPadding> createState() => _KeyboardInsetPaddingState();
}

class _KeyboardInsetPaddingState extends State<KeyboardInsetPadding> {
  double _lastInset = 0;
  bool _wasPresented = false;

  @override
  Widget build(BuildContext context) {
    final liveInset = MediaQuery.viewInsetsOf(context).bottom;
    final status = ModalRoute.of(context)?.animation?.status;
    if (status != null && status != AnimationStatus.dismissed) {
      _wasPresented = true;
    }
    // dismissed 也要冻结，但只在弹过一次之后：首帧的 dismissed 是入场前的状态，
    // 那时候冻结会把编辑已有笔记（进来时键盘还开着）的初始内边距顶掉。
    final isLeaving = status == AnimationStatus.reverse ||
        (status == AnimationStatus.dismissed && _wasPresented);
    final keyboardInset = isLeaving ? _lastInset : liveInset;
    if (!isLeaving) {
      _lastInset = liveInset;
    }
    widget.onInsetBuild?.call(keyboardInset);
    return Padding(
      padding: EdgeInsets.only(
        bottom: keyboardInset,
        left: 16,
        right: 16,
        top: 16,
      ),
      child: RepaintBoundary(
        child: widget.child,
      ),
    );
  }
}

/// 标签选择区域 - 独立组件，避免AddNoteDialog重建时重复构建
class TagSelectionSection extends StatefulWidget {
  final List<NoteTag> tags;
  final List<String> selectedTagIds;
  final ValueChanged<List<String>> onSelectionChanged;
  final bool isLoading;

  const TagSelectionSection({
    super.key,
    required this.tags,
    required this.selectedTagIds,
    required this.onSelectionChanged,
    this.isLoading = false,
  });

  @override
  State<TagSelectionSection> createState() => _TagSelectionSectionState();
}

class _TagSelectionSectionState extends State<TagSelectionSection> {
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  List<NoteTag> _filteredTags = [];
  bool _isExpanded = false;

  @override
  void initState() {
    super.initState();
    // 性能优化：初始化时不过滤标签，只在展开时才处理
    _searchController.addListener(_onSearchChanged);
  }

  @override
  void dispose() {
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(TagSelectionSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 只在已展开的情况下才更新过滤
    if (_isExpanded && oldWidget.tags != widget.tags) {
      _updateFilteredTags(_searchController.text);
    }
  }

  void _onSearchChanged() {
    _updateFilteredTags(_searchController.text);
  }

  void _updateFilteredTags(String query) {
    setState(() {
      if (query.isEmpty) {
        _filteredTags = widget.tags;
      } else {
        final lowerQuery = query.toLowerCase();
        final l10n = AppLocalizations.of(context);
        _filteredTags = widget.tags
            .where(
              (tag) => tag.localizedName(l10n).toLowerCase().contains(
                    lowerQuery,
                  ),
            )
            .toList();
      }
    });
  }

  void _toggleTag(String tagId, bool selected) {
    final newSelection = List<String>.from(widget.selectedTagIds);
    if (selected) {
      newSelection.add(tagId);
    } else {
      newSelection.remove(tagId);
    }
    widget.onSelectionChanged(newSelection);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (widget.tags.isEmpty) {
      return Center(child: Text(l10n.noTagsAvailableHint));
    }

    return ExpansionTile(
      title: Row(
        children: [
          Flexible(
            child: Text(
              l10n.selectTagsWithCount(widget.selectedTagIds.length),
              style: Theme.of(context).textTheme.titleSmall,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (widget.isLoading) ...[
            const SizedBox(width: 8),
            const SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ],
        ],
      ),
      leading: const Icon(Icons.tag),
      initiallyExpanded: _isExpanded,
      onExpansionChanged: (expanded) {
        setState(() {
          _isExpanded = expanded;
          // 性能优化：只在首次展开时初始化过滤列表
          if (expanded && _filteredTags.isEmpty) {
            _filteredTags = widget.tags;
          }
        });
      },
      childrenPadding: const EdgeInsets.symmetric(
        horizontal: 16.0,
        vertical: 8.0,
      ),
      children: [
        if (_isExpanded) // ✅ 只在展开时构建内容
          _TagSelectionContent(
            searchController: _searchController,
            scrollController: _scrollController,
            filteredTags: _filteredTags,
            selectedTagIds: widget.selectedTagIds,
            onToggleTag: _toggleTag,
          ),
      ],
    );
  }
}

/// 标签选择内容 - 进一步拆分，使用const优化
class _TagSelectionContent extends StatelessWidget {
  final TextEditingController searchController;
  final ScrollController scrollController;
  final List<NoteTag> filteredTags;
  final List<String> selectedTagIds;
  final void Function(String tagId, bool selected) onToggleTag;

  const _TagSelectionContent({
    required this.searchController,
    required this.scrollController,
    required this.filteredTags,
    required this.selectedTagIds,
    required this.onToggleTag,
  });

  double _computeTagListHeight() {
    const double minHeight = 160.0;
    const double maxHeight = 280.0;
    const double itemHeight = 52.0;

    if (filteredTags.isEmpty) {
      return minHeight;
    }

    final int visibleCount = filteredTags.length < 6 ? filteredTags.length : 6;
    final double estimatedHeight = visibleCount * itemHeight;
    return estimatedHeight.clamp(minHeight, maxHeight);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          controller: searchController,
          decoration: InputDecoration(
            hintText: l10n.searchTags,
            prefixIcon: const Icon(Icons.search),
            border: const OutlineInputBorder(),
            contentPadding: const EdgeInsets.symmetric(
              vertical: 8.0,
              horizontal: 12.0,
            ),
          ),
        ),
        const SizedBox(height: 8),
        if (filteredTags.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Center(child: Text(l10n.noMatchingTags)),
          )
        else
          RepaintBoundary(
            // ✅ 隔离标签列表的重绘
            child: SizedBox(
              height: _computeTagListHeight(),
              child: wrapWithDesktopScrollbar(
                context,
                controller: scrollController,
                thumbVisibility: filteredTags.length > 6,
                child: ListView.builder(
                  controller: scrollController,
                  padding: EdgeInsets.zero,
                  physics: const ClampingScrollPhysics(),
                  cacheExtent: 100.0, // ✅ 移动端减少预渲染
                  itemCount: filteredTags.length,
                  itemBuilder: (context, index) {
                    final tag = filteredTags[index];
                    return _TagListItem(
                      tag: tag,
                      isSelected: selectedTagIds.contains(tag.id),
                      onChanged: (selected) =>
                          onToggleTag(tag.id, selected ?? false),
                    );
                  },
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 单个标签项 - 使用const构造函数
class _TagListItem extends StatelessWidget {
  final NoteTag tag;
  final bool isSelected;
  final ValueChanged<bool?> onChanged;

  const _TagListItem({
    required this.tag,
    required this.isSelected,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final bool isEmoji = IconUtils.isEmoji(tag.iconName);
    final bool isHiddenTag = tag.id == DatabaseService.hiddenTagId;
    final String displayName = tag.localizedName(l10n);

    final Widget leading = isEmoji
        ? Text(
            IconUtils.getDisplayIcon(tag.iconName),
            style: const TextStyle(fontSize: 20),
          )
        : Icon(IconUtils.getIconData(tag.iconName));

    return CheckboxListTile(
      title: Row(
        children: [
          leading,
          const SizedBox(width: 8),
          Flexible(
            child: Text(displayName, overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
      subtitle: isHiddenTag
          ? Text(
              l10n.hiddenTagUsageHint,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            )
          : null,
      value: isSelected,
      dense: true,
      controlAffinity: ListTileControlAffinity.trailing,
      onChanged: onChanged,
    );
  }
}

/// 已选标签展示 - 独立组件
class SelectedTagsDisplay extends StatelessWidget {
  final List<String> selectedTagIds;
  final List<NoteTag> allTags;
  final ValueChanged<String> onRemoveTag;

  const SelectedTagsDisplay({
    super.key,
    required this.selectedTagIds,
    required this.allTags,
    required this.onRemoveTag,
  });

  @override
  Widget build(BuildContext context) {
    if (selectedTagIds.isEmpty) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.selectedTags,
            style: Theme.of(context).textTheme.labelMedium,
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 4.0,
            runSpacing: 4.0,
            children: () {
              final tagMap = {for (var t in allTags) t.id: t};
              return selectedTagIds.map((tagId) {
                final tag =
                    tagMap[tagId] ?? NoteTag(id: tagId, name: l10n.unknownTag);
                final String displayName = tag.localizedName(l10n);

                return Chip(
                  label: IconUtils.isEmoji(tag.iconName)
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              IconUtils.getDisplayIcon(tag.iconName),
                              style: const TextStyle(fontSize: 20),
                            ),
                            const SizedBox(width: 4),
                            Text(displayName,
                                style: const TextStyle(fontSize: 12)),
                          ],
                        )
                      : Text(displayName),
                  avatar: !IconUtils.isEmoji(tag.iconName)
                      ? Icon(IconUtils.getIconData(tag.iconName), size: 18)
                      : null,
                  deleteIcon: const Icon(Icons.cancel, size: 18),
                  onDeleted: () => onRemoveTag(tagId),
                );
              }).toList();
            }(),
          ),
        ],
      ),
    );
  }
}
