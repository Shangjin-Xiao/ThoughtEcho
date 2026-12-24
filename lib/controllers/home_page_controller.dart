import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/utils/aptabase_helper.dart';

/// Owns the observable navigation and note-list state composed by [HomePage].
///
/// I/O remains behind callbacks so this module can be exercised without a
/// widget tree and does not retain a page [BuildContext].
class HomePageController extends ChangeNotifier {
  HomePageController({required int initialPage}) : _currentIndex = initialPage;

  int _currentIndex;
  List<NoteTag> _tags = const [];
  UnmodifiableListView<NoteTag> _tagsView =
      UnmodifiableListView<NoteTag>(const []);
  List<String> _selectedTagIds = const [];
  bool _isLoadingTags = true;
  String _sortType = 'time';
  bool _sortAscending = false;
  List<String> _selectedWeathers = const [];
  List<String> _selectedDayPeriods = const [];
  int _tagLoadGeneration = 0;
  bool _disposed = false;

  // Transient orchestration state. Keeping it here prevents navigation,
  // guide and intent flows from leaking private flags into the page State.
  String? lastConsumedExcerptText;
  bool isHandlingExcerptIntent = false;

  int get currentIndex => _currentIndex;
  UnmodifiableListView<NoteTag> get tags => _tagsView;
  UnmodifiableListView<String> get selectedTagIds =>
      UnmodifiableListView(_selectedTagIds);
  bool get isLoadingTags => _isLoadingTags;
  String get sortType => _sortType;
  bool get sortAscending => _sortAscending;
  UnmodifiableListView<String> get selectedWeathers =>
      UnmodifiableListView(_selectedWeathers);
  UnmodifiableListView<String> get selectedDayPeriods =>
      UnmodifiableListView(_selectedDayPeriods);

  void selectPage(int index) {
    if (_currentIndex == index) return;
    _currentIndex = index;
    notifyListeners();
  }

  void setSelectedTagIds(Iterable<String> tagIds) {
    final next = List<String>.unmodifiable(tagIds);
    if (listEquals(_selectedTagIds, next)) return;
    _selectedTagIds = next;
    AptabaseHelper.trackEvent('feature_used', {'action': 'filter_by_tag'});
    notifyListeners();
  }

  void setSort({required String type, required bool ascending}) {
    if (_sortType == type && _sortAscending == ascending) return;
    _sortType = type;
    _sortAscending = ascending;
    AptabaseHelper.trackEvent('feature_used', {'action': 'sort_changed'});
    notifyListeners();
  }

  void setFilters({
    required Iterable<String> weathers,
    required Iterable<String> dayPeriods,
  }) {
    final nextWeathers = List<String>.unmodifiable(weathers);
    final nextDayPeriods = List<String>.unmodifiable(dayPeriods);
    if (listEquals(_selectedWeathers, nextWeathers) &&
        listEquals(_selectedDayPeriods, nextDayPeriods)) {
      return;
    }
    _selectedWeathers = nextWeathers;
    _selectedDayPeriods = nextDayPeriods;
    notifyListeners();
  }

  /// 加载标签并在已持有标签的后台刷新路径中复用等价实例，避免无实质变化时的重复通知。
  Future<void> loadTags(
    Future<List<NoteTag>> Function() fetchTags,
  ) async {
    final generation = ++_tagLoadGeneration;
    final hasExistingTags = _tags.isNotEmpty;
    if (!hasExistingTags && !_isLoadingTags) {
      _isLoadingTags = true;
      notifyListeners();
    }

    var tagsChanged = false;
    try {
      final fetchedTags = await fetchTags();
      if (_disposed || generation != _tagLoadGeneration) return;
      final reconciled = _reconcileTags(_tags, fetchedTags);
      if (!identical(reconciled, _tags)) {
        _tags = reconciled;
        _tagsView = UnmodifiableListView<NoteTag>(_tags);
        tagsChanged = true;
      }
    } finally {
      if (!_disposed && generation == _tagLoadGeneration) {
        final loadingChanged = _isLoadingTags;
        _isLoadingTags = false;
        if (loadingChanged || tagsChanged) {
          notifyListeners();
        }
      }
    }
  }

  /// 由标签流（watchTags）推送最新标签，复用等价实例并在无实质变化时跳过通知。
  void syncTags(List<NoteTag> incomingTags) {
    if (_disposed) return;
    _tagLoadGeneration++;
    final reconciled = _reconcileTags(_tags, incomingTags);
    final tagsChanged = !identical(reconciled, _tags);
    if (tagsChanged) {
      _tags = reconciled;
      _tagsView = UnmodifiableListView<NoteTag>(_tags);
    }
    final loadingChanged = _isLoadingTags;
    _isLoadingTags = false;
    if (loadingChanged || tagsChanged) {
      notifyListeners();
    }
  }

  /// 按 ID 复用展示内容未变的既有标签实例；顺序与展示内容完全一致时原样返回 [existing]。
  static List<NoteTag> _reconcileTags(
    List<NoteTag> existing,
    List<NoteTag> incoming,
  ) {
    if (identical(existing, incoming)) return existing;
    if (existing.isEmpty) {
      return incoming.isEmpty ? existing : List<NoteTag>.unmodifiable(incoming);
    }
    if (incoming.isEmpty) {
      return const <NoteTag>[];
    }

    if (existing.length == incoming.length) {
      var allSameOrderAndContent = true;
      for (var i = 0; i < incoming.length; i++) {
        if (!existing[i].hasSameDisplayContentAs(incoming[i])) {
          allSameOrderAndContent = false;
          break;
        }
      }
      if (allSameOrderAndContent) {
        return existing;
      }
    }

    final existingById = <String, NoteTag>{
      for (final tag in existing) tag.id: tag,
    };
    final resolved = List<NoteTag>.generate(
      incoming.length,
      (index) {
        final next = incoming[index];
        final prev = existingById[next.id];
        return prev != null && prev.hasSameDisplayContentAs(next) ? prev : next;
      },
      growable: false,
    );
    return List<NoteTag>.unmodifiable(resolved);
  }

  @override
  void dispose() {
    _disposed = true;
    _tagLoadGeneration++;
    super.dispose();
  }
}
