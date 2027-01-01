import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';

import '../controllers/home_card_deck_controller.dart';
import '../controllers/home_page_controller.dart';
import '../services/database_service.dart';
import '../services/home_memory_selector.dart';
import '../services/location_service.dart';
import '../services/weather_service.dart';
import '../services/ai_service.dart';
import '../services/clipboard_service.dart';
import '../services/connectivity_service.dart';
import '../services/excerpt_intent_service.dart';
import '../controllers/search_controller.dart'; // 导入搜索控制器
import '../models/home_card_slot.dart';
import '../models/note_tag.dart';
import '../models/quote_model.dart';
import '../widgets/app_empty_view.dart';
import '../widgets/app_loading_view.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/daily_quote_view.dart';
import '../widgets/home/home_card_deck.dart';
import '../widgets/home/home_memory_card.dart';
import '../widgets/home/home_memory_reader.dart';
import '../widgets/note_list_view.dart';
import 'explore_page.dart';
import 'release_notes_page.dart';
import 'settings_page.dart';
import 'note_full_editor_page.dart';
import '../services/settings_service.dart'; // Import SettingsService
import '../utils/app_logger.dart';
import '../utils/aptabase_helper.dart';
import '../services/ai_card_generation_service.dart';
import '../gen_l10n/app_localizations.dart';
import '../services/draft_service.dart';
import '../services/smart_push_service.dart';
import '../widgets/anniversary_animation_overlay.dart';
import '../utils/anniversary_display_utils.dart';
import '../utils/draft_restore_utils.dart';
import '../utils/quote_text_extractor.dart';
import 'home/home_card_actions.dart';
import 'home/home_capture_actions.dart';
import 'home/daily_prompt_panel.dart';
import 'home/home_guide_coordinator.dart';
import 'home/home_note_editor_actions.dart';
import 'home/home_note_mutation_actions.dart';
import 'home/home_refresh_coordinator.dart';
import 'home/home_target_navigation.dart';
import '../theme/theme_style.dart';

class HomePage extends StatefulWidget {
  final int initialPage; // 添加初始页面参数
  final String? initialTargetNoteId;

  const HomePage({super.key, this.initialPage = 0, this.initialTargetNoteId});

  @override
  State<HomePage> createState() => _HomePageState();
}

class HomeLocationWeatherDisplay extends StatelessWidget {
  static const Key chipKey = ValueKey('home.location_weather_chip');

  final String locationText;
  final String weatherText;
  final IconData weatherIcon;

  const HomeLocationWeatherDisplay({
    super.key,
    required this.locationText,
    required this.weatherText,
    required this.weatherIcon,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.onPrimaryContainer;
    final shape = AppShapeTokens.of(context);

    return Padding(
      padding: const EdgeInsets.only(right: 8.0),
      child: Align(
        alignment: Alignment.centerRight,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerRight,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: theme.colorScheme.primaryContainer,
              borderRadius: BorderRadius.circular(shape.cardRadius),
              boxShadow: shape.restShadow,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.location_on, size: 14, color: color),
                const SizedBox(width: 4),
                Text(
                  locationText,
                  maxLines: 1,
                  softWrap: false,
                  style: theme.textTheme.bodySmall?.copyWith(color: color),
                ),
                const SizedBox(width: 8),
                Text(
                  '|',
                  maxLines: 1,
                  softWrap: false,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: color.withAlpha(128),
                  ),
                ),
                const SizedBox(width: 8),
                Icon(weatherIcon, size: 18, color: color),
                const SizedBox(width: 4),
                Text(
                  weatherText,
                  maxLines: 1,
                  softWrap: false,
                  style: theme.textTheme.bodySmall?.copyWith(color: color),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  late final HomePageController _pageController;
  late final Set<int> _activatedTabs;

  // 新增：NoteListView的全局Key
  final ValueNotifier<bool> _noteSelectionModeNotifier = ValueNotifier<bool>(
    false,
  );
  final GlobalKey<NoteListViewState> _noteListViewKey =
      GlobalKey<NoteListViewState>();
  final GlobalKey<DailyQuoteViewState> _dailyQuoteViewKey =
      GlobalKey<DailyQuoteViewState>();
  final GlobalKey<HomeCardDeckState> _homeCardDeckKey =
      GlobalKey<HomeCardDeckState>();
  final ValueNotifier<HomeMemoryCandidate?> _activeMemoryNotifier =
      ValueNotifier<HomeMemoryCandidate?>(null);
  final ValueNotifier<String?> _invalidatedMemoryIdNotifier =
      ValueNotifier<String?>(null);

  // 功能引导：每日一言的 Key
  final GlobalKey _dailyQuoteGuideKey = GlobalKey();
  final GlobalKey<HomeDailyPromptPanelState> _dailyPromptPanelKey =
      GlobalKey<HomeDailyPromptPanelState>();

  // 功能引导：记录页的 Keys
  final GlobalKey _noteFilterGuideKey = GlobalKey();
  final GlobalKey _noteFavoriteGuideKey = GlobalKey();
  final GlobalKey _noteMoreGuideKey = GlobalKey(); // 功能引导：更多按钮 Key
  final GlobalKey _noteFoldGuideKey = GlobalKey();
  final GlobalKey _noteMultiselectGuideKey = GlobalKey();
  final GlobalKey _exploreMapGuideKey = GlobalKey();
  final GlobalKey _settingsTabGuideKey = GlobalKey(); // 功能引导：设置标签 Key（用于回收站引导）
  final GlobalKey<SettingsPageState> _settingsPageKey =
      GlobalKey<SettingsPageState>();
  // 通知定位与首页回忆卡片同步依赖的服务引用
  SmartPushService? _smartPushService;
  DatabaseService? _databaseService;
  SettingsService? _settingsService;
  LocationService? _locationService;
  WeatherService? _weatherService;
  late final HomeCardDeckController _deckController;
  String? _lastDispatchedDeckLocation;
  double? _lastDispatchedDeckLatitude;
  double? _lastDispatchedDeckLongitude;
  String? _lastDispatchedDeckPoiName;
  String? _lastDispatchedDeckWeather;
  Map<String, double>? _cachedContentTypeScores;
  bool _deckInitialized = false;
  static const Duration _environmentSyncDebounce = Duration(milliseconds: 250);
  Timer? _environmentSyncDebounceTimer;

  late HomeCardActions _cardActions;
  late final HomeCaptureActions _captureActions;
  late final HomeGuideCoordinator _guideCoordinator;
  late final HomeRefreshCoordinator _refreshCoordinator;
  late final HomeTargetNavigation _targetNavigation;
  late final HomeNoteMutationActions _noteMutationActions;
  late final HomeNoteEditorActions _noteEditorActions;

  // 网络恢复监听
  ConnectivityService? _connectivityService;
  StreamSubscription<List<NoteTag>>? _tagsSubscription;
  bool _pendingInitialDailyPromptLoad = false;
  Timer? _initialGuideTimer;
  Timer? _resumeClipboardTimer;

  int? _lastTrackedIndex;

  void _trackTab(int index) {
    if (_lastTrackedIndex == index) return;
    _lastTrackedIndex = index;
    final pageName = switch (index) {
      0 => 'home',
      1 => 'notes',
      2 => 'explore',
      3 => 'settings',
      _ => 'unknown',
    };
    AptabaseHelper.trackPageView(pageName);
  }

  @override
  void initState() {
    super.initState();
    final databaseService = context.read<DatabaseService>();
    final settingsService = context.read<SettingsService>();
    final smartPushService = context.read<SmartPushService>();
    final locationService = context.read<LocationService>();
    final weatherService = context.read<WeatherService>();
    _databaseService = databaseService;
    _settingsService = settingsService;
    _smartPushService = smartPushService;
    _locationService = locationService;
    _weatherService = weatherService;

    _deckController = HomeCardDeckController(
      selector: HomeMemorySelector(
        databaseService: databaseService,
        interactionLedger: smartPushService.interactionLedger,
      ),
      isMemoryCardEnabled: () => settingsService.homeMemoryCardEnabled,
      isDailyQuoteCardEnabled: () => settingsService.homeDailyQuoteCardEnabled,
      filterSettingsProvider: () => smartPushService.settings,
      contentTypeScoresProvider: () => _cachedContentTypeScores,
      interactionLedger: smartPushService.interactionLedger,
      initialDatabaseMutationEpoch:
          DatabaseService.tryGetDataMutationEpoch(databaseService) ?? 0,
      onMemoryInvalidated: (removedId) {
        _invalidatedMemoryIdNotifier.value = removedId;
      },
    )..addListener(_onDeckControllerChanged);
    _activeMemoryNotifier.value = _deckController.activeMemory;

    databaseService.addListener(_onDatabaseServiceChanged);
    settingsService.addListener(_onSettingsServiceChanged);
    locationService.addListener(_onEnvironmentServiceChanged);
    weatherService.addListener(_onEnvironmentServiceChanged);

    final hasInitialTargetNote =
        widget.initialTargetNoteId?.isNotEmpty ?? false;
    final effectiveInitialPage =
        hasInitialTargetNote ? 1 : widget.initialPage.clamp(0, 3);
    _activatedTabs = <int>{effectiveInitialPage};
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _trackTab(_pageController.currentIndex);
      }
    });
    _pageController = HomePageController(initialPage: effectiveInitialPage)
      ..addListener(_onPageStateChanged);
    _cardActions = HomeCardActions(
      context: context,
      isMounted: () => mounted,
      cardService: null,
    );
    _captureActions = HomeCaptureActions(
      context: context,
      isMounted: () => mounted,
      onInsertText: (text) => _showAddQuoteDialog(prefilledContent: text),
    );
    _guideCoordinator = HomeGuideCoordinator(
      context: context,
      isMounted: () => mounted,
      currentPage: () => _pageController.currentIndex,
      dailyQuoteKey: _dailyQuoteGuideKey,
      noteListKey: _noteListViewKey,
      noteFilterKey: _noteFilterGuideKey,
      noteFavoriteKey: _noteFavoriteGuideKey,
      noteMoreKey: _noteMoreGuideKey,
      noteFoldKey: _noteFoldGuideKey,
      noteMultiselectKey: _noteMultiselectGuideKey,
      exploreMapKey: _exploreMapGuideKey,
      settingsTabKey: _settingsTabGuideKey,
      settingsPageKey: _settingsPageKey,
      isDailyQuoteSlotActive: () =>
          _deckController.activeSlotId == HomeCardSlotId.dailyQuote,
    );
    _refreshCoordinator = HomeRefreshCoordinator(
      context: context,
      isMounted: () => mounted,
      refreshQuote: () async {
        await _dailyQuoteViewKey.currentState?.refreshQuote();
      },
      refreshPrompt: ({bool initialLoad = false}) async {
        final promptState = _dailyPromptPanelKey.currentState;
        if (promptState == null) {
          if (initialLoad) {
            _pendingInitialDailyPromptLoad = true;
          }
          return;
        }
        _pendingInitialDailyPromptLoad = false;
        await promptState.refreshPrompt(initialLoad: initialLoad);
      },
      isMemorySlotActive: () =>
          _deckController.activeSlotId == HomeCardSlotId.memory,
      cycleNextMemory: () async {
        await _deckController.cycleNextMemory();
      },
      initializeHomeDeck: _initializeHomeDeck,
      onEnvironmentUpdated: _syncEnvironmentToDeck,
    );
    _targetNavigation = HomeTargetNavigation(
      initialTargetNoteId: widget.initialTargetNoteId,
      currentPage: () => _pageController.currentIndex,
      selectNotesPage: () => _pageController.selectPage(1),
      isTagsLoading: () => _pageController.isLoadingTags,
      ensureTagsLoaded: _loadTags,
      scrollToNote: (noteId) async {
        context.read<NoteSearchController>().clearSearch();
        if (_noteListViewKey.currentState == null && mounted) {
          await WidgetsBinding.instance.endOfFrame;
        }
        return await _noteListViewKey.currentState?.scrollToQuoteById(noteId) ??
            false;
      },
    );
    _noteMutationActions = HomeNoteMutationActions(
      context: context,
      isMounted: () => mounted,
      noteListKey: _noteListViewKey,
      onTrashGuideRequested: _guideCoordinator.scheduleTrashLocationGuide,
    );
    _noteEditorActions = HomeNoteEditorActions(
      context: context,
      isMounted: () => mounted,
      readTags: () => _pageController.tags,
      isLoadingTags: () => _pageController.isLoadingTags,
      loadTags: _loadTags,
      releaseNoteSearchFocus: _releaseNoteSearchFocus,
      noteListKey: _noteListViewKey,
    );

    // 注册生命周期观察器
    WidgetsBinding.instance.addObserver(this);

    // 使用延迟方法来确保在UI构建完成后执行初始化
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      // 注册 SmartPushService 通知定位监听（暖启动路径）
      if (mounted) {
        _subscribeToTags();
        _smartPushService = Provider.of<SmartPushService>(
          context,
          listen: false,
        );
        _smartPushService!.addListener(_onSmartPushServiceChanged);
        // 检查是否已有待处理的通知定位（可能在 initState 之前就到达了）
        _onSmartPushServiceChanged();
      }

      // 如果初始页面是记录页，优先加载标签数据
      if (effectiveInitialPage == 1) {
        // 记录页启动时，先加载标签（高优先级）
        await _loadTags();
        _targetNavigation.onNotesReady();
      }

      // 1. 检查是否有未保存的草稿（最高优先级，阻塞后续弹窗）
      final draftRecovered = await _checkDraftRecovery();

      // 2. 如果没有恢复草稿，再检查剪贴板
      if (!draftRecovered) {
        _checkClipboard();
        _consumePendingExcerptIntent();
      }

      // 如果不是记录页启动，确保标签也被加载
      if (effectiveInitialPage != 1) {
        _refreshTags();
      }

      // 先初始化位置和天气，然后再获取每日提示
      unawaited(_refreshCoordinator.initialize());

      // 监听网络恢复，自动刷新位置和天气
      if (mounted) {
        _connectivityService = Provider.of<ConnectivityService>(
          context,
          listen: false,
        );
        _connectivityService!.addListener(_onConnectivityChanged);
      }

      // 检查是否应该显示周年庆典动画（在其他检查之后，优先级最低）
      await _checkAndShowAnniversaryAnimation();

      // 检查这次升级有没有该给用户看的更新内容（含 3.7.0 的崩溃诊断说明）
      if (mounted) {
        await ReleaseNotesPage.checkAndShow(context);
      }
    });

    // 根据初始页面尝试触发对应的功能引导
    _initialGuideTimer = Timer(const Duration(milliseconds: 400), () {
      if (!mounted) return;
      _triggerGuideForCurrentIndex();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();

    final aiService = context.read<AIService>();
    final settingsService = context.read<SettingsService>();
    _cardActions.configure(AICardGenerationService(aiService, settingsService));
  }

  @override
  void dispose() {
    // 移除生命周期观察器
    WidgetsBinding.instance.removeObserver(this);
    _initialGuideTimer?.cancel();
    _resumeClipboardTimer?.cancel();
    _environmentSyncDebounceTimer?.cancel();
    _tagsSubscription?.cancel();
    _databaseService?.removeListener(_onDatabaseServiceChanged);
    _settingsService?.removeListener(_onSettingsServiceChanged);
    _locationService?.removeListener(_onEnvironmentServiceChanged);
    _weatherService?.removeListener(_onEnvironmentServiceChanged);
    _connectivityService?.removeListener(_onConnectivityChanged);
    _smartPushService?.removeListener(_onSmartPushServiceChanged);
    _deckController
      ..removeListener(_onDeckControllerChanged)
      ..dispose();
    _activeMemoryNotifier.dispose();
    _invalidatedMemoryIdNotifier.dispose();
    _guideCoordinator.dispose();
    _targetNavigation.dispose();
    _noteSelectionModeNotifier.dispose();
    _noteMutationActions.dispose();
    _pageController
      ..removeListener(_onPageStateChanged)
      ..dispose();
    super.dispose();
  }

  void _onDeckControllerChanged() {
    final activeMemory = _deckController.activeMemory;
    if (_activeMemoryNotifier.value != activeMemory) {
      _activeMemoryNotifier.value = activeMemory;
    }
  }

  void _onDatabaseServiceChanged() {
    final db = _databaseService;
    if (!mounted || db == null) return;
    final epoch = DatabaseService.tryGetDataMutationEpoch(db);
    if (epoch == null) return;
    unawaited(_deckController.syncWithDatabaseMutation(epoch));
  }

  void _onSettingsServiceChanged() {
    if (!mounted) return;
    _deckController.onSettingsChanged();
    if (_pageController.currentIndex == 0 &&
        _deckController.activeSlotId == HomeCardSlotId.dailyQuote) {
      _guideCoordinator.onDailyQuoteSlotActivated();
    }
  }

  String? _currentNormalizedLocation() {
    final locSvc = _locationService;
    if (locSvc == null) return null;
    final raw = locSvc.getFormattedLocation().trim();
    if (raw.isEmpty || LocationService.isNonDisplayMarker(raw)) {
      return null;
    }
    return raw;
  }

  String? _currentNormalizedWeather() {
    final weaSvc = _weatherService;
    if (weaSvc == null) return null;
    final raw = weaSvc.currentWeather?.trim();
    if (raw == null || raw.isEmpty || raw == 'error' || raw == 'unknown') {
      return null;
    }
    return raw;
  }

  Future<void> _initializeHomeDeck() async {
    if (!mounted) return;
    // 先等待内容偏好分数加载完成，消除冷启动首次召回 contentTypeScores 为 null 的竞态。
    if (_cachedContentTypeScores == null) {
      await _loadContentTypeScores();
    }
    if (!mounted) return;
    final location = _currentNormalizedLocation();
    final position = _locationService?.currentPosition;
    final poiName = _locationService?.currentPoiName?.trim();
    final normalizedPoi =
        (poiName != null && poiName.isNotEmpty) ? poiName : null;
    final weather = _currentNormalizedWeather();
    _lastDispatchedDeckLocation = location;
    _lastDispatchedDeckLatitude = position?.latitude;
    _lastDispatchedDeckLongitude = position?.longitude;
    _lastDispatchedDeckPoiName = normalizedPoi;
    _lastDispatchedDeckWeather = weather;
    _deckInitialized = true;
    await _deckController.initialize(
      currentLocation: location,
      currentLatitude: position?.latitude,
      currentLongitude: position?.longitude,
      currentPoiName: normalizedPoi,
      currentWeather: weather,
    );
  }

  Future<void> _syncEnvironmentToDeck() async {
    _environmentSyncDebounceTimer?.cancel();
    _environmentSyncDebounceTimer = null;
    if (!mounted || !_deckInitialized) return;
    final location = _currentNormalizedLocation();
    final position = _locationService?.currentPosition;
    final lat = position?.latitude;
    final lon = position?.longitude;
    final poiName = _locationService?.currentPoiName?.trim();
    final normalizedPoi =
        (poiName != null && poiName.isNotEmpty) ? poiName : null;
    final weather = _currentNormalizedWeather();
    if (location == _lastDispatchedDeckLocation &&
        lat == _lastDispatchedDeckLatitude &&
        lon == _lastDispatchedDeckLongitude &&
        normalizedPoi == _lastDispatchedDeckPoiName &&
        weather == _lastDispatchedDeckWeather) {
      return;
    }
    _lastDispatchedDeckLocation = location;
    _lastDispatchedDeckLatitude = lat;
    _lastDispatchedDeckLongitude = lon;
    _lastDispatchedDeckPoiName = normalizedPoi;
    _lastDispatchedDeckWeather = weather;
    await _deckController.onEnvironmentUpdated(
      currentLocation: location,
      currentLatitude: lat,
      currentLongitude: lon,
      currentPoiName: normalizedPoi,
      currentWeather: weather,
      replaceSnapshot: true,
    );
  }

  void _onEnvironmentServiceChanged() {
    if (!mounted || !_deckInitialized) return;
    // 合并冷启动期间 GPS 坐标 -> 逆地理编码 -> 天气接连到达的突发通知，
    // 避免短时间内重复重算候选池。
    _environmentSyncDebounceTimer?.cancel();
    _environmentSyncDebounceTimer = Timer(_environmentSyncDebounce, () {
      _environmentSyncDebounceTimer = null;
      if (!mounted || !_deckInitialized) return;
      unawaited(_syncEnvironmentToDeck());
    });
  }

  Future<void> _loadContentTypeScores() async {
    final service = _smartPushService;
    if (service == null) return;
    try {
      final scores = await service.analytics.getContentTypeScores();
      if (!mounted) return;
      _cachedContentTypeScores = scores;
    } catch (e) {
      logDebug('读取智能推送内容偏好分数跳过: ${e.runtimeType}', source: 'HomePage');
    }
  }

  void _onPageStateChanged() {
    _activatedTabs.add(_pageController.currentIndex);
    _trackTab(_pageController.currentIndex);
    if (mounted) setState(() {});
    if (_pageController.currentIndex == 0 && _pendingInitialDailyPromptLoad) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_pendingInitialDailyPromptLoad) return;
        final promptState = _dailyPromptPanelKey.currentState;
        if (promptState == null) return;
        _pendingInitialDailyPromptLoad = false;
        unawaited(promptState.refreshPrompt(initialLoad: true));
      });
    }
  }

  /// 响应 SmartPushService 的通知定位请求（暖启动路径，无页面重建）
  void _onSmartPushServiceChanged() {
    if (!mounted || _smartPushService == null) return;

    final homeMemoryNoteId =
        _smartPushService!.consumePendingHomeMemoryNoteId();
    if (homeMemoryNoteId != null && homeMemoryNoteId.isNotEmpty) {
      logDebug(
        '收到通知首页往日回忆展示请求: $homeMemoryNoteId',
        source: 'HomePage',
      );
      unawaited(_showNotificationHomeMemory(homeMemoryNoteId));
      return;
    }

    if (_smartPushService!.consumePendingHomeDailyQuoteFocus()) {
      logDebug('收到每日一言通知聚焦首页请求', source: 'HomePage');
      _focusNotificationDailyQuote();
      return;
    }

    final noteId = _smartPushService!.consumePendingTargetNoteId();
    if (noteId == null || noteId.isEmpty) return;
    logDebug('收到通知定位请求（原地导航）: $noteId', source: 'HomePage');
    unawaited(_targetNavigation.acceptNotificationTarget(noteId));
  }

  Future<void> _showNotificationHomeMemory(String noteId) async {
    final shown = await _deckController.showPinnedNotificationNote(noteId);
    if (!mounted || !shown) return;
    if (_noteSelectionModeNotifier.value) {
      _noteListViewKey.currentState?.exitSelectionMode();
    }
    _pageController.selectPage(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _homeCardDeckKey.currentState?.animateToSlot(HomeCardSlotId.memory);
    });
  }

  void _focusNotificationDailyQuote() {
    if (_noteSelectionModeNotifier.value) {
      _noteListViewKey.currentState?.exitSelectionMode();
    }
    _pageController.selectPage(0);
    final shouldAnimate = !_deckController.isNotificationLocked &&
        _deckController.activeSlotId != HomeCardSlotId.dailyQuote &&
        _deckController.visibleSlots
            .any((slot) => slot.id == HomeCardSlotId.dailyQuote);
    if (shouldAnimate) {
      _homeCardDeckKey.currentState?.animateToSlot(HomeCardSlotId.dailyQuote);
    }
    _deckController.focusDailyQuoteFromNotification();
    if (_deckController.activeSlotId == HomeCardSlotId.dailyQuote) {
      _guideCoordinator.onDailyQuoteSlotActivated();
    }
  }

  void _handleDeckActiveSlotChanged(HomeCardSlotId slotId) {
    if (!mounted) return;
    if (slotId == HomeCardSlotId.dailyQuote) {
      _guideCoordinator.onDailyQuoteSlotActivated();
    }
  }

  Future<void> _copyMemoryQuote(Quote quote) async {
    final l10n = AppLocalizations.of(context);
    final text = QuoteTextExtractor.formatForCopy(quote);
    if (text.isEmpty) return;

    ClipboardService? clipboardService;
    try {
      clipboardService = context.read<ClipboardService>();
    } catch (_) {
      // 隔离测试环境未注入 ClipboardService 时降级跳过
    }

    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (e) {
      logDebug('复制往日回忆到剪贴板失败: ${e.runtimeType}', source: 'HomePage');
      if (!mounted) return;
      AppSnackBar.error(context, l10n.operationFailedSimple);
      return;
    }

    clipboardService?.recordInternalCopy(text);
    HapticFeedback.selectionClick();
    AptabaseHelper.trackEvent('feature_used', {'action': 'home_memory_copy'});
    if (!mounted) return;
    AppSnackBar.success(context, l10n.copiedToClipboard);
  }

  void _openHomeMemoryReader(
    HomeMemoryCandidate candidate, {
    required Rect? sourceRect,
    required bool showFavoriteButton,
  }) {
    AptabaseHelper.trackPageView('home_memory_reader');
    _deckController.recordMemoryOpened(candidate);
    if (candidate.quote.id != null &&
        _invalidatedMemoryIdNotifier.value == candidate.quote.id) {
      _invalidatedMemoryIdNotifier.value = null;
    }
    Quote latestQuote() {
      final live = _activeMemoryNotifier.value;
      if (live != null &&
          candidate.quote.id != null &&
          live.quote.id == candidate.quote.id) {
        return live.quote;
      }
      return candidate.quote;
    }

    unawaited(
      showHomeMemoryReader(
        context: context,
        candidate: candidate,
        sourceRect: sourceRect,
        liveCandidateListenable: _activeMemoryNotifier,
        invalidatedNoteIdListenable: _invalidatedMemoryIdNotifier,
        showFavoriteButton: showFavoriteButton,
        onFavoriteTap: () {
          _deckController.recordMemoryFavorited(candidate);
          _handleFavoriteClick(latestQuote());
        },
        onFavoriteLongPress: () => _handleLongPressFavorite(latestQuote()),
        onEdit: () => _showEditQuoteDialog(latestQuote()),
        onCopy: () => unawaited(_copyMemoryQuote(latestQuote())),
        onLocateInNotes: () {
          final id = latestQuote().id;
          if (Navigator.of(context).canPop()) {
            Navigator.of(context).pop();
          }
          if (id != null && id.isNotEmpty) {
            _smartPushService?.requestNoteLocation(id);
          }
        },
        onAskThoughter: () {
          AptabaseHelper.trackEvent(
            'feature_used',
            {'action': 'home_memory_ask_thoughter'},
          );
          _showAIQuestionDialog(latestQuote());
        },
      ),
    );
  }

  /// 网络状态变化回调：恢复联网时自动刷新位置和天气
  void _onConnectivityChanged() {
    final isConnected = _connectivityService?.isConnected ?? false;
    if (isConnected && mounted) {
      logDebug('网络已恢复，自动刷新位置和天气...');
      unawaited(_refreshCoordinator.refreshEnvironment());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 当应用从后台恢复时检查剪贴板
    if (state == AppLifecycleState.resumed) {
      // 确保在Resume状态下使用延迟执行剪贴板检查，避免在UI更新前调用
      _resumeClipboardTimer?.cancel();
      _resumeClipboardTimer = Timer(const Duration(milliseconds: 500), () {
        if (mounted) {
          _checkClipboard();
          _consumePendingExcerptIntent();
        }
      });
    }
  }

  Future<void> _consumePendingExcerptIntent() async {
    if (!mounted || _pageController.isHandlingExcerptIntent) {
      return;
    }

    const excerptIntentService = ExcerptIntentService();
    // 摘录入口只有 Android 原生侧实现，其他平台直接跳过。
    if (!excerptIntentService.isSupported) {
      return;
    }

    final settingsService = context.read<SettingsService>();
    if (!settingsService.excerptIntentEnabled) {
      return;
    }

    _pageController.isHandlingExcerptIntent = true;
    try {
      final excerptText =
          await excerptIntentService.consumePendingExcerptText();
      if (!mounted || excerptText == null) {
        return;
      }

      if (_pageController.lastConsumedExcerptText == excerptText) {
        return;
      }

      _pageController.lastConsumedExcerptText = excerptText;
      _showAddQuoteDialog(prefilledContent: excerptText);
    } catch (e) {
      logError('消费外部摘录失败', error: e, source: 'HomePage');
    } finally {
      _pageController.isHandlingExcerptIntent = false;
    }
  }

  // 检查是否应该显示周年庆典动画（每一届只自动播放一次）
  Future<void> _checkAndShowAnniversaryAnimation() async {
    if (!mounted) return;
    final settingsService = context.read<SettingsService>();
    final settings = settingsService.appSettings;

    final now = DateTime.now();
    final simulatedYear = settings.anniversarySimulatedYear;
    final edition = AnniversaryDisplayUtils.currentEdition(
      now,
      simulatedYear: simulatedYear,
    );
    final shouldShow = AnniversaryDisplayUtils.shouldAutoShowAnimation(
      now: now,
      shownYears: settings.anniversaryShownYears,
      anniversaryAnimationEnabled: settings.anniversaryAnimationEnabled,
      simulatedYear: simulatedYear,
    );
    if (edition == null || !shouldShow) {
      return;
    }

    // 模拟中不写记录：勋章墙是用户真实参与出来的，别让调试给它添一枚。
    if (simulatedYear <= 0) {
      // 记下这一届的参与：届数、时间、当时的版本。取版本失败不能挡住庆典。
      String? appVersion;
      try {
        appVersion = (await PackageInfo.fromPlatform()).version;
      } catch (e) {
        logDebug('读取应用版本失败，庆典记录不带版本号: $e', source: 'HomePage');
      }
      await settingsService.markAnniversaryShown(
        edition.year,
        seenAt: now,
        appVersion: appVersion,
      );
    }

    if (!mounted) return;

    // 显示全屏覆盖动画
    await showAnniversaryAnimationOverlay(context, edition: edition);
  }

  // 检查是否有未保存的草稿
  Future<bool> _checkDraftRecovery() async {
    if (!mounted) return false;

    try {
      final draftData = await DraftService().getLatestDraft();
      if (draftData == null) return false;

      if (!mounted) return false;

      final l10n = AppLocalizations.of(context);
      final shouldRestore = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: Text(l10n.draftRecoverTitle),
          content: Text(l10n.draftRecoverMessage),
          actions: [
            TextButton(
              onPressed: () {
                // 用户选择丢弃，删除所有草稿，避免重复提示
                unawaited(
                  DraftService().deleteAllDrafts().catchError((Object e) {
                    logDebug('丢弃所有草稿失败: $e');
                  }),
                );
                Navigator.pop(ctx, false);
              },
              child: Text(
                l10n.discard,
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(l10n.restore),
            ),
          ],
        ),
      );

      if (shouldRestore == true && mounted) {
        final draftId = draftData['id'] as String;
        final isNew = draftId.startsWith('new_');

        Quote? initialQuote;
        Quote? original;

        if (!isNew) {
          // 如果是现有笔记，尝试从数据库获取原始信息
          try {
            final db = context.read<DatabaseService>();
            original = await db.getQuoteById(draftId);
            if (original != null) {
              initialQuote = buildRestoredDraftQuote(
                draftData: draftData,
                original: original,
              );
            } else {
              logDebug('恢复草稿时发现原始笔记已删除，将作为新笔记处理');
            }
          } catch (e, stack) {
            logError(
              '恢复草稿时获取原始笔记失败',
              error: e,
              stackTrace: stack,
              source: 'HomePage',
            );
          }
        }

        initialQuote ??= buildRestoredDraftQuote(
          draftData: draftData,
          original: original,
        );

        // 导航到全屏编辑器
        if (mounted) {
          final saved = await Navigator.push<bool>(
            context,
            MaterialPageRoute(
              builder: (context) => NoteFullEditorPage(
                initialContent: initialQuote!.content,
                initialQuote: initialQuote,
                isRestoredDraft: true, // 标记为恢复的草稿
                restoredDraftId: draftId, // 传递恢复草稿的原始ID，确保 key 稳定
                // 如果有标签信息，也可以传递 allTags，但这通常由编辑器自己加载
              ),
            ),
          );

          // 如果保存成功返回，强制刷新列表
          if (saved == true && mounted) {
            logDebug('编辑器保存成功返回，触发列表刷新');
            context.read<DatabaseService>().refreshQuotes();
          }
          return true; // 已处理恢复
        }
      }
    } catch (e) {
      logError('检查草稿恢复失败', error: e, source: 'HomePage');
    }
    return false;
  }

  // 检查剪贴板内容并处理
  Future<void> _checkClipboard() async {
    if (!mounted) return;

    final clipboardService = Provider.of<ClipboardService>(
      context,
      listen: false,
    );

    // 如果剪贴板监控功能未启用，则不进行检查
    if (!clipboardService.enableClipboardMonitoring) {
      logDebug('剪贴板监控已禁用，跳过检查');
      return;
    }

    logDebug('执行剪贴板检查');
    // 检查剪贴板内容
    final clipboardData = await clipboardService.checkClipboard();
    if (clipboardData != null && mounted) {
      // 提示条只负责询问，接受后仍走页面统一的新增笔记入口：
      // 标签加载、"跳过非全屏编辑器"偏好和保存反馈都在那条路径上。
      clipboardService.showClipboardCapturePrompt(
        context,
        clipboardData,
        onAccept: (content, author, source) => _showAddQuoteDialog(
          prefilledContent: content,
          prefilledAuthor: author,
          prefilledWork: source,
        ),
      );
    }
  }

  // 切换到笔记列表时刷新标签
  void _onTabChanged(int index) {
    if (index != 1 && _noteSelectionModeNotifier.value) {
      _noteListViewKey.currentState?.exitSelectionMode();
    }
    _pageController.selectPage(index);

    // 当切换到笔记列表页时，重新加载标签
    if (_pageController.currentIndex == 1) {
      _refreshTags();
      _targetNavigation.onNotesReady();
    }

    _triggerGuideForCurrentIndex();
  }

  // 刷新标签列表
  Future<void> _refreshTags() async {
    logDebug('刷新标签列表');
    await _loadTags();
  }

  // 改进标签加载逻辑
  void _subscribeToTags() {
    try {
      _tagsSubscription?.cancel();
      _tagsSubscription = context.read<DatabaseService>().watchTags().listen(
        (tags) {
          if (!mounted) return;
          _pageController.syncTags(tags);
        },
        onError: (Object error, StackTrace stackTrace) {
          logError(
            '监听标签流失败',
            error: error,
            stackTrace: stackTrace,
            source: 'HomePage',
          );
        },
      );
    } catch (e) {
      logDebug('订阅标签流失败，回退至手动加载: $e', source: 'HomePage');
    }
  }

  Future<void> _loadTags() async {
    try {
      logDebug('加载标签数据...');
      if (!context.mounted) return; // 添加 mounted 检查
      await _pageController.loadTags(context.read<DatabaseService>().getTags);
      if (mounted) logDebug('标签加载完成，共 ${_pageController.tags.length} 个标签');
    } catch (e, stack) {
      logError('加载标签时出错', error: e, stackTrace: stack, source: 'HomePage');
    }
  }

  void _triggerGuideForCurrentIndex() {
    _guideCoordinator.triggerForCurrentPage();
  }

  void _handleNoteGuideTargetsReady() {
    _guideCoordinator.onNoteTargetsReady(
      onConsumeTarget: _targetNavigation.onNotesReady,
    );
  }

  void _releaseNoteSearchFocus() {
    _guideCoordinator.unfocusNoteSearch();
  }

  void _showAddQuoteDialog({
    String? prefilledContent,
    String? prefilledAuthor,
    String? prefilledWork,
    Map<String, dynamic>? hitokotoData,
  }) {
    unawaited(
      _noteEditorActions.add(
        prefilledContent: prefilledContent,
        prefilledAuthor: prefilledAuthor,
        prefilledWork: prefilledWork,
        hitokotoData: hitokotoData,
      ),
    );
  }

  // FAB 短按处理
  void _onFABTap() {
    AptabaseHelper.trackEvent('feature_used', {'action': 'create_note'});
    _showAddQuoteDialog();
  }

  // FAB 长按由捕获模块处理语音与 OCR 的完整交互。
  void _onFABLongPress() {
    AptabaseHelper.trackEvent('feature_used', {'action': 'create_note'});
    unawaited(_captureActions.startVoiceCapture());
  }

  void _showEditQuoteDialog(Quote quote) {
    _noteEditorActions.edit(quote);
  }

  Future<void> _deleteQuote(Quote quote) {
    return _noteMutationActions.delete(quote);
  }

  void _handleFavoriteClick(Quote quote) {
    unawaited(_noteMutationActions.favorite(quote));
  }

  void _handleLongPressFavorite(Quote quote) {
    unawaited(_noteMutationActions.clearFavorite(quote));
  }

  void _showAIQuestionDialog(Quote quote) {
    _noteEditorActions.askAi(quote);
  }

  // AI 卡片模块隐藏生成、预览、分享和保存的完整流程。
  void _generateAICard(Quote quote) {
    unawaited(_cardActions.generateCard(quote));
  }

  // 处理排序变更
  void _handleSortChanged(String sortType, bool sortAscending) {
    _pageController.setSort(type: sortType, ascending: sortAscending);
  }

  /// 构建首页位置天气显示。
  /// chip 在位置与天气同时就绪后才显示，保持 AppBar 干净：
  /// - 联网时：位置（城市/坐标）AND 天气数据同时可用才淡入
  /// - 离线时：有位置即可显示（无法获取天气，不能永久隐藏）
  /// AnimatedSwitcher 保证 chip 首次出现时淡入一次，页面切回不重复动画。
  Widget _buildLocationWeatherDisplay(
    BuildContext context,
    LocationService locationService,
    WeatherService weatherService,
  ) {
    final l10n = AppLocalizations.of(context);
    final connectivityService = Provider.of<ConnectivityService>(context);
    final isConnected = connectivityService.isConnected;
    final hasCoordinates = locationService.hasCoordinates;
    final hasCity =
        locationService.city != null && locationService.city!.isNotEmpty;
    final hasWeather = weatherService.currentWeather != null &&
        weatherService.currentWeather != 'error' &&
        weatherService.currentWeather != 'unknown';

    final hasRealLocation = hasCity || hasCoordinates;

    // 联网时：位置和天气都就绪才显示，避免天气加载中出现 '--' 中间态；
    // 离线时：有位置即可显示（离线本来就获取不到天气，不能永远不显示）。
    final shouldShow = hasRealLocation && (hasWeather || !isConnected);

    Widget chip;
    if (!shouldShow) {
      // 无 key → AnimatedSwitcher 视为"空"，两者就绪后 chipKey 出现触发一次淡入
      chip = const SizedBox.shrink();
    } else {
      // 位置文字：优先城市名，其次坐标
      final locationText = hasCity
          ? locationService.getDisplayLocation()
          : LocationService.formatCoordinates(
              locationService.currentPosition!.latitude,
              locationService.currentPosition!.longitude,
            );

      // 天气文字：有数据就显示；离线时显示 '--' + 断网图标
      final String weatherText;
      final IconData weatherIcon;
      if (hasWeather) {
        final desc = WeatherService.getLocalizedWeatherDescription(
          l10n,
          weatherService.currentWeather!,
        );
        final temp = (weatherService.temperature?.isNotEmpty ?? false)
            ? ' ${weatherService.temperature}'
            : '';
        weatherText = '$desc$temp';
        weatherIcon = weatherService.getWeatherIconData();
      } else {
        // 离线且无天气缓存
        weatherText = '--';
        weatherIcon = Icons.cloud_off;
      }

      chip = HomeLocationWeatherDisplay(
        key: HomeLocationWeatherDisplay.chipKey,
        locationText: locationText,
        weatherText: weatherText,
        weatherIcon: weatherIcon,
      );
    }

    // key 变化时（null → chipKey）AnimatedSwitcher 触发淡入；
    // 页面切回时 key 不变，直接复用，无动画。
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 400),
      switchInCurve: Curves.easeOut,
      switchOutCurve: Curves.easeIn,
      child: chip,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shape = AppShapeTokens.of(context);
    final l10n = AppLocalizations.of(context);
    // 直接用context.watch<bool>()获取服务初始化状态（仅变化一次）
    final bool servicesInitialized = context.watch<bool>();

    // 修复：根据当前页面动态设置背景色，确保底部安全区域颜色正确
    // 记录页使用专属背景色，其他页面使用通用页面背景色
    final surfaces = AppSurfaceTokens.of(context);
    final scaffoldBackgroundColor =
        _pageController.currentIndex == 1 ? surfaces.noteList : surfaces.page;

    // 底部导航栏走 M3 给 NavigationBar 定的 surfaceContainer，不再跟着页面底色变。
    // 手工色板里 surfaceContainer 就是纸色，两者本来就重合；material 下它是
    // M3 期望的那一档，栏和内容区因此有明确边界。
    final navigationBarColor = theme.colorScheme.surfaceContainer;
    // 系统导航栏要跟**应用的导航栏**同色，不是跟 Scaffold 底色——记录页的底色
    // 和导航栏并不一样，跟错了会在屏幕最下方多出一道色带。
    final systemUiOverlayStyle = _buildSystemUiOverlayStyle(
      theme,
      navigationBarColor,
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: systemUiOverlayStyle,
      child: Scaffold(
        // BottomSheet 已自行处理键盘 inset，关闭 Scaffold 级重排，
        // 避免首页背景（如每日一言）在非全屏编辑器弹出/收起时跟随位移。
        resizeToAvoidBottomInset: false,
        backgroundColor: scaffoldBackgroundColor,
        appBar: _pageController.currentIndex == 1
            ? null // 记录页不需要标题栏
            : _pageController.currentIndex == 0
                ? AppBar(
                    automaticallyImplyLeading: false,
                    leadingWidth: NavigationToolbar.kMiddleSpacing,
                    leading: const SizedBox.shrink(),
                    titleSpacing: 0, // 左侧保留默认留白，且让标题充分利用空间
                    title: Consumer<ConnectivityService>(
                      builder: (context, connectivityService, child) {
                        final locale = Localizations.localeOf(context);
                        final isEnglish = locale.languageCode == 'en';

                        Widget titleWidget;
                        if (!connectivityService.isConnected) {
                          titleWidget = Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.wifi_off,
                                size: 16,
                                color: theme.colorScheme.error,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                  AppLocalizations.of(context).appTitleOffline),
                            ],
                          );
                        } else {
                          titleWidget =
                              Text(AppLocalizations.of(context).appTitle);
                        }

                        // 英文标题使用 FittedBox 自动缩放以完整显示，不显示省略号
                        // 中文标题本身很短，不需要特殊处理
                        final Widget titleContent;
                        if (isEnglish) {
                          titleContent = FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: titleWidget,
                          );
                        } else {
                          titleContent = titleWidget;
                        }

                        return Row(
                          children: [
                            titleContent,
                            const SizedBox(width: 8),
                            Expanded(
                              child: Consumer2<LocationService, WeatherService>(
                                builder: (context, locSvc, weaSvc, _) {
                                  return _buildLocationWeatherDisplay(
                                    context,
                                    locSvc,
                                    weaSvc,
                                  );
                                },
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                    actions: [
                      if (!servicesInitialized && kDebugMode)
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 8.0),
                          child: SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
                    ],
                  )
                : _pageController.currentIndex == 2
                    ? null // 探索页自行处理顶部安全区，避免额外 AppBar 形成色带
                    : AppBar(toolbarHeight: 0),
        body: IndexedStack(
          index: _pageController.currentIndex,
          children: [
            // 首页 - 每日一言和每日提示
            _buildTabSlot(
              0,
              () => RefreshIndicator(
                onRefresh: _refreshCoordinator.refresh,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final screenHeight = constraints.maxHeight;
                    final screenWidth = constraints.maxWidth;
                    final isSmallScreen = screenHeight < 600;
                    final isVerySmallScreen = screenHeight < 550;

                    return SingleChildScrollView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      child: SizedBox(
                        height: screenHeight, // 确保占满整个屏幕高度
                        child: Column(
                          children: [
                            // 每日一言部分 - 占用大部分空间，但保留足够空间给今日思考。
                            //
                            // 卡片刻意撑满这块区域而不是按内容收缩：试过收缩版
                            // （2026-08-16 出图比对），一言只有一两行时卡片缩成中间
                            // 一条，留白全跑到页面上，首页反而更空。撑满的版本把留白
                            // 收在卡片内部，一言居中，观感更稳。
                            Expanded(
                              child: ConstrainedBox(
                                constraints: BoxConstraints(
                                  minHeight: screenHeight *
                                      (isVerySmallScreen
                                          ? 0.55
                                          : 0.50), // 极小屏幕调整比例
                                ),
                                child: Selector<SettingsService, bool>(
                                  selector: (context, settings) =>
                                      settings.showFavoriteButton,
                                  builder: (context, showFavoriteButton, _) {
                                    return HomeCardDeck(
                                      key: _homeCardDeckKey,
                                      controller: _deckController,
                                      onActiveSlotChanged:
                                          _handleDeckActiveSlotChanged,
                                      slotBuilder: (context, slot, isActive) =>
                                          _buildHomeCardSlot(
                                        context,
                                        slot: slot,
                                        isActive: isActive,
                                        showFavoriteButton: showFavoriteButton,
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ),
                            RepaintBoundary(
                              child: HomeDailyPromptPanel(
                                key: _dailyPromptPanelKey,
                                screenWidth: screenWidth,
                                isSmallScreen: isSmallScreen,
                                isVerySmallScreen: isVerySmallScreen,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
            // 笔记列表页
            _buildTabSlot(
              1,
              () => Selector<SettingsService, bool>(
                selector: (context, settings) => settings.showFavoriteButton,
                builder: (context, showFavoriteButton, child) {
                  return Selector<NoteSearchController, String>(
                    selector: (context, searchController) =>
                        searchController.searchQuery,
                    builder: (context, searchQuery, child) {
                      return NoteListView(
                        key: _noteListViewKey, // 绑定全局Key
                        isActive: _pageController.currentIndex == 1,
                        tags: _pageController.tags,
                        selectedTagIds: _pageController.selectedTagIds,
                        onTagSelectionChanged: (tagIds) {
                          _pageController.setSelectedTagIds(tagIds);
                        },
                        searchQuery: searchQuery,
                        sortType: _pageController.sortType,
                        sortAscending: _pageController.sortAscending,
                        onSortChanged: _handleSortChanged,
                        onSearchChanged: (query) {
                          context.read<NoteSearchController>().updateSearch(
                                query,
                              );
                        },
                        onEdit: _showEditQuoteDialog,
                        onDelete: _deleteQuote,
                        onAskAI: _showAIQuestionDialog,
                        onGenerateCard: _generateAICard,
                        onFavorite: showFavoriteButton
                            ? _handleFavoriteClick
                            : null, // 根据设置控制心形按钮显示
                        onLongPressFavorite: showFavoriteButton
                            ? _handleLongPressFavorite
                            : null, // 长按清除收藏
                        onSelectionModeChanged: (isSelectionMode) {
                          if (!mounted ||
                              _noteSelectionModeNotifier.value ==
                                  isSelectionMode) {
                            return;
                          }
                          _noteSelectionModeNotifier.value = isSelectionMode;
                        },
                        isLoadingTags:
                            _pageController.isLoadingTags, // 传递标签加载状态
                        selectedWeathers: _pageController.selectedWeathers,
                        selectedDayPeriods: _pageController.selectedDayPeriods,
                        onFilterChanged: (weathers, dayPeriods) {
                          _pageController.setFilters(
                            weathers: weathers,
                            dayPeriods: dayPeriods,
                          );
                        },
                        filterButtonKey: _noteFilterGuideKey, // 功能引导 key
                        favoriteButtonGuideKey: _noteFavoriteGuideKey,
                        moreButtonGuideKey: _noteMoreGuideKey,
                        foldToggleGuideKey: _noteFoldGuideKey,
                        multiselectGuideKey: _noteMultiselectGuideKey,
                        onGuideTargetsReady: _handleNoteGuideTargetsReady,
                      );
                    },
                  );
                },
              ),
            ),
            // 探索页
            _buildTabSlot(
              2,
              () => ExplorePage(
                isActive: _pageController.currentIndex == 2,
                mapMemoryGuideKey: _exploreMapGuideKey,
                onGuideTargetsReady: _guideCoordinator.onExploreTargetsReady,
              ),
            ),
            // 设置页
            _buildTabSlot(3, () => SettingsPage(key: _settingsPageKey)),
          ],
        ),
        floatingActionButton: RepaintBoundary(
          child: ValueListenableBuilder<bool>(
            valueListenable: _noteSelectionModeNotifier,
            builder: (context, isSelectionMode, child) {
              if (isSelectionMode && _pageController.currentIndex == 1) {
                return const SizedBox.shrink();
              }
              return child!;
            },
            child: Semantics(
              button: true,
              label: '${l10n.add} / ${l10n.voiceInputTitle}',
              child: GestureDetector(
                onLongPressStart: (_) => _onFABLongPress(),
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(shape.fabRadius),
                    boxShadow: shape.accentShadow,
                  ),
                  child: FloatingActionButton(
                    heroTag: 'homePageFAB',
                    tooltip: '${l10n.add} / ${l10n.voiceInputTitle}',
                    onPressed: _onFABTap,
                    elevation: 0,
                    backgroundColor: theme
                        .floatingActionButtonTheme.backgroundColor, // 使用主题定义的颜色
                    foregroundColor: theme
                        .floatingActionButtonTheme.foregroundColor, // 使用主题定义的颜色
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(shape.fabRadius),
                    ),
                    child: const Icon(Icons.add, size: 28),
                  ),
                ),
              ),
            ),
          ),
        ),
        // 保持 `centerDocked`：FAB 骑在导航栏上缘，读起来是「安放在那里」的。
        // 试过 `endFloat` 和 `centerFloat`（2026-08-16 出图比对）——浮空的那颗
        // 悬在一条空纸带里，反而像没着落。
        //
        // docked 原本的毛病是压住上方内容，但那是**净空**问题不是位置问题：
        // 它只向上探出半颗（28），由下方面板的 `_fabClearance` 让开即可。
        floatingActionButtonLocation: FloatingActionButtonLocation.centerDocked,
        // 导航栏是一张实心的纸，上缘一道发丝线——判据仍是 borderWidth 这个取值。
        //
        // 原来这里包了一层 `BackdropFilter(blur 20)`，但 Scaffold 没开
        // `extendBody`，body 根本没画到栏后面：模糊的是 Scaffold 的纯色底，
        // 每帧白付一次全宽 saveLayer。磨砂玻璃也不在这套设计的语汇里
        // （见 DESIGN.md：层次靠边框和留白，不靠渐变与玻璃）。
        bottomNavigationBar: RepaintBoundary(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: navigationBarColor,
              border: shape.borderWidth > 0
                  ? Border(
                      top: BorderSide(
                        color: theme.colorScheme.outlineVariant,
                        width: shape.borderWidth,
                      ),
                    )
                  : null,
            ),
            child: NavigationBar(
              selectedIndex: _pageController.currentIndex,
              onDestinationSelected: (index) {
                _onTabChanged(index);
              },
              elevation: 0,
              // 底色由外层 DecoratedBox 承担，栏本身保持透明。
              backgroundColor: Colors.transparent,
              surfaceTintColor: Colors.transparent,
              destinations: [
                NavigationDestination(
                  icon: const Icon(Icons.home_outlined),
                  selectedIcon: Icon(
                    Icons.home,
                    color: theme.colorScheme.primary,
                  ),
                  label: AppLocalizations.of(context).navHome,
                ),
                NavigationDestination(
                  icon: const Icon(Icons.book_outlined),
                  selectedIcon: Icon(
                    Icons.book,
                    color: theme.colorScheme.primary,
                  ),
                  label: AppLocalizations.of(context).navNotes,
                ),
                NavigationDestination(
                  icon: const Icon(Icons.auto_awesome_outlined),
                  selectedIcon: Icon(
                    Icons.auto_awesome,
                    color: theme.colorScheme.primary,
                  ),
                  label: AppLocalizations.of(context).explore,
                ),
                NavigationDestination(
                  key: _settingsTabGuideKey, // 功能引导 key
                  icon: const Icon(Icons.settings_outlined),
                  selectedIcon: Icon(
                    Icons.settings,
                    color: theme.colorScheme.primary,
                  ),
                  label: AppLocalizations.of(context).navSettings,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHomeCardSlot(
    BuildContext context, {
    required HomeCardSlotDescriptor slot,
    required bool isActive,
    required bool showFavoriteButton,
  }) {
    switch (slot.id) {
      case HomeCardSlotId.memory:
        final candidate = _deckController.activeMemory;
        if (candidate == null) {
          return _buildMemoryPlaceholderCard(
            context,
            isLoading: _deckController.isLoadingMemory,
          );
        }
        return HomeMemoryCard(
          candidate: candidate,
          isActive: isActive,
          showFavoriteButton: showFavoriteButton,
          onTapCard: (sourceRect) => _openHomeMemoryReader(
            candidate,
            sourceRect: sourceRect,
            showFavoriteButton: showFavoriteButton,
          ),
          onFavoriteTap: () {
            _deckController.recordMemoryFavorited(candidate);
            _handleFavoriteClick(candidate.quote);
          },
          onFavoriteLongPress: () => _handleLongPressFavorite(candidate.quote),
        );
      case HomeCardSlotId.dailyQuote:
        return Container(
          key: _dailyQuoteGuideKey,
          child: RepaintBoundary(
            child: DailyQuoteView(
              key: _dailyQuoteViewKey,
              embeddedInDeck: true,
              onAddQuote: (
                content,
                author,
                work,
                hitokotoData,
              ) =>
                  _showAddQuoteDialog(
                prefilledContent: content,
                prefilledAuthor: author,
                prefilledWork: work,
                hitokotoData: hitokotoData,
              ),
            ),
          ),
        );
    }
  }

  Widget _buildMemoryPlaceholderCard(
    BuildContext context, {
    required bool isLoading,
  }) {
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);
    final surfaceTokens = AppSurfaceTokens.of(context);
    final l10n = AppLocalizations.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: surfaceTokens.card,
        borderRadius: BorderRadius.circular(shapeTokens.cardRadius),
        boxShadow: shapeTokens.restShadow,
        border: Border.all(
          color: shapeTokens.borderWidth > 0
              ? theme.colorScheme.outlineVariant
              : theme.colorScheme.outline.withValues(alpha: 0.10),
          width: shapeTokens.borderWidth > 0 ? shapeTokens.borderWidth : 1,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: isLoading
            ? const AppLoadingView()
            : AppEmptyView(text: l10n.noNotesFound),
      ),
    );
  }

  Widget _buildTabSlot(int tabIndex, Widget Function() builder) {
    return RepaintBoundary(
      child: _activatedTabs.contains(tabIndex)
          ? TickerMode(
              enabled: _pageController.currentIndex == tabIndex,
              child: builder(),
            )
          : const SizedBox.shrink(),
    );
  }

  SystemUiOverlayStyle _buildSystemUiOverlayStyle(
    ThemeData theme,
    Color navColor,
  ) {
    final navBrightness = ThemeData.estimateBrightnessForColor(navColor);
    final bool navIconsShouldBeDark = navBrightness == Brightness.light;
    final bool statusIconsShouldBeDark = theme.brightness == Brightness.light;

    return SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness:
          statusIconsShouldBeDark ? Brightness.dark : Brightness.light,
      statusBarBrightness:
          statusIconsShouldBeDark ? Brightness.light : Brightness.dark,
      systemNavigationBarColor: navColor,
      systemNavigationBarIconBrightness:
          navIconsShouldBeDark ? Brightness.dark : Brightness.light,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarContrastEnforced: false,
    );
  }
}
