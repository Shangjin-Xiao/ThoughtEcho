import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/controllers/home_card_deck_controller.dart';
import 'package:thoughtecho/models/home_card_slot.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/home_memory_selector.dart';
import 'package:thoughtecho/utils/aptabase_helper.dart';

class _FakeMemoryStore {
  final Map<String, Quote> fullQuotes = <String, Quote>{};
  final Set<String> hiddenIds = <String>{};
  int getByIdCalls = 0;

  void put(Quote quote, {bool hidden = false}) {
    final id = quote.id!;
    fullQuotes[id] = quote;
    if (hidden) {
      hiddenIds.add(id);
    } else {
      hiddenIds.remove(id);
    }
  }

  /// 模拟 `getQuotesForSmartPush` 轻量查询：排除隐藏和已删除，且不带 `deltaContent`。
  Future<List<Quote>> loadLightweight({int limit = 5000}) async {
    return fullQuotes.values
        .where((q) => !q.isDeleted && !hiddenIds.contains(q.id))
        .map(
          (q) => Quote(
            id: q.id,
            content: q.content,
            date: q.date,
            tagIds: q.tagIds,
            location: q.location,
            poiName: q.poiName,
            weather: q.weather,
            favoriteCount: q.favoriteCount,
            isDeleted: q.isDeleted,
            lastModified: q.lastModified,
            deltaContent: null,
          ),
        )
        .take(limit)
        .toList();
  }

  Future<Quote?> loadById(String id) async {
    getByIdCalls++;
    final q = fullQuotes[id];
    if (q == null || q.isDeleted) return null;
    return q;
  }

  Future<bool> isHidden(String id) async => hiddenIds.contains(id);
}

Quote _quote({
  required String id,
  required DateTime date,
  String content = '这是一条用于测试首页卡片组控制器的中等长度笔记内容。',
  String? location,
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
    location: location,
    poiName: poiName,
    weather: weather,
    favoriteCount: favoriteCount,
    isDeleted: isDeleted,
    deltaContent: deltaContent ?? '[{"insert":"$content\\n"}]',
  );
}

void main() {
  final now = DateTime(2026, 6, 15, 14, 30);

  tearDown(() {
    AptabaseHelper.onTrackEventForTesting = null;
  });

  HomeCardDeckController buildController(
    _FakeMemoryStore store, {
    bool Function()? isMemoryEnabled,
    bool Function()? isDailyQuoteEnabled,
    int initialEpoch = 0,
  }) {
    final selector = HomeMemorySelector(
      loadQuotes: store.loadLightweight,
      loadQuoteById: store.loadById,
      isQuoteHidden: store.isHidden,
      nowProvider: () => now,
      random: Random(42),
    );
    return HomeCardDeckController(
      selector: selector,
      isMemoryCardEnabled: isMemoryEnabled ?? () => true,
      isDailyQuoteCardEnabled: isDailyQuoteEnabled ?? () => true,
      nowProvider: () => now,
      initialDatabaseMutationEpoch: initialEpoch,
    );
  }

  group('Initialization, slot priority, and nudge peek', () {
    test(
        'promotes yearAgoToday memory to index 0, hydrates deltaContent, and sets shouldPlayNudgePeek once',
        () async {
      final store = _FakeMemoryStore()
        ..put(
          _quote(
            id: 'year-1',
            date: DateTime(2025, 6, 15, 10, 0),
            deltaContent: '[{"insert":"去年今日完整富文本\\n"}]',
          ),
        );

      final controller = buildController(store);
      addTearDown(controller.dispose);

      await controller.initialize();

      expect(controller.isLoadingMemory, isFalse);
      expect(controller.visibleSlots.map((s) => s.id).toList(), [
        HomeCardSlotId.memory,
        HomeCardSlotId.dailyQuote,
      ]);
      expect(controller.activeSlotId, HomeCardSlotId.memory);
      expect(controller.activeIndex, 0);
      expect(controller.activeMemory?.quote.id, 'year-1');
      expect(
        controller.activeMemory?.quote.deltaContent,
        '[{"insert":"去年今日完整富文本\\n"}]',
      );
      expect(controller.shouldPlayNudgePeek, isTrue);

      controller.markNudgePeekPlayed();
      expect(controller.shouldPlayNudgePeek, isFalse);

      // 同一会话内再次初始化不再重复触发轻推提示
      await controller.initialize();
      expect(controller.shouldPlayNudgePeek, isFalse);
    });

    test(
      'keeps dailyQuote at index 0 when top memory is weekAgoToday (55 < 64)',
      () async {
        final store = _FakeMemoryStore()
          ..put(_quote(id: 'week-1', date: DateTime(2026, 6, 8, 10, 0)));

        final controller = buildController(store);
        addTearDown(controller.dispose);

        await controller.initialize();

        expect(controller.visibleSlots.map((s) => s.id).toList(), [
          HomeCardSlotId.dailyQuote,
          HomeCardSlotId.memory,
        ]);
        expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
        expect(controller.activeIndex, 0);
        expect(controller.shouldPlayNudgePeek, isFalse);
      },
    );

    test(
        'omits memory slot on zero notes when dailyQuote is enabled, keeps memory slot when dailyQuote is disabled',
        () async {
      final emptyStore = _FakeMemoryStore();
      var dailyQuoteEnabled = true;
      final controller = buildController(
        emptyStore,
        isDailyQuoteEnabled: () => dailyQuoteEnabled,
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      expect(controller.activeMemory, isNull);
      expect(controller.visibleSlots.map((s) => s.id).toList(), [
        HomeCardSlotId.dailyQuote,
      ]);
      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);

      dailyQuoteEnabled = false;
      controller.onSettingsChanged();
      expect(controller.visibleSlots.map((s) => s.id).toList(), [
        HomeCardSlotId.memory,
      ]);
      expect(controller.activeSlotId, HomeCardSlotId.memory);
      expect(controller.activeMemory, isNull);
    });
  });

  group('Async environment updates and location cue', () {
    _FakeMemoryStore buildStoreWithRareLocation() {
      final store = _FakeMemoryStore();
      for (var i = 0; i < 20; i++) {
        store.put(
          _quote(
            id: 'base-$i',
            date: DateTime(2026, 3 + (i ~/ 10), 1 + (i % 10), 9, 0),
            location: '示例省,示例市,常驻区',
          ),
        );
      }
      store.put(
        _quote(
          id: 'week-1',
          date: DateTime(2026, 6, 8, 9, 0),
          location: '示例省,示例市,常驻区',
        ),
      );
      store.put(
        _quote(
          id: 'rare-loc-1',
          date: now.subtract(const Duration(days: 45)),
          location: '示例省,示例市,远行区',
          poiName: 'MockPOI',
          deltaContent: '[{"insert":"故地重游完整富文本\\n"}]',
        ),
      );
      return store;
    }

    test(
        'surfaces non-preemptive pendingLocationCue when reading dailyQuote, and acceptLocationCue switches + tracks event',
        () async {
      final trackedEvents = <(String, Map<String, Object>?)>[];
      AptabaseHelper.onTrackEventForTesting = (event, props) {
        trackedEvents.add((event, props));
      };

      final store = buildStoreWithRareLocation();
      final controller = buildController(store);
      addTearDown(controller.dispose);

      await controller.initialize();
      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
      expect(controller.activeMemory?.quote.id, 'week-1');

      await controller.onEnvironmentUpdated(currentLocation: '示例省,示例市,远行区');

      // 不强行切走正在阅读的每日一言，而是产出待确认提示条
      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
      expect(controller.activeMemory?.quote.id, 'week-1');
      expect(controller.pendingLocationCue, isNotNull);
      expect(controller.pendingLocationCue!.candidate.quote.id, 'rare-loc-1');
      expect(
        controller.pendingLocationCue!.candidate.quote.deltaContent,
        '[{"insert":"故地重游完整富文本\\n"}]',
      );
      expect(controller.pendingLocationCue!.placeLabel, 'MockPOI');

      controller.acceptLocationCue();

      expect(controller.pendingLocationCue, isNull);
      expect(controller.activeSlotId, HomeCardSlotId.memory);
      expect(controller.activeMemory?.quote.id, 'rare-loc-1');
      expect(controller.visibleSlots.first.id, HomeCardSlotId.memory);
      expect(trackedEvents, hasLength(1));
      expect(trackedEvents.single.$1, 'feature_used');
      expect(
        trackedEvents.single.$2,
        equals(<String, Object>{'action': 'home_memory_revisit_cue_tap'}),
      );
    });

    test(
      'dismissLocationCue clears cue without changing active slot',
      () async {
        final store = buildStoreWithRareLocation();
        final controller = buildController(store);
        addTearDown(controller.dispose);

        await controller.initialize();
        await controller.onEnvironmentUpdated(currentLocation: '示例省,示例市,远行区');
        expect(controller.pendingLocationCue, isNotNull);

        controller.dismissLocationCue();
        expect(controller.pendingLocationCue, isNull);
        expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
      },
    );

    test(
        'keeps displayed front memory card stable on late environment updates without flickering, while refreshing pool for next cycle',
        () async {
      final store = buildStoreWithRareLocation();
      final controller = buildController(store);
      addTearDown(controller.dispose);

      await controller.initialize();
      controller.selectSlot(HomeCardSlotId.memory);
      expect(controller.activeSlotId, HomeCardSlotId.memory);
      expect(controller.activeMemory?.quote.id, 'week-1');

      final observedFrontIds = <String?>[];
      void listener() {
        observedFrontIds.add(controller.activeMemory?.quote.id);
      }

      controller.addListener(listener);
      addTearDown(() => controller.removeListener(listener));

      // 模拟冷启动后 GPS -> 逆地理编码 -> 天气接连晚到
      await controller.onEnvironmentUpdated(currentLocation: '示例省,示例市,远行区');
      await controller.onEnvironmentUpdated(
        currentLocation: '示例省,示例市,远行区',
        currentWeather: 'rain',
      );

      // 前卡已展示给用户，绝不原地覆盖闪烁
      expect(controller.pendingLocationCue, isNull);
      expect(controller.activeSlotId, HomeCardSlotId.memory);
      expect(controller.activeMemory?.quote.id, 'week-1');
      expect(observedFrontIds, isEmpty);

      // 手动切下一张时，平滑展示新进入候选池的高优故地重游回忆
      final cycled = await controller.cycleNextMemory();
      expect(cycled, isTrue);
      expect(controller.activeMemory?.quote.id, 'rare-loc-1');
      expect(
        controller.activeMemory?.quote.deltaContent,
        '[{"insert":"故地重游完整富文本\\n"}]',
      );
    });

    test(
      'does not overwrite activeMemory after user manually cycled memories',
      () async {
        final store = buildStoreWithRareLocation();
        final controller = buildController(store);
        addTearDown(controller.dispose);

        await controller.initialize();
        controller.selectSlot(HomeCardSlotId.memory);
        final cycled = await controller.cycleNextMemory();
        expect(cycled, isTrue);
        final manuallyChosenId = controller.activeMemory?.quote.id;

        await controller.onEnvironmentUpdated(currentLocation: '示例省,示例市,远行区');

        expect(controller.activeMemory?.quote.id, manuallyChosenId);
        expect(controller.pendingLocationCue, isNull);
      },
    );
  });

  group('Notification pinning, temporary override, and daily quote focus', () {
    test(
        'pins notification note with isTemporaryOverride when memory card setting is disabled, and clears override on daily quote focus',
        () async {
      final store = _FakeMemoryStore()
        ..put(
          _quote(
            id: 'pushed-note',
            date: now.subtract(const Duration(days: 10)),
            deltaContent: '[{"insert":"推送直达的完整内容\\n"}]',
          ),
        );

      final controller = buildController(
        store,
        isMemoryEnabled: () => false,
        isDailyQuoteEnabled: () => true,
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      expect(controller.visibleSlots.map((s) => s.id).toList(), [
        HomeCardSlotId.dailyQuote,
      ]);

      final ok = await controller.showPinnedNotificationNote('pushed-note');
      expect(ok, isTrue);
      expect(controller.isNotificationLocked, isTrue);
      expect(controller.activeSlotId, HomeCardSlotId.memory);
      expect(controller.activeMemory?.quote.id, 'pushed-note');
      expect(
        controller.activeMemory?.reason,
        HomeMemoryReason.notificationPush,
      );
      expect(controller.visibleSlots.first.id, HomeCardSlotId.memory);
      expect(controller.visibleSlots.first.isTemporaryOverride, isTrue);

      // 点击每日一言通知后清除临时覆盖并切回每日一言
      controller.focusDailyQuoteFromNotification();
      expect(controller.isNotificationLocked, isFalse);
      expect(controller.visibleSlots.map((s) => s.id).toList(), [
        HomeCardSlotId.dailyQuote,
      ]);
      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
    });

    test(
        'returns false without blanking state when pinned note is missing, deleted, or hidden',
        () async {
      final store = _FakeMemoryStore()
        ..put(_quote(id: 'existing-year', date: DateTime(2025, 6, 15, 9, 0)))
        ..put(
          _quote(id: 'hidden-note', date: DateTime(2025, 6, 15, 10, 0)),
          hidden: true,
        );

      final controller = buildController(store);
      addTearDown(controller.dispose);

      await controller.initialize();
      expect(controller.activeMemory?.quote.id, 'existing-year');

      expect(await controller.showPinnedNotificationNote('missing'), isFalse);
      expect(
        await controller.showPinnedNotificationNote('hidden-note'),
        isFalse,
      );

      expect(controller.isNotificationLocked, isFalse);
      expect(controller.activeMemory?.quote.id, 'existing-year');
      expect(controller.activeSlotId, HomeCardSlotId.memory);
    });
  });

  group('Circular navigation and memory cycling', () {
    test('cycles slots circularly forward and backward', () async {
      final store = _FakeMemoryStore()
        ..put(_quote(id: 'year-1', date: DateTime(2025, 6, 15, 9, 0)));

      final controller = buildController(store);
      addTearDown(controller.dispose);

      await controller.initialize();
      expect(controller.activeSlotId, HomeCardSlotId.memory);

      controller.cycleNext();
      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);

      controller.cycleNext();
      expect(controller.activeSlotId, HomeCardSlotId.memory);

      controller.cyclePrevious();
      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);

      controller.cyclePrevious();
      expect(controller.activeSlotId, HomeCardSlotId.memory);
    });

    test(
      'cycleNextMemory wraps around candidates and clears notification lock',
      () async {
        final store = _FakeMemoryStore()
          ..put(_quote(id: 'm1', date: DateTime(2025, 6, 15, 9, 0)))
          ..put(_quote(id: 'm2', date: DateTime(2026, 5, 15, 9, 0)));

        final controller = buildController(store);
        addTearDown(controller.dispose);

        await controller.initialize();
        expect(controller.hasMoreMemories, isTrue);
        expect(controller.activeMemory?.quote.id, 'm1');

        await controller.showPinnedNotificationNote('m1');
        expect(controller.isNotificationLocked, isTrue);

        final firstAdvance = await controller.cycleNextMemory();
        expect(firstAdvance, isTrue);
        expect(controller.isNotificationLocked, isFalse);
        expect(controller.activeMemory?.quote.id, 'm2');

        final secondAdvance = await controller.cycleNextMemory();
        expect(secondAdvance, isTrue);
        expect(controller.activeMemory?.quote.id, 'm1');
      },
    );
  });

  group('Database mutation sync and lifecycle safety', () {
    test(
        'skips unchanged epoch, syncs favoriteCount live, and advances when active note is deleted or hidden',
        () async {
      final store = _FakeMemoryStore()
        ..put(
          _quote(id: 'm1', date: DateTime(2025, 6, 15, 9, 0), favoriteCount: 0),
        )
        ..put(
          _quote(id: 'm2', date: DateTime(2026, 5, 15, 9, 0), favoriteCount: 2),
        );

      final controller = buildController(store, initialEpoch: 5);
      addTearDown(controller.dispose);

      await controller.initialize();
      final callsAfterInit = store.getByIdCalls;

      // 相同纪元直接跳过，不触发额外查询
      await controller.syncWithDatabaseMutation(5);
      expect(store.getByIdCalls, callsAfterInit);

      // 珍藏数增加后，新纪元实时同步到当前回忆
      store.put(
        _quote(id: 'm1', date: DateTime(2025, 6, 15, 9, 0), favoriteCount: 3),
      );
      await controller.syncWithDatabaseMutation(6);
      expect(controller.activeMemory?.quote.favoriteCount, 3);

      // 当前回忆被删除后，顺延切换到下一条候选 m2
      store.put(
        _quote(id: 'm1', date: DateTime(2025, 6, 15, 9, 0), isDeleted: true),
      );
      await controller.syncWithDatabaseMutation(7);
      expect(controller.activeMemory?.quote.id, 'm2');

      // 剩余唯一回忆被隐藏后，自动收起回忆槽位并回退到每日一言
      store.put(
        _quote(id: 'm2', date: DateTime(2026, 5, 15, 9, 0)),
        hidden: true,
      );
      await controller.syncWithDatabaseMutation(8);
      expect(controller.activeMemory, isNull);
      expect(controller.visibleSlots.map((s) => s.id).toList(), [
        HomeCardSlotId.dailyQuote,
      ]);
      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
    });

    test(
        'handles slow initialize finishing after showPinnedNotificationNote and after dispose safely',
        () async {
      final loadCompleter = Completer<List<Quote>>();
      final pinnedQuote = _quote(
        id: 'pin-fast',
        date: now.subtract(const Duration(days: 5)),
      );
      final slowQuote = _quote(
        id: 'slow-year',
        date: DateTime(2025, 6, 15, 9, 0),
      );

      final selector = HomeMemorySelector(
        loadQuotes: ({int limit = 5000}) => loadCompleter.future,
        loadQuoteById: (id) async => id == 'pin-fast' ? pinnedQuote : slowQuote,
        isQuoteHidden: (_) async => false,
        nowProvider: () => now,
      );

      final controller = HomeCardDeckController(
        selector: selector,
        isMemoryCardEnabled: () => true,
        isDailyQuoteCardEnabled: () => true,
        nowProvider: () => now,
      );

      final initFuture = controller.initialize();
      final pinnedOk = await controller.showPinnedNotificationNote('pin-fast');
      expect(pinnedOk, isTrue);

      loadCompleter.complete([slowQuote]);
      await initFuture;

      // 慢初始化不得覆盖已置顶的通知笔记
      expect(controller.activeMemory?.quote.id, 'pin-fast');
      expect(controller.isNotificationLocked, isTrue);

      controller.dispose();
      // dispose 后调用不会抛错
      await controller.syncWithDatabaseMutation(99);
      controller.onSettingsChanged();
    });

    test(
        'failed showPinnedNotificationNote during initialize does not stall loading or cancel initialize',
        () async {
      final loadCompleter = Completer<List<Quote>>();
      final slowQuote = _quote(
        id: 'slow-year',
        date: DateTime(2025, 6, 15, 9, 0),
      );

      final selector = HomeMemorySelector(
        loadQuotes: ({int limit = 5000}) => loadCompleter.future,
        loadQuoteById: (id) async => id == 'slow-year' ? slowQuote : null,
        isQuoteHidden: (_) async => false,
        nowProvider: () => now,
      );

      final controller = HomeCardDeckController(
        selector: selector,
        isMemoryCardEnabled: () => true,
        isDailyQuoteCardEnabled: () => true,
        nowProvider: () => now,
      );
      addTearDown(controller.dispose);

      final initFuture = controller.initialize();
      expect(controller.isLoadingMemory, isTrue);

      final pinnedOk = await controller.showPinnedNotificationNote(
        'missing-note',
      );
      expect(pinnedOk, isFalse);

      loadCompleter.complete([slowQuote]);
      await initFuture;

      expect(controller.isLoadingMemory, isFalse);
      expect(controller.activeMemory?.quote.id, 'slow-year');
      expect(controller.isNotificationLocked, isFalse);
    });

    test(
        'slow initialize still populates candidate pool for cycleNextMemory after notification pin',
        () async {
      final loadCompleter = Completer<List<Quote>>();
      final pinnedQuote = _quote(
        id: 'pin-1',
        date: now.subtract(const Duration(days: 5)),
      );
      final candidateQuote = _quote(
        id: 'cand-2',
        date: DateTime(2025, 6, 15, 9, 0),
      );

      final selector = HomeMemorySelector(
        loadQuotes: ({int limit = 5000}) => loadCompleter.future,
        loadQuoteById: (id) async =>
            id == 'pin-1' ? pinnedQuote : candidateQuote,
        isQuoteHidden: (_) async => false,
        nowProvider: () => now,
      );

      final controller = HomeCardDeckController(
        selector: selector,
        isMemoryCardEnabled: () => true,
        isDailyQuoteCardEnabled: () => true,
        nowProvider: () => now,
      );
      addTearDown(controller.dispose);

      final initFuture = controller.initialize();
      expect(await controller.showPinnedNotificationNote('pin-1'), isTrue);

      loadCompleter.complete([candidateQuote]);
      await initFuture;

      expect(controller.activeMemory?.quote.id, 'pin-1');
      expect(controller.isNotificationLocked, isTrue);
      expect(controller.hasMoreMemories, isTrue);

      expect(await controller.cycleNextMemory(), isTrue);
      expect(controller.activeMemory?.quote.id, 'cand-2');
      expect(controller.isNotificationLocked, isFalse);
    });

    test(
        'in-flight cycleNextMemory cannot overwrite newer showPinnedNotificationNote',
        () async {
      final cycleHydrateCompleter = Completer<Quote?>();
      final m1 = _quote(id: 'm1', date: DateTime(2025, 6, 15, 9, 0));
      final m2 = _quote(id: 'm2', date: DateTime(2026, 5, 15, 9, 0));
      final pinned = _quote(id: 'pin-override', date: DateTime(2024, 6, 15));

      var interceptM2 = false;
      final selector = HomeMemorySelector(
        loadQuotes: ({int limit = 5000}) async => [m1, m2],
        loadQuoteById: (id) async {
          if (id == 'm2' && interceptM2) return cycleHydrateCompleter.future;
          if (id == 'm1') return m1;
          if (id == 'm2') return m2;
          if (id == 'pin-override') return pinned;
          return null;
        },
        isQuoteHidden: (_) async => false,
        nowProvider: () => now,
      );

      final controller = HomeCardDeckController(
        selector: selector,
        isMemoryCardEnabled: () => true,
        isDailyQuoteCardEnabled: () => true,
        nowProvider: () => now,
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      expect(controller.activeMemory?.quote.id, 'm1');

      interceptM2 = true;
      final cycleFuture = controller.cycleNextMemory();
      expect(
        await controller.showPinnedNotificationNote('pin-override'),
        isTrue,
      );

      cycleHydrateCompleter.complete(m2);
      expect(await cycleFuture, isFalse);
      expect(controller.activeMemory?.quote.id, 'pin-override');
      expect(controller.isNotificationLocked, isTrue);
    });

    test(
      'enabling memory card via onSettingsChanged automatically loads memories',
      () async {
        final store = _FakeMemoryStore()
          ..put(_quote(id: 'year-1', date: DateTime(2025, 6, 15, 9, 0)));
        var memoryEnabled = false;

        final controller = buildController(
          store,
          isMemoryEnabled: () => memoryEnabled,
          isDailyQuoteEnabled: () => true,
        );
        addTearDown(controller.dispose);

        await controller.initialize();
        expect(controller.activeMemory, isNull);
        expect(controller.visibleSlots.map((s) => s.id).toList(), [
          HomeCardSlotId.dailyQuote,
        ]);

        memoryEnabled = true;
        controller.onSettingsChanged();
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        expect(controller.activeMemory?.quote.id, 'year-1');
        expect(controller.visibleSlots.map((s) => s.id).toList(), [
          HomeCardSlotId.memory,
          HomeCardSlotId.dailyQuote,
        ]);
      },
    );

    test(
        'recovers from zero notes on database mutation and emits onMemoryInvalidated on deletion',
        () async {
      final store = _FakeMemoryStore();
      final invalidated = <String>[];
      final selector = HomeMemorySelector(
        loadQuotes: store.loadLightweight,
        loadQuoteById: store.loadById,
        isQuoteHidden: store.isHidden,
        nowProvider: () => now,
        random: Random(42),
      );
      final controller = HomeCardDeckController(
        selector: selector,
        isMemoryCardEnabled: () => true,
        isDailyQuoteCardEnabled: () => false,
        nowProvider: () => now,
        initialDatabaseMutationEpoch: 1,
        onMemoryInvalidated: invalidated.add,
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      expect(controller.activeMemory, isNull);
      expect(controller.visibleSlots.map((s) => s.id).toList(), [
        HomeCardSlotId.memory,
      ]);

      // 恢复备份/新增过往笔记后，数据库写入纪元推进即可自动填充回忆卡
      store.put(_quote(id: 'restored-1', date: DateTime(2025, 6, 15, 9, 0)));
      await controller.syncWithDatabaseMutation(2);
      expect(controller.activeMemory?.quote.id, 'restored-1');

      // 删除当前回忆时发出失效回调，供阅读页自动关闭
      store.put(
        _quote(
          id: 'restored-1',
          date: DateTime(2025, 6, 15, 9, 0),
          isDeleted: true,
        ),
      );
      await controller.syncWithDatabaseMutation(3);
      expect(invalidated, ['restored-1']);
      expect(controller.activeMemory, isNull);
    });

    test(
      'bounds initialize retries when database mutations keep firing',
      () async {
        final store = _FakeMemoryStore()
          ..put(_quote(id: 'm1', date: DateTime(2025, 6, 15, 9, 0)));
        var loadCalls = 0;
        var nextEpoch = 2;
        late HomeCardDeckController controller;

        final selector = HomeMemorySelector(
          loadQuotes: ({int limit = 5000}) async {
            loadCalls++;
            final notes = await store.loadLightweight(limit: limit);
            unawaited(controller.syncWithDatabaseMutation(nextEpoch++));
            return notes;
          },
          loadQuoteById: store.loadById,
          isQuoteHidden: store.isHidden,
          nowProvider: () => now,
          random: Random(42),
        );
        controller = HomeCardDeckController(
          selector: selector,
          isMemoryCardEnabled: () => true,
          isDailyQuoteCardEnabled: () => true,
          nowProvider: () => now,
          initialDatabaseMutationEpoch: 1,
        );
        addTearDown(controller.dispose);

        await controller.initialize();
        // 首次加载 + 最多 1 次有界重试 = 2 次
        expect(loadCalls, 2);
        expect(controller.isLoadingMemory, isFalse);
        expect(controller.activeMemory?.quote.id, 'm1');
      },
    );

    test(
        'populates memory slot when location cue arrives during startup without stealing focus',
        () async {
      final store = _FakeMemoryStore()
        ..put(_quote(id: 'year-1', date: DateTime(2025, 6, 15, 9, 0)));
      for (var i = 0; i < 20; i++) {
        store.put(
          _quote(
            id: 'hist-$i',
            date: now.subtract(Duration(days: 30 + i)),
            location: i == 0 ? '示例省,示例市,示例区' : '示例省,示例市,其它区$i',
          ),
        );
      }

      final initLoadGate = Completer<List<Quote>>();
      var loadCall = 0;
      final selector = HomeMemorySelector(
        loadQuotes: ({int limit = 5000}) {
          loadCall++;
          if (loadCall == 1) return initLoadGate.future;
          return store.loadLightweight(limit: limit);
        },
        loadQuoteById: store.loadById,
        isQuoteHidden: store.isHidden,
        nowProvider: () => now,
        random: Random(42),
      );
      final controller = HomeCardDeckController(
        selector: selector,
        isMemoryCardEnabled: () => true,
        isDailyQuoteCardEnabled: () => true,
        nowProvider: () => now,
      );
      addTearDown(controller.dispose);

      final initFuture = controller.initialize();
      await controller.onEnvironmentUpdated(currentLocation: '示例省,示例市,示例区');
      initLoadGate.complete(await store.loadLightweight());
      await initFuture;

      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
      expect(controller.pendingLocationCue?.candidate.quote.id, 'hist-0');
      expect(controller.activeMemory, isNotNull);
      expect(controller.activeMemory?.quote.id, isNot('hist-0'));

      controller.dismissLocationCue();
      expect(controller.pendingLocationCue, isNull);
      expect(
        controller.visibleSlots.map((s) => s.id).toSet(),
        contains(HomeCardSlotId.memory),
      );
    });

    test(
      'keeps mutation validation pending when only slot focus changes',
      () async {
        final store = _FakeMemoryStore()
          ..put(_quote(id: 'year-1', date: DateTime(2025, 6, 15, 9, 0)))
          ..put(_quote(id: 'month-1', date: DateTime(2026, 5, 15, 9, 0)));
        final refreshGate = Completer<Quote?>();
        var interceptNext = false;
        final invalidated = <String>[];

        final selector = HomeMemorySelector(
          loadQuotes: store.loadLightweight,
          loadQuoteById: (id) {
            if (interceptNext && id == 'year-1') {
              interceptNext = false;
              return refreshGate.future;
            }
            return store.loadById(id);
          },
          isQuoteHidden: store.isHidden,
          nowProvider: () => now,
          random: Random(42),
        );
        final controller = HomeCardDeckController(
          selector: selector,
          isMemoryCardEnabled: () => true,
          isDailyQuoteCardEnabled: () => true,
          nowProvider: () => now,
          initialDatabaseMutationEpoch: 1,
          onMemoryInvalidated: invalidated.add,
        );
        addTearDown(controller.dispose);

        await controller.initialize();
        expect(controller.activeMemory?.quote.id, 'year-1');
        expect(controller.activeSlotId, HomeCardSlotId.memory);

        // 在删除校验异步等待期间仅切换槽位焦点，校验结果仍应落地
        interceptNext = true;
        final syncFuture = controller.syncWithDatabaseMutation(2);
        controller.selectSlot(HomeCardSlotId.dailyQuote, userInitiated: true);
        refreshGate.complete(null);
        await syncFuture;

        expect(invalidated, ['year-1']);
        expect(controller.activeMemory?.quote.id, 'month-1');
        expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
      },
    );

    test(
        'onEnvironmentUpdated refreshes active metadata in pool without re-inserting disqualified active card',
        () async {
      final store = _FakeMemoryStore()
        ..put(
          _quote(
            id: 'harbor-1',
            date: now.subtract(const Duration(days: 45)),
            location: 'State X,City X,Harbor District',
            poiName: 'Harbor Park',
          ),
        )
        ..put(
          _quote(
            id: 'other-1',
            date: now.subtract(const Duration(days: 60)),
            location: 'State X,City X,Other District',
          ),
        );
      for (var i = 0; i < 18; i++) {
        store.put(
          _quote(
            id: 'bg-',
            date: now.subtract(Duration(days: 70 + i)),
            location: 'State X,City X,District ',
          ),
        );
      }

      final selector = HomeMemorySelector(
        loadQuotes: store.loadLightweight,
        loadQuoteById: store.loadById,
        isQuoteHidden: store.isHidden,
        nowProvider: () => now,
        random: Random(42),
      );
      final controller = HomeCardDeckController(
        selector: selector,
        isMemoryCardEnabled: () => true,
        isDailyQuoteCardEnabled: () => true,
        nowProvider: () => now,
      );
      addTearDown(controller.dispose);

      await controller.initialize(
        currentLocation: 'State X,City X,Harbor District',
        currentLatitude: 31.3500,
        currentLongitude: 121.4500,
        currentPoiName: 'Harbor Park',
      );
      expect(controller.activeMemory?.quote.id, 'harbor-1');
      expect(controller.activeMemory?.reason, HomeMemoryReason.sameLocation);

      // 离开 Harbor Park：当前展示卡保持稳定（不跳闪），但候选池中的同 ID 元数据已刷新
      await controller.onEnvironmentUpdated(
        currentLocation: 'State X,City X,Away District',
        currentLatitude: 35.0,
        currentLongitude: 135.0,
        currentPoiName: 'Away Station',
        replaceSnapshot: true,
      );
      expect(controller.activeMemory?.quote.id, 'harbor-1');
      expect(controller.activeMemory?.reason, HomeMemoryReason.sameLocation);

      // 切走再切回 harbor-1 时，应使用刷新后的非 sameLocation 元数据
      HomeMemoryCandidate? returnedHarbor;
      for (var step = 0; step < 30; step++) {
        await controller.cycleNextMemory();
        if (controller.activeMemory?.quote.id == 'harbor-1') {
          returnedHarbor = controller.activeMemory;
          break;
        }
      }
      expect(returnedHarbor, isNotNull);
      expect(returnedHarbor!.reason, isNot(HomeMemoryReason.sameLocation));

      // 置顶一条今天刚写的笔记（不在历史 ranked 候选池中）：
      // 环境刷新后当前展示不跳闪，但不应将其重新插回候选池。
      store.put(
        _quote(
          id: 'pinned-today',
          date: now.subtract(const Duration(hours: 1)),
          location: 'State X,City X,Away District',
        ),
      );
      final pinnedOk = await controller.showPinnedNotificationNote(
        'pinned-today',
      );
      expect(pinnedOk, isTrue);
      expect(controller.activeMemory?.quote.id, 'pinned-today');

      await controller.onEnvironmentUpdated(
        currentLocation: 'State X,City X,Away District',
        replaceSnapshot: true,
      );
      expect(controller.activeMemory?.quote.id, 'pinned-today');

      // 切走后遍历整个候选池，不应再次循环回已不符合候选条件的 pinned-today
      final visitedIds = <String>{};
      for (var step = 0; step < 25; step++) {
        await controller.cycleNextMemory();
        final id = controller.activeMemory?.quote.id;
        if (id != null) visitedIds.add(id);
      }
      expect(visitedIds, isNot(contains('pinned-today')));
    });

    test(
        'onEnvironmentUpdated clears obsolete revisit cue without replacing displayed memory',
        () async {
      final store = _FakeMemoryStore()
        ..put(
          _quote(
            id: 'mem-a',
            date: now.subtract(const Duration(days: 365)),
            location: 'State X,City X,Alpha District',
          ),
        )
        ..put(
          _quote(
            id: 'mem-b',
            date: now.subtract(const Duration(days: 45)),
            location: 'State X,City X,Beta District',
            poiName: 'Beta Park',
          ),
        )
        ..put(
          _quote(
            id: 'mem-c',
            date: now.subtract(const Duration(days: 50)),
            location: 'State X,City X,Gamma District',
            poiName: 'Gamma Station',
          ),
        );
      for (var i = 0; i < 18; i++) {
        store.put(
          _quote(
            id: 'bg-geo-$i',
            date: now.subtract(Duration(days: 70 + i)),
            location: 'State X,City X,Other $i',
          ),
        );
      }

      final selector = HomeMemorySelector(
        loadQuotes: store.loadLightweight,
        loadQuoteById: store.loadById,
        isQuoteHidden: store.isHidden,
        nowProvider: () => now,
        random: Random(7),
      );
      final controller = HomeCardDeckController(
        selector: selector,
        isMemoryCardEnabled: () => true,
        isDailyQuoteCardEnabled: () => true,
        nowProvider: () => now,
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      expect(controller.activeMemory?.quote.id, 'mem-a');

      // 1. 切到每日一言后，到达地点 B：收到地点 B 的故地重游提示条
      controller.selectSlot(HomeCardSlotId.dailyQuote, userInitiated: true);
      await controller.onEnvironmentUpdated(
        currentLocation: 'State X,City X,Beta District',
        currentLatitude: 31.2000,
        currentLongitude: 121.4000,
        currentPoiName: 'Beta Park',
        replaceSnapshot: true,
      );
      expect(controller.pendingLocationCue?.candidate.quote.id, 'mem-b');

      // 2. 用户直接切回回忆卡查看记忆 A（未点提示条也未切换回忆）
      controller.selectSlot(HomeCardSlotId.memory, userInitiated: true);
      expect(controller.activeMemory?.quote.id, 'mem-a');
      expect(controller.pendingLocationCue?.candidate.quote.id, 'mem-b');

      // 3. 在回忆卡停留期间到达地点 C：不覆写正在展示的记忆 A，但必须清除已过期的地点 B 提示并通知监听者
      var notifyCount = 0;
      controller.addListener(() => notifyCount++);
      await controller.onEnvironmentUpdated(
        currentLocation: 'State X,City X,Gamma District',
        currentLatitude: 31.3000,
        currentLongitude: 121.5000,
        currentPoiName: 'Gamma Station',
        replaceSnapshot: true,
      );
      expect(controller.activeMemory?.quote.id, 'mem-a');
      expect(controller.pendingLocationCue, isNull);
      expect(notifyCount, greaterThan(0));

      // 4. 再切回每日一言，不应残留过期的地点 B 提示条
      controller.selectSlot(HomeCardSlotId.dailyQuote, userInitiated: true);
      expect(controller.pendingLocationCue, isNull);
    });

    test(
      'concurrent onEnvironmentUpdated during initialize does not cancel initialize or drop memory slot',
      () async {
        final store = _FakeMemoryStore()
          ..put(_quote(id: 'year-1', date: DateTime(2025, 6, 15, 9, 0)));
        for (var i = 0; i < 20; i++) {
          store.put(
            _quote(
              id: 'base-$i',
              date: now.subtract(Duration(days: 40 + i)),
              location: '示例省,示例市,常驻区',
            ),
          );
        }
        store.put(
          _quote(
            id: 'rare-loc-1',
            date: now.subtract(const Duration(days: 45)),
            location: '示例省,示例市,远行区',
            poiName: 'MockPOI',
          ),
        );

        final initLoadGate = Completer<List<Quote>>();
        var loadCall = 0;
        final selector = HomeMemorySelector(
          loadQuotes: ({int limit = 5000}) {
            loadCall++;
            if (loadCall == 1) return initLoadGate.future;
            return store.loadLightweight(limit: limit);
          },
          loadQuoteById: store.loadById,
          isQuoteHidden: store.isHidden,
          nowProvider: () => now,
          random: Random(42),
        );
        final controller = HomeCardDeckController(
          selector: selector,
          isMemoryCardEnabled: () => true,
          isDailyQuoteCardEnabled: () => true,
          nowProvider: () => now,
        );
        addTearDown(controller.dispose);

        final initFuture = controller.initialize();
        expect(controller.isLoadingMemory, isTrue);

        // 初始化尚在等待期间到达非高优地点环境更新（仅天气变化），不应作废 initialize()
        await controller.onEnvironmentUpdated(currentWeather: 'rain');
        expect(controller.isLoadingMemory, isTrue);

        initLoadGate.complete(await store.loadLightweight());
        await initFuture;

        expect(controller.isLoadingMemory, isFalse);
        expect(controller.activeMemory?.quote.id, 'year-1');
        expect(controller.activeSlotId, HomeCardSlotId.memory);
        expect(controller.shouldPlayNudgePeek, isTrue);

        // 首屏回忆落地后晚到高优地点更新，不原地覆写前卡
        await controller.onEnvironmentUpdated(
          currentLocation: '示例省,示例市,远行区',
          currentPoiName: 'MockPOI',
        );
        expect(controller.activeMemory?.quote.id, 'year-1');
      },
    );

    test(
      'backfills high-priority location memory after cycleNextMemory and deletion/hiding clear activeMemory',
      () async {
        final store = _FakeMemoryStore()
          ..put(_quote(id: 'm1', date: DateTime(2025, 6, 15, 9, 0)))
          ..put(_quote(id: 'm2', date: DateTime(2026, 5, 15, 9, 0)));

        final controller = buildController(
          store,
          isMemoryEnabled: () => true,
          isDailyQuoteEnabled: () => false,
          initialEpoch: 1,
        );
        addTearDown(controller.dispose);

        await controller.initialize();
        expect(controller.activeSlotId, HomeCardSlotId.memory);
        expect(controller.activeMemory?.quote.id, 'm1');

        // 用户手动换条至 m2
        expect(await controller.cycleNextMemory(), isTrue);
        expect(controller.activeMemory?.quote.id, 'm2');

        // m1 被删除、m2 被隐藏，数据库变更同步清空当前回忆
        store.put(
          _quote(
            id: 'm1',
            date: DateTime(2025, 6, 15, 9, 0),
            isDeleted: true,
          ),
        );
        store.put(
          _quote(id: 'm2', date: DateTime(2026, 5, 15, 9, 0)),
          hidden: true,
        );
        await controller.syncWithDatabaseMutation(2);
        expect(controller.activeMemory, isNull);
        expect(controller.activeSlotId, HomeCardSlotId.memory);

        // 后续环境更新带来新的高优地点回忆，应正常补全而不被残留标志阻断
        for (var i = 0; i < 20; i++) {
          store.put(
            _quote(
              id: 'filler-$i',
              date: now.subtract(Duration(days: 60 + i)),
              location: '示例省,示例市,常驻区',
            ),
          );
        }
        store.put(
          _quote(
            id: 'loc-recover',
            date: now.subtract(const Duration(days: 45)),
            location: '示例省,示例市,远行区',
            poiName: 'MockPOI',
          ),
        );

        await controller.onEnvironmentUpdated(
          currentLocation: '示例省,示例市,远行区',
          currentPoiName: 'MockPOI',
        );
        expect(controller.activeMemory?.quote.id, 'loc-recover');
        expect(controller.activeSlotId, HomeCardSlotId.memory);
      },
    );

    test(
      'notification lock blocks concurrent initialize and onEnvironmentUpdated, and restores cleanly on unlock',
      () async {
        final store = _FakeMemoryStore()
          ..put(
              _quote(id: 'pin-1', date: now.subtract(const Duration(days: 5))))
          ..put(_quote(id: 'year-1', date: DateTime(2025, 6, 15, 9, 0)))
          ..put(
            _quote(
              id: 'rare-loc-1',
              date: now.subtract(const Duration(days: 45)),
              location: '示例省,示例市,远行区',
              poiName: 'MockPOI',
            ),
          );
        for (var i = 0; i < 20; i++) {
          store.put(
            _quote(
              id: 'bg-$i',
              date: now.subtract(Duration(days: 70 + i)),
              location: '示例省,示例市,常驻区',
            ),
          );
        }

        final initLoadGate = Completer<List<Quote>>();
        var loadCall = 0;
        final selector = HomeMemorySelector(
          loadQuotes: ({int limit = 5000}) {
            loadCall++;
            if (loadCall == 1) return initLoadGate.future;
            return store.loadLightweight(limit: limit);
          },
          loadQuoteById: store.loadById,
          isQuoteHidden: store.isHidden,
          nowProvider: () => now,
          random: Random(42),
        );
        final controller = HomeCardDeckController(
          selector: selector,
          isMemoryCardEnabled: () => true,
          isDailyQuoteCardEnabled: () => true,
          nowProvider: () => now,
        );
        addTearDown(controller.dispose);

        final initFuture = controller.initialize();
        expect(await controller.showPinnedNotificationNote('pin-1'), isTrue);
        expect(controller.isNotificationLocked, isTrue);
        expect(controller.isLoadingMemory, isFalse);
        expect(controller.canAnimateToDailyQuoteFromNotification, isFalse);

        // 锁定期间环境更新与慢初始化均不得覆盖锁定回忆或产出提示条
        await controller.onEnvironmentUpdated(
          currentLocation: '示例省,示例市,远行区',
          currentPoiName: 'MockPOI',
        );
        initLoadGate.complete(await store.loadLightweight());
        await initFuture;

        expect(controller.activeMemory?.quote.id, 'pin-1');
        expect(controller.isNotificationLocked, isTrue);
        expect(controller.isLoadingMemory, isFalse);
        expect(controller.pendingLocationCue, isNull);

        // 解除锁定后状态与环境提示完整恢复
        controller.focusDailyQuoteFromNotification();
        expect(controller.isNotificationLocked, isFalse);
        expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
        expect(controller.canAnimateToDailyQuoteFromNotification, isFalse);

        controller.selectSlot(HomeCardSlotId.memory, userInitiated: true);
        expect(controller.canAnimateToDailyQuoteFromNotification, isTrue);

        controller.selectSlot(HomeCardSlotId.dailyQuote, userInitiated: true);
        await controller.onEnvironmentUpdated(
          currentLocation: '示例省,示例市,远行区',
          currentPoiName: 'MockPOI',
        );
        expect(controller.pendingLocationCue?.candidate.quote.id, 'rare-loc-1');
      },
    );
  });
}
