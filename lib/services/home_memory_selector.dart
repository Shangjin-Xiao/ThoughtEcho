import 'dart:math';

import '../models/home_card_slot.dart';
import '../models/quote_model.dart';
import '../models/smart_push_settings.dart';
import '../utils/app_logger.dart';
import 'database_service.dart';
import 'memory_interaction_ledger.dart';
import 'memory_recommendation_engine.dart';
import 'smart_push_computation.dart';

typedef HomeMemoryQuotesLoader = Future<List<Quote>> Function({int limit});
typedef HomeMemoryQuoteByIdLoader = Future<Quote?> Function(String id);
typedef HomeMemoryQuoteHiddenChecker = Future<bool> Function(String id);

/// 首页前台往日回忆选择器（纯计算 + 配额隔离）。
///
/// 复用 [smart_push_computation.dart] 中的纯筛选与打分函数，但完全独立于
/// `SmartPushService` 的推送配额、疲劳系统与历史记录，绝不写入或消耗推送额度。
class HomeMemorySelector {
  /// 默认单次轻量拉取上限，与智能推送预调度保持一致。
  static const int defaultQueryLimit = 5000;

  /// 小库保护门槛：总笔记数达到该阈值才允许「故地重游」晋升为高优先级卡片。
  static const int smallDbMinNotesForLocationPromotion = 20;

  /// 笔记距今最小天数门槛：至少跨越该天数才允许「故地重游」晋升为高优先级卡片。
  static const int minNoteAgeDaysForLocationPromotion = 14;

  /// 未满足小库保护或时间跨度门槛时的「故地重游」优先级上限。
  static const int cappedLocationPriority = 50;

  static const int notificationPushPriority = 110;
  static const int yearAgoPriority = 100;
  static const int monthAgoPriority = 70;
  static const int weekAgoPriority = 55;
  static const int sameWeatherPriority = 40;
  static const int randomMemoryPriority = 35;
  static const int sameTimeOfDayPriority = 20;

  final HomeMemoryQuotesLoader? _loadQuotes;
  final HomeMemoryQuoteByIdLoader? _loadQuoteById;
  final HomeMemoryQuoteHiddenChecker? _isQuoteHidden;
  final DatabaseService? _strictDatabaseService;
  final MemoryInteractionLedger? _interactionLedger;
  final DateTime Function() _nowProvider;
  final Random _random;

  HomeMemorySelector({
    DatabaseService? databaseService,
    HomeMemoryQuotesLoader? loadQuotes,
    HomeMemoryQuoteByIdLoader? loadQuoteById,
    HomeMemoryQuoteHiddenChecker? isQuoteHidden,
    MemoryInteractionLedger? interactionLedger,
    DateTime Function()? nowProvider,
    Random? random,
  })  : _loadQuotes = loadQuotes ??
            (databaseService != null
                ? ({int limit = defaultQueryLimit}) =>
                    databaseService.getQuotesForSmartPush(limit: limit)
                : null),
        _loadQuoteById = loadQuoteById ??
            (databaseService != null
                ? (id) => databaseService.getQuoteById(id)
                : null),
        _isQuoteHidden = isQuoteHidden ??
            (databaseService != null
                ? (id) => databaseService.isQuoteHidden(id)
                : null),
        _strictDatabaseService = (databaseService != null &&
                loadQuoteById == null &&
                isQuoteHidden == null)
            ? databaseService
            : null,
        _interactionLedger = interactionLedger,
        _nowProvider = nowProvider ?? DateTime.now,
        _random = random ?? Random();

  /// 读取轻量笔记快照供上层控制器按 `mutationEpoch` 内存复用。
  Future<List<Quote>> loadLightweightNotes({
    int limit = defaultQueryLimit,
  }) async {
    final loader = _loadQuotes;
    if (loader == null) {
      throw StateError(
        'HomeMemorySelector requires databaseService or loadQuotes callback',
      );
    }
    return loader(limit: limit);
  }

  /// 前台阅读软长度偏置（仅影响同级/弱候选排序分，绝不改变 [basePriority]）。
  ///
  /// 对 `basePriority >= 65`（如那年今日、往月今日、稀少地点故地重游）返回 `0.0`，
  /// 保证高纪念价值回忆即便篇幅较长依然自然胜出；对低优先级候选则温和偏好适合卡片
  /// 一眼阅读的中短篇幅。
  static double computeSoftLengthBias({
    required int basePriority,
    required String content,
  }) {
    if (basePriority >= HomeCardSlotDescriptor.memoryPromotionThreshold) {
      return 0.0;
    }
    final trimmedLength = content.trim().length;
    if (trimmedLength < 15) return -4.0;
    if (trimmedLength <= 280) return 8.0;
    if (trimmedLength <= 600) return 0.0;
    return -10.0;
  }

  /// 提取适合首页提示与卡片展示的地点标签（优先 `poiName`，否则提取区县名）。
  static String? resolvePlaceLabel(
    Quote quote, {
    String? fallbackLocation,
  }) {
    final poi = quote.poiName?.trim();
    if (poi != null && poi.isNotEmpty) {
      return poi;
    }
    final loc = quote.location?.trim();
    if (loc != null && loc.isNotEmpty) {
      final district = extractDistrict(loc)?.trim();
      if (district != null && district.isNotEmpty) {
        return district;
      }
      return loc;
    }
    final fallback = fallbackLocation?.trim();
    if (fallback != null && fallback.isNotEmpty) {
      final district = extractDistrict(fallback)?.trim();
      if (district != null && district.isNotEmpty) {
        return district;
      }
      return fallback;
    }
    return null;
  }

  /// 从已加载的轻量笔记集合中纯计算并排序首页回忆候选列表。
  ///
  /// - 委托统一四阶段引擎 [MemoryRecommendationEngine.selectHomeDeck]：
  ///   多路召回（含 GPS `<=500m`/同 POI 精确故地重游、规范天气、跨午夜同时段、
  ///   分层长尾池与纯新手兜底）→ 6 维白盒打分与跨端冷却 → Stage-4 贪心 MMR 多样性重排。
  List<HomeMemoryCandidate> selectCandidates({
    required List<Quote> notes,
    DateTime? now,
    String? currentLocation,
    double? currentLatitude,
    double? currentLongitude,
    String? currentPoiName,
    String? currentWeather,
    SmartPushSettings? filterSettings,
    Map<String, double>? contentTypeScores,
    MemoryLedgerSnapshot? ledgerSnapshot,
  }) {
    final effectiveNow = now ?? _nowProvider();
    final effectiveLedger = ledgerSnapshot ??
        _interactionLedger?.snapshot() ??
        MemoryLedgerSnapshot.empty;

    return MemoryRecommendationEngine.selectHomeDeck(
      notes: notes,
      now: effectiveNow,
      currentLocation: currentLocation,
      currentLatitude: currentLatitude,
      currentLongitude: currentLongitude,
      currentPoiName: currentPoiName,
      currentWeather: currentWeather,
      filterSettings: filterSettings,
      contentTypeScores: contentTypeScores,
      ledgerSnapshot: effectiveLedger,
      random: _random,
    );
  }

  /// 从本地数据库轻量拉取笔记并生成排序后的候选池。
  Future<List<HomeMemoryCandidate>> selectFromDatabase({
    DateTime? now,
    String? currentLocation,
    double? currentLatitude,
    double? currentLongitude,
    String? currentPoiName,
    String? currentWeather,
    SmartPushSettings? filterSettings,
    Map<String, double>? contentTypeScores,
    MemoryLedgerSnapshot? ledgerSnapshot,
    int limit = defaultQueryLimit,
  }) async {
    final loader = _loadQuotes;
    if (loader == null) {
      throw StateError(
        'HomeMemorySelector requires databaseService or loadQuotes callback',
      );
    }

    try {
      final notes = await loader(limit: limit);
      return selectCandidates(
        notes: notes,
        now: now,
        currentLocation: currentLocation,
        currentLatitude: currentLatitude,
        currentLongitude: currentLongitude,
        currentPoiName: currentPoiName,
        currentWeather: currentWeather,
        filterSettings: filterSettings,
        contentTypeScores: contentTypeScores,
        ledgerSnapshot: ledgerSnapshot,
      );
    } catch (e, stackTrace) {
      AppLogger.w(
        '加载首页回忆候选失败: ${e.runtimeType}',
        source: 'HomeMemorySelector',
        error: e is FormatException ? e.runtimeType : e,
        stackTrace: stackTrace,
      );
      return const <HomeMemoryCandidate>[];
    }
  }

  /// 回填候选笔记的完整内容（包含 `deltaContent` 与媒体嵌入），并再次校验可见性。
  ///
  /// 由于 `getQuotesForSmartPush` 省略了 `delta_content`，在渲染回忆卡片或全文阅读页
  /// 之前必须通过此方法补全完整 [Quote] 对象。
  Future<HomeMemoryCandidate?> hydrateCandidate(
    HomeMemoryCandidate candidate,
  ) async {
    final result = await hydrateCandidateWithStatus(candidate);
    return result.candidate;
  }

  /// 带瞬时错误区分的候选回填：仅当笔记确认不存在或已隐藏时返回
  /// `(candidate: null, transientError: false)`；数据库 I/O 异常返回
  /// `transientError: true`，避免调用方把临时失败误删出候选池。
  Future<({HomeMemoryCandidate? candidate, bool transientError})>
      hydrateCandidateWithStatus(
    HomeMemoryCandidate candidate,
  ) async {
    final id = candidate.quote.id;
    if (id == null || id.isEmpty) {
      return (candidate: null, transientError: false);
    }

    final loaded = await _loadVisibleQuoteByIdWithStatus(id);
    if (loaded.transientError) {
      return (candidate: null, transientError: true);
    }
    final fullQuote = loaded.quote;
    if (fullQuote == null) {
      return (candidate: null, transientError: false);
    }

    final refreshedPlace = resolvePlaceLabel(fullQuote);
    final hadOwnLocation =
        (candidate.quote.poiName?.trim().isNotEmpty ?? false) ||
            (candidate.quote.location?.trim().isNotEmpty ?? false);
    final resolvedLocationLabel =
        refreshedPlace ?? (hadOwnLocation ? null : candidate.locationLabel);

    return (
      candidate: HomeMemoryCandidate(
        quote: fullQuote,
        reason: candidate.reason,
        basePriority: candidate.basePriority,
        score: candidate.score,
        yearsAgo: candidate.yearsAgo,
        locationLabel: resolvedLocationLabel,
      ),
      transientError: false,
    );
  }

  /// 为点击通知直达首页场景加载完整且可见的置顶回忆候选。
  Future<HomeMemoryCandidate?> loadPinnedNote(String noteId) async {
    final trimmedId = noteId.trim();
    if (trimmedId.isEmpty) return null;

    final loaded = await _loadVisibleQuoteByIdWithStatus(trimmedId);
    final fullQuote = loaded.quote;
    if (fullQuote == null) return null;

    return HomeMemoryCandidate(
      quote: fullQuote,
      reason: HomeMemoryReason.notificationPush,
      basePriority: notificationPushPriority,
      score: notificationPushPriority.toDouble(),
      locationLabel: resolvePlaceLabel(fullQuote),
    );
  }

  Future<({Quote? quote, bool transientError})> _loadVisibleQuoteByIdWithStatus(
      String id) async {
    final strictDb = _strictDatabaseService;
    if (strictDb != null) {
      try {
        final result = await strictDb.getQuoteVisibilityAndDataStrict(id);
        if (result.isHidden) {
          return (quote: null, transientError: false);
        }
        final quote = result.quote;
        if (quote == null ||
            quote.isDeleted ||
            quote.tagIds.contains(DatabaseService.hiddenTagId)) {
          return (quote: null, transientError: false);
        }
        return (quote: quote, transientError: false);
      } catch (e, stackTrace) {
        AppLogger.w(
          '回填首页回忆笔记失败: id=$id, error=${e.runtimeType}',
          source: 'HomeMemorySelector',
          error: e is FormatException ? e.runtimeType : e,
          stackTrace: stackTrace,
        );
        return (quote: null, transientError: true);
      }
    }

    final loadById = _loadQuoteById;
    final checkHidden = _isQuoteHidden;
    if (loadById == null || checkHidden == null) {
      throw StateError(
        'HomeMemorySelector requires databaseService or '
        'loadQuoteById/isQuoteHidden callbacks',
      );
    }

    try {
      final hidden = await checkHidden(id);
      if (hidden) return (quote: null, transientError: false);

      final quote = await loadById(id);
      if (quote == null ||
          quote.isDeleted ||
          quote.tagIds.contains(DatabaseService.hiddenTagId)) {
        return (quote: null, transientError: false);
      }
      return (quote: quote, transientError: false);
    } catch (e, stackTrace) {
      AppLogger.w(
        '回填首页回忆笔记失败: id=$id, error=${e.runtimeType}',
        source: 'HomeMemorySelector',
        error: e is FormatException ? e.runtimeType : e,
        stackTrace: stackTrace,
      );
      return (quote: null, transientError: true);
    }
  }
}
