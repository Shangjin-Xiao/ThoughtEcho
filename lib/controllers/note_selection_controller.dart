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
  final Map<String, Set<VoidCallback>> _itemListeners =
      <String, Set<VoidCallback>>{};
  bool _disposed = false;

  /// 订阅单个笔记 ID 的选中态变更（仅在该 ID 自身选中布尔值翻转时触发）。
  void addItemSelectionListener(String id, VoidCallback listener) {
    if (_disposed || id.isEmpty) return;
    _itemListeners.putIfAbsent(id, () => <VoidCallback>{}).add(listener);
  }

  /// 取消订阅单个笔记 ID 的选中态变更。
  void removeItemSelectionListener(String id, VoidCallback listener) {
    final listeners = _itemListeners[id];
    if (listeners == null) return;
    listeners.remove(listener);
    if (listeners.isEmpty) {
      _itemListeners.remove(id);
    }
  }

  void _notifyItemListener(String id) {
    if (_disposed) return;
    final listeners = _itemListeners[id];
    if (listeners == null || listeners.isEmpty) return;
    if (listeners.length == 1) {
      listeners.first();
      return;
    }
    for (final listener in List<VoidCallback>.of(listeners)) {
      if (_disposed) return;
      listener();
    }
  }

  void _notifyItemListeners(Iterable<String> ids) {
    if (_disposed || _itemListeners.isEmpty) return;
    for (final id in ids) {
      if (_disposed) return;
      _notifyItemListener(id);
    }
  }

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
    List<String>? changedItemIds;

    if (clearExisting && _selectedIds.isNotEmpty) {
      final hadInitial = initialId != null &&
          initialId.isNotEmpty &&
          _selectedIds.contains(initialId);
      changedItemIds = <String>[
        for (final id in _selectedIds)
          if (id != initialId) id,
      ];
      _selectedIds.clear();
      if (hadInitial) {
        _selectedIds.add(initialId);
      }
      if (changedItemIds.isNotEmpty) {
        changed = true;
      }
    }

    if (initialId != null && initialId.isNotEmpty) {
      if (_selectedIds.add(initialId)) {
        (changedItemIds ??= <String>[]).add(initialId);
        changed = true;
      }
    }

    if (!_isSelectionModeNotifier.value) {
      _isSelectionModeNotifier.value = true;
      changed = true;
    }

    if (changedItemIds != null && changedItemIds.isNotEmpty) {
      _notifyItemListeners(changedItemIds);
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

    final removedIds =
        hadSelection ? List<String>.of(_selectedIds) : const <String>[];
    _selectedIds.clear();
    if (hadMode) {
      _isSelectionModeNotifier.value = false;
    }
    if (removedIds.isNotEmpty) {
      _notifyItemListeners(removedIds);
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
    _notifyItemListener(id);
    notifyListeners();
  }

  /// 增量批量勾选一组 ID（供「选同月」「选同标签」等快捷选区复用）。
  ///
  /// 返回本次实际新增勾选的数量。
  int selectIds(Iterable<String> ids) {
    if (_disposed || !isSelectionMode) return 0;
    List<String>? addedIds;
    for (final id in ids) {
      if (id.isNotEmpty && _selectedIds.add(id)) {
        (addedIds ??= <String>[]).add(id);
      }
    }
    if (addedIds != null) {
      _notifyItemListeners(addedIds);
      notifyListeners();
      return addedIds.length;
    }
    return 0;
  }

  /// 批量移除指定 ID 的选中状态（例如单条或批量删除/恢复后调用）。
  ///
  /// 返回实际被移除的数量。
  int removeIds(Iterable<String> ids) {
    if (_disposed || _selectedIds.isEmpty) return 0;
    List<String>? removedIds;
    for (final id in ids) {
      if (_selectedIds.remove(id)) {
        (removedIds ??= <String>[]).add(id);
      }
    }
    if (removedIds != null) {
      _notifyItemListeners(removedIds);
      notifyListeners();
      return removedIds.length;
    }
    return 0;
  }

  /// 切换「全选当前已加载项 / 清空已加载项」。
  void toggleSelectAll(Iterable<String> loadedIds) {
    if (_disposed || !isSelectionMode) return;
    final validIds = loadedIds.where((id) => id.isNotEmpty).toList();
    if (validIds.isEmpty) return;

    if (isAllLoadedSelected(validIds)) {
      List<String>? removedIds;
      for (final id in validIds) {
        if (_selectedIds.remove(id)) {
          (removedIds ??= <String>[]).add(id);
        }
      }
      if (removedIds != null) {
        _notifyItemListeners(removedIds);
        notifyListeners();
      }
    } else {
      selectIds(validIds);
    }
  }

  /// 清空所有已选中的 ID，保持多选模式开启。
  void clearSelection() {
    if (_disposed || _selectedIds.isEmpty) return;
    final removedIds = List<String>.of(_selectedIds);
    _selectedIds.clear();
    _notifyItemListeners(removedIds);
    notifyListeners();
  }

  /// 裁剪不再存在于 [validIds] 集合中的幽灵选中 ID。
  ///
  /// 可选当 [exitIfEmpty] 为 `true` 且裁剪后 [validIds] 本身为空时自动退出多选模式。
  void pruneNotIn(Set<String> validIds, {bool exitIfEmpty = false}) {
    if (_disposed) return;
    List<String>? removedIds;
    _selectedIds.removeWhere((id) {
      if (!validIds.contains(id)) {
        (removedIds ??= <String>[]).add(id);
        return true;
      }
      return false;
    });

    final removed = removedIds;
    if (exitIfEmpty && validIds.isEmpty && isSelectionMode) {
      _isSelectionModeNotifier.value = false;
      if (removed != null) {
        _notifyItemListeners(removed);
      }
      notifyListeners();
      return;
    }

    if (removed != null) {
      _notifyItemListeners(removed);
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _itemListeners.clear();
    _isSelectionModeNotifier.dispose();
    super.dispose();
  }
}
