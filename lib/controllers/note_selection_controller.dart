import 'dart:collection';

import 'package:flutter/foundation.dart';

/// 通用笔记多选状态控制器（供笔记主页与回收站共同复用）。
///
/// 独立持有选择态与已选 ID 集合，通过 [ChangeNotifier] 与 [isSelectionModeListenable]
/// 驱动局部重建，避免在切换勾选时触发整个列表页 `setState`。
class NoteSelectionController extends ChangeNotifier {
  final ValueNotifier<bool> _isSelectionModeNotifier =
      ValueNotifier<bool>(false);
  final LinkedHashSet<String> _selectedIds = LinkedHashSet<String>();
  bool _disposed = false;

  /// 是否处于多选模式。
  bool get isSelectionMode => _isSelectionModeNotifier.value;

  /// 仅在进入/退出多选模式时触发通知，适合驱动顶/底悬浮栏和返回键拦截。
  ValueListenable<bool> get isSelectionModeListenable =>
      _isSelectionModeNotifier;

  /// 当前已选中的笔记 ID 不可变视图（保持勾选先后顺序）。
  Set<String> get selectedIds => UnmodifiableSetView<String>(_selectedIds);

  /// 当前已选中数量。
  int get selectedCount => _selectedIds.length;

  /// 是否尚未选中任何笔记。
  bool get isEmpty => _selectedIds.isEmpty;

  /// 是否至少选中了一条笔记。
  bool get isNotEmpty => _selectedIds.isNotEmpty;

  /// 判断指定 ID 是否被选中。
  bool isSelected(String id) => _selectedIds.contains(id);

  /// 判断当前已加载的有效 ID 是否已全部选中。
  ///
  /// 若 [loadedIds] 中无有效非空 ID，返回 `false`。
  bool isAllLoadedSelected(Iterable<String> loadedIds) {
    var validCount = 0;
    for (final id in loadedIds) {
      if (id.isEmpty) continue;
      validCount++;
      if (!_selectedIds.contains(id)) {
        return false;
      }
    }
    return validCount > 0;
  }

  /// 进入多选模式，可选默认勾选 [initialId]。
  ///
  /// 若 [clearExisting] 为 `true`（默认），在进入前清空历史残留选区。
  void enter([String? initialId, bool clearExisting = true]) {
    if (_disposed) return;
    var changed = false;

    if (clearExisting && _selectedIds.isNotEmpty) {
      _selectedIds.clear();
      changed = true;
    }

    if (initialId != null && initialId.isNotEmpty) {
      if (_selectedIds.add(initialId)) {
        changed = true;
      }
    }

    if (!_isSelectionModeNotifier.value) {
      _isSelectionModeNotifier.value = true;
      changed = true;
    }

    if (changed) {
      notifyListeners();
    }
  }

  /// 退出多选模式并清空所有选中状态。
  void exit() {
    if (_disposed) return;
    final hadMode = _isSelectionModeNotifier.value;
    final hadSelection = _selectedIds.isNotEmpty;
    if (!hadMode && !hadSelection) return;

    _selectedIds.clear();
    if (hadMode) {
      _isSelectionModeNotifier.value = false;
    }
    notifyListeners();
  }

  /// 切换单条笔记的选中状态。
  ///
  /// 若尚未处于多选模式，默认忽略（调用方应通过 [enter] 显式进入）。
  void toggle(String id) {
    if (_disposed || !isSelectionMode || id.isEmpty) return;
    if (_selectedIds.contains(id)) {
      _selectedIds.remove(id);
    } else {
      _selectedIds.add(id);
    }
    notifyListeners();
  }

  /// 增量批量勾选一组 ID（供「选同月」「选同标签」等快捷选区复用）。
  ///
  /// 返回本次实际新增勾选的数量。
  int selectIds(Iterable<String> ids) {
    if (_disposed || !isSelectionMode) return 0;
    var addedCount = 0;
    for (final id in ids) {
      if (id.isNotEmpty && _selectedIds.add(id)) {
        addedCount++;
      }
    }
    if (addedCount > 0) {
      notifyListeners();
    }
    return addedCount;
  }

  /// 批量移除指定 ID 的选中状态（例如单条或批量删除/恢复后调用）。
  ///
  /// 返回实际被移除的数量。
  int removeIds(Iterable<String> ids) {
    if (_disposed || _selectedIds.isEmpty) return 0;
    var removedCount = 0;
    for (final id in ids) {
      if (_selectedIds.remove(id)) {
        removedCount++;
      }
    }
    if (removedCount > 0) {
      notifyListeners();
    }
    return removedCount;
  }

  /// 切换「全选当前已加载项 / 清空已加载项」。
  void toggleSelectAll(Iterable<String> loadedIds) {
    if (_disposed || !isSelectionMode) return;
    final validIds = loadedIds.where((id) => id.isNotEmpty).toList();
    if (validIds.isEmpty) return;

    if (isAllLoadedSelected(validIds)) {
      var removed = false;
      for (final id in validIds) {
        if (_selectedIds.remove(id)) {
          removed = true;
        }
      }
      if (removed) {
        notifyListeners();
      }
    } else {
      selectIds(validIds);
    }
  }

  /// 清空所有已选中的 ID，保持多选模式开启。
  void clearSelection() {
    if (_disposed || _selectedIds.isEmpty) return;
    _selectedIds.clear();
    notifyListeners();
  }

  /// 裁剪不再存在于 [validIds] 集合中的幽灵选中 ID。
  ///
  /// 可选当 [exitIfEmpty] 为 `true` 且裁剪后 [validIds] 本身为空时自动退出多选模式。
  void pruneNotIn(Set<String> validIds, {bool exitIfEmpty = false}) {
    if (_disposed) return;
    final beforeLen = _selectedIds.length;
    _selectedIds.removeWhere((id) => !validIds.contains(id));
    final removedAny = _selectedIds.length != beforeLen;

    if (exitIfEmpty && validIds.isEmpty && isSelectionMode) {
      _isSelectionModeNotifier.value = false;
      notifyListeners();
      return;
    }

    if (removedAny) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _isSelectionModeNotifier.dispose();
    super.dispose();
  }
}
