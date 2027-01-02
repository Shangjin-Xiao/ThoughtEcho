import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../models/home_card_slot.dart';
import '../models/quote_model.dart';
import '../models/smart_push_settings.dart';
import '../services/home_memory_selector.dart';
import '../services/memory_interaction_ledger.dart';
import '../utils/aptabase_helper.dart';

/// 回忆槽位的互斥状态模型。
sealed class MemorySlotState {
  const MemorySlotState();
}

/// 尚未初始化或回忆卡片处于关闭空闲态。
final class MemorySlotIdle extends MemorySlotState {
  const MemorySlotIdle();
}

/// 正在执行首页回忆初始加载。
final class MemorySlotLoading extends MemorySlotState {
  const MemorySlotLoading();
}

/// 已就绪并持有当前展示的回忆候选（可携带通知置顶锁定标记）。
final class MemorySlotReady extends MemorySlotState {
  const MemorySlotReady(
    this.candidate, {
    this.notificationLocked = false,
  });

  final HomeMemoryCandidate candidate;
  final bool notificationLocked;

  MemorySlotReady copyWith({
    HomeMemoryCandidate? candidate,
    bool? notificationLocked,
  }) {
    return MemorySlotReady(
      candidate ?? this.candidate,
      notificationLocked: notificationLocked ?? this.notificationLocked,
    );
  }
}

/// 已完成加载或当前回忆已失效且候选池为空，当前无可用回忆。
final class MemorySlotEmpty extends MemorySlotState {
  const MemorySlotEmpty();
}

/// 首页回忆卡首次晋升首位时的轻推预览（Nudge Peek）生命周期阶段。
enum NudgePeekPhase {
  /// 尚未在本会话触发过轻推预览。
  idle,

  /// 已满足触发条件，等待视图层播放或被交互消费。
  pending,

  /// 本次会话已完成播放或被用户交互打断消费，不再重复触发。
  consumed,
}

enum _DeckOperationKind {
  initialize,
  environmentUpdate,
  pinNotification,
  cycleMemory,
  databaseSync,
}

/// 首页顶部可滑动卡片组控制器。
///
/// 负责编排「往日回忆」与「每日一言」（以及未来扩展的更多卡片槽位）的动态优先级、
/// 异步定位到达后的非抢占式提示、通知深链置顶与临时覆盖、换一条轮换及数据库变更同步。
class HomeCardDeckController extends ChangeNotifier {
  final HomeMemorySelector _selector;
  final bool Function() _isMemoryCardEnabled;
  final bool Function() _isDailyQuoteCardEnabled;
  final SmartPushSettings? Function()? _filterSettingsProvider;
  final Map<String, double>? Function()? _contentTypeScoresProvider;
  final DateTime Function() _nowProvider;
  final ValueChanged<String>? _onMemoryInvalidated;
  final MemoryInteractionLedger? _interactionLedger;

  List<HomeCardSlotDescriptor> _visibleSlots = const <HomeCardSlotDescriptor>[];
  HomeCardSlotId? _activeSlotId;
  MemorySlotState _memorySlotState = const MemorySlotIdle();
  List<HomeMemoryCandidate> _candidates = <HomeMemoryCandidate>[];
  HomeMemoryLocationCue? _pendingLocationCue;
  NudgePeekPhase _nudgePeekPhase = NudgePeekPhase.idle;
  bool _wasMemoryCardEnabled;

  int _lastSyncedMutationEpoch;
  List<Quote>? _cachedNotesSnapshot;
  int? _cachedNotesEpoch;
  String? _lastKnownLocation;
  double? _lastKnownLatitude;
  double? _lastKnownLongitude;
  String? _lastKnownPoiName;
  String? _lastKnownWeather;
  String? _lastRecordedImpressionId;

  int _operationEpoch = 0;
  int _commitEpoch = 0;
  final Map<_DeckOperationKind, int> _activeOperationEpochs =
      <_DeckOperationKind, int>{};
  bool _disposed = false;

  HomeCardDeckController({
    required HomeMemorySelector selector,
    required bool Function() isMemoryCardEnabled,
    required bool Function() isDailyQuoteCardEnabled,
    SmartPushSettings? Function()? filterSettingsProvider,
    Map<String, double>? Function()? contentTypeScoresProvider,
    MemoryInteractionLedger? interactionLedger,
    DateTime Function()? nowProvider,
    int initialDatabaseMutationEpoch = 0,
    ValueChanged<String>? onMemoryInvalidated,
  })  : _selector = selector,
        _isMemoryCardEnabled = isMemoryCardEnabled,
        _isDailyQuoteCardEnabled = isDailyQuoteCardEnabled,
        _filterSettingsProvider = filterSettingsProvider,
        _contentTypeScoresProvider = contentTypeScoresProvider,
        _interactionLedger = interactionLedger,
        _nowProvider = nowProvider ?? DateTime.now,
        _lastSyncedMutationEpoch = initialDatabaseMutationEpoch,
        _onMemoryInvalidated = onMemoryInvalidated,
        _wasMemoryCardEnabled = isMemoryCardEnabled() {
    _recomputeVisibleSlots();
    _activeSlotId = _visibleSlots.isNotEmpty ? _visibleSlots.first.id : null;
  }

  /// 当前可见槽位列表（按优先级降序排列）。
  List<HomeCardSlotDescriptor> get visibleSlots => _visibleSlots;

  /// 当前处于焦点状态的槽位 ID。
  HomeCardSlotId? get activeSlotId => _activeSlotId;

  /// 当前焦点槽位在 [visibleSlots] 中的索引；无可见槽位时返回 `-1`。
  int get activeIndex {
    final id = _activeSlotId;
    if (id == null) return -1;
    return _visibleSlots.indexWhere((slot) => slot.id == id);
  }

  /// 当前展示的往日回忆候选（已完成完整 `deltaContent` 回填）。
  HomeMemoryCandidate? get activeMemory => switch (_memorySlotState) {
        MemorySlotReady(:final candidate) => candidate,
        _ => null,
      };

  /// 候选池中是否存在除当前回忆之外的其他可切换回忆。
  bool get hasMoreMemories {
    if (_candidates.isEmpty) return false;
    final activeId = activeMemory?.quote.id;
    if (activeId == null) return _candidates.isNotEmpty;
    return _candidates.any((c) => c.quote.id != activeId);
  }

  /// 是否正在执行首页回忆初始加载。
  bool get isLoadingMemory => _memorySlotState is MemorySlotLoading;

  /// 当前回忆是否由点击推送通知置顶锁定。
  bool get isNotificationLocked => switch (_memorySlotState) {
        MemorySlotReady(:final notificationLocked) => notificationLocked,
        _ => false,
      };

  /// 异步定位到达后发现的高优「故地重游」提示（仅在用户未停留在回忆卡时展示）。
  HomeMemoryLocationCue? get pendingLocationCue => _pendingLocationCue;

  /// 是否应在本次会话首次回忆卡晋升至首位时播放轻推预览提示动效。
  bool get shouldPlayNudgePeek => _nudgePeekPhase == NudgePeekPhase.pending;

  /// 响应每日一言通知直达时，是否应通过翻页动效切换到每日一言槽位。
  ///
  /// 通知置顶锁定期间（可能存在临时覆盖槽位）需由 [focusDailyQuoteFromNotification]
  /// 直接解除锁定并重算可见槽位，不播放跨槽位翻页动效。
  bool get canAnimateToDailyQuoteFromNotification =>
      !isNotificationLocked &&
      _activeSlotId != HomeCardSlotId.dailyQuote &&
      _visibleSlots.any((slot) => slot.id == HomeCardSlotId.dailyQuote);

  static const int _maxInitializeMutationRetries = 1;

  int _beginOperation(_DeckOperationKind kind) {
    final token = ++_operationEpoch;
    _activeOperationEpochs[kind] = token;
    return token;
  }

  bool _isOperationCurrent(_DeckOperationKind kind, int token) {
    return !_disposed && _activeOperationEpochs[kind] == token;
  }

  void _invalidateOperations(Iterable<_DeckOperationKind> kinds) {
    final barrier = ++_operationEpoch;
    for (final kind in kinds) {
      _activeOperationEpochs[kind] = barrier;
    }
  }

  /// 本地数据库快速冷启动初始化（不阻塞等待 GPS 定位）。
  Future<void> initialize({
    String? currentLocation,
    double? currentLatitude,
    double? currentLongitude,
    String? currentPoiName,
    String? currentWeather,
  }) {
    return _initializeAttempt(
      currentLocation: currentLocation,
      currentLatitude: currentLatitude,
      currentLongitude: currentLongitude,
      currentPoiName: currentPoiName,
      currentWeather: currentWeather,
      retryCount: 0,
    );
  }

  Future<void> _initializeAttempt({
    String? currentLocation,
    double? currentLatitude,
    double? currentLongitude,
    String? currentPoiName,
    String? currentWeather,
    required int retryCount,
  }) async {
    if (_disposed) return;

    final loadToken = _beginOperation(_DeckOperationKind.initialize);
    final startCommitEpoch = _commitEpoch;
    final startEnvToken =
        _activeOperationEpochs[_DeckOperationKind.environmentUpdate];
    final startEpoch = _lastSyncedMutationEpoch;
    _lastKnownLocation = currentLocation;
    _lastKnownLatitude = currentLatitude;
    _lastKnownLongitude = currentLongitude;
    _lastKnownPoiName = currentPoiName;
    _lastKnownWeather = currentWeather;

    if (!_isMemoryCardEnabled() && !isNotificationLocked) {
      if (_memorySlotState is MemorySlotLoading) {
        _memorySlotState = const MemorySlotIdle();
      }
      _recomputeVisibleSlots();
      _activeSlotId = _visibleSlots.isNotEmpty ? _visibleSlots.first.id : null;
      _notifyIfAlive();
      return;
    }

    final enteredLoading = _memorySlotState is! MemorySlotReady;
    if (enteredLoading) {
      _memorySlotState = const MemorySlotLoading();
      _notifyIfAlive();
    }

    final ranked = await _selectRankedMemories(
      currentLocation: currentLocation,
      currentLatitude: currentLatitude,
      currentLongitude: currentLongitude,
      currentPoiName: currentPoiName,
      currentWeather: currentWeather,
    );

    if (!_isOperationCurrent(_DeckOperationKind.initialize, loadToken)) return;

    if (!_isMemoryCardEnabled() && !isNotificationLocked) {
      if (_memorySlotState is MemorySlotLoading) {
        _memorySlotState = const MemorySlotIdle();
      }
      _recomputeVisibleSlots();
      _ensureActiveSlotValid();
      _notifyIfAlive();
      return;
    }

    final envUpdatedDuringLoad =
        _activeOperationEpochs[_DeckOperationKind.environmentUpdate] !=
            startEnvToken;
    if (_candidates.isEmpty ||
        (_commitEpoch == startCommitEpoch && !envUpdatedDuringLoad)) {
      _candidates = List<HomeMemoryCandidate>.from(ranked);
    }

    // 若加载期间通知深链已置顶锁定回忆、用户已完成显式操作，或并发环境更新已静默落地回忆，
    // 保留当前状态，仅保存候选池供后续切换。
    final backfilledDuringLoad =
        enteredLoading && _memorySlotState is MemorySlotReady;
    if (_commitEpoch != startCommitEpoch ||
        isNotificationLocked ||
        backfilledDuringLoad) {
      if (_memorySlotState is MemorySlotLoading) {
        _memorySlotState = const MemorySlotEmpty();
      }
      _recomputeVisibleSlots();
      _ensureActiveSlotValid();
      _notifyIfAlive();
      return;
    }

    final hydrated = await _hydrateFirstAvailableFromCandidates(
      isStale: () =>
          !_isOperationCurrent(_DeckOperationKind.initialize, loadToken) ||
          _commitEpoch != startCommitEpoch ||
          isNotificationLocked ||
          (enteredLoading && _memorySlotState is MemorySlotReady) ||
          !_isMemoryCardEnabled(),
    );
    if (!_isOperationCurrent(_DeckOperationKind.initialize, loadToken)) return;

    if (!_isMemoryCardEnabled() && !isNotificationLocked) {
      if (_memorySlotState is MemorySlotLoading) {
        _memorySlotState = const MemorySlotIdle();
      }
      _recomputeVisibleSlots();
      _ensureActiveSlotValid();
      _notifyIfAlive();
      return;
    }

    if (_commitEpoch != startCommitEpoch ||
        isNotificationLocked ||
        (enteredLoading && _memorySlotState is MemorySlotReady)) {
      if (_memorySlotState is MemorySlotLoading) {
        _memorySlotState = const MemorySlotEmpty();
      }
      _recomputeVisibleSlots();
      _ensureActiveSlotValid();
      _notifyIfAlive();
      return;
    }

    // 若在初始化读取/回填期间数据库发生写入，有界重试一次以放弃旧快照并基于最新数据重新加载；
    // 超过重试上限时直接落地当前已回填结果并保留已失效缓存，避免持续写入引发无界全库重读。
    if (_lastSyncedMutationEpoch != startEpoch &&
        retryCount < _maxInitializeMutationRetries) {
      await _initializeAttempt(
        currentLocation: _lastKnownLocation,
        currentLatitude: _lastKnownLatitude,
        currentLongitude: _lastKnownLongitude,
        currentPoiName: _lastKnownPoiName,
        currentWeather: _lastKnownWeather,
        retryCount: retryCount + 1,
      );
      return;
    }

    _memorySlotState =
        hydrated != null ? MemorySlotReady(hydrated) : const MemorySlotEmpty();
    _recomputeVisibleSlots();
    _activeSlotId = _visibleSlots.isNotEmpty ? _visibleSlots.first.id : null;
    if (_activeSlotId == HomeCardSlotId.memory && hydrated != null) {
      _recordImpressionIfNeeded(hydrated);
    }

    if (_nudgePeekPhase == NudgePeekPhase.idle &&
        _visibleSlots.length >= 2 &&
        _visibleSlots.first.id == HomeCardSlotId.memory) {
      _nudgePeekPhase = NudgePeekPhase.pending;
    }

    _notifyIfAlive();
  }

  /// 异步定位或天气到达后重新评估候选池（`mutationEpoch` 未变时复用内存轻量快照，零重复查库）。
  ///
  /// [replaceSnapshot] 为 `true` 时，显式传入的 `null` 字段会清除先前缓存的环境值
  /// （适用于完整环境快照同步）；默认 `false` 时 `null` 表示沿用既有值。
  Future<void> onEnvironmentUpdated({
    String? currentLocation,
    double? currentLatitude,
    double? currentLongitude,
    String? currentPoiName,
    String? currentWeather,
    bool replaceSnapshot = false,
  }) async {
    if (_disposed) return;

    final effectiveLocation = replaceSnapshot
        ? currentLocation
        : (currentLocation ?? _lastKnownLocation);
    final effectiveLatitude = replaceSnapshot
        ? currentLatitude
        : (currentLatitude ?? _lastKnownLatitude);
    final effectiveLongitude = replaceSnapshot
        ? currentLongitude
        : (currentLongitude ?? _lastKnownLongitude);
    final effectivePoiName = replaceSnapshot
        ? currentPoiName
        : (currentPoiName ?? _lastKnownPoiName);
    final effectiveWeather = replaceSnapshot
        ? currentWeather
        : (currentWeather ?? _lastKnownWeather);
    _lastKnownLocation = effectiveLocation;
    _lastKnownLatitude = effectiveLatitude;
    _lastKnownLongitude = effectiveLongitude;
    _lastKnownPoiName = effectivePoiName;
    _lastKnownWeather = effectiveWeather;

    if (!_isMemoryCardEnabled() && !isNotificationLocked) {
      return;
    }

    final envToken = _beginOperation(_DeckOperationKind.environmentUpdate);
    final startCommitEpoch = _commitEpoch;
    final startEpoch = _lastSyncedMutationEpoch;
    final ranked = await _selectRankedMemories(
      currentLocation: effectiveLocation,
      currentLatitude: effectiveLatitude,
      currentLongitude: effectiveLongitude,
      currentPoiName: effectivePoiName,
      currentWeather: effectiveWeather,
    );

    if (!_isOperationCurrent(_DeckOperationKind.environmentUpdate, envToken) ||
        (!_isMemoryCardEnabled() && !isNotificationLocked)) {
      return;
    }

    final nextPool = List<HomeMemoryCandidate>.from(ranked);
    final currentActive = activeMemory;
    if (currentActive != null) {
      final activeId = currentActive.quote.id;
      if (activeId != null && activeId.isNotEmpty) {
        final existingIdx = nextPool.indexWhere((c) => c.quote.id == activeId);
        if (existingIdx != -1) {
          final refreshed = nextPool.removeAt(existingIdx);
          nextPool.insert(0, refreshed.copyWith(quote: currentActive.quote));
        }
      }
    }
    _candidates = nextPool;

    if (!_isMemoryCardEnabled()) {
      return;
    }

    bool isEnvCommitStale({bool checkMutationEpoch = false}) =>
        !_isOperationCurrent(_DeckOperationKind.environmentUpdate, envToken) ||
        isNotificationLocked ||
        _commitEpoch != startCommitEpoch ||
        (checkMutationEpoch && _lastSyncedMutationEpoch != startEpoch) ||
        !_isMemoryCardEnabled();

    final topLocationCandidate = _findTopHighPriorityLocationCandidate(ranked);
    if (topLocationCandidate != null &&
        topLocationCandidate.quote.id != activeMemory?.quote.id) {
      if (isEnvCommitStale()) {
        return;
      }

      final hydrated = await _selector.hydrateCandidate(topLocationCandidate);
      if (hydrated == null || isEnvCommitStale()) {
        return;
      }

      _replaceCandidateInPool(hydrated);

      if (_activeSlotId != HomeCardSlotId.memory) {
        final placeLabel = hydrated.locationLabel ??
            HomeMemorySelector.resolvePlaceLabel(
              hydrated.quote,
              fallbackLocation: effectiveLocation,
            );
        final nextCue = HomeMemoryLocationCue(
          candidate: hydrated,
          placeLabel: placeLabel,
        );
        var stateChanged = false;
        if (_pendingLocationCue != nextCue) {
          _pendingLocationCue = nextCue;
          stateChanged = true;
        }
        // 启动期间定位先到时静默回填回忆槽位且不抢占焦点，
        // 避免用户关闭「故地重游」提示条后首页仅剩每日一言。
        final backfilled = await _backfillMemorySlotSilently(
          preferredExcludedId: hydrated.quote.id,
          fallbackCandidate: hydrated,
          isStale: () => isEnvCommitStale(checkMutationEpoch: true),
        );
        if (backfilled || stateChanged) {
          _notifyIfAlive();
        }
        return;
      }

      var stateChanged = false;
      if (_pendingLocationCue != null) {
        _pendingLocationCue = null;
        stateChanged = true;
      }

      // 前卡一旦已呈现给用户，后台定位/天气晚到绝不原地覆写前卡，彻底消除冷启动连闪；
      // 仅在尚未展示任何回忆卡（含删/隐清空后）时静默补全，否则新候选保留在候选池供下次切换展示。
      final backfilled = await _backfillMemorySlotSilently(
        preferredCandidate: hydrated,
        isStale: isEnvCommitStale,
      );
      if (backfilled || stateChanged) {
        _notifyIfAlive();
      }
      return;
    }

    var cueCleared = false;
    if (_pendingLocationCue != null &&
        (topLocationCandidate == null ||
            _pendingLocationCue!.candidate.quote.id !=
                topLocationCandidate.quote.id)) {
      _pendingLocationCue = null;
      cueCleared = true;
    }

    // 若此前无可用回忆且非初始加载中、但本次环境信息带来了新候选，静默补全回忆槽位且不抢占当前视图。
    if (!isLoadingMemory && _candidates.isNotEmpty) {
      final backfilled = await _backfillMemorySlotSilently(
        isStale: isEnvCommitStale,
      );
      if (backfilled || cueCleared) {
        _notifyIfAlive();
      }
      return;
    }

    if (cueCleared) {
      _notifyIfAlive();
    }
  }

  /// 在当前无展示回忆时静默回填回忆槽位（不抢占焦点、不覆写既有回忆）。
  ///
  /// 若传入 [preferredCandidate] 则直接使用；否则从候选池按顺序回填首个可用条目
  /// （可排除 [preferredExcludedId]，回填失败时可选回退至 [fallbackCandidate]）。
  Future<bool> _backfillMemorySlotSilently({
    required bool Function() isStale,
    HomeMemoryCandidate? preferredCandidate,
    String? preferredExcludedId,
    HomeMemoryCandidate? fallbackCandidate,
  }) async {
    if (activeMemory != null || isNotificationLocked || isStale()) {
      return false;
    }

    final HomeMemoryCandidate? resolved;
    if (preferredCandidate != null) {
      resolved = preferredCandidate;
    } else {
      final hydrated = await _hydrateFirstAvailableFromCandidates(
        preferredExcludedId: preferredExcludedId,
        isStale: isStale,
      );
      if (isStale()) return false;
      resolved = hydrated ?? fallbackCandidate;
    }

    if (resolved == null ||
        activeMemory != null ||
        isNotificationLocked ||
        isStale()) {
      return false;
    }

    _memorySlotState = MemorySlotReady(resolved);
    _recomputeVisibleSlots();
    _ensureActiveSlotValid();
    if (_activeSlotId == HomeCardSlotId.memory) {
      _recordImpressionIfNeeded(resolved);
    }
    return true;
  }

  /// 向后循环切换到下一张卡片槽位。
  void cycleNext() {
    if (_visibleSlots.length <= 1) return;
    final currentIdx = activeIndex;
    final nextIdx =
        currentIdx < 0 ? 0 : (currentIdx + 1) % _visibleSlots.length;
    selectSlot(_visibleSlots[nextIdx].id, userInitiated: true);
  }

  /// 向前循环切换到上一张卡片槽位。
  void cyclePrevious() {
    if (_visibleSlots.length <= 1) return;
    final currentIdx = activeIndex;
    final prevIdx = currentIdx < 0
        ? 0
        : (currentIdx - 1 + _visibleSlots.length) % _visibleSlots.length;
    selectSlot(_visibleSlots[prevIdx].id, userInitiated: true);
  }

  /// 切换焦点到指定槽位。
  void selectSlot(HomeCardSlotId id, {bool userInitiated = true}) {
    if (_disposed) return;
    final exists = _visibleSlots.any((slot) => slot.id == id);
    if (!exists) return;

    final slotChanged = _activeSlotId != id;
    if (userInitiated && slotChanged) {
      _commitEpoch++;
    }
    _activeSlotId = id;

    var cueCleared = false;
    final currentMemory = activeMemory;
    if (id == HomeCardSlotId.memory &&
        _pendingLocationCue != null &&
        _pendingLocationCue!.candidate.quote.id == currentMemory?.quote.id) {
      _pendingLocationCue = null;
      cueCleared = true;
    }

    if (slotChanged || cueCleared) {
      if (id == HomeCardSlotId.memory && currentMemory != null) {
        _recordImpressionIfNeeded(currentMemory);
      }
      _notifyIfAlive();
    }
  }

  /// 记录用户点开首页回忆全文阅读的正向反馈信号。
  void recordMemoryOpened(HomeMemoryCandidate candidate) {
    final id = candidate.quote.id;
    if (id == null || id.isEmpty) return;
    _recordLedgerInteraction(candidate, MemoryInteractionKind.homeOpen);
  }

  /// 记录用户在首页回忆卡/阅读器点击珍藏的正向反馈信号。
  void recordMemoryFavorited(HomeMemoryCandidate candidate) {
    final id = candidate.quote.id;
    if (id == null || id.isEmpty) return;
    _recordLedgerInteraction(candidate, MemoryInteractionKind.homeFavorite);
  }

  /// 用户点击「故地重游」非抢占提示条：将回忆卡切换为该地点回忆并跳转到回忆槽位。
  void acceptLocationCue() {
    if (_disposed) return;
    final cue = _pendingLocationCue;
    if (cue == null) return;

    _commitEpoch++;
    _invalidateOperations(const [
      _DeckOperationKind.environmentUpdate,
      _DeckOperationKind.cycleMemory,
      _DeckOperationKind.databaseSync,
    ]);

    _pendingLocationCue = null;
    _memorySlotState = MemorySlotReady(cue.candidate);
    _upsertCandidateAtFrontIfMissing(cue.candidate);
    _recomputeVisibleSlots();

    if (_visibleSlots.any((slot) => slot.id == HomeCardSlotId.memory)) {
      _activeSlotId = HomeCardSlotId.memory;
    } else {
      _ensureActiveSlotValid();
    }

    _recordLedgerInteraction(cue.candidate, MemoryInteractionKind.homeOpen);
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'home_memory_revisit_cue_tap',
    });
    _notifyIfAlive();
  }

  /// 关闭「故地重游」提示条。
  void dismissLocationCue() {
    if (_disposed || _pendingLocationCue == null) return;
    final dismissed = _pendingLocationCue!;
    _invalidateOperations(const [_DeckOperationKind.environmentUpdate]);
    _pendingLocationCue = null;
    _recordLedgerInteraction(
      dismissed.candidate,
      MemoryInteractionKind.homeSkip,
    );
    _notifyIfAlive();
  }

  /// 响应智能推送通知点击，加载并置顶展示指定笔记。
  ///
  /// 若目标笔记不存在、已删除或已隐藏，返回 `false` 且保持现有状态与进行中的初始化不被中断。
  Future<bool> showPinnedNotificationNote(String noteId) async {
    if (_disposed) return false;
    final pinToken = _beginOperation(_DeckOperationKind.pinNotification);

    final candidate = await _selector.loadPinnedNote(noteId);
    if (!_isOperationCurrent(_DeckOperationKind.pinNotification, pinToken)) {
      return false;
    }
    if (candidate == null) return false;

    _commitEpoch++;
    _invalidateOperations(const [
      _DeckOperationKind.environmentUpdate,
      _DeckOperationKind.cycleMemory,
      _DeckOperationKind.databaseSync,
    ]);

    _memorySlotState = MemorySlotReady(candidate, notificationLocked: true);
    _pendingLocationCue = null;
    _recomputeVisibleSlots();
    _activeSlotId = HomeCardSlotId.memory;
    _notifyIfAlive();
    return true;
  }

  /// 响应每日一言通知点击：解除回忆卡临时覆盖并聚焦每日一言槽位（若已启用）。
  void focusDailyQuoteFromNotification() {
    if (_disposed) return;

    _commitEpoch++;
    _invalidateOperations(const [
      _DeckOperationKind.pinNotification,
      _DeckOperationKind.cycleMemory,
      _DeckOperationKind.environmentUpdate,
    ]);

    var changed = false;
    if (_memorySlotState
        case MemorySlotReady(:final candidate, notificationLocked: true)) {
      _memorySlotState = MemorySlotReady(candidate, notificationLocked: false);
      changed = true;
    }

    final previousSlots = _visibleSlots;
    final previousActive = _activeSlotId;
    _recomputeVisibleSlots();

    if (_visibleSlots.any((slot) => slot.id == HomeCardSlotId.dailyQuote)) {
      _activeSlotId = HomeCardSlotId.dailyQuote;
    } else {
      _ensureActiveSlotValid();
    }

    if (changed ||
        !listEquals(previousSlots, _visibleSlots) ||
        previousActive != _activeSlotId) {
      _notifyIfAlive();
    }
  }

  /// 切换回忆槽位中的下一条候选回忆（循环遍历候选池并按需完整回填）。
  Future<bool> cycleNextMemory() async {
    if (_disposed || _candidates.isEmpty) return false;

    final cycleToken = _beginOperation(_DeckOperationKind.cycleMemory);
    final startCommitEpoch = _commitEpoch;
    final currentId = activeMemory?.quote.id;
    final currentIdx = currentId == null ? -1 : _indexOfCandidateId(currentId);

    // 若候选池仅包含当前正在展示的唯一笔记，则无法切换到其他回忆。
    if (currentIdx != -1 && _candidates.length == 1) {
      if (_memorySlotState
          case MemorySlotReady(:final candidate, notificationLocked: true)) {
        _commitEpoch++;
        _memorySlotState =
            MemorySlotReady(candidate, notificationLocked: false);
        _recomputeVisibleSlots();
        _ensureActiveSlotValid();
        _notifyIfAlive();
      }
      return false;
    }

    final candidateOrder = <HomeMemoryCandidate>[];
    final total = _candidates.length;
    if (currentIdx == -1) {
      candidateOrder.addAll(_candidates);
    } else {
      for (var offset = 1; offset < total; offset++) {
        candidateOrder.add(_candidates[(currentIdx + offset) % total]);
      }
    }

    final deadIds = <String>{};
    HomeMemoryCandidate? nextHydrated;
    for (final candidate in candidateOrder) {
      final result = await _selector.hydrateCandidateWithStatus(candidate);
      if (!_isOperationCurrent(_DeckOperationKind.cycleMemory, cycleToken) ||
          _commitEpoch != startCommitEpoch) {
        return false;
      }
      if (result.candidate != null) {
        nextHydrated = result.candidate;
        break;
      }
      if (!result.transientError) {
        final deadId = candidate.quote.id;
        if (deadId != null) {
          deadIds.add(deadId);
        }
      }
    }

    if (deadIds.isNotEmpty) {
      _candidates.removeWhere((c) => deadIds.contains(c.quote.id));
    }

    if (nextHydrated == null) {
      if (deadIds.isNotEmpty) {
        _recomputeVisibleSlots();
        _ensureActiveSlotValid();
        _notifyIfAlive();
      }
      return false;
    }

    final previousMemory = activeMemory;
    _commitEpoch++;
    _invalidateOperations(const [
      _DeckOperationKind.environmentUpdate,
      _DeckOperationKind.databaseSync,
    ]);
    _memorySlotState = MemorySlotReady(nextHydrated);
    _replaceCandidateInPool(nextHydrated);

    if (previousMemory != null &&
        previousMemory.quote.id != nextHydrated.quote.id) {
      _recordLedgerInteraction(previousMemory, MemoryInteractionKind.homeSkip);
    }
    _recordImpressionIfNeeded(nextHydrated);

    if (_pendingLocationCue != null &&
        _pendingLocationCue!.candidate.quote.id == nextHydrated.quote.id) {
      _pendingLocationCue = null;
    }

    _recomputeVisibleSlots();
    if (_visibleSlots.any((slot) => slot.id == HomeCardSlotId.memory)) {
      _activeSlotId = HomeCardSlotId.memory;
    } else {
      _ensureActiveSlotValid();
    }

    _notifyIfAlive();
    return true;
  }

  /// 响应数据库写入纪元变更：刷新当前回忆（如珍藏数、正文编辑）或清理已删除/隐藏笔记。
  Future<void> syncWithDatabaseMutation(int currentEpoch) async {
    if (_disposed || currentEpoch == _lastSyncedMutationEpoch) return;
    _lastSyncedMutationEpoch = currentEpoch;
    _cachedNotesSnapshot = null;
    _cachedNotesEpoch = null;

    final syncToken = _beginOperation(_DeckOperationKind.databaseSync);
    var changed = false;

    final currentMemory = activeMemory;
    if (currentMemory != null) {
      final refreshed = await _selector.hydrateCandidate(currentMemory);
      if (!_isOperationCurrent(_DeckOperationKind.databaseSync, syncToken) ||
          activeMemory?.quote.id != currentMemory.quote.id ||
          (!_isMemoryCardEnabled() && !isNotificationLocked)) {
        return;
      }

      if (refreshed != null) {
        if (!refreshed.quote.hasSameContentAs(currentMemory.quote) ||
            refreshed.locationLabel != currentMemory.locationLabel) {
          _memorySlotState = MemorySlotReady(
            refreshed,
            notificationLocked: isNotificationLocked,
          );
          _replaceCandidateInPool(refreshed);
          changed = true;
        }
      } else {
        // 当前回忆已被删除或隐藏：从候选池剔除并尝试顺延下一条可用回忆。
        final removedId = currentMemory.quote.id;
        if (removedId != null) {
          _candidates.removeWhere((c) => c.quote.id == removedId);
          _onMemoryInvalidated?.call(removedId);
        }
        _memorySlotState = const MemorySlotEmpty();

        final replacement = await _hydrateFirstAvailableFromCandidates(
          isStale: () =>
              !_isOperationCurrent(
                  _DeckOperationKind.databaseSync, syncToken) ||
              !_isMemoryCardEnabled(),
        );
        if (!_isOperationCurrent(_DeckOperationKind.databaseSync, syncToken) ||
            !_isMemoryCardEnabled()) {
          return;
        }

        _memorySlotState = replacement != null
            ? MemorySlotReady(replacement)
            : const MemorySlotEmpty();
        _recomputeVisibleSlots();
        _ensureActiveSlotValid();
        if (_activeSlotId == HomeCardSlotId.memory && replacement != null) {
          _recordImpressionIfNeeded(replacement);
        }
        changed = true;
      }
    } else if (_isMemoryCardEnabled() && !isLoadingMemory) {
      // 此前无回忆（例如零笔记或恢复备份/回收站前）：在数据库写入后重新探测候选池。
      final ranked = await _selectRankedMemories(
        currentLocation: _lastKnownLocation,
        currentLatitude: _lastKnownLatitude,
        currentLongitude: _lastKnownLongitude,
        currentPoiName: _lastKnownPoiName,
        currentWeather: _lastKnownWeather,
      );
      if (!_isOperationCurrent(_DeckOperationKind.databaseSync, syncToken) ||
          activeMemory != null ||
          !_isMemoryCardEnabled()) {
        return;
      }
      if (ranked.isNotEmpty) {
        _candidates = List<HomeMemoryCandidate>.from(ranked);
        final hydrated = await _hydrateFirstAvailableFromCandidates(
          isStale: () =>
              !_isOperationCurrent(
                  _DeckOperationKind.databaseSync, syncToken) ||
              activeMemory != null ||
              !_isMemoryCardEnabled(),
        );
        if (!_isOperationCurrent(_DeckOperationKind.databaseSync, syncToken) ||
            activeMemory != null ||
            !_isMemoryCardEnabled()) {
          return;
        }
        if (hydrated != null) {
          _memorySlotState = MemorySlotReady(hydrated);
          _recomputeVisibleSlots();
          _ensureActiveSlotValid();
          if (_activeSlotId == HomeCardSlotId.memory) {
            _recordImpressionIfNeeded(hydrated);
          }
          changed = true;
        }
      }
    }

    final cue = _pendingLocationCue;
    if (cue != null) {
      final refreshedCue = await _selector.hydrateCandidate(cue.candidate);
      if (!_isOperationCurrent(_DeckOperationKind.databaseSync, syncToken) ||
          _pendingLocationCue?.candidate.quote.id != cue.candidate.quote.id) {
        return;
      }

      if (refreshedCue == null) {
        _pendingLocationCue = null;
        changed = true;
      } else if (!refreshedCue.quote.hasSameContentAs(cue.candidate.quote) ||
          refreshedCue.locationLabel != cue.candidate.locationLabel) {
        _pendingLocationCue = HomeMemoryLocationCue(
          candidate: refreshedCue,
          placeLabel: refreshedCue.locationLabel,
        );
        changed = true;
      }
    }

    if (changed) {
      _notifyIfAlive();
    }
  }

  /// 响应首页卡片开关设置变化：重算可见槽位并保持焦点槽位有效；
  /// 若回忆卡片从关闭切换为开启且尚未加载回忆，则自动触发加载。
  void onSettingsChanged() {
    if (_disposed) return;

    final memoryEnabled = _isMemoryCardEnabled();
    final justEnabledMemory = memoryEnabled && !_wasMemoryCardEnabled;
    _wasMemoryCardEnabled = memoryEnabled;

    final previousSlots = _visibleSlots;
    final previousActive = _activeSlotId;
    final previousCue = _pendingLocationCue;

    if (!memoryEnabled && !isNotificationLocked) {
      _pendingLocationCue = null;
      _commitEpoch++;
      _invalidateOperations(const [
        _DeckOperationKind.initialize,
        _DeckOperationKind.environmentUpdate,
      ]);
      if (_memorySlotState is MemorySlotLoading) {
        _memorySlotState = const MemorySlotIdle();
      }
    }

    _recomputeVisibleSlots();
    _ensureActiveSlotValid();

    if (!listEquals(previousSlots, _visibleSlots) ||
        previousActive != _activeSlotId ||
        previousCue != _pendingLocationCue) {
      _notifyIfAlive();
    }

    if (justEnabledMemory && activeMemory == null && !isLoadingMemory) {
      unawaited(
        initialize(
          currentLocation: _lastKnownLocation,
          currentLatitude: _lastKnownLatitude,
          currentLongitude: _lastKnownLongitude,
          currentPoiName: _lastKnownPoiName,
          currentWeather: _lastKnownWeather,
        ),
      );
    }
  }

  Future<List<HomeMemoryCandidate>> _selectRankedMemories({
    required String? currentLocation,
    required double? currentLatitude,
    required double? currentLongitude,
    required String? currentPoiName,
    required String? currentWeather,
  }) async {
    final cached = _cachedNotesSnapshot;
    if (cached != null && _cachedNotesEpoch == _lastSyncedMutationEpoch) {
      return _selector.selectCandidates(
        notes: cached,
        now: _nowProvider(),
        currentLocation: currentLocation,
        currentLatitude: currentLatitude,
        currentLongitude: currentLongitude,
        currentPoiName: currentPoiName,
        currentWeather: currentWeather,
        filterSettings: _filterSettingsProvider?.call(),
        contentTypeScores: _contentTypeScoresProvider?.call(),
        ledgerSnapshot: _interactionLedger?.snapshot(),
      );
    }

    try {
      final epochAtLoad = _lastSyncedMutationEpoch;
      final loadedNotes = await _selector.loadLightweightNotes();
      if (_lastSyncedMutationEpoch == epochAtLoad) {
        _cachedNotesSnapshot = loadedNotes;
        _cachedNotesEpoch = epochAtLoad;
      }
      return _selector.selectCandidates(
        notes: loadedNotes,
        now: _nowProvider(),
        currentLocation: currentLocation,
        currentLatitude: currentLatitude,
        currentLongitude: currentLongitude,
        currentPoiName: currentPoiName,
        currentWeather: currentWeather,
        filterSettings: _filterSettingsProvider?.call(),
        contentTypeScores: _contentTypeScoresProvider?.call(),
        ledgerSnapshot: _interactionLedger?.snapshot(),
      );
    } catch (_) {
      return _selector.selectFromDatabase(
        now: _nowProvider(),
        currentLocation: currentLocation,
        currentLatitude: currentLatitude,
        currentLongitude: currentLongitude,
        currentPoiName: currentPoiName,
        currentWeather: currentWeather,
        filterSettings: _filterSettingsProvider?.call(),
        contentTypeScores: _contentTypeScoresProvider?.call(),
        ledgerSnapshot: _interactionLedger?.snapshot(),
      );
    }
  }

  void _recordImpressionIfNeeded(HomeMemoryCandidate candidate) {
    final id = candidate.quote.id;
    if (id == null || id.isEmpty || id == _lastRecordedImpressionId) return;
    _lastRecordedImpressionId = id;
    _recordLedgerInteraction(candidate, MemoryInteractionKind.homeImpression);
  }

  void _recordLedgerInteraction(
    HomeMemoryCandidate candidate,
    MemoryInteractionKind kind,
  ) {
    final ledger = _interactionLedger;
    final id = candidate.quote.id;
    if (ledger == null || id == null || id.isEmpty) return;
    unawaited(
      ledger.recordHomeInteraction(
        noteId: id,
        reasonKey: candidate.reason.name,
        kind: kind,
        tagIds: candidate.quote.tagIds,
        at: _nowProvider(),
      ),
    );
  }

  /// 标记本次会话的轻推预览动效已播放完毕或被用户交互消费。
  void markNudgePeekPlayed() {
    if (_disposed || _nudgePeekPhase == NudgePeekPhase.consumed) return;
    final wasPending = _nudgePeekPhase == NudgePeekPhase.pending;
    _nudgePeekPhase = NudgePeekPhase.consumed;
    if (wasPending) {
      _notifyIfAlive();
    }
  }

  void _recomputeVisibleSlots() {
    final memoryEnabled = _isMemoryCardEnabled();
    final dailyQuoteEnabled = _isDailyQuoteCardEnabled();
    final memory = activeMemory;
    final hasMemory = memory != null;

    final slots = <HomeCardSlotDescriptor>[];

    if (isNotificationLocked && hasMemory) {
      slots.add(
        HomeCardSlotDescriptor(
          id: HomeCardSlotId.memory,
          priority: max(
            memory.basePriority,
            HomeCardSlotDescriptor.memoryPromotionThreshold,
          ),
          isTemporaryOverride: !memoryEnabled,
        ),
      );
    } else if (memoryEnabled) {
      if (hasMemory) {
        final effectivePriority = memory.beatsDailyQuote
            ? max(
                memory.basePriority,
                HomeCardSlotDescriptor.memoryPromotionThreshold,
              )
            : min(
                memory.basePriority,
                HomeCardSlotDescriptor.dailyQuoteBaselinePriority - 1,
              );
        slots.add(
          HomeCardSlotDescriptor(
            id: HomeCardSlotId.memory,
            priority: effectivePriority,
          ),
        );
      } else if (!dailyQuoteEnabled) {
        // 每日一言关闭且无回忆笔记时保留回忆槽位，以便 UI 展示空态引导。
        slots.add(
          const HomeCardSlotDescriptor(id: HomeCardSlotId.memory, priority: 0),
        );
      }
    }

    if (dailyQuoteEnabled) {
      slots.add(
        const HomeCardSlotDescriptor(
          id: HomeCardSlotId.dailyQuote,
          priority: HomeCardSlotDescriptor.dailyQuoteBaselinePriority,
        ),
      );
    }

    slots.sort((a, b) {
      final priorityCmp = b.priority.compareTo(a.priority);
      if (priorityCmp != 0) return priorityCmp;
      return a.id.index.compareTo(b.id.index);
    });

    _visibleSlots = List<HomeCardSlotDescriptor>.unmodifiable(slots);
  }

  void _ensureActiveSlotValid() {
    if (_visibleSlots.isEmpty) {
      _activeSlotId = null;
      return;
    }
    final current = _activeSlotId;
    if (current == null || !_visibleSlots.any((slot) => slot.id == current)) {
      _activeSlotId = _visibleSlots.first.id;
    }
  }

  Future<HomeMemoryCandidate?> _hydrateFirstAvailableFromCandidates({
    required bool Function() isStale,
    String? preferredExcludedId,
  }) async {
    final snapshot = List<HomeMemoryCandidate>.of(_candidates);
    for (final candidate in snapshot) {
      if (preferredExcludedId != null &&
          candidate.quote.id == preferredExcludedId) {
        continue;
      }
      if (isStale()) return null;
      final result = await _selector.hydrateCandidateWithStatus(candidate);
      if (isStale()) return null;
      final hydrated = result.candidate;
      if (hydrated != null) {
        _replaceCandidateInPool(hydrated);
        return hydrated;
      }
      if (!result.transientError) {
        final deadId = candidate.quote.id;
        if (deadId != null && deadId.isNotEmpty) {
          _candidates.removeWhere((c) => c.quote.id == deadId);
        }
      }
    }
    return null;
  }

  HomeMemoryCandidate? _findTopHighPriorityLocationCandidate(
    List<HomeMemoryCandidate> ranked,
  ) {
    for (final candidate in ranked) {
      if (candidate.reason == HomeMemoryReason.sameLocation &&
          candidate.basePriority >=
              HomeCardSlotDescriptor.memoryPromotionThreshold) {
        return candidate;
      }
    }
    return null;
  }

  int _indexOfCandidateId(String? quoteId) {
    if (quoteId == null || quoteId.isEmpty) return -1;
    return _candidates.indexWhere((c) => c.quote.id == quoteId);
  }

  void _replaceCandidateInPool(HomeMemoryCandidate updated) {
    final idx = _indexOfCandidateId(updated.quote.id);
    if (idx != -1) {
      _candidates[idx] = updated;
    }
  }

  void _upsertCandidateAtFrontIfMissing(HomeMemoryCandidate candidate) {
    final idx = _indexOfCandidateId(candidate.quote.id);
    if (idx != -1) {
      _candidates[idx] = candidate;
    } else {
      _candidates.insert(0, candidate);
    }
  }

  void _notifyIfAlive() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _commitEpoch++;
    _invalidateOperations(_DeckOperationKind.values);
    super.dispose();
  }
}
