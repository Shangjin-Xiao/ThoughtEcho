import 'dart:math';

import '../models/home_card_slot.dart';
import '../models/quote_model.dart';
import '../models/smart_push_settings.dart';
import '../utils/app_logger.dart';
import 'database_service.dart';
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
  final DateTime Function() _nowProvider;
  final Random _random;

  HomeMemorySelector({
    DatabaseService? databaseService,
    HomeMemoryQuotesLoader? loadQuotes,
    HomeMemoryQuoteByIdLoader? loadQuoteById,
    HomeMemoryQuoteHiddenChecker? isQuoteHidden,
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
        _nowProvider = nowProvider ?? DateTime.now,
        _random = random ?? Random();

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
  /// - 严格过滤回收站笔记（`isDeleted`）与隐藏笔记（`hiddenTagId`）。
  /// - 按 `quote.id` 去重，每条笔记仅保留优先级最高的原因。
  /// - 返回列表按 `basePriority` 降序，同级按 `score` 降序排列。
  List<HomeMemoryCandidate> selectCandidates({
    required List<Quote> notes,
    DateTime? now,
    String? currentLocation,
    String? currentWeather,
    SmartPushSettings? filterSettings,
    Map<String, double>? contentTypeScores,
  }) {
    final effectiveNow = now ?? _nowProvider();

    final activeNotes = <Quote>[
      for (final note in notes)
        if (!note.isDeleted &&
            note.id != null &&
            note.id!.isNotEmpty &&
            !note.tagIds.contains(DatabaseService.hiddenTagId))
          note,
    ];
    if (activeNotes.isEmpty) {
      return const <HomeMemoryCandidate>[];
    }

    final isSmartMode =
        filterSettings == null || filterSettings.pushMode == PushMode.smart;
    final Set<PastNoteType> enabledTypes =
        (isSmartMode || filterSettings.enabledPastNoteTypes.isEmpty)
            ? PastNoteType.values.toSet()
            : filterSettings.enabledPastNoteTypes;
    final List<String> requiredTagIds =
        isSmartMode ? const <String>[] : filterSettings.filterTagIds;
    final Set<WeatherFilterType> weatherFilters = isSmartMode
        ? const <WeatherFilterType>{}
        : filterSettings.filterWeatherTypes;

    bool matchesTagFilter(Quote quote) {
      if (requiredTagIds.isEmpty) return true;
      return quote.tagIds.any(requiredTagIds.contains);
    }

    final hasLocationCriteria =
        enabledTypes.contains(PastNoteType.sameLocation) &&
            currentLocation != null &&
            currentLocation.trim().isNotEmpty;
    final hasWeatherCriteria =
        enabledTypes.contains(PastNoteType.sameWeather) &&
            (weatherFilters.isNotEmpty ||
                (currentWeather != null && currentWeather.trim().isNotEmpty));

    final candidateIndex = SmartPushCandidateIndex(
      notes: activeNotes,
      currentLocation: hasLocationCriteria ? currentLocation : null,
      currentWeather: hasWeatherCriteria ? currentWeather : null,
      weatherFilters: hasWeatherCriteria ? weatherFilters : const {},
      indexLocation: hasLocationCriteria,
      indexWeather: hasWeatherCriteria,
    );

    final totalNotesCount = activeNotes.length;
    final bestById = <String, HomeMemoryCandidate>{};

    double scoreFor(
      Quote quote, {
      required int basePriority,
      required String contentTypeKey,
    }) {
      final baseScore = scoreSmartPushCandidate(
        basePriority: basePriority,
        note: quote,
        contentTypeScore: contentTypeScores?[contentTypeKey] ?? 0.5,
      );
      return baseScore +
          computeSoftLengthBias(
            basePriority: basePriority,
            content: quote.content,
          );
    }

    void consider(HomeMemoryCandidate candidate) {
      final id = candidate.quote.id;
      if (id == null || id.isEmpty) return;
      final existing = bestById[id];
      if (existing == null ||
          candidate.basePriority > existing.basePriority ||
          (candidate.basePriority == existing.basePriority &&
              candidate.score > existing.score)) {
        bestById[id] = candidate;
      }
    }

    // 1. 那年今日（basePriority = 100）
    if (enabledTypes.contains(PastNoteType.yearAgoToday)) {
      for (final note in candidateIndex.yearAgoToday(effectiveNow)) {
        if (!matchesTagFilter(note)) continue;
        final noteDate = note.tryParsedDate;
        final yearsAgo =
            noteDate != null ? effectiveNow.year - noteDate.year : 1;
        consider(
          HomeMemoryCandidate(
            quote: note,
            reason: HomeMemoryReason.yearAgoToday,
            basePriority: yearAgoPriority,
            score: scoreFor(
              note,
              basePriority: yearAgoPriority,
              contentTypeKey: 'yearAgoToday',
            ),
            yearsAgo: yearsAgo,
            locationLabel: resolvePlaceLabel(note),
          ),
        );
      }
    }

    // 2. 往月今日（basePriority = 70）
    // 显式排除同月跨年笔记（noteDate.month == effectiveNow.month），防止周年笔记被误标为往月今日。
    if (enabledTypes.contains(PastNoteType.monthAgoToday)) {
      for (final note in candidateIndex.monthAgoToday(effectiveNow)) {
        final noteDate = note.tryParsedDate;
        if (noteDate == null || noteDate.month == effectiveNow.month) continue;
        if (!matchesTagFilter(note)) continue;
        consider(
          HomeMemoryCandidate(
            quote: note,
            reason: HomeMemoryReason.monthAgoToday,
            basePriority: monthAgoPriority,
            score: scoreFor(
              note,
              basePriority: monthAgoPriority,
              contentTypeKey: 'monthAgoToday',
            ),
            locationLabel: resolvePlaceLabel(note),
          ),
        );
      }
    }

    // 3. 故地重游（25 ~ 75；小库或近期笔记受保护封顶为 50）
    if (hasLocationCriteria) {
      final sameLocationNotes = candidateIndex.sameLocationNotes(effectiveNow);
      final rawLocationPriority = calcLocationPriority(
        sameLocationNotes.length,
        totalNotesCount,
      );
      for (final note in sameLocationNotes) {
        if (!matchesTagFilter(note)) continue;
        final noteDate = note.tryParsedDate;
        final ageDays =
            noteDate == null ? 0 : effectiveNow.difference(noteDate).inDays;
        final canPromoteLocation =
            totalNotesCount >= smallDbMinNotesForLocationPromotion &&
                ageDays >= minNoteAgeDaysForLocationPromotion;
        final effectivePriority = canPromoteLocation
            ? rawLocationPriority
            : min(rawLocationPriority, cappedLocationPriority);
        consider(
          HomeMemoryCandidate(
            quote: note,
            reason: HomeMemoryReason.sameLocation,
            basePriority: effectivePriority,
            score: scoreFor(
              note,
              basePriority: effectivePriority,
              contentTypeKey: 'sameLocation',
            ),
            locationLabel: resolvePlaceLabel(
              note,
              fallbackLocation: currentLocation,
            ),
          ),
        );
      }
    }

    // 4. 上周今日（basePriority = 55，不抢占每日一言）
    if (enabledTypes.contains(PastNoteType.weekAgoToday)) {
      for (final note in candidateIndex.weekAgoToday(effectiveNow)) {
        if (!matchesTagFilter(note)) continue;
        consider(
          HomeMemoryCandidate(
            quote: note,
            reason: HomeMemoryReason.weekAgoToday,
            basePriority: weekAgoPriority,
            score: scoreFor(
              note,
              basePriority: weekAgoPriority,
              contentTypeKey: 'weekAgoToday',
            ),
            locationLabel: resolvePlaceLabel(note),
          ),
        );
      }
    }

    // 5. 同样天气（basePriority = 40）
    if (hasWeatherCriteria) {
      for (final note in candidateIndex.sameWeatherNotes(effectiveNow)) {
        if (!matchesTagFilter(note)) continue;
        consider(
          HomeMemoryCandidate(
            quote: note,
            reason: HomeMemoryReason.sameWeather,
            basePriority: sameWeatherPriority,
            score: scoreFor(
              note,
              basePriority: sameWeatherPriority,
              contentTypeKey: 'sameWeather',
            ),
            locationLabel: resolvePlaceLabel(note),
          ),
        );
      }
    }

    // 6. 往日随记（basePriority = 35，复用 filterRandomMemory）
    if (enabledTypes.contains(PastNoteType.randomMemory)) {
      final tagEligibleNotes = requiredTagIds.isEmpty
          ? activeNotes
          : activeNotes.where(matchesTagFilter).toList();
      final randomNotes = filterRandomMemory(
        tagEligibleNotes,
        effectiveNow,
        _random,
      );
      for (final note in randomNotes) {
        consider(
          HomeMemoryCandidate(
            quote: note,
            reason: HomeMemoryReason.randomMemory,
            basePriority: randomMemoryPriority,
            score: scoreFor(
              note,
              basePriority: randomMemoryPriority,
              contentTypeKey: 'randomMemory',
            ),
            locationLabel: resolvePlaceLabel(note),
          ),
        );
      }
    }

    // 7. 往日此时（basePriority = 20，最低优先级兜底）
    if (isSmartMode || enabledTypes.contains(PastNoteType.randomMemory)) {
      for (final note in candidateIndex.sameTimeOfDay(effectiveNow)) {
        if (!matchesTagFilter(note)) continue;
        consider(
          HomeMemoryCandidate(
            quote: note,
            reason: HomeMemoryReason.sameTimeOfDay,
            basePriority: sameTimeOfDayPriority,
            score: scoreFor(
              note,
              basePriority: sameTimeOfDayPriority,
              contentTypeKey: 'sameTimeOfDay',
            ),
            locationLabel: resolvePlaceLabel(note),
          ),
        );
      }
    }

    final ranked = bestById.values.toList()
      ..sort((a, b) {
        final priorityCmp = b.basePriority.compareTo(a.basePriority);
        if (priorityCmp != 0) return priorityCmp;
        final scoreCmp = b.score.compareTo(a.score);
        if (scoreCmp != 0) return scoreCmp;
        return (b.quote.id ?? '').compareTo(a.quote.id ?? '');
      });

    return ranked;
  }

  /// 从本地数据库轻量拉取笔记并生成排序后的候选池。
  Future<List<HomeMemoryCandidate>> selectFromDatabase({
    DateTime? now,
    String? currentLocation,
    String? currentWeather,
    SmartPushSettings? filterSettings,
    Map<String, double>? contentTypeScores,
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
        currentWeather: currentWeather,
        filterSettings: filterSettings,
        contentTypeScores: contentTypeScores,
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
    final id = candidate.quote.id;
    if (id == null || id.isEmpty) return null;

    final fullQuote = await _loadVisibleQuoteById(id);
    if (fullQuote == null) return null;

    final refreshedPlace = resolvePlaceLabel(fullQuote);
    final hadOwnLocation =
        (candidate.quote.poiName?.trim().isNotEmpty ?? false) ||
            (candidate.quote.location?.trim().isNotEmpty ?? false);
    final resolvedLocationLabel =
        refreshedPlace ?? (hadOwnLocation ? null : candidate.locationLabel);

    return HomeMemoryCandidate(
      quote: fullQuote,
      reason: candidate.reason,
      basePriority: candidate.basePriority,
      score: candidate.score,
      yearsAgo: candidate.yearsAgo,
      locationLabel: resolvedLocationLabel,
    );
  }

  /// 为点击通知直达首页场景加载完整且可见的置顶回忆候选。
  Future<HomeMemoryCandidate?> loadPinnedNote(String noteId) async {
    final trimmedId = noteId.trim();
    if (trimmedId.isEmpty) return null;

    final fullQuote = await _loadVisibleQuoteById(trimmedId);
    if (fullQuote == null) return null;

    return HomeMemoryCandidate(
      quote: fullQuote,
      reason: HomeMemoryReason.notificationPush,
      basePriority: notificationPushPriority,
      score: notificationPushPriority.toDouble(),
      locationLabel: resolvePlaceLabel(fullQuote),
    );
  }

  Future<Quote?> _loadVisibleQuoteById(String id) async {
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
      if (hidden) return null;

      final quote = await loadById(id);
      if (quote == null ||
          quote.isDeleted ||
          quote.tagIds.contains(DatabaseService.hiddenTagId)) {
        return null;
      }
      return quote;
    } catch (e, stackTrace) {
      AppLogger.w(
        '回填首页回忆笔记失败: id=$id, error=${e.runtimeType}',
        source: 'HomeMemorySelector',
        error: e is FormatException ? e.runtimeType : e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }
}
