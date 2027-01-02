import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:thoughtecho/pages/settings_page.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/pages/home/guide_quota.dart';
import 'package:thoughtecho/utils/feature_guide_helper.dart';
import 'package:thoughtecho/widgets/note_list_view.dart';

/// Owns home-page guide eligibility, scheduling and sequencing.
class HomeGuideCoordinator {
  HomeGuideCoordinator({
    required this.context,
    required this.isMounted,
    required this.currentPage,
    required this.dailyQuoteKey,
    required this.noteListKey,
    required this.noteFilterKey,
    required this.noteFavoriteKey,
    required this.noteMoreKey,
    required this.noteFoldKey,
    this.noteMultiselectKey,
    this.exploreMapKey,
    required this.settingsTabKey,
    required this.settingsPageKey,
    this.isDailyQuoteSlotActive,
  });

  final BuildContext context;
  final bool Function() isMounted;
  final int Function() currentPage;
  final GlobalKey dailyQuoteKey;
  final GlobalKey<NoteListViewState> noteListKey;
  final GlobalKey noteFilterKey;
  final GlobalKey noteFavoriteKey;
  final GlobalKey noteMoreKey;
  final GlobalKey noteFoldKey;
  final GlobalKey? noteMultiselectKey;
  final GlobalKey? exploreMapKey;
  final GlobalKey settingsTabKey;
  final GlobalKey<SettingsPageState> settingsPageKey;
  final bool Function()? isDailyQuoteSlotActive;

  bool _homePending = false;
  bool _notePending = false;
  bool _explorePending = false;
  bool _settingsPending = false;
  bool _trashPending = false;
  Timer? _noteDelay;
  Timer? _exploreDelay;
  Timer? _trashDelay;
  bool _disposed = false;

  /// 被动引导的打扰配额，语义和取值见 [GuideQuota]。
  final GuideQuota _quota = GuideQuota();

  bool get _active => !_disposed && isMounted() && context.mounted;
  bool get _isDailyQuoteActive => isDailyQuoteSlotActive?.call() ?? true;

  void triggerForCurrentPage() {
    final page = currentPage();
    _quota.onPageChanged(page);

    switch (page) {
      case 0:
        _scheduleHomeGuide();
      case 1:
        _scheduleNoteGuide();
      case 2:
        _scheduleExploreGuide();
      case 3:
        _scheduleSettingsGuide();
    }
  }

  void onDailyQuoteSlotActivated() {
    if (!_active || currentPage() != 0 || !_isDailyQuoteActive) return;
    _scheduleHomeGuide();
  }

  void onNoteTargetsReady({required VoidCallback onConsumeTarget}) {
    if (!_active || currentPage() != 1) return;
    onConsumeTarget();
    _scheduleNoteGuide(delay: const Duration(milliseconds: 150));
  }

  void onExploreTargetsReady() {
    if (!_active || currentPage() != 2) return;
    _scheduleExploreGuide(delay: const Duration(milliseconds: 150));
  }

  void unfocusNoteSearch() {
    noteListKey.currentState?.unfocusSearchField();
  }

  void scheduleTrashLocationGuide() {
    if (!_active ||
        _trashPending ||
        FeatureGuideHelper.hasShown(context, 'trash_location_guide')) {
      return;
    }
    _trashPending = true;
    _trashDelay?.cancel();
    _trashDelay = Timer(const Duration(milliseconds: 1200), () {
      if (!_active) {
        _trashPending = false;
        return;
      }
      unawaited(
        FeatureGuideHelper.show(
          context: context,
          guideId: 'trash_location_guide',
          targetKey: settingsTabKey,
          autoDismissDuration: const Duration(milliseconds: 3000),
          shouldShow: () => _active,
        ).whenComplete(() => _trashPending = false),
      );
    });
  }

  void _scheduleHomeGuide() {
    if (!_quota.isAvailable ||
        _homePending ||
        !_isDailyQuoteActive ||
        FeatureGuideHelper.hasShown(context, 'homepage_daily_quote')) {
      return;
    }
    _homePending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!_active || currentPage() != 0 || !_isDailyQuoteActive) {
        _homePending = false;
        return;
      }
      final shown = await FeatureGuideHelper.show(
        context: context,
        guideId: 'homepage_daily_quote',
        targetKey: dailyQuoteKey,
        shouldShow: () => _active && currentPage() == 0 && _isDailyQuoteActive,
      );
      if (shown) _quota.consume();
      _homePending = false;
    });
  }

  void _scheduleNoteGuide({Duration delay = Duration.zero}) {
    if (!_quota.isAvailable || _notePending || _allNoteGuidesShown()) return;
    _notePending = true;

    void schedule() {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!_active || currentPage() != 1) {
          _notePending = false;
          return;
        }
        await _showNoteGuides();
        _notePending = false;
      });
    }

    _noteDelay?.cancel();
    if (delay == Duration.zero) {
      schedule();
    } else {
      _noteDelay = Timer(delay, schedule);
    }
  }

  static const String _notePageFilterGuideId = 'note_page_filter';
  static const String _notePageFavoriteGuideId = 'note_page_favorite';
  static const String _notePageExpandGuideId = 'note_page_expand';
  static const String _noteItemMoreShareGuideId = 'note_item_more_share';
  static const String _notePageMultiselectGuideId = 'note_page_multiselect';
  static const String _smartPushEntryGuideId = 'smart_push_entry';

  /// 笔记页全部引导项，供短路判定与队列构建共用，避免漏检导致引导永久短路。
  static const List<String> _notePageGuideIds = <String>[
    _notePageFilterGuideId,
    _notePageFavoriteGuideId,
    _notePageExpandGuideId,
    _noteItemMoreShareGuideId,
    _notePageMultiselectGuideId,
    _smartPushEntryGuideId,
  ];

  bool _allNoteGuidesShown() {
    for (final guideId in _notePageGuideIds) {
      if (guideId == _smartPushEntryGuideId) {
        if (!_isSmartPushGuideSatisfied()) return false;
      } else if (!FeatureGuideHelper.hasShown(context, guideId)) {
        return false;
      }
    }
    return true;
  }

  /// 智能推送入口引导的轻量快速判定：
  /// 已展示过或用户已开启任一推送开关时视同无需再展示，避免在笔记页反复查库计数。
  bool _isSmartPushGuideSatisfied() {
    if (FeatureGuideHelper.hasShown(context, _smartPushEntryGuideId)) {
      return true;
    }
    try {
      final smartPush = Provider.of<SmartPushService>(context, listen: false);
      final settings = smartPush.settings;
      return settings.enabled || settings.dailyQuotePushEnabled;
    } catch (_) {
      // 未注入 SmartPushService 时视同无需展示，避免触发无效调度。
      return true;
    }
  }

  Future<void> _showNoteGuides() async {
    final noteListState = noteListKey.currentState;
    if (noteListState == null) return;
    final guides = <(String, GlobalKey?)>[];

    if (!FeatureGuideHelper.hasShown(context, _notePageFilterGuideId) &&
        noteListState.isFilterGuideReady) {
      guides.add((_notePageFilterGuideId, noteFilterKey));
    }
    if (!FeatureGuideHelper.hasShown(context, _notePageFavoriteGuideId) &&
        noteListState.canShowFavoriteGuide) {
      guides.add((_notePageFavoriteGuideId, noteFavoriteKey));
    }
    if (!FeatureGuideHelper.hasShown(context, _notePageExpandGuideId) &&
        noteListState.canShowExpandGuide) {
      guides.add((_notePageExpandGuideId, noteFoldKey));
    }
    if (!FeatureGuideHelper.hasShown(context, _noteItemMoreShareGuideId) &&
        noteListState.hasQuotes) {
      guides.add((_noteItemMoreShareGuideId, noteMoreKey));
    }
    if (!FeatureGuideHelper.hasShown(context, _notePageMultiselectGuideId) &&
        noteListState.canShowMultiselectGuide) {
      guides.add((_notePageMultiselectGuideId, noteMultiselectKey));
    }
    // 智能推送排在这一页自己的引导之后：它是「去别处看看」的发现提示，
    // 优先级低于用户此刻正看着的这个列表怎么用。
    if (await _shouldSuggestSmartPush()) {
      guides.add((_smartPushEntryGuideId, settingsTabKey));
    }
    // 上面那次判断要查数据库，回来时页面可能已经不在了。
    // `context.mounted` 要显式写出来，包在 `_active` 里分析器看不穿。
    if (!context.mounted || !_active || currentPage() != 1) return;
    if (guides.isEmpty) return;

    final shown = await FeatureGuideHelper.showFirstAvailable(
      context: context,
      guides: guides,
      shouldShow: () =>
          _active &&
          currentPage() == 1 &&
          !(noteListKey.currentState?.isSelectionMode ?? false),
    );
    if (shown) _quota.consume();
  }

  /// 智能推送默认关闭，入口只有设置里的一个二级页，用户几乎发现不了。
  ///
  /// 但这个功能的内容是「把你写过的旧笔记推回来」，笔记太少时推不出东西，
  /// 提示了反而像空头承诺——所以要等攒够 [_smartPushNoteThreshold] 条再提，
  /// 而且已经自己开过的人不再提。
  static const int _smartPushNoteThreshold = 5;

  Future<bool> _shouldSuggestSmartPush() async {
    if (!_active) return false;
    if (_isSmartPushGuideSatisfied()) return false;

    try {
      final database = Provider.of<DatabaseService>(context, listen: false);
      final count = await database.getQuotesCount();
      return count >= _smartPushNoteThreshold;
    } catch (e) {
      // 拿不到服务或数不出来时就不提示——引导不值得为此打断用户或抛错。
      debugPrint('判断智能推送引导条件失败: $e');
      return false;
    }
  }

  void _scheduleExploreGuide({Duration delay = Duration.zero}) {
    if (!_quota.isAvailable ||
        _explorePending ||
        exploreMapKey == null ||
        FeatureGuideHelper.hasShown(context, 'explore_map_memory')) {
      return;
    }
    _explorePending = true;

    void schedule() {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!_active ||
            currentPage() != 2 ||
            !_isTargetVisibleInViewport(exploreMapKey)) {
          _explorePending = false;
          return;
        }
        final shown = await FeatureGuideHelper.show(
          context: context,
          guideId: 'explore_map_memory',
          targetKey: exploreMapKey,
          shouldShow: () =>
              _active &&
              currentPage() == 2 &&
              _isTargetVisibleInViewport(exploreMapKey),
        );
        if (shown) _quota.consume();
        _explorePending = false;
      });
    }

    _exploreDelay?.cancel();
    if (delay == Duration.zero) {
      schedule();
    } else {
      _exploreDelay = Timer(delay, schedule);
    }
  }

  bool _isTargetVisibleInViewport(GlobalKey? key) {
    final targetContext = key?.currentContext;
    if (targetContext == null) return false;
    final targetRender = targetContext.findRenderObject();
    if (targetRender is! RenderBox ||
        !targetRender.attached ||
        !targetRender.hasSize) {
      return false;
    }

    final targetRect =
        targetRender.localToGlobal(Offset.zero) & targetRender.size;
    if (targetRect.isEmpty) return false;

    final scrollableBox =
        Scrollable.maybeOf(targetContext)?.context.findRenderObject();
    final Rect viewportRect;
    if (scrollableBox is RenderBox &&
        scrollableBox.attached &&
        scrollableBox.hasSize) {
      viewportRect =
          scrollableBox.localToGlobal(Offset.zero) & scrollableBox.size;
    } else {
      final mediaSize = MediaQuery.maybeSizeOf(context);
      if (mediaSize == null || mediaSize.isEmpty) return false;
      viewportRect = Offset.zero & mediaSize;
    }

    final intersection = viewportRect.intersect(targetRect);
    if (intersection.isEmpty) return false;
    final minVisibleHeight =
        math.min(targetRect.height, viewportRect.height) * 0.5;
    return intersection.height >= minVisibleHeight;
  }

  void _scheduleSettingsGuide() {
    if (!_quota.isAvailable || _settingsPending) return;
    final allShown =
        FeatureGuideHelper.hasShown(context, 'settings_preferences') &&
            FeatureGuideHelper.hasShown(context, 'settings_startup') &&
            FeatureGuideHelper.hasShown(context, 'settings_theme');
    if (allShown) return;

    _settingsPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!_active || currentPage() != 3) {
        _settingsPending = false;
        return;
      }
      final shown = await settingsPageKey.currentState?.showGuidesIfNeeded(
        shouldShow: () => _active && currentPage() == 3,
      );
      if (shown ?? false) _quota.consume();
      _settingsPending = false;
    });
  }

  void dispose() {
    _disposed = true;
    _noteDelay?.cancel();
    _exploreDelay?.cancel();
    _trashDelay?.cancel();
  }
}
