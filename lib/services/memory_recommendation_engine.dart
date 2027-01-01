import 'dart:math';

import '../models/home_card_slot.dart';
import '../models/quote_model.dart';
import '../models/smart_push_settings.dart';
import 'database_service.dart';
import 'memory_interaction_ledger.dart';
import 'smart_push_computation.dart' as spc;

/// 推荐目标表面（首页卡组 vs 智能推送）。
enum MemorySurfaceProfile { homeDeck, smartPush }

/// 引擎产出的带可解释分项与多通道共鸣信息的候选条目。
class MemoryScoredCandidate {
  final Quote quote;
  final HomeMemoryReason reason;
  final String contentTypeKey;
  final int basePriority;

  /// 用于排序与多样性重排的综合分（含跨端冷却、亲和度、怀旧、共鸣与扰动）。
  final double rankScore;

  /// 标尺校准后的质量门控分（兼容 `extraQualityFloor = 55 / 70 / 85`）。
  final double gateScore;

  /// 命中的全部共鸣原因集合（主原因 + 次要叠加共鸣）。
  final Set<HomeMemoryReason> matchedReasons;
  final int? yearsAgo;
  final String? locationLabel;
  final bool isPreciseGeoMatch;

  const MemoryScoredCandidate({
    required this.quote,
    required this.reason,
    required this.contentTypeKey,
    required this.basePriority,
    required this.rankScore,
    required this.gateScore,
    required this.matchedReasons,
    this.yearsAgo,
    this.locationLabel,
    this.isPreciseGeoMatch = false,
  });

  HomeMemoryCandidate toHomeMemoryCandidate() {
    return HomeMemoryCandidate(
      quote: quote,
      reason: reason,
      basePriority: basePriority,
      score: rankScore,
      yearsAgo: yearsAgo,
      locationLabel: locationLabel,
    );
  }
}

/// 可跨 Isolate (`compute()`) 传递的智能推送统一引擎输入。
class MemorySmartPushEngineInput {
  final List<Quote> notes;
  final DateTime now;
  final String? currentLocation;
  final double? currentLatitude;
  final double? currentLongitude;
  final String? currentPoiName;
  final String? currentWeather;
  final SmartPushSettings? filterSettings;
  final Map<String, double>? contentTypeScores;
  final MemoryLedgerSnapshot ledgerSnapshot;
  final Set<String> strictExcludedIds;
  final Set<String> recentlyPushedIds;
  final Set<String> plannedRecentTags;
  final Set<String> plannedRecentSources;
  final List<String> plannedRecentTypes;
  final double? minGateScore;
  final int? randomSeed;

  const MemorySmartPushEngineInput({
    required this.notes,
    required this.now,
    this.currentLocation,
    this.currentLatitude,
    this.currentLongitude,
    this.currentPoiName,
    this.currentWeather,
    this.filterSettings,
    this.contentTypeScores,
    this.ledgerSnapshot = MemoryLedgerSnapshot.empty,
    this.strictExcludedIds = const <String>{},
    this.recentlyPushedIds = const <String>{},
    this.plannedRecentTags = const <String>{},
    this.plannedRecentSources = const <String>{},
    this.plannedRecentTypes = const <String>[],
    this.minGateScore,
    this.randomSeed,
  });
}

/// 顶层纯函数：供 `compute()` 在后台 Isolate 执行智能推送统一引擎选拔。
MemoryScoredCandidate? runSmartPushEngineTopCandidate(
  MemorySmartPushEngineInput input,
) {
  final ranked = MemoryRecommendationEngine.selectSmartPushCandidates(
    notes: input.notes,
    now: input.now,
    currentLocation: input.currentLocation,
    currentLatitude: input.currentLatitude,
    currentLongitude: input.currentLongitude,
    currentPoiName: input.currentPoiName,
    currentWeather: input.currentWeather,
    filterSettings: input.filterSettings,
    contentTypeScores: input.contentTypeScores,
    ledgerSnapshot: input.ledgerSnapshot,
    strictExcludedIds: input.strictExcludedIds,
    recentlyPushedIds: input.recentlyPushedIds,
    plannedRecentTags: input.plannedRecentTags,
    plannedRecentSources: input.plannedRecentSources,
    plannedRecentTypes: input.plannedRecentTypes,
    minGateScore: input.minGateScore,
    random: input.randomSeed != null ? Random(input.randomSeed) : Random(),
  );
  return ranked.isEmpty ? null : ranked.first;
}

/// 首页回忆卡组与智能推送统一四阶段纯端侧推荐引擎（V2）。
///
/// 流水线：
/// 1. Stage 1 — 多路召回（修复天气规范分组、`sameTimeOfDay` 1440 分钟跨午夜、
///    双端统一 `monthAgoToday` 跨年排除与小库/14天故地重游保护、GPS `<=500m`/同 POI
///    精确故地重游、分层长尾随机池替代 `.take(5)`、纯新手 `<7天` 零空态兜底）。
/// 2. Stage 2 — 可见性与自定义过滤（回收站/隐藏标签/标签与天气筛选）。
/// 3. Stage 3 — 6 维白盒打分（AnchorBase + SynergyBonus + Quality + Nostalgia/DustOff
///    + OnlineAffinity - UnifiedCrossSurfaceFatigue + DeterministicExploreNoise）。
/// 4. Stage 4 — 场景化重排（HomeDeck 贪心 MMR 多样性重排 + 长尾探索槽；
///    SmartPush 跨日防重复与标尺兼容门控）。
class MemoryRecommendationEngine {
  static const int smallDbMinNotesForLocationPromotion = 20;
  static const int minNoteAgeDaysForLocationPromotion = 14;
  static const int cappedLocationPriority = 50;
  static const double habitualDistrictShareThreshold = 0.35;
  static const double habitualPreciseGeoShareThreshold = 0.30;
  static const int minLocationNotesForHabitualCheck = 5;
  static const int revisitAbsenceWindowDays = 14;
  static const int yearAgoPriority = 100;
  static const int preciseGeoPriority = 78;
  static const int monthAgoPriority = 70;
  static const int weekAgoPriority = 55;
  static const int smartPushSameTimePriority = 42;
  static const int sameWeatherPriority = 40;
  static const int homeRandomMemoryPriority = 35;
  static const int smartPushRandomMemoryPriority = 36;
  static const int homeSameTimePriority = 20;
  static const int recentFallbackPriority = 15;
  static const double preciseGeoRadiusMeters = 500.0;
  static const int sameTimeWindowMinutes = 45;
  static const int homeDeckMaxCards = 40;
  static const int homeRerankPool = 90;
  static const int maxChannelCandidates = 160;

  /// 将天气 key 或多语言文案映射至规范 5 大天气分组：
  /// `clear` / `cloudy` / `rain` / `snow` / `fog`。
  ///
  /// 复用 [smart_push_computation.dart] 中的单源实现，避免双端逻辑漂移。
  static String? canonicalWeatherGroup(String? rawWeather) =>
      spc.canonicalWeatherGroup(rawWeather);

  /// 1440 分钟环形差值（修复 `23:45` 与 `00:15` 跨午夜漏召回）。
  static int circularMinuteDiff(int m1, int m2) =>
      spc.circularMinuteDiff(m1, m2);

  /// Haversine 球面距离（米），用于 `<= 500m` 精确故地重游匹配。
  static double haversineDistanceMeters(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const earthRadiusMeters = 6371000.0;
    final dLat = _degToRad(lat2 - lat1);
    final dLon = _degToRad(lon2 - lon1);
    final a = sin(dLat / 2) * sin(dLat / 2) +
        cos(_degToRad(lat1)) *
            cos(_degToRad(lat2)) *
            sin(dLon / 2) *
            sin(dLon / 2);
    final c = 2 * atan2(sqrt(a), sqrt(max(0.0, 1.0 - a)));
    return earthRadiusMeters * c;
  }

  static double _degToRad(double deg) => deg * (pi / 180.0);

  /// 首页回忆卡组选拔 + Stage-4 贪心 MMR 多样性重排。
  static List<HomeMemoryCandidate> selectHomeDeck({
    required List<Quote> notes,
    required DateTime now,
    String? currentLocation,
    double? currentLatitude,
    double? currentLongitude,
    String? currentPoiName,
    String? currentWeather,
    SmartPushSettings? filterSettings,
    Map<String, double>? contentTypeScores,
    MemoryLedgerSnapshot ledgerSnapshot = MemoryLedgerSnapshot.empty,
    Random? random,
    int maxCards = homeDeckMaxCards,
  }) {
    final effectiveRandom = random ?? Random();
    final scored = _recallAndScore(
      notes: notes,
      now: now,
      surface: MemorySurfaceProfile.homeDeck,
      currentLocation: currentLocation,
      currentLatitude: currentLatitude,
      currentLongitude: currentLongitude,
      currentPoiName: currentPoiName,
      currentWeather: currentWeather,
      filterSettings: filterSettings,
      contentTypeScores: contentTypeScores,
      ledgerSnapshot: ledgerSnapshot,
      strictExcludedIds: const <String>{},
      recentlyPushedIds: const <String>{},
      plannedRecentTags: const <String>{},
      plannedRecentSources: const <String>{},
      plannedRecentTypes: const <String>[],
      random: effectiveRandom,
    );

    if (scored.isEmpty) return const <HomeMemoryCandidate>[];

    // 首次全空账本且仅有极少量锚点时保持干净确定性序，大池进入 Stage-4 贪心 MMR 多样性重排。
    scored.sort((a, b) {
      final scoreCmp = b.rankScore.compareTo(a.rankScore);
      if (scoreCmp != 0) return scoreCmp;
      final prioCmp = b.basePriority.compareTo(a.basePriority);
      if (prioCmp != 0) return prioCmp;
      return (b.quote.id ?? '').compareTo(a.quote.id ?? '');
    });

    final reranked = _mmrDiversityRerank(
      scored: scored,
      now: now,
      maxCards: maxCards,
    );

    return reranked
        .map((c) => c.toHomeMemoryCandidate())
        .toList(growable: false);
  }

  /// 智能推送统一候选选拔（告别通道内先随机盲抽，支持跨日多样性与标尺校准门控）。
  static List<MemoryScoredCandidate> selectSmartPushCandidates({
    required List<Quote> notes,
    required DateTime now,
    String? currentLocation,
    double? currentLatitude,
    double? currentLongitude,
    String? currentPoiName,
    String? currentWeather,
    SmartPushSettings? filterSettings,
    Map<String, double>? contentTypeScores,
    MemoryLedgerSnapshot ledgerSnapshot = MemoryLedgerSnapshot.empty,
    Set<String> strictExcludedIds = const <String>{},
    Set<String> recentlyPushedIds = const <String>{},
    Set<String> plannedRecentTags = const <String>{},
    Set<String> plannedRecentSources = const <String>{},
    List<String> plannedRecentTypes = const <String>[],
    double? minGateScore,
    Random? random,
    int limit = 16,
  }) {
    final effectiveRandom = random ?? Random();
    final scored = _recallAndScore(
      notes: notes,
      now: now,
      surface: MemorySurfaceProfile.smartPush,
      currentLocation: currentLocation,
      currentLatitude: currentLatitude,
      currentLongitude: currentLongitude,
      currentPoiName: currentPoiName,
      currentWeather: currentWeather,
      filterSettings: filterSettings,
      contentTypeScores: contentTypeScores,
      ledgerSnapshot: ledgerSnapshot,
      strictExcludedIds: strictExcludedIds,
      recentlyPushedIds: recentlyPushedIds,
      plannedRecentTags: plannedRecentTags,
      plannedRecentSources: plannedRecentSources,
      plannedRecentTypes: plannedRecentTypes,
      random: effectiveRandom,
    );

    if (scored.isEmpty) return const <MemoryScoredCandidate>[];

    final eligible = (minGateScore != null && minGateScore > 0)
        ? scored.where((c) => c.gateScore >= minGateScore).toList()
        : scored;
    if (eligible.isEmpty) return const <MemoryScoredCandidate>[];

    eligible.sort((a, b) {
      final scoreCmp = b.rankScore.compareTo(a.rankScore);
      if (scoreCmp != 0) return scoreCmp;
      final prioCmp = b.basePriority.compareTo(a.basePriority);
      if (prioCmp != 0) return prioCmp;
      return (b.quote.id ?? '').compareTo(a.quote.id ?? '');
    });

    if (eligible.length <= limit) return eligible;
    return eligible.sublist(0, limit);
  }

  static List<MemoryScoredCandidate> _recallAndScore({
    required List<Quote> notes,
    required DateTime now,
    required MemorySurfaceProfile surface,
    required String? currentLocation,
    required double? currentLatitude,
    required double? currentLongitude,
    required String? currentPoiName,
    required String? currentWeather,
    required SmartPushSettings? filterSettings,
    required Map<String, double>? contentTypeScores,
    required MemoryLedgerSnapshot ledgerSnapshot,
    required Set<String> strictExcludedIds,
    required Set<String> recentlyPushedIds,
    required Set<String> plannedRecentTags,
    required Set<String> plannedRecentSources,
    required List<String> plannedRecentTypes,
    required Random random,
  }) {
    final isPush = surface == MemorySurfaceProfile.smartPush;
    final isSmartMode =
        filterSettings == null || filterSettings.pushMode == PushMode.smart;
    final Set<PastNoteType> enabledTypes =
        (isSmartMode || filterSettings.enabledPastNoteTypes.isEmpty)
            ? PastNoteType.values.toSet()
            : filterSettings.enabledPastNoteTypes;
    final List<String> requiredTagIds =
        isSmartMode ? const <String>[] : filterSettings.filterTagIds;
    final Set<WeatherFilterType> weatherFilters =
        filterSettings?.filterWeatherTypes ?? const <WeatherFilterType>{};

    final allValidDated = <_IndexedNote>[];
    final activeDated = <_IndexedNote>[];
    for (final note in notes) {
      if (note.isDeleted) continue;
      final id = note.id;
      if (id == null || id.isEmpty) continue;
      if (note.tagIds.contains(DatabaseService.hiddenTagId)) continue;
      final date = note.tryParsedDate;
      if (date == null) continue;
      final indexed = _IndexedNote(note, date);
      allValidDated.add(indexed);
      if (!strictExcludedIds.contains(id)) {
        activeDated.add(indexed);
      }
    }

    if (activeDated.isEmpty) return const <MemoryScoredCandidate>[];

    final totalCount = allValidDated.length;
    final todayYear = now.year;
    final todayMonth = now.month;
    final todayDay = now.day;
    final nowMs = now.millisecondsSinceEpoch;
    final todayOrd = _dayOrdinal(now);
    final weekAgo = now.subtract(const Duration(days: 7));
    final currentMinutes = now.hour * 60 + now.minute;

    bool matchesTagFilter(Quote quote) {
      if (requiredTagIds.isEmpty) return true;
      return quote.tagIds.any(requiredTagIds.contains);
    }

    bool isHistorical(DateTime date) => !(date.year == todayYear &&
        date.month == todayMonth &&
        date.day == todayDay);

    final targetDistrict =
        (currentLocation != null && currentLocation.trim().isNotEmpty)
            ? spc.extractNormalizedDistrict(currentLocation)
            : null;
    final targetPoiLower =
        (currentPoiName != null && currentPoiName.trim().isNotEmpty)
            ? currentPoiName.trim().toLowerCase()
            : null;
    final hasLiveGps = currentLatitude != null &&
        currentLongitude != null &&
        currentLatitude.isFinite &&
        currentLongitude.isFinite;
    final hasLocationCriteria =
        enabledTypes.contains(PastNoteType.sameLocation) &&
            ((targetDistrict != null && targetDistrict.isNotEmpty) ||
                targetPoiLower != null ||
                hasLiveGps);

    final hasWeatherFilters = weatherFilters.isNotEmpty;
    final loweredWeatherKeywords = hasWeatherFilters
        ? <String>[
            for (final wt in weatherFilters)
              for (final kw in spc.getWeatherKeywords(wt)) kw.toLowerCase(),
          ]
        : const <String>[];
    final currentWeatherGroup =
        !hasWeatherFilters ? canonicalWeatherGroup(currentWeather) : null;
    final hasWeatherCriteria =
        enabledTypes.contains(PastNoteType.sameWeather) &&
            (hasWeatherFilters || currentWeatherGroup != null);

    // 单趟分类建立轻量索引桶（O(N)）
    final yearAgoHits = <_IndexedNote>[];
    final monthAgoHits = <_IndexedNote>[];
    final weekAgoHits = <_IndexedNote>[];
    final preciseGeoHits = <_IndexedNote>[];
    final districtHits = <_IndexedNote>[];
    final weatherHits = <_IndexedNote>[];
    final sameTimeHits = <_IndexedNote>[];
    final longTailPool = <_IndexedNote>[];
    final midAgePool = <_IndexedNote>[];
    final recentHistoricalPool = <_IndexedNote>[];

    final sevenDaysCutoff = now.subtract(const Duration(days: 7));
    final longTailCutoff = now.subtract(const Duration(days: 180));

    // 统计全部有效非未来笔记的地点分布与近期驻留情况（在排除 strictExcludedIds 之前，
    // 包含当天笔记、排除未来日期笔记、且不受标签筛选遮蔽），防止因推送去重或当天记录
    // 扭曲常驻比例与近期驻留判断。
    var totalLocationTaggedHistorical = 0;
    var districtHistoricalCount = 0;
    var hasRecentDistrictPresence = false;
    var totalGeoTaggedHistorical = 0;
    var preciseGeoHistoricalCount = 0;
    var hasRecentPreciseGeoPresence = false;
    final preciseMatchedIds = <String>{};
    final districtMatchedIds = <String>{};

    if (hasLocationCriteria) {
      for (final item in allValidDated) {
        final note = item.note;
        final d = item.date;
        if (d.isAfter(now)) continue;

        final ageDays = now.difference(d).inDays;
        final isWithinAbsenceWindow =
            ageDays >= 0 && ageDays < revisitAbsenceWindowDays;
        final notePoi = note.poiName?.trim().toLowerCase();
        final hasNotePoi = notePoi != null && notePoi.isNotEmpty;
        final hasNoteGps = note.latitude != null &&
            note.longitude != null &&
            note.latitude!.isFinite &&
            note.longitude!.isFinite;

        if (hasNotePoi || hasNoteGps) {
          totalGeoTaggedHistorical++;
          var matchedPrecise = false;
          if (targetPoiLower != null &&
              hasNotePoi &&
              notePoi == targetPoiLower) {
            matchedPrecise = true;
          }
          if (!matchedPrecise && hasLiveGps && hasNoteGps) {
            final distMeters = haversineDistanceMeters(
              currentLatitude,
              currentLongitude,
              note.latitude!,
              note.longitude!,
            );
            if (distMeters <= preciseGeoRadiusMeters) {
              matchedPrecise = true;
            }
          }
          if (matchedPrecise) {
            preciseGeoHistoricalCount++;
            preciseMatchedIds.add(note.id!);
            if (isWithinAbsenceWindow) {
              hasRecentPreciseGeoPresence = true;
            }
          }
        }

        final noteLocation = note.location?.trim();
        if (noteLocation != null && noteLocation.isNotEmpty) {
          totalLocationTaggedHistorical++;
          if (targetDistrict != null &&
              spc.extractNormalizedDistrict(noteLocation) == targetDistrict) {
            districtHistoricalCount++;
            districtMatchedIds.add(note.id!);
            if (isWithinAbsenceWindow) {
              hasRecentDistrictPresence = true;
            }
          }
        }
      }
    }

    for (final item in activeDated) {
      final note = item.note;
      final d = item.date;
      if (!isHistorical(d)) continue;

      if (!matchesTagFilter(note)) continue;

      if (enabledTypes.contains(PastNoteType.yearAgoToday) &&
          d.month == todayMonth &&
          d.day == todayDay &&
          d.year < todayYear) {
        yearAgoHits.add(item);
      }

      // 统一修复：显式排除同月跨年笔记（d.month == todayMonth）
      if (enabledTypes.contains(PastNoteType.monthAgoToday) &&
          d.day == todayDay &&
          d.month != todayMonth &&
          (d.year < todayYear ||
              (d.year == todayYear && d.month < todayMonth))) {
        monthAgoHits.add(item);
      }

      if (enabledTypes.contains(PastNoteType.weekAgoToday) &&
          d.year == weekAgo.year &&
          d.month == weekAgo.month &&
          d.day == weekAgo.day) {
        weekAgoHits.add(item);
      }

      if (hasLocationCriteria) {
        final noteId = note.id!;
        if (preciseMatchedIds.contains(noteId)) {
          preciseGeoHits.add(item);
        } else if (districtMatchedIds.contains(noteId)) {
          districtHits.add(item);
        }
      }

      if (hasWeatherCriteria) {
        final rawWeather = note.weather;
        if (rawWeather != null && rawWeather.isNotEmpty) {
          if (hasWeatherFilters) {
            final lowerW = rawWeather.toLowerCase();
            final noteGroup = canonicalWeatherGroup(rawWeather);
            final matchedFilter = loweredWeatherKeywords.any(lowerW.contains) ||
                (noteGroup != null &&
                    weatherFilters.any(
                      (wf) => _weatherFilterMatchesGroup(wf, noteGroup),
                    ));
            if (matchedFilter) {
              weatherHits.add(item);
            }
          } else if (currentWeatherGroup != null &&
              canonicalWeatherGroup(rawWeather) == currentWeatherGroup) {
            weatherHits.add(item);
          }
        }
      }

      if (isSmartMode || enabledTypes.contains(PastNoteType.randomMemory)) {
        final noteMin = d.hour * 60 + d.minute;
        if (circularMinuteDiff(currentMinutes, noteMin) <=
            sameTimeWindowMinutes) {
          sameTimeHits.add(item);
        }
      }

      if (d.isBefore(sevenDaysCutoff)) {
        if (d.isBefore(longTailCutoff)) {
          longTailPool.add(item);
        } else {
          midAgePool.add(item);
        }
      } else {
        recentHistoricalPool.add(item);
      }
    }

    // 合并多路命中并保留主原因 + 全部共鸣集合
    final recalled = <String, _RecalledNote>{};
    final surfaceSalt = isPush ? 1 : 2;

    void addHit(
      _IndexedNote item,
      HomeMemoryReason reason,
      int priority, {
      bool isPreciseGeo = false,
      int? yearsAgo,
    }) {
      final id = item.note.id!;
      final existing = recalled[id];
      if (existing == null) {
        recalled[id] = _RecalledNote(
          item: item,
          primaryReason: reason,
          basePriority: priority,
          matchedReasons: <HomeMemoryReason>{reason},
          isPreciseGeo: isPreciseGeo,
          yearsAgo: yearsAgo,
        );
      } else {
        existing.matchedReasons.add(reason);
        if (isPreciseGeo) {
          existing.isPreciseGeo = true;
        }
        if (priority > existing.basePriority) {
          existing.primaryReason = reason;
          existing.basePriority = priority;
          existing.yearsAgo = yearsAgo ?? existing.yearsAgo;
        }
      }
    }

    // 1. 那年今日
    for (final item in yearAgoHits) {
      addHit(
        item,
        HomeMemoryReason.yearAgoToday,
        yearAgoPriority,
        yearsAgo: todayYear - item.date.year,
      );
    }

    // 2. 精确故地重游（GPS <= 500m 或同 POI）
    // 常驻点（带坐标/POI 历史笔记占比 >= 30%）或近 14 天内曾在此驻留均不视为故地重游。
    final isHabitualPreciseSpot =
        totalGeoTaggedHistorical >= minLocationNotesForHabitualCheck &&
            (preciseGeoHistoricalCount / totalGeoTaggedHistorical) >=
                habitualPreciseGeoShareThreshold;
    final canEmitPreciseRevisit =
        !isHabitualPreciseSpot && !hasRecentPreciseGeoPresence;
    if (canEmitPreciseRevisit) {
      for (final item in _subsample(
        preciseGeoHits,
        maxChannelCandidates,
        todayOrd,
        surfaceSalt + 5,
      )) {
        final ageDays = now.difference(item.date).inDays;
        final canPromote = ageDays >= minNoteAgeDaysForLocationPromotion;
        addHit(
          item,
          HomeMemoryReason.sameLocation,
          canPromote ? preciseGeoPriority : cappedLocationPriority,
          isPreciseGeo: true,
        );
      }
    }

    // 3. 往月今日
    for (final item in monthAgoHits) {
      addHit(item, HomeMemoryReason.monthAgoToday, monthAgoPriority);
    }

    // 4. 行政区级故地重游（常驻区占比 >= 35% 或近 14 天曾在该区记录时直接抑制，
    //    并统一双端小库 >= 20 & 年龄 >= 14 天保护）
    final isHabitualDistrict =
        totalLocationTaggedHistorical >= minLocationNotesForHabitualCheck &&
            (districtHistoricalCount / totalLocationTaggedHistorical) >=
                habitualDistrictShareThreshold;
    final canEmitDistrictRevisit =
        !isHabitualDistrict && !hasRecentDistrictPresence;
    if (canEmitDistrictRevisit && districtHits.isNotEmpty) {
      final rawLocPriority = spc.calcLocationPriority(
        max(districtHistoricalCount, districtHits.length),
        max(totalLocationTaggedHistorical, 1),
      );
      final canDbPromote = totalCount >= smallDbMinNotesForLocationPromotion;
      for (final item in _subsample(
        districtHits,
        maxChannelCandidates,
        todayOrd,
        surfaceSalt + 10,
      )) {
        final ageDays = now.difference(item.date).inDays;
        final canPromote =
            canDbPromote && ageDays >= minNoteAgeDaysForLocationPromotion;
        final effPriority = canPromote
            ? rawLocPriority
            : min(rawLocPriority, cappedLocationPriority);
        addHit(item, HomeMemoryReason.sameLocation, effPriority);
      }
    }

    // 5. 上周今日
    for (final item in weekAgoHits) {
      addHit(item, HomeMemoryReason.weekAgoToday, weekAgoPriority);
    }

    // 6. 同样天气
    for (final item in _subsample(
      weatherHits,
      maxChannelCandidates,
      todayOrd,
      surfaceSalt + 20,
    )) {
      addHit(item, HomeMemoryReason.sameWeather, sameWeatherPriority);
    }

    // 7. 分层随机长尾回忆（告别 .take(5) 截断）
    if (enabledTypes.contains(PastNoteType.randomMemory)) {
      final sampleCap = isPush ? 50 : 70;
      final randomPriority =
          isPush ? smartPushRandomMemoryPriority : homeRandomMemoryPriority;
      var takenLongTail = 0;
      if (longTailPool.isNotEmpty) {
        final kLt = min(longTailPool.length, (sampleCap * 2) ~/ 3);
        for (final item in _sampleWithoutReplacement(
          longTailPool,
          kLt,
          random,
        )) {
          addHit(item, HomeMemoryReason.randomMemory, randomPriority);
          takenLongTail++;
        }
      }
      if (midAgePool.isNotEmpty) {
        final kMid = min(midAgePool.length, sampleCap - takenLongTail);
        if (kMid > 0) {
          for (final item in _sampleWithoutReplacement(
            midAgePool,
            kMid,
            random,
          )) {
            addHit(item, HomeMemoryReason.randomMemory, randomPriority);
          }
        }
      }
    }

    // 8. 往日此时（跨午夜 ±45 分钟）
    final sameTimePriority =
        isPush ? smartPushSameTimePriority : homeSameTimePriority;
    for (final item in _subsample(
      sameTimeHits,
      maxChannelCandidates,
      todayOrd,
      surfaceSalt + 30,
    )) {
      addHit(item, HomeMemoryReason.sameTimeOfDay, sameTimePriority);
    }

    // 9. 纯新手 <7 天兜底（仅限首页卡组；智能推送须严格遵循 >7 天历史规则，不误抢每日一言兜底或新笔记）
    if (!isPush &&
        recalled.length < 12 &&
        (isSmartMode || enabledTypes.contains(PastNoteType.randomMemory))) {
      for (final item in recentHistoricalPool) {
        if (!recalled.containsKey(item.note.id)) {
          addHit(item, HomeMemoryReason.randomMemory, recentFallbackPriority);
        }
      }
    }

    if (recalled.isEmpty) return const <MemoryScoredCandidate>[];

    // Stage 3: 6 维白盒打分
    final applyFullHomeNoise =
        !isPush && (!ledgerSnapshot.isEmpty || totalCount > 8);
    final results = <MemoryScoredCandidate>[];

    for (final rec in recalled.values) {
      final note = rec.item.note;
      final nid = note.id!;
      final reason = rec.primaryReason;
      final contentTypeKey = _reasonToContentTypeKey(reason);
      final basePriority = rec.basePriority;
      final ageDays = max(0.0, (nowMs - rec.item.epochMs) / 86400000.0);

      // 1. SynergyBonus（多维度共鸣叠加，排除 randomMemory，上限 +12）
      final nonRandomCount = rec.matchedReasons.length -
          (rec.matchedReasons.contains(HomeMemoryReason.randomMemory) ? 1 : 0);
      final synergy = min(12.0, max(0, nonRandomCount - 1) * 6.0);

      // 2. Quality（收藏 + 适读篇幅 + 元数据完整度）
      final fav = note.favoriteCount;
      final favBonus =
          fav > 0 ? 1.5 + min((log(fav + 1) / ln2) * 2.5, 8.5) : 0.0;
      final clen = note.content.trim().length;
      final double lenBias;
      if (basePriority >= HomeCardSlotDescriptor.memoryPromotionThreshold) {
        if (clen < 15) {
          lenBias = -3.0;
        } else if (clen <= 280) {
          lenBias = 2.0;
        } else if (clen <= 600) {
          lenBias = 0.0;
        } else {
          lenBias = -4.0;
        }
      } else {
        if (clen < 15) {
          lenBias = -4.0;
        } else if (clen <= 280) {
          lenBias = 6.0;
        } else if (clen <= 600) {
          lenBias = 0.0;
        } else {
          lenBias = -10.0;
        }
      }
      final hasSource = (note.sourceWork?.trim().isNotEmpty ?? false) ||
          (note.sourceAuthor?.trim().isNotEmpty ?? false);
      final hasPoi = note.poiName?.trim().isNotEmpty ?? false;
      final metaBonus = (hasSource ? 1.0 : 0.0) + (hasPoi ? 1.0 : 0.0);
      final quality = favBonus + lenBias + metaBonus;

      // 3. Nostalgia & Dust-Off Bonus
      final double ageNostalgia;
      if (ageDays <= 3.0) {
        ageNostalgia = -6.0;
      } else if (ageDays <= 14.0) {
        ageNostalgia = 0.0;
      } else if (ageDays <= 90.0) {
        ageNostalgia = 2.5;
      } else if (ageDays <= 180.0) {
        ageNostalgia = 4.5;
      } else if (ageDays <= 365.0) {
        ageNostalgia = 6.5;
      } else {
        ageNostalgia = 7.5;
      }
      final lastAnyMs = ledgerSnapshot.everSurfacedEpochMs[nid];
      final dustOff =
          (lastAnyMs == null || (nowMs - lastAnyMs) >= 90 * 86400000)
              ? 3.5
              : 0.0;
      final nostalgia = ageNostalgia + dustOff;

      // 4. Online Affinity（内容类型 + 标签偏好）
      final ctypeScore = ledgerSnapshot.contentTypeScore(
        contentTypeKey,
        externalScores: contentTypeScores,
      );
      final tagAff = ledgerSnapshot.tagAffinityScore(note.tagIds);
      final affinity = (ctypeScore - 0.5) * 14.0 + (tagAff - 0.5) * 32.0;

      // 5. Unified Cross-Surface FatiguePenalty
      var fatigue = 0.0;
      final pushRec = ledgerSnapshot.lastPushNoteEvents[nid];
      if (pushRec != null) {
        final dtHours = max(0.0, (nowMs - pushRec.epochMs) / 3600000.0);
        if (pushRec.kind == MemoryInteractionKind.pushOpen) {
          fatigue += 48.0 * exp(-dtHours / 288.0);
        } else {
          fatigue += 58.0 * exp(-dtHours / 336.0);
        }
        if (!isPush && dtHours < 168.0) {
          fatigue += 44.0 * exp(-dtHours / 168.0);
        }
      } else if (recentlyPushedIds.contains(nid)) {
        // 兼容既有 recentlyPushedNoteIds 队列，防止旧历史在账本冷启动期被重复推送
        fatigue += isPush ? 38.0 : 20.0;
      }

      final homeRec = ledgerSnapshot.lastHomeNoteEvents[nid];
      if (homeRec != null) {
        final dtHours = max(0.0, (nowMs - homeRec.epochMs) / 3600000.0);
        switch (homeRec.kind) {
          case MemoryInteractionKind.homeSkip:
            fatigue += 40.0 * exp(-dtHours / 144.0);
            break;
          case MemoryInteractionKind.homeOpen:
          case MemoryInteractionKind.homeFavorite:
            fatigue += 34.0 * exp(-dtHours / 168.0);
            break;
          default:
            fatigue += 28.0 * exp(-dtHours / 96.0);
            break;
        }
        if (isPush && dtHours < 168.0) {
          fatigue += 44.0 * exp(-dtHours / 168.0);
        }
      }

      if (isPush) {
        // SmartPush 连续同标签 / 近期标签 / 同类型 / 多日预排程防疲劳
        if (note.tagIds.isNotEmpty) {
          final activePrevTags = plannedRecentTags.isNotEmpty
              ? plannedRecentTags
              : ledgerSnapshot.lastPushTags;
          if (activePrevTags.isNotEmpty) {
            var overlap = 0;
            for (final t in note.tagIds) {
              if (activePrevTags.contains(t)) overlap++;
            }
            if (overlap > 0) {
              fatigue += 20.0 * (overlap / note.tagIds.length);
            }
          }
          var maxTagPen = 0.0;
          for (final t in note.tagIds) {
            final lastMs = ledgerSnapshot.tagLastPushEpochMs[t];
            if (lastMs != null) {
              final dtDays = max(0.0, (nowMs - lastMs) / 86400000.0);
              final pen = 11.0 * exp(-dtDays / 3.0);
              if (pen > maxTagPen) maxTagPen = pen;
            }
          }
          fatigue += maxTagPen;
        }

        final srcKey = _sourceKeyOf(note);
        if (srcKey != null && plannedRecentSources.contains(srcKey)) {
          fatigue += 18.0;
        }

        final prevType = plannedRecentTypes.isNotEmpty
            ? plannedRecentTypes.last
            : ledgerSnapshot.lastPushType;
        if (prevType == contentTypeKey) {
          fatigue += contentTypeKey == 'yearAgoToday' ? 6.0 : 9.0;
        }
        final lastTypeMs = ledgerSnapshot.typeLastPushEpochMs[contentTypeKey];
        if (lastTypeMs != null) {
          final dtDays = max(0.0, (nowMs - lastTypeMs) / 86400000.0);
          fatigue += 6.0 * exp(-dtDays / 2.5);
        }
      } else {
        // HomeDeck 温和标签近期惩罚
        if (note.tagIds.isNotEmpty) {
          var maxTagPen = 0.0;
          for (final t in note.tagIds) {
            final lastMs = ledgerSnapshot.tagLastHomeEpochMs[t];
            if (lastMs != null) {
              final dtDays = max(0.0, (nowMs - lastMs) / 86400000.0);
              final pen = 7.0 * exp(-dtDays / 2.0);
              if (pen > maxTagPen) maxTagPen = pen;
            }
          }
          fatigue += maxTagPen;
        }
      }

      // 6. 可控确定性探索扰动
      final unitNoise = _deterministicUnitNoise(todayOrd, surfaceSalt, nid);
      final double noiseAmp;
      if (isPush) {
        noiseAmp = basePriority >= 70 ? 1.2 : 3.0;
      } else if (applyFullHomeNoise) {
        noiseAmp = basePriority >= 70 ? 1.5 : 6.5;
      } else {
        noiseAmp = basePriority >= 70 ? 0.5 : 1.0;
      }
      final noise = unitNoise * noiseAmp;

      // 首页 sameTimeOfDay 保留 basePriority=20 契约同时在排序中获得合理情境加权
      final effectiveAnchor =
          (!isPush && reason == HomeMemoryReason.sameTimeOfDay)
              ? 36.0
              : basePriority.toDouble();

      final rankScore = effectiveAnchor +
          synergy +
          quality +
          nostalgia +
          affinity -
          fatigue +
          noise;

      // SmartPush 门控分严格对齐 scoreSmartPushCandidate 标尺，
      // 兼容 extraQualityFloor = 55 / 70 / 85；跨端冷却与多样性由 rankScore 承担。
      final gateScore = spc.scoreSmartPushCandidate(
        basePriority: basePriority,
        note: note,
        contentTypeScore: ctypeScore,
      );

      results.add(
        MemoryScoredCandidate(
          quote: note,
          reason: reason,
          contentTypeKey: contentTypeKey,
          basePriority: basePriority,
          rankScore: rankScore,
          gateScore: gateScore,
          matchedReasons: Set<HomeMemoryReason>.unmodifiable(
            rec.matchedReasons,
          ),
          yearsAgo: rec.yearsAgo,
          locationLabel: _resolvePlaceLabel(
            note,
            fallbackLocation: reason == HomeMemoryReason.sameLocation
                ? currentLocation
                : null,
          ),
          isPreciseGeoMatch: rec.isPreciseGeo,
        ),
      );
    }

    return results;
  }

  /// Stage 4: HomeDeck 贪心 MMR 多样性重排（O(K * M)，5000 条库 < 1ms）。
  static List<MemoryScoredCandidate> _mmrDiversityRerank({
    required List<MemoryScoredCandidate> scored,
    required DateTime now,
    required int maxCards,
  }) {
    final poolSize = min(scored.length, homeRerankPool);
    final targetK = min(poolSize, maxCards);
    if (targetK <= 1) return scored.take(targetK).toList(growable: false);

    final pool = scored.sublist(0, poolSize);
    final poolDates = <String>[];
    final poolSources = <String?>[];
    final poolTags = <Set<String>>[];
    final poolAges = <int>[];
    for (final c in pool) {
      final d = c.quote.tryParsedDate;
      poolDates.add(d != null ? _formatDateKey(d) : '');
      poolSources.add(_sourceKeyOf(c.quote));
      poolTags.add(c.quote.tagIds.where((t) => t.isNotEmpty).toSet());
      poolAges.add(d != null ? max(0, now.difference(d).inDays) : 0);
    }

    final selected = <MemoryScoredCandidate>[];
    final selDates = <String>[];
    final selSources = <String?>[];
    final selReasons = <HomeMemoryReason>[];
    final selTags = <Set<String>>[];
    final used = List<bool>.filled(poolSize, false);

    for (var pos = 0; pos < targetK; pos++) {
      var bestIdx = -1;
      var bestAdj = -1e12;
      final isLongTailSlot = pos > 0 && pos % 4 == 3;
      final lastDate = pos > 0 ? selDates.last : null;
      final lastSource = pos > 0 ? selSources.last : null;
      final lastReason = pos > 0 ? selReasons.last : null;
      final prev2SameReason =
          pos >= 2 && selReasons[pos - 1] == selReasons[pos - 2];

      final winDateStart = max(0, pos - 5);
      final winSrcStart = max(0, pos - 4);
      final winTagStart = max(0, pos - 3);

      for (var i = 0; i < poolSize; i++) {
        if (used[i]) continue;
        final c = pool[i];
        var adj = c.rankScore;

        if (pos > 0) {
          // 1. 同自然日惩罚（相邻强抑制，防旅行爆发日扎堆）
          final dKey = poolDates[i];
          if (dKey.isNotEmpty) {
            if (lastDate == dKey) {
              adj -= 44.0;
            } else {
              var sameDCount = 0;
              for (var w = winDateStart; w < pos; w++) {
                if (selDates[w] == dKey) sameDCount++;
              }
              if (sameDCount > 0) adj -= 12.0 * sameDCount;
            }
          }

          // 2. 同出处惩罚（防书摘用户连续刷到同一本书）
          final sKey = poolSources[i];
          if (sKey != null) {
            if (lastSource == sKey) {
              adj -= 44.0;
            } else {
              var sameSCount = 0;
              for (var w = winSrcStart; w < pos; w++) {
                if (selSources[w] == sKey) sameSCount++;
              }
              if (sameSCount > 0) adj -= 12.0 * sameSCount;
            }
          }

          // 3. 同命中原因惩罚（严控 3 连同原因）
          if (prev2SameReason && c.reason == lastReason) {
            adj -= 78.0;
          } else if (c.reason == lastReason) {
            adj -= 4.0;
          }

          // 4. 标签 Jaccard 重叠惩罚（最近 3 张窗口）
          final tags = poolTags[i];
          if (tags.isNotEmpty) {
            for (var w = winTagStart; w < pos; w++) {
              final prevTags = selTags[w];
              if (prevTags.isEmpty) continue;
              var inter = 0;
              for (final t in tags) {
                if (prevTags.contains(t)) inter++;
              }
              if (inter > 0) {
                final union = tags.length + prevTags.length - inter;
                adj -= 9.0 * (inter / union);
              }
            }
          }
        }

        // 5. 每 4 张插入 1 个长尾探索窗口（>= 180 天且未收藏的老笔记）
        if (isLongTailSlot &&
            poolAges[i] >= 180 &&
            c.quote.favoriteCount == 0) {
          adj += 8.0;
        }

        if (adj > bestAdj) {
          bestAdj = adj;
          bestIdx = i;
        }
      }

      if (bestIdx < 0) break;
      used[bestIdx] = true;
      selected.add(pool[bestIdx]);
      selDates.add(poolDates[bestIdx]);
      selSources.add(poolSources[bestIdx]);
      selReasons.add(pool[bestIdx].reason);
      selTags.add(poolTags[bestIdx]);
    }

    return selected;
  }

  static bool _weatherFilterMatchesGroup(
    WeatherFilterType filter,
    String canonicalGroup,
  ) {
    switch (filter) {
      case WeatherFilterType.clear:
        return canonicalGroup == 'clear';
      case WeatherFilterType.cloudy:
        return canonicalGroup == 'cloudy';
      case WeatherFilterType.rain:
        return canonicalGroup == 'rain';
      case WeatherFilterType.snow:
        return canonicalGroup == 'snow';
      case WeatherFilterType.fog:
        return canonicalGroup == 'fog';
    }
  }

  static List<_IndexedNote> _subsample(
    List<_IndexedNote> pool,
    int cap,
    int dayOrd,
    int salt,
  ) {
    final n = pool.length;
    if (n <= cap) return pool;
    final offset = (dayOrd * 31 + salt * 17) % n;
    final out = <_IndexedNote>[];
    for (var i = 0; i < cap; i++) {
      final idx = (offset + (i * n) ~/ cap) % n;
      out.add(pool[idx]);
    }
    return out;
  }

  static List<_IndexedNote> _sampleWithoutReplacement(
    List<_IndexedNote> pool,
    int k,
    Random random,
  ) {
    final n = pool.length;
    if (k >= n) return pool;
    // 部分 Fisher-Yates，O(k) 无全量拷贝大池开销
    final chosen = <_IndexedNote>[];
    final swapped = <int, int>{};
    for (var i = 0; i < k; i++) {
      final j = i + random.nextInt(n - i);
      final vi = swapped[i] ?? i;
      final vj = swapped[j] ?? j;
      chosen.add(pool[vj]);
      swapped[j] = vi;
    }
    return chosen;
  }

  static String? _sourceKeyOf(Quote quote) {
    final work = quote.sourceWork?.trim();
    if (work == null || work.isEmpty) return null;
    final author = quote.sourceAuthor?.trim() ?? '';
    return '$author::$work';
  }

  static String? _resolvePlaceLabel(Quote quote, {String? fallbackLocation}) {
    final poi = quote.poiName?.trim();
    if (poi != null && poi.isNotEmpty) return poi;
    final loc = quote.location?.trim();
    if (loc != null && loc.isNotEmpty) {
      final district = spc.extractDistrict(loc)?.trim();
      if (district != null && district.isNotEmpty) return district;
      return loc;
    }
    final fallback = fallbackLocation?.trim();
    if (fallback != null && fallback.isNotEmpty) {
      final district = spc.extractDistrict(fallback)?.trim();
      if (district != null && district.isNotEmpty) return district;
      return fallback;
    }
    return null;
  }

  static String _reasonToContentTypeKey(HomeMemoryReason reason) {
    switch (reason) {
      case HomeMemoryReason.yearAgoToday:
        return 'yearAgoToday';
      case HomeMemoryReason.monthAgoToday:
        return 'monthAgoToday';
      case HomeMemoryReason.weekAgoToday:
        return 'weekAgoToday';
      case HomeMemoryReason.sameLocation:
        return 'sameLocation';
      case HomeMemoryReason.sameWeather:
        return 'sameWeather';
      case HomeMemoryReason.sameTimeOfDay:
        return 'sameTimeOfDay';
      case HomeMemoryReason.randomMemory:
        return 'randomMemory';
      case HomeMemoryReason.notificationPush:
        return 'notificationPush';
    }
  }

  static double _deterministicUnitNoise(
    int dayOrd,
    int surfaceSalt,
    String noteId,
  ) {
    var h = 2166136261;
    for (var i = 0; i < noteId.length; i++) {
      h ^= noteId.codeUnitAt(i);
      h = (h * 16777619) & 0xFFFFFFFF;
    }
    var x =
        ((dayOrd * 2654435761) ^ (surfaceSalt * 2246822519) ^ h) & 0xFFFFFFFF;
    x = (((x >> 16) ^ x) * 0x45D9F3B) & 0xFFFFFFFF;
    x = ((x >> 16) ^ x) & 0xFFFFFFFF;
    return (x / 4294967295.0) * 2.0 - 1.0;
  }

  static int _dayOrdinal(DateTime dt) =>
      DateTime.utc(dt.year, dt.month, dt.day).millisecondsSinceEpoch ~/
      86400000;

  static String _formatDateKey(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }
}

class _IndexedNote {
  final Quote note;
  final DateTime date;
  final int epochMs;

  _IndexedNote(this.note, this.date) : epochMs = date.millisecondsSinceEpoch;
}

class _RecalledNote {
  final _IndexedNote item;
  HomeMemoryReason primaryReason;
  int basePriority;
  final Set<HomeMemoryReason> matchedReasons;
  bool isPreciseGeo;
  int? yearsAgo;

  _RecalledNote({
    required this.item,
    required this.primaryReason,
    required this.basePriority,
    required this.matchedReasons,
    required this.isPreciseGeo,
    this.yearsAgo,
  });
}
