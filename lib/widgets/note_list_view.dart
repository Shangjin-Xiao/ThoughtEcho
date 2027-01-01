import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:ui' show FrameTiming, PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../extensions/note_tag_localization_extension.dart';
import '../gen_l10n/app_localizations.dart';
import '../models/app_settings.dart';
import '../models/quote_model.dart';
import '../models/note_tag.dart';
import '../services/clipboard_service.dart';
import '../services/database_service.dart';
import '../utils/app_scroll_behavior.dart';
import '../utils/delta_media_extractor.dart';
import '../utils/icon_utils.dart';
import '../utils/frame_timing_stats.dart';
import '../utils/note_list_image_profile.dart';
import '../utils/note_list_load_more_profile.dart';
import '../utils/quote_text_extractor.dart';
import '../utils/spread_from_anchor_cursor.dart';
import '../utils/jank_detector.dart';
import '../widgets/quote_item_widget.dart';
import 'note_list/collapsed_media_banner.dart';
import 'note_list/collapsed_rich_text.dart';
import 'note_list/collapsed_media_thumbnail.dart';
import '../widgets/quote_content_widget.dart';
import '../widgets/app_loading_view.dart';
import '../widgets/app_empty_view.dart';
import '../widgets/app_error_view.dart';
import 'app_empty_animation.dart';
import 'note_filter_sort_sheet.dart';

import 'package:thoughtecho/utils/app_logger.dart';

import '../utils/app_tracer.dart';
import '../services/weather_service.dart'; // 导入天气服务
import '../utils/time_utils.dart'; // 导入时间工具
import '../controllers/note_selection_controller.dart';
import '../controllers/search_controller.dart';
import '../constants/app_constants.dart'; // 导入应用常量

import 'package:thoughtecho/utils/quill_editor_extensions.dart'
    show QuillImageEmbedPerfStats, isListScrolling, isListDragActive;

import '../services/settings_service.dart'; // 导入设置服务
import '../services/pdf_export_service.dart';
import '../services/pdf_font_service.dart';
import '../widgets/pdf_preview_dialog.dart';
import 'selection/batch_tag_edit_sheet.dart';
import 'selection/note_selection_overlay_bar.dart';
import '../utils/aptabase_helper.dart';
import 'note_list/note_item_motion.dart';
import 'note_list/scroll_alignment.dart';
import 'app_snackbar.dart';
import '../theme/app_semantic_colors.dart';
import '../theme/theme_style.dart';

part 'note_list/note_list_scroll.dart';
part 'note_list/note_list_data_stream.dart';
part 'note_list/note_list_items.dart';
part 'note_list/note_list_selection.dart';
part 'note_list/note_list_filters.dart';
part 'note_list/note_list_warmup.dart';

class NoteListView extends StatefulWidget {
  final List<NoteTag> tags;
  final List<String> selectedTagIds;
  final Function(List<String>) onTagSelectionChanged;
  final String searchQuery;
  final String sortType;
  final bool sortAscending;
  final Function(String, bool) onSortChanged;
  final Function(String) onSearchChanged; // 新增搜索变化回调
  final Function(Quote) onEdit;
  final Function(Quote) onDelete;
  final Function(Quote) onAskAI;
  final Function(Quote)? onGenerateCard;
  final Function(Quote)? onFavorite; // 心形按钮点击回调
  final Function(Quote)? onLongPressFavorite; // 心形按钮长按回调（清除收藏）
  final bool isLoadingTags; // 新增标签加载状态参数
  final List<String> selectedWeathers; // 新增天气筛选参数
  final List<String> selectedDayPeriods; // 新增时间段筛选参数
  final Function(List<String>, List<String>) onFilterChanged; // 新增筛选变化回调
  final GlobalKey? filterButtonKey; // 功能引导：筛选按钮的 Key
  final GlobalKey? favoriteButtonGuideKey; // 功能引导：心形按钮 Key
  final GlobalKey? moreButtonGuideKey; // 功能引导：更多按钮 Key
  final GlobalKey? foldToggleGuideKey; // 功能引导：折叠/展开区域 Key
  final GlobalKey? multiselectGuideKey; // 功能引导：长按多选卡片 Key
  final VoidCallback? onGuideTargetsReady; // 功能引导：目标就绪回调
  final ValueChanged<bool>? onSelectionModeChanged; // 多选模式状态变更回调
  final bool isActive; // 当前页面是否处于前台可见标签页

  const NoteListView({
    super.key,
    required this.tags,
    required this.selectedTagIds,
    required this.onTagSelectionChanged,
    required this.searchQuery,
    required this.sortType,
    required this.sortAscending,
    required this.onSortChanged,
    required this.onSearchChanged, // 新增必需的搜索回调
    required this.onEdit,
    required this.onDelete,
    required this.onAskAI,
    this.onGenerateCard,
    this.onFavorite, // 心形按钮点击回调
    this.onLongPressFavorite, // 心形按钮长按回调（清除收藏）
    this.isLoadingTags = false, // 默认为false
    this.selectedWeathers = const [],
    this.selectedDayPeriods = const [],
    required this.onFilterChanged,
    this.filterButtonKey, // 功能引导 Key
    this.favoriteButtonGuideKey,
    this.moreButtonGuideKey,
    this.foldToggleGuideKey,
    this.multiselectGuideKey,
    this.onGuideTargetsReady,
    this.onSelectionModeChanged,
    this.isActive = true,
  });

  @override
  State<NoteListView> createState() => NoteListViewState();

  /// 返回笔记是否属于富媒体/可展开分级保活档位。
  ///
  /// 折叠态的富媒体或可展开全屏富文本笔记使用更宽的有界分级保活窗口（而非永久保活），
  /// 处于展开态的笔记优先维持保活；普通笔记使用更紧的视口保活窗口。
  @visibleForTesting
  static bool shouldKeepAliveQuoteItem(Quote quote) {
    final deltaContent = quote.deltaContent;
    if (deltaContent == null || quote.editSource != 'fullscreen') {
      return false;
    }

    // 走缓存，**不要**退回 `deltaContent.contains('"image"')` 那一套。
    // 这个方法在 `_obtainNoteListRow` 里被每次条目构建调一次，
    // 三次 `contains` 就是三次全量扫描整份 delta JSON，正文越长越贵，
    // 而且每次构建都要重扫一遍——结果一次都不复用。
    if (DeltaMediaCache.hasMediaOf(deltaContent)) {
      return true;
    }

    return QuoteItemWidget.needsExpansionFor(quote);
  }

  /// 计算单个列表行在分级有界保活策略下的保活状态（含滞回边界与展开态优先）。
  @visibleForTesting
  static bool computeKeepAliveForItem({
    required bool isExpanded,
    required bool isRichTier,
    required bool isKeepAll,
    required int itemIndex,
    required int centerIndex,
    required bool currentlyKeptAlive,
  }) {
    if (isExpanded || isKeepAll) {
      return true;
    }
    final distance = (itemIndex - centerIndex).abs();
    final baseRadius = isRichTier
        ? NoteListViewState.richKeepAliveWindowRadius
        : NoteListViewState.plainKeepAliveWindowRadius;
    final hysteresis = isRichTier
        ? NoteListViewState.richKeepAliveHysteresis
        : NoteListViewState.plainKeepAliveHysteresis;
    final limit = currentlyKeptAlive ? baseRadius + hysteresis : baseRadius;
    return distance <= limit;
  }
}

class NoteListViewState extends State<NoteListView>
    with WidgetsBindingObserver {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode(); // 添加焦点节点管理
  final ScrollController _scrollController = ScrollController(); // 添加滚动控制器
  final Map<String, bool> _expandedItems = {};
  final Map<String, ValueNotifier<bool>> _expansionNotifiers = {};
  String? _positioningQuoteId;
  GlobalKey? _positioningItemKey;
  int _positioningRequest = 0;

  /// 保存/修改笔记后触发入场动画的 ID 计数。
  /// 同一 ID 的动画进行中时保持当前版本，避免保存回流重复触发造成闪烁。
  final Map<String, int> _animatingQuoteVersions = {};
  final Set<String> _structuralInsertQuoteIds = {};
  final Map<String, Timer> _animationTimers = {};

  /// 按笔记 ID 隔离的单卡动效状态通道，避免单卡入场/清理/删除折叠触发整表重建。
  final Map<String, ValueNotifier<_NoteItemMotionState>> _motionNotifiers = {};

  /// 兜底清理窗口：正常路径由入场动画播完的回调驱动清理，
  /// 该定时器仅在 item 始终没有 build 出来（数据流一直未回推该笔记）时
  /// 移除挂起状态，避免状态永久残留。
  static const Duration _insertAnimationSafetyCleanupDelay = Duration(
    milliseconds: 3000,
  );
  static const Duration _noteDeleteAnimationDuration =
      NoteItemMotion.deleteDuration;

  /// 删除动画兜底宽限期：折叠动画所在的 item 若在动画期间被滚出视口而销毁，
  /// 完成回调不会到达，由该窗口保证删除最终一定执行。
  static const Duration _deleteAnimationSafetyGrace = Duration(
    milliseconds: 400,
  );

  /// 正在等待折叠动画播完的删除请求（key = 笔记 ID）。
  final Map<String, Timer> _deleteSafetyTimers = {};
  final Map<String, Quote> _pendingDeleteQuotes = {};

  static String _normalizeSearchQuery(String query) {
    return query.trim();
  }

  String get _effectiveSearchQuery =>
      NoteListViewState._normalizeSearchQuery(widget.searchQuery);

  /// 删除笔记时触发缩小渐隐动画的 ID 集合
  final Set<String> _deletingQuoteIds = {};

  /// 事件驱动：首批数据加载完成信号，替代忙等轮询
  Completer<void>? _initialDataCompleter = Completer<void>();

  /// 安全超时：防止首次加载永久卡在加载动画
  static const int maxInitialLoadAutoRecoveries = 2;
  Timer? _initialLoadSafetyTimer;
  int _initialLoadTimeoutRecoveries = 0;
  bool _isLifecycleActive = true;
  bool _initialLoadSuspendedByLifecycle = false;
  String? _initialLoadErrorMessage;

  DatabaseService? _databaseService;
  bool _databaseServiceListenerAttached = false;

  // 通用笔记多选状态控制器（独立局部通知，避免勾选切换触发整表 rebuild）
  final NoteSelectionController _selectionController =
      NoteSelectionController();
  final ValueNotifier<bool> _isBatchOperationRunningNotifier =
      ValueNotifier<bool>(false);
  bool _pendingExitAfterBatch = false;

  /// 收起对齐的超时兜底定时器：优先由 [QuoteItemWidget.onCollapseCompleted] 驱动，
  /// 若因异常路径未回调则由兜底定时器触发并清理。
  final Map<String, Timer> _collapseAlignFallbackTimers = <String, Timer>{};

  /// 当前是否处于笔记多选模式。
  bool get isSelectionMode => _selectionController.isSelectionMode;

  /// 多选模式状态的局部可监听源，供父页（如 HomePage FAB）局部订阅，避免整页 setState。
  ValueListenable<bool> get isSelectionModeListenable =>
      _selectionController.isSelectionModeListenable;

  /// 外部可调用的退出多选方法（如切底栏 Tab 时）。
  void exitSelectionMode() => _exitSelectionMode();

  /// 返回键处理：处于多选模式时退出多选并返回 `true`。
  bool handleBackPress() {
    if (!_selectionController.isSelectionMode) {
      return false;
    }
    _exitSelectionMode();
    return true;
  }

  // 分页和懒加载状态
  final List<Quote> _quotes = [];

  /// 行键到列表行索引位置的持久映射缓存，避免在 build() 中逐帧重复构造。
  Map<String, int> _rowIndexByKey = {};

  @visibleForTesting
  Map<String, int> get rowIndexByKey => _rowIndexByKey;

  /// 全量重新构建行键索引映射缓存。
  void _rebuildRowIndexByKey() {
    _rowIndexByKey = <String, int>{
      for (var i = 0; i < _quotes.length; i++)
        if (_quotes[i].id case final id?) 'note-list-row-$id': i,
    };
  }

  /// 将多选选区裁剪到当前已加载列表，避免在批量操作或重置中误清选区。
  void _pruneSelectionToLoadedQuotes() {
    if (!_selectionController.isSelectionMode ||
        _isBatchOperationRunningNotifier.value) {
      return;
    }
    final validIds = _quotes.map((q) => q.id).whereType<String>().toSet();
    _selectionController.pruneNotIn(validIds, exitIfEmpty: true);
  }

  /// 针对分页加载场景增量追加行键索引映射缓存。
  void _appendRowIndexByKey([Iterable<Quote>? quotes, int? startIndex]) {
    final start = startIndex ??
        (quotes != null
            ? (_quotes.length >= quotes.length &&
                    _quotes.length > _rowIndexByKey.length
                ? _quotes.length - quotes.length
                : _quotes.length)
            : _rowIndexByKey.length);
    final targetQuotes = quotes ?? _quotes.skip(start);

    var index = start;
    for (final quote in targetQuotes) {
      if (quote.id case final id?) {
        _rowIndexByKey['note-list-row-$id'] = index;
      }
      index++;
    }
  }

  @visibleForTesting
  void rebuildRowIndexByKey() => _rebuildRowIndexByKey();

  @visibleForTesting
  void appendRowIndexByKey([Iterable<Quote>? quotes, int? startIndex]) =>
      _appendRowIndexByKey(quotes, startIndex);

  /// 按笔记 ID 记住上次建出来的卡片 widget，见 [_obtainQuoteItem]。
  ///
  /// 入参没变时返回同一个实例，`Element.updateChild` 会整棵子树短路掉 ——
  /// 分页落地、父组件重建这类"数据没变却全表重建"的场合因此几乎不要钱。
  /// 条目数跟着 `_quotes` 走，由 [_pruneExpansionControllers] 一起清理。
  final Map<String, _QuoteItemMemo> _quoteItemMemos = {};
  int _quoteItemMemoHits = 0;
  int _quoteItemMemoMisses = 0;

  /// 按笔记 ID 记住列表子项委托产出的完整行级根组件，见 [_obtainNoteListRow]。
  ///
  /// 将记忆化边界上提至委托根出口后，分页追加或局部更新遍历已挂载项时，
  /// 未变更行可在 `Element.updateChild` 顶层直接短路，免除整条外层包装链重建。
  final Map<String, _NoteListRowMemo> _noteListRowMemos = {};
  int _noteListRowMemoHits = 0;
  int _noteListRowMemoMisses = 0;

  @visibleForTesting
  Map<String, QuoteItemMemo> get quoteItemMemosForTest => _quoteItemMemos;

  @visibleForTesting
  int get quoteItemMemoHitsForTest => _quoteItemMemoHits;

  @visibleForTesting
  int get quoteItemMemoMissesForTest => _quoteItemMemoMisses;

  @visibleForTesting
  int get noteListRowMemoHitsForTest => _noteListRowMemoHits;

  @visibleForTesting
  int get noteListRowMemoMissesForTest => _noteListRowMemoMisses;

  @visibleForTesting
  Map<String, NoteTag>? get tagMapForTest => _tagMapCache;

  @visibleForTesting
  void Function(String quoteId)? debugOnSelectionRowBuild;

  /// 标签映射表及其来源，见 [_obtainTagMap]。
  List<NoteTag>? _tagMapSource;
  Map<String, NoteTag>? _tagMapCache;

  bool _isLoadingBacking = true; // 初始化为 true，避免闪现"无笔记"

  /// 分页加载中标志。既是 `_loadMore` 的并发闸门，也决定底部指示器是否可见。
  ///
  /// 通过 setter 把可见性同步给 [_loadMoreIndicator]：底部指示器因此不再依赖
  /// 整列表 setState 才能收起。此前 [_settleLoadMoreLoadingFlag] 在滚动中会
  /// 只改字段、不触发重建（为了不在滚动帧里重建整列表），若之后恰好没有别的
  /// setState，加载动画就会一直挂在列表底部转下去。
  bool get _isLoading => _isLoadingBacking;

  set _isLoading(bool value) {
    if (_isLoadingBacking == value) return;
    _isLoadingBacking = value;
    // dispose 之后仍可能有在途回调改写闸门，此时 notifier 已释放。
    if (mounted) {
      _loadMoreIndicator.value = value;
    }
  }

  /// 底部加载指示器的可见性。单独用 ValueNotifier 驱动，
  /// 切换时只重建那一格，不会牵动已加载的上百个 item。
  final ValueNotifier<bool> _loadMoreIndicator = ValueNotifier<bool>(true);

  /// 是否还有下一页。
  ///
  /// 它直接参与 `itemCount`，所以翻转必须走 setState —— 尾部占位格**不能**常驻。
  /// 试过把它改成 ValueNotifier 驱动的常驻格子（想省掉整列表重建），但
  /// `SliverMultiBoxAdaptorElement._extrapolateMaxScrollOffset` 会按已建条目的
  /// 平均高度去估还没建出来的尾部格：itemCount 常年多一格，`maxScrollExtent`
  /// 就常年多估一张卡片的高度，等用户真滑到底、那一格以 0 高建出来时再缩回去 ——
  /// 又是一次"滚动范围骤减 → 偏移被夹紧 → 列表往回弹"。这条路走不通。
  bool _hasMore = true;
  static const int _pageSize = AppConstants.defaultPageSize;
  StreamSubscription<List<Quote>>? _quotesSub;

  /// 数据事件里「内容没变、于是沿用旧实例」的行数，
  /// 见 `_reuseUnchangedQuoteInstances`。日志里的 `reuse=`。
  int _quoteInstanceReuseCount = 0;
  @visibleForTesting
  static const int plainKeepAliveWindowRadius = 6;
  @visibleForTesting
  static const int plainKeepAliveHysteresis = 2;
  @visibleForTesting
  static const int plainKeepAliveWindowStep = 2;
  @visibleForTesting
  static const int richKeepAliveWindowRadius = 10;
  @visibleForTesting
  static const int richKeepAliveHysteresis = 2;

  /// 笔记行视口相对保活窗口的独立通知通道，解耦保活状态更新与行根组件重建。
  final ValueNotifier<_PlainKeepAliveWindow> _plainKeepAliveWindowNotifier =
      ValueNotifier<_PlainKeepAliveWindow>(_PlainKeepAliveWindow.keepAll);

  /// 当前实际处于保活状态的笔记 ID 到行保活状态实例的映射，由各行 [_NoteListItemKeepAliveState] 实时维护。
  /// 记录归属实例可避免定位更换 GlobalKey 时旧实例 `dispose()` 误删新实例已登记的 ID。
  final Map<String, Object> _activeKeepAliveQuoteOwners = <String, Object>{};

  // 空闲预取：首屏就绪后趁列表静止把后续几页提前取好，
  // 让首次快速下滑不在滚动帧内触发分页（数据事件→整列表重建的级联）。
  Timer? _idlePrefetchTimer;
  static const int _idlePrefetchTargetItems = 120;
  bool _pendingIdlePrefetchOnActive = false;

  // 空闲预热：趁列表静止把「卡片首次布局才做」的测量提前算好，见
  // note_list/note_list_warmup.dart。
  Timer? _idleWarmupTimer;
  bool _pendingIdleWarmupOnActive = false;
  bool _pendingResumeRefreshOnActive = false;
  bool _scrollListenerAttached = false;
  VoidCallback? _pendingInactiveStreamApply;
  bool _pendingStreamResubscribeOnActive = false;
  String? _subscribedSearchQuery;
  List<String>? _subscribedTagIds;
  List<String>? _subscribedWeathers;
  List<String>? _subscribedDayPeriods;
  String? _subscribedSortType;
  bool? _subscribedSortAscending;

  /// 这一轮从视口所在那条向两边扩散地暖，而不是从索引 0 一路往下。
  /// 2026-08-23 的日志里用户停在第 45~72 条，预热的进度却是 `23/121` ——
  /// 功夫全花在了屏幕外面。
  final SpreadFromAnchorCursor _idleWarmupPass = SpreadFromAnchorCursor();

  /// 连续「什么都没暖成」的轮次。宽度一直取不到、或列表一直在滚时，
  /// 预热不能无限改期下去：那会留下一个永远不结束的定时器
  /// （生产里是白转，widget 测试里 `pumpAndSettle` 直接卡死）。
  int _idleWarmupDeferrals = 0;
  static const int _maxIdleWarmupDeferrals = 20;
  double? _idleWarmupWidth;

  /// 上一轮预热是在哪一组设置下跑的。
  ///
  /// **凡是参与预热缓存键的设置都必须在这里**：媒体版式决定缩略图预留宽和图片解码
  /// 尺寸，加粗优先决定折叠排版的块序，精确时间决定头部日期那段文字。少放一个，
  /// 用户改了那个设置之后预热就会判定「暖完了」而键全对不上 —— 那正是这条线一开始
  /// 那个 bug 的形状（`expand=` 恰好等于建过的卡片数）。
  ({
    String mediaStyle,
    bool prioritizeBoldContent,
    bool showExactTime
  })? _idleWarmupSettings;

  /// 已经挂上重暖监听的那个 SettingsService，见 `_attachSettingsWarmupListener`。
  SettingsService? _warmupSettingsSource;

  /// 上一轮预热是在哪一「代」测量缓存上跑的，见 [QuoteContent.cacheGeneration]。
  int? _idleWarmupCacheGeneration;

  /// 因为缓存被清空而重新暖过几轮。进后台再回来一次就 +1；一直是 0 说明
  /// 缓存没被动过，滑动时还在 `planMiss+` 就得去别处找原因。
  int _idleWarmupRewarms = 0;
  int _idleWarmupWarmedItems = 0;
  int _idleWarmupPrecachedImages = 0;

  /// 预热**自己**做掉的测量量。这两个数是预热是否真的落地的唯一证据：
  /// `items` 只说明循环转了多少圈，转空圈时它照样涨。
  int _idleWarmupExpandMisses = 0;
  int _idleWarmupPlanMisses = 0;

  /// 已经预解过的图片，键是「解码尺寸 + 来源」：缩略图的边长按正文高度分档，
  /// 只按来源记的话，同一张图的另一档永远等不到预热。
  final Set<String> _idleWarmupPrecachedKeys = <String>{};

  /// 单轮预热的时间预算。一次暖满整张列表会在空闲帧里堆出一个上百毫秒的长任务，
  /// 用户正好这时开始滑就白优化了；分成小片，随时能让路。
  static const int _idleWarmupBudgetMicros = 3000;
  static const int _idleWarmupPrecacheTrackLimit = 240;

  /// 空闲期在基础缓存区之上额外撑开的像素，见 `_growIdleCacheExtent`。
  ///
  /// 测量预热只能把「量」提前；卡片的**挂载**只有 Viewport 在它进入缓存区时才会
  /// 做。把缓存区在静止期一级一级撑大，这批挂载就落进空闲帧，下次滑过去时是现成的。
  /// 采用 ValueNotifier 隔离管理局部数值变动，避免调用 setState 重建全量列表树。
  final ValueNotifier<double> _idleCacheExtentBoostNotifier =
      ValueNotifier<double>(0.0);

  @visibleForTesting
  ValueNotifier<double> get idleCacheExtentBoostNotifierForTest =>
      _idleCacheExtentBoostNotifier;

  @visibleForTesting
  int get stateUpdateCountForTest => _stateUpdateCount;

  @visibleForTesting
  String debugQuoteMixStatsText() => _quoteMixStatsText();

  _NoteListChildBuilderDelegate? _currentChildDelegate;

  @visibleForTesting
  int get mountedItemRebuildCountForTest =>
      _currentChildDelegate?.mountedItemRebuildCount ?? 0;

  /// 每级撑开的量。一步大约一张卡片：每撑一步都要跑一次布局并建出那几张卡片，
  /// 一次撑到位就是一个上百毫秒的长任务，正好撞上用户重新开始滑。
  static const double _idleCacheExtentStepPx = 400;

  /// 撑开的上限。缓存区是**上下对称**的，所以这个数要按「两侧各多留这么多」来读。
  @visibleForTesting
  static const double maxIdleCacheExtentBoostPx = 800;
  static const double _maxIdleCacheExtentBoostPx = maxIdleCacheExtentBoostPx;

  // 修复：添加等待服务初始化的标志
  bool _waitingForServices = true;

  // 修复：本地标签缓存，用于在外部标签为空时自己加载
  List<NoteTag> _localTagsCache = [];

  // 修复：用于检测和恢复滚动范围异常的计数器
  int _scrollExtentCheckCounter = 0;
  static const int _maxScrollExtentChecks = 3;

  // 数据事件（整表替换）后的滚动锚点保护：
  // 列表在用户滑动途中被换成更短的数据时，maxScrollExtent 会骤减并把当前
  // 偏移夹紧，视觉上就是"列表突然飞走/弹回顶部"。这里记住被夹掉的偏移，
  // 等后续事件把列表补长后无动画还原。
  final ScrollAnchorTracker _scrollAnchor = ScrollAnchorTracker(
    retention: const Duration(milliseconds: 1500),
  );
  static const double _dataEventScrollShiftTolerance = 1.0;

  // 修复：添加防抖定时器和性能优化
  Timer? _searchDebounceTimer;

  // 搜索过渡动画状态：搜索开始时置 true 让列表轻微变淡提示"更新中"，
  // 搜索结果到达后置 false 恢复。配合 AnimatedOpacity 实现 200ms 淡入淡出。
  // _searchDimTimer：延迟 120ms 再变淡，避免快速搜索（< 120ms）触发不必要的闪烁。
  bool _isSearchUpdating = false;
  Timer? _searchUpdatingTimer;
  Timer? _searchDimTimer; // 延迟变淡，防止快速搜索结果回来之前列表闪烁
  int _searchTimeoutVersion = 0; // 超时 SnackBar 版本号，过期不弹
  // ---- 自动滚动控制新增状态 ----
  bool _initialDataLoaded = false; // 标记是否已收到首批数据（后续用于启用自动滚动）
  bool _isAutoScrolling = false; // 当前是否有程序驱动的滚动动画
  bool _isInitializing = true; // 标记是否正在初始化，避免冷启动滚动冲突
  Timer? _initialScrollGuardTimer;

  // 开发者模式：首次打开后首次手势滑动性能监测（非首帧）
  bool _perfTimingsCallbackAttached = false;
  AppTracer? _firstOpenTracer;
  AppTracer? _loadMoreTracer;
  AppTracer? _scrollSessionTracer;
  bool _firstOpenScrollPerfEnabled = false;
  bool _firstOpenScrollPerfRecording = false;
  bool _firstOpenScrollPerfCaptured = false;
  final List<FrameTiming> _firstOpenScrollFrameTimings = <FrameTiming>[];
  final List<int> _firstOpenScrollUpdateMicros = <int>[];
  Timer? _firstOpenScrollStopTimer;
  bool _loadMorePerfRecording = false;
  bool _loadMorePerfPendingFrameSettle = false;
  int _loadMorePerfStartCount = 0;
  int _loadMorePerfTriggerOffset = 0;
  final Stopwatch _loadMorePerfStopwatch = Stopwatch();
  final List<FrameTiming> _loadMorePerfFrameTimings = <FrameTiming>[];
  Timer? _loadMorePerfStopTimer;
  bool _loadMoreAwaitingPage = false;
  int _loadMoreRequestStartCount = 0;
  Timer? _loadMoreSettleTimer;
  bool _scrollSessionPerfRecording = false;
  bool _scrollSessionPerfPendingFinalize = false;
  bool _scrollSessionPerfFinalizeScheduled = false;
  int _scrollSessionSequence = 0;
  String? _scrollSessionId;
  int _scrollSessionStartMicros = 0;
  double _scrollSessionStartOffset = 0;
  double _scrollSessionLastOffset = 0;
  double _scrollSessionMinOffset = 0;
  double _scrollSessionMaxOffset = 0;
  double _scrollSessionStartMaxExtent = 0;
  double _scrollSessionLastMaxExtent = 0;
  double _scrollSessionMinMaxExtent = 0;
  double _scrollSessionMaxMaxExtent = 0;
  int _scrollSessionExtentChangeCount = 0;
  int _scrollSessionStartStateUpdateCount = 0;
  int _scrollSessionStartNoteListBuildCount = 0;
  int _scrollSessionStartDidUpdateWidgetCount = 0;
  int _scrollSessionStartDependenciesChangedCount = 0;
  int _scrollSessionStartLoadMoreAttemptCount = 0;
  int _scrollSessionStartLoadMoreStartCount = 0;
  int _scrollSessionStartLoadMoreSkipCount = 0;
  int _scrollSessionStartDataEventCount = 0;
  int _scrollSessionStartQuoteReuseCount = 0;
  int _scrollSessionNotificationStarts = 0;
  int _scrollSessionNotificationUpdates = 0;
  int _scrollSessionNotificationEnds = 0;
  int _scrollSessionItemBuildCount = 0;
  int _scrollSessionMinBuiltIndex = 1 << 30;
  int _scrollSessionMaxBuiltIndex = -1;
  int _scrollSessionBuiltPlain = 0;
  int _scrollSessionBuiltRich = 0;
  int _scrollSessionBuiltMedia = 0;
  final List<int> _scrollSessionUpdateMicros = <int>[];

  /// 每次滚动通知时的偏移，和 [_scrollSessionUpdateMicros] 一一对应。
  /// 用来把「列表没动」的间隔从 `eventJank` 里剔掉。
  final List<double> _scrollSessionUpdateOffsets = <double>[];

  /// 帧号 → 那一帧列表的偏移，见 `_recordFrameOffset`。
  final Map<int, double> _scrollSessionFrameOffsets = <int, double>{};
  static const int _maxTrackedFrameOffsets = 900;

  /// 小于这个位移就当作「没动」。亚像素抖动不该被算成一次滚动。
  static const double _frameOffsetMovedEpsilon = 0.5;
  final List<FrameTiming> _scrollSessionFrameTimings = <FrameTiming>[];
  Timer? _scrollSessionPerfStopTimer;
  Timer? _scrollEndSettleTimer;
  int _scrollEndSettleGeneration = 0;
  Map<String, dynamic>? _scrollSessionStartQuoteContentStats;
  Map<String, int>? _scrollSessionStartQuoteItemStats;
  Map<String, int>? _scrollSessionStartImageEmbedStats;
  int _scrollSessionStartMemoHits = 0;
  int _scrollSessionStartMemoMisses = 0;
  int _scrollSessionStartImageCount = 0;
  int _scrollSessionStartImageBytes = 0;
  int _scrollSessionItemLayoutCount = 0;
  int _scrollSessionItemLayoutMicros = 0;
  int _scrollSessionItemLayoutJank = 0;
  int _scrollSessionWorstItemLayoutMicros = 0;
  // 挂载（构造 widget、建 element 与 RenderObject）此前没有任何计数器，
  // 首滑成本里最大的一块一直只能靠 avgBuild 反推。见 _NoteListItemPerfProbeElement。
  int _scrollSessionItemMountCount = 0;
  int _scrollSessionItemMountMicros = 0;
  int _scrollSessionWorstItemMountMicros = 0;
  final List<_SlowItemLayoutSample> _scrollSessionSlowItemLayouts =
      <_SlowItemLayoutSample>[];
  int _stateUpdateCount = 0;
  int _noteListBuildCount = 0;
  int _loadMoreAttemptCount = 0;
  int _loadMoreStartCount = 0;
  int _loadMoreSkipCount = 0;
  int _dataStreamEventCount = 0;
  // 诊断"stateΔ=0 却出现整列表重建"的无名 build 尖峰：
  // 区分父组件传新 widget（didUpdateWidget）与 Inherited 依赖变化。
  int _didUpdateWidgetCount = 0;
  int _dependenciesChangedCount = 0;

  bool _hasExpandableQuoteCached = false;
  bool _hasExpandableQuoteComputed = false;

  // 添加滚动状态标志，防止在用户滑动时触发自动滚动
  bool _isUserScrolling = false;
  double _lastScrollOffset = 0;
  static const double _scrollThreshold = 5.0; // 性能优化：5像素阈值

  void _updateState(VoidCallback fn) {
    if (!mounted) return;
    _stateUpdateCount++;
    setState(fn);
  }

  /// 获取有效的标签列表：优先使用外部传入的，若为空则使用本地缓存
  List<NoteTag> get _effectiveTags =>
      widget.tags.isNotEmpty ? widget.tags : _localTagsCache;

  bool get hasQuotes => _quotes.isNotEmpty;

  bool get hasExpandableQuote => _hasExpandableQuoteCached;

  DatabaseService _readDatabaseService() {
    final db = Provider.of<DatabaseService>(context, listen: false);
    _cacheDatabaseService(db);
    return db;
  }

  void _cacheDatabaseService(DatabaseService db) {
    if (identical(_databaseService, db)) {
      return;
    }

    if (_databaseServiceListenerAttached) {
      try {
        _databaseService?.removeListener(_onDatabaseServiceChanged);
      } catch (e) {
        logDebug('切换数据库服务监听器时出错: $e', source: 'NoteListView');
      }
      _databaseServiceListenerAttached = false;
    }

    _databaseService = db;
  }

  void _attachDatabaseServiceListener(DatabaseService db) {
    _cacheDatabaseService(db);
    if (_databaseServiceListenerAttached) {
      return;
    }

    db.addListener(_onDatabaseServiceChanged);
    _databaseServiceListenerAttached = true;
  }

  void _detachDatabaseServiceListener() {
    if (!_databaseServiceListenerAttached) {
      return;
    }

    final db = _databaseService;
    _databaseServiceListenerAttached = false;
    if (db == null) {
      return;
    }

    try {
      db.removeListener(_onDatabaseServiceChanged);
    } catch (e) {
      logDebug('清理数据库服务监听器时出错: $e', source: 'NoteListView');
    }
  }

  /// 安全地获取 ScrollPosition：仅当控制器恰好附加了 1 个 ScrollPosition 时才返回，
  /// 避免多个 client 同时挂载时 `.position` 抛出 "Bad state: Too many elements"。
  ScrollPosition? get _safeScrollPosition {
    final positions = _scrollController.positions;
    if (positions.length != 1) return null;
    return positions.first;
  }

  /// 安全地获取当前滚动偏移量，不可用时返回 null。
  double? get _safeScrollOffset => _safeScrollPosition?.pixels;

  bool get isFilterGuideReady =>
      widget.filterButtonKey != null &&
      widget.filterButtonKey!.currentContext != null &&
      widget.filterButtonKey!.currentContext!.findRenderObject() is RenderBox;

  bool get canShowFavoriteGuide =>
      widget.onFavorite != null &&
      hasQuotes &&
      widget.favoriteButtonGuideKey != null &&
      widget.favoriteButtonGuideKey!.currentContext != null &&
      widget.favoriteButtonGuideKey!.currentContext!.findRenderObject()
          is RenderBox;

  bool get canShowExpandGuide =>
      hasExpandableQuote &&
      widget.foldToggleGuideKey != null &&
      widget.foldToggleGuideKey!.currentContext != null &&
      widget.foldToggleGuideKey!.currentContext!.findRenderObject()
          is RenderBox;

  bool get canShowMultiselectGuide =>
      _quotes.length >= 3 &&
      !isSelectionMode &&
      widget.multiselectGuideKey != null &&
      widget.multiselectGuideKey!.currentContext != null &&
      widget.multiselectGuideKey!.currentContext!.findRenderObject()
          is RenderBox;

  @override
  void initState() {
    super.initState();
    _searchController.text = widget.searchQuery;
    _hasMore = true;
    _isLoading = true; // 修复：保持为 true，避免闪现"无笔记"
    _isInitializing = true;
    _waitingForServices = true; // 初始等待服务初始化
    final initialLifecycleState = WidgetsBinding.instance.lifecycleState;
    _isLifecycleActive = initialLifecycleState == null ||
        initialLifecycleState == AppLifecycleState.resumed;

    // 前台真缺内存时测量缓存会被整排清掉（见 main.dart 的 didHaveMemoryPressure），
    // 回前台得有人把空闲预热重新点着，否则缓存空着、游标满着，下一次滑动每张卡片
    // 都要重算一遍。
    WidgetsBinding.instance.addObserver(this);

    // 添加焦点节点监听器，用于Web平台的焦点管理
    _searchFocusNode.addListener(_onFocusChanged);

    // 添加滚动控制器监听器，用于检测用户滑动状态（仅在前台可见标签页附加）
    if (widget.isActive) {
      _attachScrollListener();
    }

    _selectionController.isSelectionModeListenable.addListener(
      _handleSelectionModeChanged,
    );

    // 优化：延迟初始化数据流订阅，避免build过程中的副作用
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkServicesAndInitialize();
      if (!mounted) return;
      widget.onGuideTargetsReady?.call();
    });
  }

  /// 修复：检查服务初始化状态并初始化数据流
  Future<void> _checkServicesAndInitialize() async {
    if (!mounted) return;

    final db = _readDatabaseService();

    // 如果数据库已初始化，直接初始化数据流
    if (db.isInitialized) {
      _detachDatabaseServiceListener();
      _waitingForServices = false;
      // 修复：如果外部传入的标签为空，先等待加载本地标签缓存
      await _loadLocalTagsCacheIfNeeded();
      _initializeDataStream();
      return;
    }

    // 否则，等待数据库初始化
    logDebug('等待数据库初始化...', source: 'NoteListView');
    _attachDatabaseServiceListener(db);
  }

  /// 修复：如果外部传入的标签为空，加载本地标签缓存
  Future<void> _loadLocalTagsCacheIfNeeded() async {
    if (widget.tags.isEmpty && _localTagsCache.isEmpty) {
      try {
        final db = _databaseService ?? _readDatabaseService();
        final categories = await db.getTags();
        if (mounted && categories.isNotEmpty) {
          setState(() {
            _localTagsCache = categories;
          });
          logDebug(
            'NoteListView 本地标签缓存加载完成，共 ${categories.length} 个标签',
            source: 'NoteListView',
          );
        }
      } catch (e) {
        logDebug('NoteListView 加载本地标签缓存失败: $e', source: 'NoteListView');
      }
    }
  }

  /// 焦点变化监听器，用于处理Web平台的焦点管理问题
  void _onFocusChanged() {
    if (!mounted) return;
    // 可以在这里添加焦点变化时的逻辑
    logDebug('搜索框焦点状态: ${_searchFocusNode.hasFocus}');
  }

  /// 释放搜索框焦点，并清掉当前 FocusScope 的历史焦点。
  ///
  /// 首页弹出非全屏编辑器后，关闭弹窗时路由可能恢复到之前的搜索框焦点；
  /// 使用 scope disposition 可以避免搜索框被重新聚焦并拉起输入法。
  void unfocusSearchField() {
    if (!_searchFocusNode.hasFocus) return;
    _searchFocusNode.unfocus(disposition: UnfocusDisposition.scope);
  }

  void _attachScrollListener() {
    if (_scrollListenerAttached) return;
    _scrollController.addListener(_onScroll);
    _scrollListenerAttached = true;
  }

  void _detachScrollListener() {
    if (!_scrollListenerAttached) return;
    _scrollController.removeListener(_onScroll);
    _scrollListenerAttached = false;
  }

  /// 滚动监听器，用于检测用户滑动状态
  void _onScroll() {
    if (!mounted || !widget.isActive || !_scrollController.hasClients) return;

    // 性能优化：增加阈值判断，避免微小滚动触发逻辑
    final currentOffset = _safeScrollOffset;
    if (currentOffset == null) return;
    if ((currentOffset - _lastScrollOffset).abs() < _scrollThreshold) {
      return;
    }
    _lastScrollOffset = currentOffset;

    // 极致轻量：仅设置标志位，不做任何分配或重操作
    // 重活（异常检测、状态重置）全部推迟到 ScrollEndNotification 中处理
    if (_isInitializing || _isAutoScrolling) return;
    _isUserScrolling = true;
  }

  void _collectFrameTimings(List<FrameTiming> timings) {
    if (_firstOpenScrollPerfRecording) {
      _firstOpenScrollFrameTimings.addAll(timings);
    }
    if (_loadMorePerfRecording) {
      _loadMorePerfFrameTimings.addAll(timings);
    }
    if (_scrollSessionPerfRecording) {
      _scrollSessionFrameTimings.addAll(timings);
      if (_scrollSessionPerfPendingFinalize &&
          !_scrollSessionPerfFinalizeScheduled) {
        _scrollSessionPerfFinalizeScheduled = true;
        Timer.run(_finalizeScrollSessionPerfCapture);
      }
    }
  }

  void _ensurePerfTimingsCallback() {
    if (_perfTimingsCallbackAttached) {
      return;
    }
    WidgetsBinding.instance.addTimingsCallback(_collectFrameTimings);
    WidgetsBinding.instance.addPersistentFrameCallback(_recordFrameOffset);
    _perfTimingsCallbackAttached = true;
  }

  /// 逐帧记下「这一帧列表在哪」，用来把「没出帧」和「不该出帧」分开。
  ///
  /// [FrameTiming] 的时间戳走引擎时钟，和滚动通知用的 `DateTime.now()` 不是同一个
  /// 时间轴，没法直接对齐；而 `frameNumber` 两边是同一个计数器，所以按帧号索引。
  /// 持久帧回调没法移除，靠 [_scrollSessionPerfRecording] 早退，静止时几乎不花钱。
  void _recordFrameOffset(Duration _) {
    if (!_scrollSessionPerfRecording) return;
    final position = _safeScrollPosition;
    if (position == null || !position.hasPixels) return;
    final frameNumber = PlatformDispatcher.instance.frameData.frameNumber;
    if (frameNumber < 0) return;
    _scrollSessionFrameOffsets[frameNumber] = position.pixels;
    // 一次滑动最多几百帧，超出就丢最旧的，防止长会话把这张表撑大。
    if (_scrollSessionFrameOffsets.length > _maxTrackedFrameOffsets) {
      _scrollSessionFrameOffsets.remove(_scrollSessionFrameOffsets.keys.first);
    }
  }

  /// 两帧之间列表挪过没有。取不到任一帧的偏移时按「挪过」算 —— 宁可多报丢帧，
  /// 也不要把真的卡顿悄悄抹掉。
  bool _movedBetweenFrames(int previousFrameNumber, int frameNumber) {
    final before = _scrollSessionFrameOffsets[previousFrameNumber];
    final after = _scrollSessionFrameOffsets[frameNumber];
    if (before == null || after == null) return true;
    return (after - before).abs() >= _frameOffsetMovedEpsilon;
  }

  void _releasePerfTimingsCallbackIfIdle() {
    if (!_perfTimingsCallbackAttached ||
        _firstOpenScrollPerfRecording ||
        _loadMorePerfRecording ||
        _scrollSessionPerfRecording) {
      return;
    }
    WidgetsBinding.instance.removeTimingsCallback(_collectFrameTimings);
    _perfTimingsCallbackAttached = false;
  }

  /// 数据库服务变化监听器
  void _onDatabaseServiceChanged() {
    if (!mounted) return;

    final db = _databaseService;
    if (db == null) {
      return;
    }

    if (db.isInitialized) {
      logDebug('数据库初始化完成，重新订阅数据流', source: 'NoteListView');
      // 移除监听器，避免重复监听
      _detachDatabaseServiceListener();

      // 修复：更新等待服务状态
      _waitingForServices = false;

      // 针对安卓平台的特殊处理
      if (!kIsWeb && Platform.isAndroid) {
        // 安卓平台延迟重新订阅，确保数据库完全准备好
        Future.delayed(const Duration(milliseconds: 200), () async {
          if (mounted) {
            // 修复：先加载本地标签缓存
            await _loadLocalTagsCacheIfNeeded();
            _initializeDataStream();
          }
        });
      } else {
        // 其他平台：先加载标签再初始化数据流
        _loadLocalTagsCacheIfNeeded().then((_) {
          if (mounted) {
            _initializeDataStream();
          }
        });
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _dependenciesChangedCount++;
    _attachSettingsWarmupListener();
  }

  @override
  void didUpdateWidget(NoteListView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _didUpdateWidgetCount++;

    // 更新搜索控制器文本，避免与外部状态不同步
    if (oldWidget.searchQuery != widget.searchQuery) {
      _searchController.text = widget.searchQuery;
    }

    // 修复：当外部标签从空变为有数据时，清空本地缓存以使用外部标签
    // 并触发 setState 确保 UI 使用新的标签数据重建
    if (oldWidget.tags.isEmpty && widget.tags.isNotEmpty) {
      setState(() {
        _localTagsCache = [];
      });
      logDebug('外部标签已更新，清空本地缓存并刷新 UI', source: 'NoteListView');
    }

    // 优化：只有在筛选条件真正改变时才更新订阅。
    // 解锁首屏未完成或首屏加载失败态下的筛选/搜索/排序切换，使条件变更能立即重建流订阅并恢复。
    final bool shouldUpdate = _shouldUpdateSubscription(oldWidget);
    final bool canUpdateStream =
        !_waitingForServices && (_databaseService?.isInitialized ?? false);

    if (shouldUpdate && canUpdateStream) {
      // 判断是否仅为排序变化（不影响列表内容，只影响顺序）
      final bool isOnlySortChange = oldWidget.searchQuery ==
              widget.searchQuery &&
          _areListsEqual(oldWidget.selectedTagIds, widget.selectedTagIds) &&
          _areListsEqual(oldWidget.selectedWeathers, widget.selectedWeathers) &&
          _areListsEqual(
            oldWidget.selectedDayPeriods,
            widget.selectedDayPeriods,
          ) &&
          (oldWidget.sortType != widget.sortType ||
              oldWidget.sortAscending != widget.sortAscending);

      // 搜索 query 变化时也保留滚动位置，避免删字时列表跳回顶部加剧闪烁感。
      // stream callback 会校验 offset 是否仍在 maxScrollExtent 范围内。
      final oldEffectiveQuery = NoteListViewState._normalizeSearchQuery(
        oldWidget.searchQuery,
      );
      final newEffectiveQuery = NoteListViewState._normalizeSearchQuery(
        widget.searchQuery,
      );
      final bool isSearchChange = oldEffectiveQuery != newEffectiveQuery;

      // 标签/天气/时间段筛选变化：新结果到达后回到列表顶部。
      final bool isFilterChange =
          !_areListsEqual(oldWidget.selectedTagIds, widget.selectedTagIds) ||
              !_areListsEqual(
                oldWidget.selectedWeathers,
                widget.selectedWeathers,
              ) ||
              !_areListsEqual(
                oldWidget.selectedDayPeriods,
                widget.selectedDayPeriods,
              );

      if (!widget.isActive) {
        _pendingStreamResubscribeOnActive = true;
      } else {
        // 更新流订阅，传入是否仅为排序变化
        _updateStreamSubscription(
          preserveScrollPosition:
              _initialDataLoaded && (isOnlySortChange || isSearchChange),
          isSearchUpdate: isSearchChange,
          resetScrollToTop: isFilterChange && !isSearchChange,
        );
      }
    } else if (shouldUpdate) {
      logDebug('跳过更新：数据库服务尚未完成初始化', source: 'NoteListView');
    }

    if (oldWidget.isActive && !widget.isActive) {
      _detachScrollListener();
      _initialLoadSafetyTimer?.cancel();
      _initialLoadSafetyTimer = null;
      if (_idlePrefetchTimer?.isActive ?? false) {
        _idlePrefetchTimer?.cancel();
        _pendingIdlePrefetchOnActive = true;
      }
      if (_idleWarmupTimer?.isActive ?? false) {
        _idleWarmupTimer?.cancel();
        _pendingIdleWarmupOnActive = true;
      }
    } else if (!oldWidget.isActive && widget.isActive) {
      _attachScrollListener();
      if (_pendingStreamResubscribeOnActive) {
        _pendingStreamResubscribeOnActive = false;
        final pendingApply = _pendingInactiveStreamApply;
        _pendingInactiveStreamApply = null;
        final prevSearch = NoteListViewState._normalizeSearchQuery(
          _subscribedSearchQuery ?? oldWidget.searchQuery,
        );
        final nextSearch = NoteListViewState._normalizeSearchQuery(
          widget.searchQuery,
        );
        final prevTags = _subscribedTagIds ?? oldWidget.selectedTagIds;
        final prevWeathers = _subscribedWeathers ?? oldWidget.selectedWeathers;
        final prevDayPeriods =
            _subscribedDayPeriods ?? oldWidget.selectedDayPeriods;
        final prevSortType = _subscribedSortType ?? oldWidget.sortType;
        final prevSortAsc = _subscribedSortAscending ?? oldWidget.sortAscending;

        final isSearchChange = prevSearch != nextSearch;
        final isFilterChange =
            !_areListsEqual(prevTags, widget.selectedTagIds) ||
                !_areListsEqual(prevWeathers, widget.selectedWeathers) ||
                !_areListsEqual(prevDayPeriods, widget.selectedDayPeriods);
        final isOnlySortChange = !isSearchChange &&
            !isFilterChange &&
            (prevSortType != widget.sortType ||
                prevSortAsc != widget.sortAscending);
        final stillNeedsResubscribe = isSearchChange ||
            isFilterChange ||
            prevSortType != widget.sortType ||
            prevSortAsc != widget.sortAscending;

        if (stillNeedsResubscribe) {
          _updateStreamSubscription(
            preserveScrollPosition:
                _initialDataLoaded && (isOnlySortChange || isSearchChange),
            isSearchUpdate: isSearchChange,
            resetScrollToTop: isFilterChange && !isSearchChange,
          );
        } else if (pendingApply != null) {
          pendingApply();
        }
      } else if (_pendingInactiveStreamApply != null) {
        final apply = _pendingInactiveStreamApply!;
        _pendingInactiveStreamApply = null;
        apply();
      }
      if (!_initialDataLoaded &&
          !_waitingForServices &&
          _quotesSub != null &&
          _isLifecycleActive &&
          _initialLoadSafetyTimer == null) {
        _scheduleInitialLoadSafetyTimer();
      }
      if (_pendingResumeRefreshOnActive) {
        _pendingResumeRefreshOnActive = false;
        _performResumeDatabaseRecovery();
      }
      if (_pendingIdlePrefetchOnActive) {
        _pendingIdlePrefetchOnActive = false;
        _scheduleIdlePrefetch();
      }
      if (_pendingIdleWarmupOnActive) {
        _pendingIdleWarmupOnActive = false;
        _scheduleIdleLayoutWarmup();
      }
    }
  }

  /// 优化：显示错误提示的统一方法（统一走 AppSnackBar.error 令牌规范）
  void _showErrorSnackBar(String message, {VoidCallback? onRetry}) {
    if (!mounted) return;
    final l10n = AppLocalizations.of(context);
    AppSnackBar.error(
      context,
      message,
      action: SnackBarAction(
        label: l10n.retry,
        textColor: Theme.of(context).colorScheme.onErrorContainer,
        onPressed: onRetry ?? _retryNoteListLoad,
      ),
    );
  }

  // 移除重复的 _areListsEqual 定义

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state != AppLifecycleState.resumed) {
      _isLifecycleActive = false;
      _initialLoadSafetyTimer?.cancel();
      _initialLoadSafetyTimer = null;
      // 后台态分页查询会被数据库生命周期门控拒绝，挂起空闲预取，回到前台再继续。
      if (_idlePrefetchTimer?.isActive ?? false) {
        _idlePrefetchTimer?.cancel();
        _pendingIdlePrefetchOnActive = true;
      }
      if (!_initialDataLoaded) {
        _initialLoadSuspendedByLifecycle = true;
        logDebug('应用进入非活跃生命周期 ($state)，取消首屏安全超时并标记待恢复', source: 'NoteListView');
      }
      return;
    }

    _isLifecycleActive = true;
    if (!widget.isActive) {
      _pendingResumeRefreshOnActive = true;
      _idleWarmupPrecachedKeys.clear();
      _restartIdleLayoutWarmupPass();
      _idleWarmupTimer?.cancel();
      _pendingIdleWarmupOnActive = true;
      return;
    }

    _pendingResumeRefreshOnActive = false;
    _performResumeDatabaseRecovery();
    if (_pendingIdlePrefetchOnActive) {
      _pendingIdlePrefetchOnActive = false;
      _scheduleIdlePrefetch();
    }

    // 后台例行 trim 现在只把 imageCache **淘汰**到一个小额度而不是清空
    // （见 [AppWidgetsBinding]），但额度之外的那些还是掉了；用户回来往回滑，
    // 越过那条线的照片照样会变灰重解一次。测量缓存这时是完整的，所以重走一遍预热
    // 几乎只花 precache 的钱，而且是从视口开始走的：正看着的那几张先回来。
    //
    // 去重集合必须一起清，否则「暖过了」的记号会让这些图永远等不到第二次预解码。
    _idleWarmupPrecachedKeys.clear();
    _restartIdleLayoutWarmupPass();
    _scheduleIdleLayoutWarmup();
  }

  void _performResumeDatabaseRecovery() {
    final db = _databaseService;
    if (!_initialDataLoaded && _initialLoadSuspendedByLifecycle) {
      if (!_waitingForServices && db != null && db.isInitialized) {
        _initialLoadSuspendedByLifecycle = false;
        if (_initialLoadErrorMessage != null || !_isLoading) {
          _updateState(() {
            _initialLoadErrorMessage = null;
            _isLoading = true;
          });
        }
        if (_quotesSub == null) {
          _initializeDataStream();
        } else {
          if (!DatabaseService.isPaginationQueryInFlight(db)) {
            DatabaseService.consumeDeferredPaginationRefresh(db);
            logDebug(
              '应用回到前台 resumed 且首屏尚未就绪，触发单次干净恢复拉取',
              source: 'NoteListView',
            );
            db.refreshQuotes();
          }
          _scheduleInitialLoadSafetyTimer();
        }
      }
    } else if (_initialDataLoaded &&
        !_waitingForServices &&
        db != null &&
        db.isInitialized &&
        !DatabaseService.isPaginationQueryInFlight(db) &&
        DatabaseService.consumeDeferredPaginationRefresh(db)) {
      logDebug('应用回到前台 resumed，补跑后台挂起的列表刷新', source: 'NoteListView');
      db.refreshQuotes();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _warmupSettingsSource?.removeListener(_onWarmupSettingsChanged);
    _warmupSettingsSource = null;
    // 修复：安全清理所有资源
    try {
      _quotesSub?.cancel();
    } catch (e) {
      logDebug('取消订阅时出错: $e');
    }

    // 修复：清理数据库服务监听器
    _detachDatabaseServiceListener();

    _selectionController.isSelectionModeListenable.removeListener(
      _handleSelectionModeChanged,
    );
    _selectionController.dispose();
    _isBatchOperationRunningNotifier.dispose();
    _searchController.dispose();

    // 清理滚动控制器和监听器
    try {
      _detachScrollListener();
      _scrollController.dispose();
    } catch (e) {
      logDebug('清理滚动控制器时出错: $e');
    }

    // 安全地清理焦点节点和监听器
    try {
      _searchFocusNode.removeListener(_onFocusChanged);
      _searchFocusNode.dispose();
    } catch (e) {
      logDebug('清理焦点节点时出错: $e');
    }

    _firstOpenTracer?.finish();
    _firstOpenTracer = null;
    _loadMoreTracer?.finish();
    _loadMoreTracer = null;
    _scrollSessionTracer?.finish();
    _scrollSessionTracer = null;
    final scrollSessionId = _scrollSessionId;
    if (scrollSessionId != null) {
      JankDetector.endSession(scrollSessionId);
      _scrollSessionId = null;
    }
    _searchDebounceTimer?.cancel(); // 清理防抖定时器
    _searchUpdatingTimer?.cancel(); // 清理搜索过渡动画安全定时器
    _searchDimTimer?.cancel(); // 清理延迟变淡定时器
    _initialLoadSafetyTimer?.cancel(); // 清理首次加载安全超时
    _initialScrollGuardTimer?.cancel();
    _firstOpenScrollStopTimer?.cancel();
    _loadMorePerfStopTimer?.cancel();
    _loadMoreSettleTimer?.cancel();
    _scrollSessionPerfStopTimer?.cancel();
    _scrollEndSettleTimer?.cancel();
    _idlePrefetchTimer?.cancel();
    _idleWarmupTimer?.cancel();
    // 清理动画定时器
    for (final timer in _animationTimers.values) {
      timer.cancel();
    }
    _animationTimers.clear();
    for (final timer in _collapseAlignFallbackTimers.values) {
      timer.cancel();
    }
    _collapseAlignFallbackTimers.clear();
    // 折叠动画期间页面被销毁：删除请求不能丢。定时器作废，但待删除的笔记
    // 立刻补执行（脱离 dispose 所在的帧，避免在卸载过程中触发上层 setState）。
    for (final timer in _deleteSafetyTimers.values) {
      timer.cancel();
    }
    _deleteSafetyTimers.clear();
    if (_pendingDeleteQuotes.isNotEmpty) {
      final pendingDeletes = _pendingDeleteQuotes.values.toList();
      _pendingDeleteQuotes.clear();
      _deletingQuoteIds.clear();
      for (final quote in pendingDeletes) {
        Timer.run(() => widget.onDelete(quote));
      }
    }

    if (_perfTimingsCallbackAttached) {
      WidgetsBinding.instance.removeTimingsCallback(_collectFrameTimings);
      _perfTimingsCallbackAttached = false;
      _firstOpenScrollPerfRecording = false;
      _loadMorePerfRecording = false;
      if (_scrollSessionPerfRecording) {
        NoteListImageProfile.endSession();
      }
      _scrollSessionPerfRecording = false;
      _scrollSessionPerfPendingFinalize = false;
    }

    for (final notifier in _expansionNotifiers.values) {
      notifier.dispose();
    }
    _expansionNotifiers.clear();
    _activeKeepAliveQuoteOwners.clear();
    for (final notifier in _motionNotifiers.values) {
      notifier.dispose();
    }
    _motionNotifiers.clear();
    _noteListRowMemos.clear();
    _plainKeepAliveWindowNotifier.dispose();
    _loadMoreIndicator.dispose();
    _idleCacheExtentBoostNotifier.dispose();

    // 修复问题3：移除页面切换时的缓存清空，保留缓存以提升返回体验
    // QuoteContent.resetCaches(); // 缓存将由 LRU 自动管理

    // 清理初始化状态
    _isInitializing = false;
    // 复位全局手势信号：若在拖拽中途离开页面，不能让冷 Quill 恢复队列永久静默
    isListDragActive.value = false;
    isListScrolling.value = false;
    // 安全释放 Completer，避免 scrollToQuoteById 永久挂起
    if (_initialDataCompleter != null && !_initialDataCompleter!.isCompleted) {
      _initialDataCompleter!.complete();
    }
    _initialDataCompleter = null;
    super.dispose();
  }

  Future<void> resetAndLoad() async {
    _quotes.clear();
    _initialLoadErrorMessage = null;
    _rebuildRowIndexByKey();
    _updatePlainKeepAliveWindow(force: true);
    _hasMore = true;
    await _loadMore();
  }

  /// 触发指定 ID 的笔记卡片入场/更新动画（保存/修改/撤销恢复后调用）。
  /// 空闲时递增版本号；同一 ID 的保存动画进行中时忽略重复触发。
  /// 对仍在待入场窗口内的结构性插入，允许重启动画，用于删除后快速撤销。
  /// 清理由动画自身的 onEnd 回调驱动（见 [_handleInsertAnimationCompleted]），
  /// 保证无论数据流何时回推、item 何时真正 build，动画都能完整播完；
  /// 仅当 item 始终未出现时由兜底定时器移除挂起状态。
  void triggerInsertAnimation(String id, {bool? animateListInsertion}) {
    if (!mounted) return;
    final shouldAnimateListInsertion =
        animateListInsertion ?? !_quotes.any((quote) => quote.id == id);
    final hasPendingStructuralInsert = _structuralInsertQuoteIds.contains(id);
    if (_animatingQuoteVersions.containsKey(id) &&
        !shouldAnimateListInsertion &&
        !hasPendingStructuralInsert) {
      return;
    }

    _animationTimers[id]?.cancel();
    final nextVersion = (_animatingQuoteVersions[id] ?? 0) + 1;
    _animatingQuoteVersions[id] = nextVersion;
    if (shouldAnimateListInsertion) {
      _structuralInsertQuoteIds.add(id);
    } else {
      _structuralInsertQuoteIds.remove(id);
    }
    _syncMotionNotifier(id);

    _animationTimers[id] = Timer(_insertAnimationSafetyCleanupDelay, () {
      if (mounted) {
        if (_animatingQuoteVersions[id] != nextVersion) {
          return;
        }
        _animatingQuoteVersions.remove(id);
        _structuralInsertQuoteIds.remove(id);
        _animationTimers.remove(id);
        _syncMotionNotifier(id);
      }
    });
  }

  /// 入场动画播完后的清理（由 [NoteItemMotion.onInsertCompleted] 驱动）。
  /// 推迟到下一个事件循环执行，避免在动画收尾回调中同步触发更新。
  void _handleInsertAnimationCompleted(String id, int version) {
    Timer.run(() {
      if (!mounted || _animatingQuoteVersions[id] != version) return;
      _animationTimers[id]?.cancel();
      _animatingQuoteVersions.remove(id);
      _structuralInsertQuoteIds.remove(id);
      _animationTimers.remove(id);
      _syncMotionNotifier(id);
    });
  }

  /// 开始删除某条笔记：先播折叠动画，真正的删除等动画播完再执行。
  /// 折叠动画进行中重复点击删除会被合并。
  void _beginNoteDelete(Quote quote) {
    final quoteId = quote.id;
    if (quoteId == null || quoteId.isEmpty) {
      widget.onDelete(quote);
      return;
    }
    if (_deletingQuoteIds.contains(quoteId)) return;

    _deletingQuoteIds.add(quoteId);
    _pendingDeleteQuotes[quoteId] = quote;
    _syncMotionNotifier(quoteId);

    _deleteSafetyTimers[quoteId]?.cancel();
    _deleteSafetyTimers[quoteId] = Timer(
      _noteDeleteAnimationDuration + _deleteAnimationSafetyGrace,
      () => _finishNoteDelete(quote),
    );
  }

  /// 折叠动画播完（或兜底超时）后：先从本地列表乐观移除，避免数据流回推时的
  /// 视觉跳动，再执行真正的删除。动画完成回调和兜底定时器谁先到都只生效一次。
  void _finishNoteDelete(Quote quote) {
    final quoteId = quote.id;
    if (quoteId == null) return;
    _deleteSafetyTimers.remove(quoteId)?.cancel();
    _pendingDeleteQuotes.remove(quoteId);
    if (!_deletingQuoteIds.remove(quoteId)) return;
    _syncMotionNotifier(quoteId);

    if (mounted) {
      _updateState(() {
        _quotes.removeWhere((q) => q.id == quoteId);
        _rebuildRowIndexByKey();
        _pruneExpansionControllers();
        _pruneSelectionToLoadedQuotes();
      });
      _updatePlainKeepAliveWindow(force: true);
    }
    widget.onDelete(quote);
  }

  void _clearPendingInsertAnimations() {
    if (_animatingQuoteVersions.isEmpty &&
        _structuralInsertQuoteIds.isEmpty &&
        _animationTimers.isEmpty) {
      return;
    }

    for (final timer in _animationTimers.values) {
      timer.cancel();
    }

    final affectedIds = <String>{
      ..._animatingQuoteVersions.keys,
      ..._structuralInsertQuoteIds,
    };
    _animatingQuoteVersions.clear();
    _structuralInsertQuoteIds.clear();
    _animationTimers.clear();
    for (final id in affectedIds) {
      _syncMotionNotifier(id);
    }
  }

  Future<bool> scrollToQuoteById(String quoteId) async {
    if (!mounted || quoteId.isEmpty) return false;

    // ── 阶段 1: 事件驱动等待首批数据（取代忙等轮询）──
    if (!_initialDataLoaded) {
      // completer 为 null 说明数据流尚未启动（initState 的 postFrameCallback 还没执行），
      // 短暂轮询等待，最多 500ms；之后 completer 会被创建或数据已加载完毕。
      if (_initialDataCompleter == null) {
        const maxWaitMs = 500;
        const stepMs = 50;
        for (var waited = 0;
            waited < maxWaitMs &&
                mounted &&
                !_initialDataLoaded &&
                _initialDataCompleter == null;
            waited += stepMs) {
          await Future<void>.delayed(const Duration(milliseconds: stepMs));
        }
      }
      if (!mounted) return false;
      final completer = _initialDataCompleter;
      if (!_initialDataLoaded && completer != null && !completer.isCompleted) {
        try {
          // 超时后返回 false，由 home_page 的重试机制（250ms 间隔）重新尝试。
          await completer.future.timeout(const Duration(seconds: 5));
        } on TimeoutException {
          logDebug(
            'scrollToQuoteById 超时（数据流尚未就绪），将由调用方重试',
            source: 'NoteListView',
          );
          return false;
        }
      }
      if (!mounted || !_initialDataLoaded) return false;
    }

    // ── 阶段 2: 在分页数据中查找目标笔记 ──
    const maxAttempts = 20;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final index = _quotes.indexWhere((quote) => quote.id == quoteId);
      if (index >= 0) {
        // 展开目标笔记
        final notifier = _obtainExpansionNotifier(quoteId);
        if (!notifier.value) {
          notifier.value = true;
          _expandedItems[quoteId] = true;
        }

        await Future.delayed(const Duration(milliseconds: 80));
        if (!mounted) return false;

        _isInitializing = false;
        _isUserScrolling = false;

        final result = await _positionAndAlignQuote(
          quoteId,
          index,
          forceAlignToTop: true,
        );

        // 定位完成后重置加载门控并主动预加载后续页面，
        // 确保目标笔记下方不出现留白。
        if (mounted && _hasMore) {
          _resetLoadMoreGate();
          if (_isLoading) {
            _updateState(() {
              _isLoading = false;
            });
          }
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _hasMore && !_isLoading) {
              unawaited(_loadMore(showErrorFeedback: false));
            }
          });
        }

        return result;
      }

      // 目标不在已加载范围内，等待或加载更多
      if (!_hasMore) {
        logDebug('目标笔记不在可见列表且已无更多分页: $quoteId', source: 'NoteListView');
        return false;
      }
      if (_isLoading) {
        await Future.delayed(const Duration(milliseconds: 200));
      } else {
        final loaded = await _loadMore(showErrorFeedback: false);
        if (!loaded) {
          return false;
        }
      }
    }

    logDebug('未能在列表中定位笔记: $quoteId', source: 'NoteListView');
    return false;
  }

  ValueNotifier<bool> _obtainExpansionNotifier(String quoteId) {
    return _expansionNotifiers.putIfAbsent(
      quoteId,
      () => ValueNotifier<bool>(_expandedItems[quoteId] ?? false),
    );
  }

  _NoteItemMotionState _currentMotionStateFor(String quoteId) {
    final version = _animatingQuoteVersions[quoteId];
    final isDeleting = _deletingQuoteIds.contains(quoteId);
    if (version == null && !isDeleting) {
      return _NoteItemMotionState.idle;
    }
    return _NoteItemMotionState(
      insertVersion: version,
      animateInsertLayout: _structuralInsertQuoteIds.contains(quoteId),
      isDeleting: isDeleting,
    );
  }

  ValueNotifier<_NoteItemMotionState> _obtainMotionNotifier(String quoteId) {
    return _motionNotifiers.putIfAbsent(
      quoteId,
      () =>
          ValueNotifier<_NoteItemMotionState>(_currentMotionStateFor(quoteId)),
    );
  }

  void _syncMotionNotifier(String quoteId) {
    final notifier = _motionNotifiers[quoteId];
    if (notifier == null) return;
    notifier.value = _currentMotionStateFor(quoteId);
  }

  void _pruneExpansionControllers() {
    final activeIds = <String>{};
    for (final quote in _quotes) {
      if (quote.id != null) {
        activeIds.add(quote.id!);
      }
    }

    _expansionNotifiers.removeWhere((id, notifier) {
      if (!activeIds.contains(id)) {
        notifier.dispose();
        _expandedItems.remove(id);
        return true;
      }
      return false;
    });
    _motionNotifiers.removeWhere((id, notifier) {
      if (!activeIds.contains(id) &&
          !_animatingQuoteVersions.containsKey(id) &&
          !_deletingQuoteIds.contains(id)) {
        notifier.dispose();
        return true;
      }
      return false;
    });
    // 记忆化的卡片与行根组件跟着 `_quotes` 走：笔记不在列表里了就没人再问它，留着只占内存。
    _quoteItemMemos.removeWhere((id, _) => !activeIds.contains(id));
    _noteListRowMemos.removeWhere((id, _) => !activeIds.contains(id));
  }

  @override
  Widget build(BuildContext context) => _buildNoteListView(context);
}
