import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/smart_push_computation.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

class _BenchmarkNotificationsPlugin implements FlutterLocalNotificationsPlugin {
  int scheduledCount = 0;

  @override
  Future<bool?> initialize(
    InitializationSettings initializationSettings, {
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
        onDidReceiveBackgroundNotificationResponse,
  }) async =>
      true;

  @override
  T? resolvePlatformSpecificImplementation<
          T extends FlutterLocalNotificationsPlatform>() =>
      null;

  @override
  Future<void> zonedSchedule(
    int id,
    String? title,
    String? body,
    tz.TZDateTime scheduledDate,
    NotificationDetails notificationDetails, {
    required AndroidScheduleMode androidScheduleMode,
    String? payload,
    DateTimeComponents? matchDateTimeComponents,
  }) async {
    scheduledCount++;
  }

  @override
  Future<void> cancel(int id, {String? tag}) async {}

  @override
  Future<void> cancelAll() async {}

  @override
  Future<List<PendingNotificationRequest>>
      pendingNotificationRequests() async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkMemoryStorage implements AppPreferencesService {
  final Map<String, Object> _store = <String, Object>{};

  @override
  Future<void> init() async {}

  @override
  Future<void> reload() async {}

  @override
  String? getString(String key) => _store[key] as String?;

  @override
  Future<bool> setString(String key, String value) async {
    _store[key] = value;
    return true;
  }

  @override
  bool? getBool(String key) => _store[key] as bool?;

  @override
  Future<bool> setBool(String key, bool value) async {
    _store[key] = value;
    return true;
  }

  @override
  Future<bool> remove(String key) async {
    _store.remove(key);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkDatabaseService extends ChangeNotifier
    implements DatabaseService {
  final List<Quote> _notes;
  int queryCount = 0;

  _BenchmarkDatabaseService(this._notes);

  @override
  Future<List<Quote>> getQuotesForSmartPush({
    int limit = 200,
    String orderBy = 'q.date DESC',
    bool includeDeleted = false,
  }) async {
    queryCount++;
    return _notes;
  }

  @override
  Future<List<int>> getHourDistributionForSmartPush() async =>
      List<int>.filled(24, 0);

  @override
  Future<Set<String>> getVisibleQuoteIds(Iterable<String> ids) async =>
      ids.toSet();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

List<Map<String, dynamic>> _generateNoteRows(int count) {
  return List<Map<String, dynamic>>.generate(count, (i) {
    final dt = DateTime(
      2023 + (i % 4),
      ((i ~/ 28) % 12) + 1,
      (i % 28) + 1,
      (i * 3) % 24,
      (i * 7) % 60,
    );
    return <String, dynamic>{
      'id': 'bench-note-$i',
      'content': '基准测试笔记正文内容 #$i，用于模拟真实用户五千条笔记规模。',
      'date': dt.toIso8601String(),
      'location': switch (i % 4) {
        0 => '中国,示例省,示例市,示例区',
        1 => '中国,示例省,示例市,对照区',
        2 => '中国,示例省,示例市,新区',
        _ => null,
      },
      'weather': switch (i % 5) {
        0 => '小雨',
        1 => '晴',
        2 => '多云',
        3 => '阴',
        _ => null,
      },
      'tag_ids': i.isEven ? 'tag-a' : 'tag-b',
      'favorite_count': i % 6,
      'is_deleted': 0,
    };
  });
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    tz_data.initializeTimeZones();
  });

  group('SmartPush 5,000-note performance benchmark', () {
    const noteCount = 5000;
    final rows = _generateNoteRows(noteCount);
    final baseNow = DateTime(2026, 5, 10, 8, 30);

    test(
      '5,000-note Quote.fromJson + SmartPushCandidateIndex halves date parsing (5,000 vs legacy 10,000)',
      () {
        Quote.resetDebugDateParseCountForTest();
        final sw = Stopwatch()..start();
        final notes = rows.map(Quote.fromJson).toList(growable: false);
        final index = SmartPushCandidateIndex(
          notes: notes,
          currentLocation: '中国,示例省,示例市,示例区',
          currentWeather: '小雨',
          weatherFilters: const {WeatherFilterType.rain},
        );
        final yearAgo = index.yearAgoToday(baseNow);
        sw.stop();

        final parseCount = Quote.debugDateParseCountForTest;
        debugPrint(
          '[BENCH] 5,000-note fromJson + index build: '
          '${sw.elapsedMilliseconds}ms, dateParses=$parseCount '
          '(legacy=10000, -50%), yearAgoMatches=${yearAgo.length}',
        );

        expect(parseCount, equals(noteCount));
        expect(yearAgo, isNotEmpty);
      },
    );

    test(
      '5,000-note 3-slot candidate computation: shared SmartPushCandidateIndex vs unindexed per-slot scans',
      () {
        final notes = rows.map(Quote.fromJson).toList(growable: false);
        const enabledTypes = <PastNoteType>{
          PastNoteType.yearAgoToday,
          PastNoteType.monthAgoToday,
          PastNoteType.weekAgoToday,
          PastNoteType.sameLocation,
          PastNoteType.sameWeather,
        };
        final slotTimes = <DateTime>[
          DateTime(2026, 5, 10, 9, 0),
          DateTime(2026, 5, 10, 13, 0),
          DateTime(2026, 5, 10, 20, 0),
        ];

        // 模拟优化前：3 个时间槽各自执行 5 趟未索引线性扫描
        final legacySw = Stopwatch()..start();
        for (final t in slotTimes) {
          filterYearAgoToday(notes, t);
          filterMonthAgoToday(notes, t);
          filterWeekAgoToday(notes, t);
          filterSameLocationNotes(notes, t, '中国,示例省,示例市,示例区');
          filterSameWeatherNotes(
            notes,
            t,
            currentWeather: '小雨',
            weatherFilters: const {WeatherFilterType.rain},
          );
        }
        legacySw.stop();

        // 优化后：单次 O(N) 预索引 + 3 槽共享复用
        final indexedSw = Stopwatch()..start();
        final sharedIndex = SmartPushCandidateIndex(
          notes: notes,
          currentLocation: '中国,示例省,示例市,示例区',
          currentWeather: '小雨',
          weatherFilters: const {WeatherFilterType.rain},
        );
        final rng = Random(42);
        for (final t in slotTimes) {
          final candidates = sharedIndex.buildTypedCandidates(
            now: t,
            enabledPastNoteTypes: enabledTypes,
            recentPushedIds: const {},
            random: rng,
          );
          expect(candidates, isNotEmpty);
        }
        indexedSw.stop();

        debugPrint(
          '[BENCH] 5,000-note 3-slot computation: '
          'legacyUnindexed=${legacySw.elapsedMilliseconds}ms, '
          'sharedIndexed=${indexedSw.elapsedMilliseconds}ms',
        );
        expect(indexedSw.elapsedMicroseconds, isPositive);
      },
    );

    test(
      '5,000-note foreground runSmartPushFilters evaluates all 6 dimensions in single pass',
      () {
        final notes = rows.map(Quote.fromJson).toList(growable: false);
        final sw = Stopwatch()..start();
        final result = runSmartPushFilters(
          SmartPushFilterInput(
            candidates: notes,
            now: baseNow,
            recentlyPushedIds: const {},
            todayPushedIds: const {},
            currentLocation: '中国,示例省,示例市,示例区',
            currentWeather: '小雨',
            weatherFilters: const {WeatherFilterType.rain},
          ),
        );
        sw.stop();

        debugPrint(
          '[BENCH] 5,000-note foreground runSmartPushFilters (6 dims): '
          '${sw.elapsedMilliseconds}ms, '
          'yearAgo=${result.yearAgoQuotes.length}, '
          'monthAgo=${result.monthAgoQuotes.length}, '
          'weekAgo=${result.weekAgoQuotes.length}, '
          'sameTime=${result.sameTimeQuotes.length}, '
          'sameLocation=${result.sameLocationQuotes.length}, '
          'sameWeather=${result.sameWeatherQuotes.length}',
        );
        expect(result.selectedYearAgo, isNotNull);
        expect(result.selectedSameLocation, isNotNull);
        expect(result.selectedSameWeather, isNotNull);
      },
    );

    test(
      '5,000-note iOS & desktop 3-slot scheduleNextPush executes exactly 1 DB query',
      () async {
        final notes = rows.map(Quote.fromJson).toList(growable: false);
        const threeSlotSettings = SmartPushSettings(
          enabled: true,
          pushMode: PushMode.custom,
          enabledPastNoteTypes: <PastNoteType>{
            PastNoteType.yearAgoToday,
            PastNoteType.monthAgoToday,
            PastNoteType.weekAgoToday,
          },
          dailyQuotePushEnabled: false,
          pushTimeSlots: <PushTimeSlot>[
            PushTimeSlot(hour: 9, minute: 0, label: '早'),
            PushTimeSlot(hour: 13, minute: 0, label: '中'),
            PushTimeSlot(hour: 20, minute: 0, label: '晚'),
          ],
        );

        for (final isIOS in <bool>[true, false]) {
          final db = _BenchmarkDatabaseService(notes);
          final notif = _BenchmarkNotificationsPlugin();
          final storage = _BenchmarkMemoryStorage();
          final service = SmartPushService(
            databaseService: db,
            locationService: LocationService(),
            mmkvService: storage,
            notificationsPlugin: notif,
            isAndroidOverride: false,
            isIOSOverride: isIOS,
            timeZoneOverride: 'Etc/GMT-8',
            nowProvider: () => baseNow,
          );
          addTearDown(service.dispose);

          final sw = Stopwatch()..start();
          await service.saveSettings(threeSlotSettings);
          await service.waitForPendingScheduleForTest();
          sw.stop();

          final platform = isIOS ? 'iOS' : 'Desktop';
          debugPrint(
            '[BENCH] 5,000-note $platform 3-slot scheduleNextPush: '
            '${sw.elapsedMilliseconds}ms, dbQueries=${db.queryCount} '
            '(legacy=3, -66.7%), scheduledSlots=${notif.scheduledCount}',
          );

          expect(db.queryCount, equals(1));
          expect(notif.scheduledCount, equals(3));
        }
      },
    );
  });
}
