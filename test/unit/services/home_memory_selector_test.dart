import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/home_card_slot.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/home_memory_selector.dart';
import 'package:thoughtecho/services/memory_recommendation_engine.dart';

Quote _makeQuote({
  required String id,
  required DateTime date,
  String content = '这是一条用于测试往日回忆筛选逻辑的标准长度示例笔记内容。',
  List<String> tagIds = const [],
  String? location,
  double? latitude,
  double? longitude,
  String? poiName,
  String? weather,
  int favoriteCount = 0,
  bool isDeleted = false,
  String? deltaContent,
}) {
  return Quote(
    id: id,
    content: content,
    date: date.toIso8601String(),
    tagIds: tagIds,
    location: location,
    latitude: latitude,
    longitude: longitude,
    poiName: poiName,
    weather: weather,
    favoriteCount: favoriteCount,
    isDeleted: isDeleted,
    deltaContent: deltaContent,
  );
}

void main() {
  final now = DateTime(2026, 6, 15, 14, 30);

  group('HomeMemorySelector priority thresholds and ordering', () {
    test(
        'assigns beatsDailyQuote >= 65 for yearAgo/monthAgo/rare sameLocation and < 64 for weekAgo/weather/random/sameTime',
        () {
      final selector = HomeMemorySelector(
        nowProvider: () => now,
        random: Random(7),
      );

      final fillerNotes = List<Quote>.generate(
        20,
        (i) => _makeQuote(
          id: 'filler-$i',
          date: DateTime(2026, 3 + (i ~/ 10), 1 + (i % 10), 9, 0),
          location: '示例省,示例市,常驻区',
          weather: 'cloudy',
        ),
      );

      final yearAgo = _makeQuote(
        id: 'year-ago',
        date: DateTime(2024, 6, 15, 9, 0),
      );
      final monthAgo = _makeQuote(
        id: 'month-ago',
        date: DateTime(2026, 5, 15, 10, 0),
      );
      final rareLocation = _makeQuote(
        id: 'rare-loc',
        date: now.subtract(const Duration(days: 45)),
        location: '示例省,示例市,远行区',
        poiName: 'MockPOI',
      );
      final weekAgo = _makeQuote(
        id: 'week-ago',
        date: DateTime(2026, 6, 8, 8, 0),
      );
      final sameWeather = _makeQuote(
        id: 'same-weather',
        date: now.subtract(const Duration(days: 25)),
        weather: 'rain',
      );
      final sameTime = _makeQuote(
        id: 'same-time',
        date: DateTime(2026, 6, 12, 14, 25),
      );

      final candidates = selector.selectCandidates(
        notes: [
          ...fillerNotes,
          yearAgo,
          monthAgo,
          rareLocation,
          weekAgo,
          sameWeather,
          sameTime,
        ],
        now: now,
        currentLocation: '示例省,示例市,远行区',
        currentWeather: 'rain',
      );

      final byId = {for (final c in candidates) c.quote.id!: c};

      expect(byId['year-ago']!.reason, HomeMemoryReason.yearAgoToday);
      expect(byId['year-ago']!.basePriority, 100);
      expect(byId['year-ago']!.yearsAgo, 2);
      expect(byId['year-ago']!.beatsDailyQuote, isTrue);

      expect(byId['rare-loc']!.reason, HomeMemoryReason.sameLocation);
      expect(byId['rare-loc']!.basePriority, 75);
      expect(byId['rare-loc']!.locationLabel, 'MockPOI');
      expect(byId['rare-loc']!.beatsDailyQuote, isTrue);

      expect(byId['month-ago']!.reason, HomeMemoryReason.monthAgoToday);
      expect(byId['month-ago']!.basePriority, 70);
      expect(byId['month-ago']!.beatsDailyQuote, isTrue);

      expect(byId['week-ago']!.reason, HomeMemoryReason.weekAgoToday);
      expect(byId['week-ago']!.basePriority, 55);
      expect(byId['week-ago']!.beatsDailyQuote, isFalse);

      expect(byId['same-weather']!.reason, HomeMemoryReason.sameWeather);
      expect(byId['same-weather']!.basePriority, 40);
      expect(byId['same-weather']!.beatsDailyQuote, isFalse);

      expect(byId['same-time']!.reason, HomeMemoryReason.sameTimeOfDay);
      expect(byId['same-time']!.basePriority, 20);
      expect(byId['same-time']!.beatsDailyQuote, isFalse);

      // 排序严格按 basePriority 降序
      expect(candidates[0].quote.id, 'year-ago');
      expect(candidates[1].quote.id, 'rare-loc');
      expect(candidates[2].quote.id, 'month-ago');
      expect(candidates[3].quote.id, 'week-ago');
    });

    test(
      'deduplicates candidates by quote.id keeping highest-priority reason',
      () {
        final selector = HomeMemorySelector(
          nowProvider: () => now,
          random: Random(1),
        );

        final dualMatch = _makeQuote(
          id: 'dual-1',
          date: DateTime(2025, 6, 15, 14, 30),
          location: '示例省,示例市,示例区',
          weather: 'sunny',
        );

        final candidates = selector.selectCandidates(
          notes: [dualMatch],
          now: now,
          currentLocation: '示例省,示例市,示例区',
          currentWeather: 'sunny',
        );

        expect(candidates, hasLength(1));
        expect(candidates.first.quote.id, 'dual-1');
        expect(candidates.first.reason, HomeMemoryReason.yearAgoToday);
        expect(candidates.first.basePriority, 100);
      },
    );
  });

  group('Audit bug fixes', () {
    test(
        'monthAgoToday excludes same-month anniversary notes even when yearAgoToday is disabled',
        () {
      final selector = HomeMemorySelector(
        nowProvider: () => now,
        random: Random(2),
      );

      final anniversaryNote = _makeQuote(
        id: 'anniversary',
        date: DateTime(2025, 6, 15, 10, 0),
      );
      final lastMonthNote = _makeQuote(
        id: 'last-month',
        date: DateTime(2026, 5, 15, 10, 0),
      );
      final previousYearOtherMonth = _makeQuote(
        id: 'prev-year-other-month',
        date: DateTime(2025, 11, 15, 10, 0),
      );

      const settings = SmartPushSettings(
        pushMode: PushMode.custom,
        enabledPastNoteTypes: {PastNoteType.monthAgoToday},
      );

      final candidates = selector.selectCandidates(
        notes: [anniversaryNote, lastMonthNote, previousYearOtherMonth],
        now: now,
        filterSettings: settings,
      );

      final ids = candidates.map((c) => c.quote.id).toSet();
      expect(ids, contains('last-month'));
      expect(ids, contains('prev-year-other-month'));
      expect(ids, isNot(contains('anniversary')));
    });

    test(
        'caps sameLocation basePriority at 50 when total notes < 20 (small-DB guard)',
        () {
      final selector = HomeMemorySelector(
        nowProvider: () => now,
        random: Random(3),
      );

      final notes = <Quote>[
        for (var i = 0; i < 18; i++)
          _makeQuote(
            id: 'other-$i',
            date: now.subtract(Duration(days: 30 + i)),
            location: '示例省,示例市,常驻区',
          ),
        _makeQuote(
          id: 'rare-small-db',
          date: now.subtract(const Duration(days: 40)),
          location: '示例省,示例市,远行区',
        ),
      ];

      final candidates = selector.selectCandidates(
        notes: notes,
        now: now,
        currentLocation: '示例省,示例市,远行区',
        filterSettings: const SmartPushSettings(
          pushMode: PushMode.custom,
          enabledPastNoteTypes: {PastNoteType.sameLocation},
        ),
      );

      expect(candidates, hasLength(1));
      expect(candidates.first.reason, HomeMemoryReason.sameLocation);
      expect(candidates.first.basePriority, 50);
      expect(candidates.first.beatsDailyQuote, isFalse);
    });

    test(
        'suppresses sameLocation when user was recently present (<14 days) in that district, but promotes after >=14 days absence',
        () {
      final selector = HomeMemorySelector(
        nowProvider: () => now,
        random: Random(4),
      );

      final baseNotes = <Quote>[
        for (var i = 0; i < 25; i++)
          _makeQuote(
            id: 'other-$i',
            date: now.subtract(Duration(days: 30 + i)),
            location: 'State X,City X,District A',
          ),
        _makeQuote(
          id: 'old-loc',
          date: now.subtract(const Duration(days: 14)),
          location: 'State X,City X,Harbor District',
        ),
      ];

      // 存在 13 天前同区记录 -> 视为尚未离开，整体抑制故地重游
      final withRecentPresence = <Quote>[
        ...baseNotes,
        _makeQuote(
          id: 'recent-loc',
          date: now.subtract(const Duration(days: 13)),
          location: 'State X,City X,Harbor District',
        ),
      ];

      final suppressed = selector.selectCandidates(
        notes: withRecentPresence,
        now: now,
        currentLocation: 'State X,City X,Harbor District',
        filterSettings: const SmartPushSettings(
          pushMode: PushMode.custom,
          enabledPastNoteTypes: {PastNoteType.sameLocation},
        ),
      );
      expect(
        suppressed.where((c) => c.reason == HomeMemoryReason.sameLocation),
        isEmpty,
      );

      // 离开满 14 天且属于稀少地点 -> 正常触发故地重游并晋升 75
      final eligible = selector.selectCandidates(
        notes: baseNotes,
        now: now,
        currentLocation: 'State X,City X,Harbor District',
        filterSettings: const SmartPushSettings(
          pushMode: PushMode.custom,
          enabledPastNoteTypes: {PastNoteType.sameLocation},
        ),
      );
      final byId = {for (final c in eligible) c.quote.id!: c};
      expect(byId['old-loc']!.reason, HomeMemoryReason.sameLocation);
      expect(byId['old-loc']!.basePriority, 75);
      expect(byId['old-loc']!.beatsDailyQuote, isTrue);
    });

    test(
        'does not trigger sameLocation in habitual home district or habitual GPS base, while triggering for rarely-visited absent location',
        () {
      final selector = HomeMemorySelector(
        nowProvider: () => now,
        random: Random(11),
      );

      final notes = <Quote>[
        // 18 条常驻家/日常区笔记（即使都超过 20 天前，占比仍高达 90%）
        for (var i = 0; i < 18; i++)
          _makeQuote(
            id: 'home-$i',
            date: now.subtract(Duration(days: 20 + i)),
            location: 'State X,City X,District A',
            latitude: 31.1000,
            longitude: 121.1000,
            poiName: 'Home Base',
          ),
        // 2 条稀少且久未造访的地点笔记（Harbor Park，45 天前）
        _makeQuote(
          id: 'harbor-1',
          date: now.subtract(const Duration(days: 45)),
          location: 'State X,City X,Harbor District',
          latitude: 31.3500,
          longitude: 121.4500,
          poiName: 'Harbor Park',
        ),
        _makeQuote(
          id: 'harbor-2',
          date: now.subtract(const Duration(days: 80)),
          location: 'State X,City X,Harbor District',
          latitude: 31.3501,
          longitude: 121.4501,
          poiName: 'Harbor Park',
        ),
      ];

      // 在常驻区 + 常驻 GPS 坐标下，不应触发任何 sameLocation「故地重游」（精确点位对照）
      final atHome = selector.selectCandidates(
        notes: notes,
        now: now,
        currentLocation: 'State X,City X,District A',
        currentLatitude: 31.1000,
        currentLongitude: 121.1000,
        currentPoiName: 'Home Base',
      );
      expect(
        atHome.where((c) => c.reason == HomeMemoryReason.sameLocation),
        isEmpty,
      );

      // 仅提供行政区（无 GPS/POI），且仅启用 sameLocation，直接验证 isHabitualDistrict 过滤生效
      final atHomeDistrictOnly = selector.selectCandidates(
        notes: notes,
        now: now,
        currentLocation: 'State X,City X,District A',
        filterSettings: const SmartPushSettings(
          pushMode: PushMode.custom,
          enabledPastNoteTypes: {PastNoteType.sameLocation},
        ),
      );
      expect(atHomeDistrictOnly, isEmpty);

      // 回到久未造访的 Harbor Park，正常触发 sameLocation「故地重游」
      final atHarbor = selector.selectCandidates(
        notes: notes,
        now: now,
        currentLocation: 'State X,City X,Harbor District',
        currentLatitude: 31.3500,
        currentLongitude: 121.4500,
        currentPoiName: 'Harbor Park',
      );
      final harborRevisits = atHarbor
          .where((c) => c.reason == HomeMemoryReason.sameLocation)
          .toList();
      expect(harborRevisits, isNotEmpty);
      expect(
        harborRevisits.map((c) => c.quote.id),
        anyOf(contains('harbor-1'), contains('harbor-2')),
      );
      expect(harborRevisits.first.beatsDailyQuote, isTrue);
    });

    test(
        'suppresses sameLocation when a note was written today at the target place, '
        'while ignoring future-dated notes', () {
      final selector = HomeMemorySelector(
        nowProvider: () => now,
        random: Random(17),
      );

      final baseNotes = <Quote>[
        for (var i = 0; i < 20; i++)
          _makeQuote(
            id: 'other-',
            date: now.subtract(Duration(days: 20 + i)),
            location: 'State X,City X,District ',
            latitude: 30.0 + i * 0.05,
            longitude: 120.0 + i * 0.05,
            poiName: 'Spot ',
          ),
        _makeQuote(
          id: 'harbor-old',
          date: now.subtract(const Duration(days: 45)),
          location: 'State X,City X,Harbor District',
          latitude: 31.3500,
          longitude: 121.4500,
          poiName: 'Harbor Park',
        ),
      ];

      // (a) 当天在目标地点记录过笔记时，应抑制故地重游
      final withTodayNote = <Quote>[
        ...baseNotes,
        _makeQuote(
          id: 'harbor-today',
          date: now.subtract(const Duration(hours: 2)),
          location: 'State X,City X,Harbor District',
          latitude: 31.3500,
          longitude: 121.4500,
          poiName: 'Harbor Park',
        ),
      ];
      final suppressedByToday = selector.selectCandidates(
        notes: withTodayNote,
        now: now,
        currentLocation: 'State X,City X,Harbor District',
        currentLatitude: 31.3500,
        currentLongitude: 121.4500,
        currentPoiName: 'Harbor Park',
        filterSettings: const SmartPushSettings(
          pushMode: PushMode.custom,
          enabledPastNoteTypes: {PastNoteType.sameLocation},
        ),
      );
      expect(suppressedByToday, isEmpty);

      // (b) 未来日期笔记（含同日未来数小时与次日）不应误计为近期驻留
      final withFutureNotes = <Quote>[
        ...baseNotes,
        _makeQuote(
          id: 'harbor-future-hours',
          date: now.add(const Duration(hours: 2)),
          location: 'State X,City X,Harbor District',
          latitude: 31.3500,
          longitude: 121.4500,
          poiName: 'Harbor Park',
        ),
        _makeQuote(
          id: 'harbor-future-days',
          date: now.add(const Duration(days: 3)),
          location: 'State X,City X,Harbor District',
          latitude: 31.3500,
          longitude: 121.4500,
          poiName: 'Harbor Park',
        ),
      ];
      final withFutureResult = selector.selectCandidates(
        notes: withFutureNotes,
        now: now,
        currentLocation: 'State X,City X,Harbor District',
        currentLatitude: 31.3500,
        currentLongitude: 121.4500,
        currentPoiName: 'Harbor Park',
        filterSettings: const SmartPushSettings(
          pushMode: PushMode.custom,
          enabledPastNoteTypes: {PastNoteType.sameLocation},
        ),
      );
      expect(withFutureResult.map((c) => c.quote.id), equals(['harbor-old']));
    });

    test(
        'computes habitual share and recent presence before applying strictExcludedIds',
        () {
      // 5 条带坐标/POI 的历史笔记中 2 条位于 Spot A（占比 40% >= 30% 常驻阈值）。
      // 若把其中 1 条放入 strictExcludedIds，统计仍应基于全量有效笔记保持 40%，
      // 绝不因排除而跌至 25% 导致另一条误触故地重游。
      final habitualNotes = <Quote>[
        _makeQuote(
          id: 'spot-a-1',
          date: now.subtract(const Duration(days: 40)),
          location: 'State X,City X,District A',
          latitude: 31.1000,
          longitude: 121.1000,
          poiName: 'Spot A',
        ),
        _makeQuote(
          id: 'spot-a-2',
          date: now.subtract(const Duration(days: 60)),
          location: 'State X,City X,District A',
          latitude: 31.1000,
          longitude: 121.1000,
          poiName: 'Spot A',
        ),
        for (var i = 0; i < 3; i++)
          _makeQuote(
            id: 'other-geo-',
            date: now.subtract(Duration(days: 30 + i)),
            location: 'State X,City X,Other ',
            latitude: 32.0 + i * 0.1,
            longitude: 122.0 + i * 0.1,
            poiName: 'Other Spot ',
          ),
      ];

      final habitualResult =
          MemoryRecommendationEngine.selectSmartPushCandidates(
        notes: habitualNotes,
        now: now,
        currentLocation: 'State X,City X,District A',
        currentLatitude: 31.1000,
        currentLongitude: 121.1000,
        currentPoiName: 'Spot A',
        strictExcludedIds: const {'spot-a-1'},
        filterSettings: const SmartPushSettings(
          pushMode: PushMode.custom,
          enabledPastNoteTypes: {PastNoteType.sameLocation},
        ),
        random: Random(19),
      );
      expect(habitualResult, isEmpty);

      // 近期驻留同理：7 天前的记录即使已被推送加入 strictExcludedIds，
      // 仍应保持 14 天近期驻留抑制，不让同地更早笔记误触 sameLocation。
      final recentPresenceNotes = <Quote>[
        for (var i = 0; i < 20; i++)
          _makeQuote(
            id: 'bg-',
            date: now.subtract(Duration(days: 30 + i)),
            location: 'State X,City X,Other District ',
          ),
        _makeQuote(
          id: 'district-old',
          date: now.subtract(const Duration(days: 50)),
          location: 'State X,City X,Target District',
        ),
        _makeQuote(
          id: 'district-recent',
          date: now.subtract(const Duration(days: 7)),
          location: 'State X,City X,Target District',
        ),
      ];

      final presenceResult =
          MemoryRecommendationEngine.selectSmartPushCandidates(
        notes: recentPresenceNotes,
        now: now,
        currentLocation: 'State X,City X,Target District',
        strictExcludedIds: const {'district-recent'},
        filterSettings: const SmartPushSettings(
          pushMode: PushMode.custom,
          enabledPastNoteTypes: {PastNoteType.sameLocation},
        ),
        random: Random(23),
      );
      expect(presenceResult, isEmpty);
    });

    test(
        'applies soft length bias only to basePriority < 65 without mutating basePriority',
        () {
      expect(
        HomeMemorySelector.computeSoftLengthBias(
          basePriority: 35,
          content: '  短句  ',
        ),
        -4.0,
      );
      expect(
        HomeMemorySelector.computeSoftLengthBias(
          basePriority: 35,
          content: '这是一段恰到好处的中短篇回忆文字，适合在首页卡片上轻松读完。',
        ),
        8.0,
      );
      expect(
        HomeMemorySelector.computeSoftLengthBias(
          basePriority: 35,
          content: '文' * 350,
        ),
        0.0,
      );
      expect(
        HomeMemorySelector.computeSoftLengthBias(
          basePriority: 35,
          content: '长' * 650,
        ),
        -10.0,
      );
      // 高优先级候选不受软长度偏置惩罚
      expect(
        HomeMemorySelector.computeSoftLengthBias(
          basePriority: 70,
          content: '长' * 800,
        ),
        0.0,
      );

      final selector = HomeMemorySelector(
        nowProvider: () => now,
        random: Random(5),
      );

      final longYearAgo = _makeQuote(
        id: 'long-year-ago',
        date: DateTime(2025, 6, 15, 9, 0),
        content: '记' * 700,
      );
      final punchyRandom = _makeQuote(
        id: 'punchy-random',
        date: now.subtract(const Duration(days: 20)),
        content: '今天下午在窗边喝了杯热茶，把一直拖延的小事都理顺了。',
      );
      final tinyRandom = _makeQuote(
        id: 'tiny-random',
        date: now.subtract(const Duration(days: 21)),
        content: '打卡',
      );
      final verboseRandom = _makeQuote(
        id: 'verbose-random',
        date: now.subtract(const Duration(days: 22)),
        content: '述' * 700,
      );

      final candidates = selector.selectCandidates(
        notes: [verboseRandom, tinyRandom, punchyRandom, longYearAgo],
        now: now,
      );

      expect(candidates[0].quote.id, 'long-year-ago');
      expect(candidates[0].basePriority, 100);
      expect(candidates[1].quote.id, 'punchy-random');
      expect(candidates[1].basePriority, 35);
      expect(candidates[2].quote.id, 'tiny-random');
      expect(candidates[2].basePriority, 35);
      expect(candidates[3].quote.id, 'verbose-random');
      expect(candidates[3].basePriority, 35);
      expect(candidates[1].score, greaterThan(candidates[2].score));
      expect(candidates[2].score, greaterThan(candidates[3].score));
    });
  });

  group('Filter settings and visibility guards', () {
    test('respects custom filterTagIds and filterWeatherTypes', () {
      final selector = HomeMemorySelector(
        nowProvider: () => now,
        random: Random(6),
      );

      final matching = _makeQuote(
        id: 'match',
        date: now.subtract(const Duration(days: 20)),
        tagIds: const ['tag-reading'],
        weather: '小雨',
      );
      final wrongTag = _makeQuote(
        id: 'wrong-tag',
        date: now.subtract(const Duration(days: 20)),
        tagIds: const ['tag-work'],
        weather: '小雨',
      );
      final wrongWeather = _makeQuote(
        id: 'wrong-weather',
        date: now.subtract(const Duration(days: 20)),
        tagIds: const ['tag-reading'],
        weather: '晴',
      );

      const settings = SmartPushSettings(
        pushMode: PushMode.custom,
        enabledPastNoteTypes: {PastNoteType.sameWeather},
        filterTagIds: ['tag-reading'],
        filterWeatherTypes: {WeatherFilterType.rain},
      );

      final candidates = selector.selectCandidates(
        notes: [matching, wrongTag, wrongWeather],
        now: now,
        filterSettings: settings,
      );

      expect(candidates.map((c) => c.quote.id).toList(), ['match']);
    });

    test('excludes deleted and hidden notes from candidate selection', () {
      final selector = HomeMemorySelector(
        nowProvider: () => now,
        random: Random(8),
      );

      final deleted = _makeQuote(
        id: 'del-1',
        date: DateTime(2025, 6, 15, 9, 0),
        isDeleted: true,
      );
      final hidden = _makeQuote(
        id: 'hid-1',
        date: DateTime(2025, 6, 15, 9, 0),
        tagIds: const [DatabaseService.hiddenTagId],
      );
      final normal = _makeQuote(id: 'ok-1', date: DateTime(2025, 6, 15, 9, 0));

      final candidates = selector.selectCandidates(
        notes: [deleted, hidden, normal],
        now: now,
      );

      expect(candidates.map((c) => c.quote.id).toList(), ['ok-1']);
    });
  });

  group('Hydration and pinned note loading', () {
    test(
        'hydrateCandidate loads full deltaContent and rejects hidden or deleted notes',
        () async {
      const richDelta = '[{"insert":"带图片和格式的完整富文本\\n"}]';
      final fullQuotes = <String, Quote>{
        'q1': _makeQuote(
          id: 'q1',
          date: DateTime(2025, 6, 15, 9, 0),
          deltaContent: richDelta,
          poiName: 'MockPOI',
        ),
        'q-deleted': _makeQuote(
          id: 'q-deleted',
          date: DateTime(2025, 6, 15, 9, 0),
          isDeleted: true,
        ),
        'q-hidden': _makeQuote(
          id: 'q-hidden',
          date: DateTime(2025, 6, 15, 9, 0),
        ),
      };
      final hiddenIds = <String>{'q-hidden'};

      final selector = HomeMemorySelector(
        loadQuotes: ({int limit = 5000}) async => const [],
        loadQuoteById: (id) async => fullQuotes[id],
        isQuoteHidden: (id) async => hiddenIds.contains(id),
      );

      final lightweight = HomeMemoryCandidate(
        quote: _makeQuote(
          id: 'q1',
          date: DateTime(2025, 6, 15, 9, 0),
          deltaContent: null,
        ),
        reason: HomeMemoryReason.yearAgoToday,
        basePriority: 100,
        score: 100.0,
        yearsAgo: 1,
      );

      final hydrated = await selector.hydrateCandidate(lightweight);
      expect(hydrated, isNotNull);
      expect(hydrated!.quote.deltaContent, richDelta);
      expect(hydrated.locationLabel, 'MockPOI');

      final deletedResult = await selector.hydrateCandidate(
        lightweight.copyWith(quote: fullQuotes['q-deleted']!),
      );
      expect(deletedResult, isNull);

      final hiddenResult = await selector.hydrateCandidate(
        lightweight.copyWith(quote: fullQuotes['q-hidden']!),
      );
      expect(hiddenResult, isNull);
    });

    test(
        'loadPinnedNote returns notificationPush candidate with full deltaContent and rejects hidden/missing notes',
        () async {
      const richDelta = '[{"insert":"推送直达的完整笔记\\n"}]';
      final fullQuotes = <String, Quote>{
        'pin-1': _makeQuote(
          id: 'pin-1',
          date: DateTime(2025, 6, 15, 9, 0),
          deltaContent: richDelta,
          location: '示例省,示例市,示例区',
        ),
        'pin-hidden': _makeQuote(
          id: 'pin-hidden',
          date: DateTime(2025, 6, 15, 9, 0),
          deltaContent: richDelta,
        ),
      };

      final selector = HomeMemorySelector(
        loadQuotes: ({int limit = 5000}) async => const [],
        loadQuoteById: (id) async => fullQuotes[id],
        isQuoteHidden: (id) async => id == 'pin-hidden',
      );

      final pinned = await selector.loadPinnedNote('pin-1');
      expect(pinned, isNotNull);
      expect(pinned!.reason, HomeMemoryReason.notificationPush);
      expect(pinned.beatsDailyQuote, isTrue);
      expect(pinned.quote.deltaContent, richDelta);
      expect(pinned.locationLabel, '示例区');

      expect(await selector.loadPinnedNote('pin-hidden'), isNull);
      expect(await selector.loadPinnedNote('missing'), isNull);
      expect(await selector.loadPinnedNote('  '), isNull);
    });

    test(
        'hydrateCandidate refreshes locationLabel when poiName is edited or cleared',
        () async {
      final fullQuotes = <String, Quote>{
        'loc-edit': _makeQuote(
          id: 'loc-edit',
          date: DateTime(2025, 6, 15, 9, 0),
          poiName: 'NewMockPOI',
        ),
        'loc-clear': _makeQuote(
          id: 'loc-clear',
          date: DateTime(2025, 6, 15, 9, 0),
        ),
      };
      final selector = HomeMemorySelector(
        loadQuotes: ({int limit = 5000}) async => const [],
        loadQuoteById: (id) async => fullQuotes[id],
        isQuoteHidden: (_) async => false,
      );

      final editedCandidate = HomeMemoryCandidate(
        quote: _makeQuote(
          id: 'loc-edit',
          date: DateTime(2025, 6, 15, 9, 0),
          poiName: 'OldMockPOI',
        ),
        reason: HomeMemoryReason.yearAgoToday,
        basePriority: 100,
        score: 100,
        locationLabel: 'OldMockPOI',
      );
      final hydratedEdited = await selector.hydrateCandidate(editedCandidate);
      expect(hydratedEdited?.locationLabel, 'NewMockPOI');

      final clearedCandidate = HomeMemoryCandidate(
        quote: _makeQuote(
          id: 'loc-clear',
          date: DateTime(2025, 6, 15, 9, 0),
          poiName: 'OldMockPOI',
        ),
        reason: HomeMemoryReason.yearAgoToday,
        basePriority: 100,
        score: 100,
        locationLabel: 'OldMockPOI',
      );
      final hydratedCleared = await selector.hydrateCandidate(clearedCandidate);
      expect(hydratedCleared?.locationLabel, isNull);
    });
  });
}
