import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/controllers/home_card_deck_controller.dart';
import 'package:thoughtecho/models/home_card_slot.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/home_memory_selector.dart';
import 'package:thoughtecho/services/memory_interaction_ledger.dart';
import 'package:thoughtecho/services/memory_recommendation_engine.dart';
import 'package:thoughtecho/services/smart_push_computation.dart';

class _FakePrefsStorage extends Fake implements AppPreferencesService {
  final Map<String, String> values = <String, String>{};
  Completer<void>? reloadGate;
  Completer<void>? writeGate;

  @override
  String? getString(String key) => values[key];

  @override
  Future<bool> setString(String key, String value) async {
    if (writeGate != null) {
      await writeGate!.future;
    }
    values[key] = value;
    return true;
  }

  @override
  Future<void> reload() async {
    if (reloadGate != null) {
      await reloadGate!.future;
    }
  }
}

Quote _makeQuote({
  required String id,
  required DateTime date,
  String content = '这是一段适合在首页回忆卡与智能推送中完整阅读的示例笔记内容。',
  List<String> tagIds = const <String>[],
  int favoriteCount = 0,
  String? location,
  double? latitude,
  double? longitude,
  String? poiName,
  String? weather,
  String? sourceAuthor,
  String? sourceWork,
  String? dayPeriod,
}) {
  return Quote(
    id: id,
    content: content,
    date: date.toIso8601String(),
    tagIds: tagIds,
    favoriteCount: favoriteCount,
    location: location,
    latitude: latitude,
    longitude: longitude,
    poiName: poiName,
    weather: weather,
    sourceAuthor: sourceAuthor,
    sourceWork: sourceWork,
    dayPeriod: dayPeriod,
  );
}

void main() {
  final now = DateTime(2026, 6, 15, 20, 0);

  group('Unified Engine V2 — 4 Bug Fixes & Precise Geo Revisit', () {
    test(
        'canonical weather grouping matches drizzle, thunderstorm, and snow variants',
        () {
      expect(canonicalWeatherGroup('drizzle'), 'rain');
      expect(canonicalWeatherGroup('freezing_rain'), 'rain');
      expect(canonicalWeatherGroup('rain_shower'), 'rain');
      expect(canonicalWeatherGroup('thunderstorm'), 'rain');
      expect(canonicalWeatherGroup('thunderstorm_heavy'), 'rain');
      expect(canonicalWeatherGroup('snow_grains'), 'snow');
      expect(canonicalWeatherGroup('snow_shower'), 'snow');
      expect(canonicalWeatherGroup('partly_cloudy'), 'cloudy');

      final drizzleNote = _makeQuote(
        id: 'wx-drizzle',
        date: now.subtract(const Duration(days: 30)),
        weather: 'drizzle',
      );
      final stormNote = _makeQuote(
        id: 'wx-storm',
        date: now.subtract(const Duration(days: 40)),
        weather: 'thunderstorm_heavy',
      );
      final clearNote = _makeQuote(
        id: 'wx-clear',
        date: now.subtract(const Duration(days: 35)),
        weather: 'clear',
      );

      final deck = MemoryRecommendationEngine.selectHomeDeck(
        notes: [drizzleNote, stormNote, clearNote],
        now: now,
        currentWeather: 'thunderstorm',
        filterSettings: const SmartPushSettings(
          pushMode: PushMode.custom,
          enabledPastNoteTypes: {PastNoteType.sameWeather},
        ),
        random: Random(1),
      );
      final ids = deck.map((c) => c.quote.id).toSet();
      expect(ids, containsAll(['wx-drizzle', 'wx-storm']));
      expect(ids, isNot(contains('wx-clear')));
    });

    test(
        'circular 1440-minute wrap catches cross-midnight 23:50 <-> 00:10 memories',
        () {
      expect(circularMinuteDiff(23 * 60 + 50, 10), 20);
      expect(circularMinuteDiff(10, 23 * 60 + 50), 20);

      final midnightNow = DateTime(2026, 6, 15, 0, 10);
      final lateNote = _makeQuote(
        id: 'cross-mid-2350',
        date: DateTime(2026, 4, 2, 23, 50),
      );
      final noonNote = _makeQuote(
        id: 'noon-1200',
        date: DateTime(2026, 4, 2, 12, 0),
      );

      final ranked = MemoryRecommendationEngine.selectSmartPushCandidates(
        notes: [lateNote, noonNote],
        now: midnightNow,
        random: Random(2),
      );
      final matched = ranked.firstWhere((c) => c.quote.id == 'cross-mid-2350');
      expect(matched.reason, HomeMemoryReason.sameTimeOfDay);
    });

    test(
        'GPS <=500m Haversine and same POI promote revisit even inside frequent district',
        () {
      final frequentDistrict = '示例省,示例市,常驻区';
      final notes = <Quote>[
        for (var i = 0; i < 30; i++)
          _makeQuote(
            id: 'freq-$i',
            date: now.subtract(Duration(days: 20 + i)),
            location: frequentDistrict,
            latitude: 30.2000 + i * 0.01,
            longitude: 120.1000,
          ),
        // 距当前坐标约 120m 的老咖啡馆笔记（位于常驻区内，旧版行政区占比 >90% 会被压到 25）
        _makeQuote(
          id: 'geo-cafe',
          date: now.subtract(const Duration(days: 60)),
          location: frequentDistrict,
          latitude: 30.2505,
          longitude: 120.1505,
          poiName: '河畔旧书店',
        ),
        // 仅含坐标无地址字符串的离线笔记
        _makeQuote(
          id: 'offline-gps',
          date: now.subtract(const Duration(days: 90)),
          latitude: 30.2501,
          longitude: 120.1501,
        ),
      ];

      final dist = MemoryRecommendationEngine.haversineDistanceMeters(
        30.2500,
        120.1500,
        30.2505,
        120.1505,
      );
      expect(dist, lessThan(500.0));

      final deck = MemoryRecommendationEngine.selectHomeDeck(
        notes: notes,
        now: now,
        currentLocation: frequentDistrict,
        currentLatitude: 30.2500,
        currentLongitude: 120.1500,
        currentPoiName: '河畔旧书店',
        random: Random(3),
      );

      final geoTop = deck.firstWhere((c) => c.quote.id == 'geo-cafe');
      final offlineMatch = deck.firstWhere((c) => c.quote.id == 'offline-gps');
      expect(geoTop.reason, HomeMemoryReason.sameLocation);
      expect(
          geoTop.basePriority, MemoryRecommendationEngine.preciseGeoPriority);
      expect(geoTop.beatsDailyQuote, isTrue);
      expect(offlineMatch.reason, HomeMemoryReason.sameLocation);
      expect(offlineMatch.basePriority,
          MemoryRecommendationEngine.preciseGeoPriority);
    });

    test(
        'pure cold-start newbie (<7 days) avoids empty state without false promotion',
        () {
      final newbieNotes = <Quote>[
        for (var i = 1; i <= 5; i++)
          _makeQuote(
            id: 'newbie-$i',
            date: now.subtract(Duration(days: i)),
            location: '示例省,示例市,常驻区',
          ),
      ];

      final deck = MemoryRecommendationEngine.selectHomeDeck(
        notes: newbieNotes,
        now: now,
        random: Random(4),
      );
      expect(deck, isNotEmpty);
      expect(deck.first.beatsDailyQuote, isFalse);
      expect(deck.first.basePriority,
          lessThan(HomeCardSlotDescriptor.memoryPromotionThreshold));
    });
  });

  group('Unified Cross-Surface Ledger & Cooldown', () {
    test(
        'cross-surface cooldown prevents immediate push/home duplication and top-1 lock-in',
        () async {
      final ledger = MemoryInteractionLedger.inMemory(nowProvider: () => now);
      final notes = <Quote>[
        for (var i = 0; i < 6; i++)
          _makeQuote(
            id: 'anniv-$i',
            date: DateTime(2024 - (i % 2), 6, 15, 9 + i),
            favoriteCount: i == 0 ? 5 : 2,
            tagIds: ['tag-$i'],
          ),
      ];

      final firstDeck = MemoryRecommendationEngine.selectHomeDeck(
        notes: notes,
        now: now,
        ledgerSnapshot: ledger.snapshot(),
        random: Random(10),
      );
      final firstTopId = firstDeck.first.quote.id!;

      // 记录首页展示并跳过 + 推送发送，验证跨端冷却立即生效
      await ledger.recordHomeInteraction(
        noteId: firstTopId,
        reasonKey: 'yearAgoToday',
        kind: MemoryInteractionKind.homeSkip,
        tagIds: firstDeck.first.quote.tagIds,
        at: now,
      );

      final nextDay = now.add(const Duration(hours: 12));
      final pushRanked = MemoryRecommendationEngine.selectSmartPushCandidates(
        notes: notes,
        now: nextDay,
        ledgerSnapshot: ledger.snapshot(),
        random: Random(10),
      );
      expect(pushRanked, isNotEmpty);
      expect(pushRanked.first.quote.id, isNot(firstTopId));

      await ledger.recordPushSent(
        noteId: pushRanked.first.quote.id!,
        contentType: pushRanked.first.contentTypeKey,
        tagIds: pushRanked.first.quote.tagIds,
        at: nextDay,
      );

      final secondDeck = MemoryRecommendationEngine.selectHomeDeck(
        notes: notes,
        now: nextDay.add(const Duration(hours: 2)),
        ledgerSnapshot: ledger.snapshot(),
        random: Random(10),
      );
      expect(secondDeck.first.quote.id, isNot(firstTopId));
      expect(secondDeck.first.quote.id, isNot(pushRanked.first.quote.id));
    });

    test(
        'ring buffer enforces <= 300 entries cap and learns online tag affinity',
        () async {
      final ledger = MemoryInteractionLedger.inMemory(nowProvider: () => now);
      for (var i = 0; i < 360; i++) {
        await ledger.recordHomeInteraction(
          noteId: 'note-$i',
          reasonKey: 'randomMemory',
          kind: MemoryInteractionKind.homeImpression,
          at: now.add(Duration(seconds: i)),
        );
      }
      final snap = ledger.snapshot();
      expect(snap.lastHomeNoteEvents.length,
          lessThanOrEqualTo(MemoryInteractionLedger.maxNoteEvents));
      expect(snap.everSurfacedEpochMs.length,
          lessThanOrEqualTo(MemoryInteractionLedger.maxNoteEvents));

      // 正向交互抬升喜爱标签亲和度，负向跳过压低不感兴趣标签
      for (var i = 0; i < 5; i++) {
        await ledger.recordHomeInteraction(
          noteId: 'liked-$i',
          reasonKey: 'randomMemory',
          kind: MemoryInteractionKind.homeFavorite,
          tagIds: const ['tag-loved'],
          at: now.add(Duration(minutes: i + 10)),
        );
        await ledger.recordPushOutcome(
          noteId: 'disliked-$i',
          contentType: 'randomMemory',
          outcome: MemoryInteractionKind.pushDismiss,
          tagIds: const ['tag-bored'],
          at: now.add(Duration(minutes: i + 10)),
        );
      }
      final learned = ledger.snapshot();
      expect(
        learned.tagAffinityScore(const ['tag-loved']),
        greaterThan(learned.tagAffinityScore(const ['tag-bored'])),
      );
    });
  });

  group('Stage-4 MMR Diversity & Multi-Day SmartPush', () {
    test(
        'eliminates consecutive same-day bursts, same-book streaks, and 3-in-a-row same-reason',
        () {
      final notes = <Quote>[
        // 单日旅行爆发：10 条同一天的笔记
        for (var i = 0; i < 10; i++)
          _makeQuote(
            id: 'burst-$i',
            date: DateTime(2025, 10, 1, 9, i * 5),
            weather: 'rain',
            favoriteCount: 3,
            tagIds: const ['tag-travel'],
          ),
        // 同一本书连续 10 条高收藏摘录
        for (var i = 0; i < 10; i++)
          _makeQuote(
            id: 'bookA-$i',
            date: DateTime(2025, 8, 1 + i, 20, 0),
            sourceAuthor: '示例作者A',
            sourceWork: '示例书目A',
            favoriteCount: 4,
            tagIds: const ['tag-reading'],
          ),
        // 另一本书与多样化历史笔记
        for (var i = 0; i < 12; i++)
          _makeQuote(
            id: 'diverse-$i',
            date: DateTime(2024, 1 + (i % 12), 2 + i, 15, 0),
            sourceAuthor: i.isEven ? '示例作者B' : null,
            sourceWork: i.isEven ? '示例书目B' : null,
            weather: i % 3 == 0 ? 'rain' : 'clear',
            tagIds: ['tag-misc-${i % 4}'],
          ),
        _makeQuote(
          id: 'week-ago-1',
          date: now.subtract(const Duration(days: 7)),
          tagIds: const ['tag-weekly'],
        ),
        _makeQuote(
          id: 'month-ago-1',
          date: DateTime(2026, 5, 15, 11, 0),
          tagIds: const ['tag-monthly'],
        ),
      ];

      final deck = MemoryRecommendationEngine.selectHomeDeck(
        notes: notes,
        now: now,
        currentWeather: 'rain',
        random: Random(42),
      );
      expect(deck.length, greaterThanOrEqualTo(10));
      final top10 = deck.take(10).toList();

      var sameDayAdj = 0;
      var sameSourceAdj = 0;
      var sameReason3Streak = 0;
      for (var i = 0; i < top10.length - 1; i++) {
        final d1 = top10[i].quote.tryParsedDate!;
        final d2 = top10[i + 1].quote.tryParsedDate!;
        if (d1.year == d2.year && d1.month == d2.month && d1.day == d2.day) {
          sameDayAdj++;
        }
        final s1 = top10[i].quote.sourceWork;
        final s2 = top10[i + 1].quote.sourceWork;
        if (s1 != null && s1 == s2) {
          sameSourceAdj++;
        }
      }
      for (var i = 0; i < top10.length - 2; i++) {
        if (top10[i].reason == top10[i + 1].reason &&
            top10[i + 1].reason == top10[i + 2].reason) {
          sameReason3Streak++;
        }
      }

      expect(sameDayAdj, equals(0));
      expect(sameSourceAdj, equals(0));
      expect(sameReason3Streak, equals(0));
    });

    test(
        'HomeCardDeckController reuses mutationEpoch snapshot on environment update without duplicate DB reads',
        () async {
      var loadCount = 0;
      final notes = <Quote>[
        _makeQuote(
          id: 'n1',
          date: DateTime(2025, 6, 15, 10, 0),
          location: '示例省,示例市,示例区',
        ),
        _makeQuote(
          id: 'n2',
          date: DateTime(2025, 5, 15, 10, 0),
          weather: 'rain',
        ),
      ];
      final selector = HomeMemorySelector(
        loadQuotes: ({int limit = 5000}) async {
          loadCount++;
          return notes;
        },
        loadQuoteById: (id) async => notes.firstWhere((n) => n.id == id),
        isQuoteHidden: (_) async => false,
        nowProvider: () => now,
        random: Random(7),
      );
      final ledger = MemoryInteractionLedger.inMemory(nowProvider: () => now);
      final controller = HomeCardDeckController(
        selector: selector,
        isMemoryCardEnabled: () => true,
        isDailyQuoteCardEnabled: () => true,
        interactionLedger: ledger,
        nowProvider: () => now,
        initialDatabaseMutationEpoch: 1,
      );

      await controller.initialize();
      expect(loadCount, 1);

      // 环境到达但 mutationEpoch 未变：必须复用内存快照，不再二次查库
      await controller.onEnvironmentUpdated(
        currentLocation: '示例省,示例市,示例区',
        currentWeather: 'rain',
      );
      expect(loadCount, 1);

      controller.dispose();
    });

    test(
        'MemoryInteractionLedger keeps latest push metadata by timestamp across late writes and merges',
        () async {
      final storage = _FakePrefsStorage();
      final foreground = MemoryInteractionLedger(
        storage: storage,
        nowProvider: () => now,
      );
      final background = MemoryInteractionLedger(
        storage: storage,
        nowProvider: () => now,
      );

      final t1 = DateTime(2026, 6, 15, 9, 0);
      final t2 = DateTime(2026, 6, 15, 12, 0);

      // 先记录较新的推送（非空标签）
      await foreground.recordPushSent(
        noteId: 'n-new',
        contentType: 'yearAgoToday',
        tagIds: const <String>['tag-a'],
        at: t2,
      );
      // 迟到的旧推送记账不应覆盖较新推送的 type / tags
      await foreground.recordPushSent(
        noteId: 'n-old',
        contentType: 'sameWeather',
        tagIds: const <String>['old-tag'],
        at: t1,
      );

      final snapAfterLate = foreground.snapshot();
      expect(snapAfterLate.lastPushType, 'yearAgoToday');
      expect(snapAfterLate.lastPushTags, {'tag-a'});

      // 后台写入更新的推送（t3，空标签），前台后续写入必须按时间戳合并并保留空标签集合
      final t3 = DateTime(2026, 6, 15, 15, 0);
      await background.recordPushSent(
        noteId: 'n-newest',
        contentType: 'weekAgoToday',
        tagIds: const <String>[],
        at: t3,
      );
      await foreground.recordHomeInteraction(
        noteId: 'n-home',
        reasonKey: 'sameLocation',
        kind: MemoryInteractionKind.homeOpen,
        at: t3,
      );

      final merged = foreground.snapshot();
      expect(merged.lastPushType, 'weekAgoToday');
      expect(merged.lastPushTags, isEmpty);
    });

    test('MemoryInteractionLedger.reloadFromStorage waits for in-flight writes',
        () async {
      final storage = _FakePrefsStorage();
      final ledger = MemoryInteractionLedger(
        storage: storage,
        nowProvider: () => now,
      );

      final writeGate = Completer<void>();
      storage.writeGate = writeGate;

      final writeFuture = ledger.recordPushSent(
        noteId: 'n-inflight',
        contentType: 'yearAgoToday',
        tagIds: const <String>['tag-a'],
        at: now,
      );
      final reloadFuture = ledger.reloadFromStorage();

      // 放行在途写入后，重载必须看到已落盘的新事件而不是提前清空内存
      writeGate.complete();
      storage.writeGate = null;
      await Future.wait([writeFuture, reloadFuture]);

      final snap = ledger.snapshot();
      expect(snap.lastPushNoteEvents.containsKey('n-inflight'), isTrue);
      expect(snap.lastPushType, 'yearAgoToday');
      expect(snap.lastPushTags, {'tag-a'});
    });
  });

  group('Performance Benchmark (5,000 Notes Archive)', () {
    test(
        'P95 latency of Recall + Score + MMR Re-rank stays fast on 5,000 notes',
        () {
      final rng = Random(2026);
      const weathers = [
        'clear',
        'cloudy',
        'drizzle',
        'rain',
        'thunderstorm',
        'fog',
      ];
      final notes = List<Quote>.generate(5000, (i) {
        final ageDays = 1 + rng.nextInt(1500);
        return _makeQuote(
          id: 'perf-$i',
          date:
              now.subtract(Duration(days: ageDays, minutes: rng.nextInt(1440))),
          content: '测试长库性能基准笔记内容 $i，保持合理字数用于评估端侧延迟。',
          tagIds: ['tag-${i % 20}'],
          favoriteCount: i % 15 == 0 ? (i % 7) : 0,
          location: i % 4 == 0 ? '示例省,示例市,常驻区' : '示例省,示例市,区域${i % 6}',
          latitude: 30.2 + (i % 50) * 0.002,
          longitude: 120.1 + (i % 50) * 0.002,
          poiName: i % 10 == 0 ? '地点POI-${i % 30}' : null,
          weather: weathers[i % weathers.length],
          sourceAuthor: i % 5 == 0 ? '作者${i % 8}' : null,
          sourceWork: i % 5 == 0 ? '书目${i % 8}' : null,
        );
      });

      // Warmup
      MemoryRecommendationEngine.selectHomeDeck(
        notes: notes,
        now: now,
        currentLocation: '示例省,示例市,常驻区',
        currentLatitude: 30.202,
        currentLongitude: 120.102,
        currentWeather: 'drizzle',
        random: Random(1),
      );

      final timingsMs = <double>[];
      for (var run = 0; run < 20; run++) {
        final sw = Stopwatch()..start();
        final deck = MemoryRecommendationEngine.selectHomeDeck(
          notes: notes,
          now: now.add(Duration(days: run)),
          currentLocation: '示例省,示例市,常驻区',
          currentLatitude: 30.202,
          currentLongitude: 120.102,
          currentWeather: 'drizzle',
          random: Random(run + 10),
        );
        sw.stop();
        expect(deck, isNotEmpty);
        timingsMs.add(sw.elapsedMicroseconds / 1000.0);
      }
      timingsMs.sort();
      final p95Ms = timingsMs[((timingsMs.length * 0.95).ceil() - 1)
          .clamp(0, timingsMs.length - 1)];
      // 在常规设备与 CI 虚拟机上保证远低于单帧/卡顿上限（目标真机 < 15ms，CI 容器放宽至 < 80ms 防抖）
      expect(p95Ms, lessThan(80.0));
    });
  });
}
