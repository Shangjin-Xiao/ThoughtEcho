import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/core/config/distribution_config.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/services/api_service.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/utils/http_response.dart';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import '../../test_harness.dart';

class _ScheduledCall {
  final int id;
  final String? title;
  final String? body;
  final tz.TZDateTime scheduledDate;
  final String? payload;

  const _ScheduledCall({
    required this.id,
    required this.title,
    required this.body,
    required this.scheduledDate,
    required this.payload,
  });
}

class _ShownCall {
  final int id;
  final String? title;
  final String? body;
  final String? payload;

  const _ShownCall({
    required this.id,
    required this.title,
    required this.body,
    required this.payload,
  });
}

class _RecordingNotificationsPlugin implements FlutterLocalNotificationsPlugin {
  final DateTime Function() nowProvider;
  final List<_ScheduledCall> scheduledCalls = [];
  final Map<int, _ScheduledCall> _pendingById = <int, _ScheduledCall>{};
  final List<_ShownCall> shownCalls = [];

  _RecordingNotificationsPlugin({required this.nowProvider});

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
    final call = _ScheduledCall(
      id: id,
      title: title,
      body: body,
      scheduledDate: scheduledDate,
      payload: payload,
    );
    scheduledCalls.add(call);
    _pendingById[id] = call;
  }

  @override
  Future<void> show(
    int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails, {
    String? payload,
  }) async {
    shownCalls
        .add(_ShownCall(id: id, title: title, body: body, payload: payload));
  }

  @override
  Future<void> cancel(int id, {String? tag}) async {
    _pendingById.remove(id);
  }

  @override
  Future<void> cancelAll() async {
    _pendingById.clear();
  }

  @override
  Future<List<ActiveNotification>> getActiveNotifications() async => const [];

  @override
  Future<List<PendingNotificationRequest>> pendingNotificationRequests() async {
    final nowMs = nowProvider().millisecondsSinceEpoch;
    return [
      for (final call in _pendingById.values)
        if (call.scheduledDate.millisecondsSinceEpoch > nowMs)
          PendingNotificationRequest(
              call.id, call.title, call.body, call.payload),
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDatabaseService extends ChangeNotifier implements DatabaseService {
  List<Quote> notes;
  Map<String, dynamic>? localDailyQuoteResult;
  int localDailyQuoteQueryCount = 0;

  _FakeDatabaseService(this.notes);

  @override
  Future<List<Quote>> getAllQuotes({
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async =>
      List<Quote>.from(notes);

  @override
  Future<List<Quote>> getQuotesForSmartPush({
    int limit = 200,
    String orderBy = 'q.date DESC',
    bool includeDeleted = false,
  }) async =>
      List<Quote>.from(notes);

  @override
  Future<List<int>> getHourDistributionForSmartPush() async =>
      List<int>.filled(24, 0);

  @override
  Future<Set<String>> getVisibleQuoteIds(Iterable<String> ids) async {
    final requested = ids.toSet();
    return notes
        .map((n) => n.id)
        .whereType<String>()
        .where(requested.contains)
        .toSet();
  }

  @override
  Future<Map<String, dynamic>?> getLocalDailyQuote({
    String offlineQuoteSource = 'tagOnly',
  }) async {
    localDailyQuoteQueryCount++;
    final res = localDailyQuoteResult;
    if (res == null) return null;
    return {
      ...res,
      'offline_quote_source': res['offline_quote_source'] ?? offlineQuoteSource,
    };
  }

  @override
  Future<List<NoteTag>> getTags() async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MemoryPreferences implements AppPreferencesService {
  final Map<String, Object> values = <String, Object>{};

  @override
  Future<void> reload() async {}

  @override
  String? getString(String key) => values[key] as String?;

  @override
  Future<bool> setString(String key, String value) async {
    values[key] = value;
    return true;
  }

  @override
  bool? getBool(String key) => values[key] as bool?;

  @override
  Future<bool> setBool(String key, bool value) async {
    values[key] = value;
    return true;
  }

  @override
  Future<bool> remove(String key) async {
    values.remove(key);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await TestHarness.initialize();
    tz_data.initializeTimeZones();
    tz.timeZoneDatabase.add(
      tz.Location(
        'Etc/GMT-8',
        [tz.minTime],
        [0],
        const [
          tz.TimeZone(
            8 * Duration.millisecondsPerHour,
            isDst: false,
            abbreviation: '+08',
          ),
        ],
      ),
    );
    tz.setLocalLocation(tz.getLocation('Etc/GMT-8'));
  });

  tearDown(() {
    DistributionConfig.resetDebugOverrides();
    ApiService.resetDebugOverrides();
    tz.setLocalLocation(tz.getLocation('Etc/GMT-8'));
  });

  group('SmartPushService daily quote networking & deduplication', () {
    late _FakeDatabaseService databaseService;
    late _MemoryPreferences storage;
    late _RecordingNotificationsPlugin notificationsPlugin;
    late DateTime currentNow;

    tz.TZDateTime localTime(int y, int m, int d, [int h = 0, int min = 0]) =>
        tz.TZDateTime(tz.local, y, m, d, h, min);

    SmartPushService createAndroidService() {
      return SmartPushService(
        databaseService: databaseService,
        locationService: LocationService(),
        mmkvService: storage,
        notificationsPlugin: notificationsPlugin,
        isAndroidOverride: true,
        isIOSOverride: false,
        timeZoneOverride: 'Etc/GMT-8',
        canScheduleExactAlarmsOverride: () async => true,
        registerPreScheduleRenewalOverride: () async {},
        cancelPreScheduleRenewalOverride: () async {},
        nowProvider: () => currentNow,
      );
    }

    setUp(() {
      DistributionConfig.debugChannelOverride = DistributionChannel.play;
      tz.setLocalLocation(tz.getLocation('Etc/GMT-8'));
      currentNow = localTime(2026, 5, 10, 7, 30);
      storage = _MemoryPreferences();
      storage.values['app_settings'] = jsonEncode(
        AppSettings(
          useLocalQuotesOnly: false,
          dailyQuoteProvider: ApiService.hitokotoProvider,
          offlineQuoteSource: 'allNotes',
        ).toJson(),
      );
      databaseService = _FakeDatabaseService([
        Quote(
          id: '11111111-1111-1111-1111-111111111111',
          content: '本地历史笔记一：不应覆盖在线一言。',
          date: localTime(2026, 4, 1, 9, 0).toIso8601String(),
        ),
        Quote(
          id: '22222222-2222-2222-2222-222222222222',
          content: '本地历史笔记二：仅作离线回退使用。',
          date: localTime(2026, 4, 2, 9, 0).toIso8601String(),
        ),
      ]);
      databaseService.localDailyQuoteResult = {
        'content': '本地离线回退短句。',
        'type': 'local',
        'local_quote_id': '11111111-1111-1111-1111-111111111111',
        'from_who': '示例作者',
        'from': '示例笔记',
      };
      notificationsPlugin = _RecordingNotificationsPlugin(
        nowProvider: () => currentNow,
      );
    });

    test(
      'Android 3-day pre-schedule fetches distinct online quotes with timeout and reuses pending online entries on reschedule',
      () async {
        final responses = [
          '在线一言甲：云卷云舒。',
          '在线一言甲：云卷云舒。', // 重复结果，应触发一次重试去重
          '在线一言乙：清风徐来。',
          '在线一言丙：行到水穷处。',
        ];
        final receivedTimeouts = <int?>[];
        var callIndex = 0;
        ApiService.debugIsConnectedOverride = true;
        ApiService.debugHttpGetOverride = (
          url, {
          headers,
          timeoutSeconds,
        }) async {
          receivedTimeouts.add(timeoutSeconds);
          final text = responses[callIndex++];
          return HttpResponse(
            jsonEncode({
              'hitokoto': text,
              'from_who': '示例作家',
              'from': '示例文集',
              'type': 'i',
            }),
            200,
          );
        };

        final service = createAndroidService();
        addTearDown(service.dispose);

        await service.saveSettings(
          const SmartPushSettings(
            enabled: false,
            dailyQuotePushEnabled: true,
            dailyQuotePushTime: PushTimeSlot(hour: 8, minute: 0),
          ),
        );

        expect(callIndex, equals(4));
        expect(receivedTimeouts, everyElement(equals(5)));
        expect(databaseService.localDailyQuoteQueryCount, equals(0));
        expect(notificationsPlugin.scheduledCalls, hasLength(3));
        final bodies = notificationsPlugin.scheduledCalls
            .map((c) => c.body ?? '')
            .toList();
        expect(bodies[0], contains('在线一言甲'));
        expect(bodies[1], contains('在线一言乙'));
        expect(bodies[2], contains('在线一言丙'));
        expect(bodies.every((b) => !b.contains('本地历史笔记')), isTrue);

        // 同一天再次重排时应复用待触发的未来在线条目，不重复请求接口
        await service.scheduleNextPush(preserveDeliveredNotifications: true);
        expect(callIndex, equals(4));
      },
    );

    for (final mode in ['offline', 'exception', 'rate_limit']) {
      test(
        'Android 3-day pre-schedule falls back to local pool without retry storm on $mode',
        () async {
          var httpCalls = 0;
          ApiService.debugIsConnectedOverride = mode != 'offline';
          ApiService.debugHttpGetOverride = (
            url, {
            headers,
            timeoutSeconds,
          }) async {
            httpCalls++;
            if (mode == 'exception') {
              throw const SocketException('Network unreachable');
            }
            return HttpResponse('Too Many Requests', 429);
          };

          final service = createAndroidService();
          addTearDown(service.dispose);

          await service.saveSettings(
            const SmartPushSettings(
              enabled: false,
              dailyQuotePushEnabled: true,
              dailyQuotePushTime: PushTimeSlot(hour: 8, minute: 0),
            ),
          );

          expect(httpCalls, equals(mode == 'offline' ? 0 : 1));
          expect(
              databaseService.localDailyQuoteQueryCount, lessThanOrEqualTo(1));
          expect(notificationsPlugin.scheduledCalls, hasLength(3));
          expect(
            notificationsPlugin.scheduledCalls.first.body,
            contains('本地离线回退短句'),
          );
          expect(await service.getCachedDailyQuoteForToday(), isNull);
        },
      );
    }

    test(
      'immediate daily quote push skips quote delivered within recent 7 days and fetches a fresh online quote',
      () async {
        // 固定白天时间（Etc/GMT-8 10:00，晚于 08:00 每日一言闹钟且无 UTC 跨日偏移），
        // 避免 UTC 16:00-23:59 期间 saveSettings 预调度今日闹钟提前刷新缓存导致 flaky。
        final now = localTime(2026, 5, 10, 10, 0);
        currentNow = now;
        final twoDaysAgo = now.subtract(const Duration(days: 2));
        const recentQuote = '前两天刚推过的旧一言。';
        const freshQuote = '今天新拉取的在线一言。';

        storage.values['smart_push_prescheduled_entries_v1'] = jsonEncode([
          {
            'id': 100000001,
            'epochMs': twoDaysAgo.millisecondsSinceEpoch,
            'isDailyQuote': true,
            'contentType': 'dailyQuote',
            'accounted': true,
            'dailyQuoteData': {
              'hitokoto': recentQuote,
              'from_who': '示例作者',
              'from': '示例来源',
              'type': 'i',
              'provider': 'hitokoto',
            },
          },
        ]);
        // 模拟今日缓存中仍停留在这条近期已推送过的句子
        storage.values['smart_push_last_daily_quote'] = jsonEncode({
          'hitokoto': recentQuote,
          'from_who': '示例作者',
          'from': '示例来源',
          'type': 'i',
          'provider': 'hitokoto',
        });
        storage.values['smart_push_last_daily_quote_date'] =
            now.toIso8601String().substring(0, 10);

        var httpCalls = 0;
        ApiService.debugIsConnectedOverride = true;
        ApiService.debugHttpGetOverride = (
          url, {
          headers,
          timeoutSeconds,
        }) async {
          httpCalls++;
          final text = httpCalls == 1 ? recentQuote : freshQuote;
          return HttpResponse(
            jsonEncode({
              'hitokoto': text,
              'from_who': '示例作者',
              'from': '示例来源',
              'type': 'i',
            }),
            200,
          );
        };

        final service = SmartPushService(
          databaseService: databaseService,
          locationService: LocationService(),
          mmkvService: storage,
          notificationsPlugin: notificationsPlugin,
          isAndroidOverride: true,
          isIOSOverride: false,
          timeZoneOverride: 'Etc/GMT-8',
          canScheduleExactAlarmsOverride: () async => true,
          nowProvider: () => now,
        );
        addTearDown(service.dispose);
        await service.saveSettings(
          const SmartPushSettings(
            enabled: false,
            dailyQuotePushEnabled: true,
            dailyQuotePushTime: PushTimeSlot(hour: 8, minute: 0),
          ),
        );
        // 清空 saveSettings 触发的预调度记录，只观察即时推送行为
        httpCalls = 0;
        notificationsPlugin.shownCalls.clear();

        await service.checkAndPush(
          isBackground: true,
          triggerKind: 'dailyQuote',
        );

        expect(httpCalls, equals(2));
        expect(notificationsPlugin.shownCalls, hasLength(1));
        expect(
            notificationsPlugin.shownCalls.single.body, contains(freshQuote));
      },
    );

    test(
      'positive quality floor lets qualifying sameTimeOfDay memory pass instead of being displaced by daily quote',
      () async {
        final now = DateTime.now();
        currentNow = now;
        final todayKey = now.toIso8601String().substring(0, 10);

        // 构造 12 天前同时段的笔记（不命中去年/上月/上周今日），高珍藏数使 gateScore = 42 + 16 = 58 >= 55
        final sameTimeNote = Quote(
          id: '33333333-3333-3333-3333-333333333333',
          content: '十二天前此刻写下的高价值回忆笔记。',
          date: now.subtract(const Duration(days: 12)).toIso8601String(),
          favoriteCount: 15,
        );
        databaseService.notes = [sameTimeNote];

        // 活跃档 + frequent 配额第 2 条：extraQualityFloor = 55 > 0
        storage.values['smart_push_app_open_times'] = [
          now.subtract(const Duration(days: 1)).toIso8601String(),
          now.subtract(const Duration(days: 2)).toIso8601String(),
          now.subtract(const Duration(days: 3)).toIso8601String(),
          now.subtract(const Duration(days: 4)).toIso8601String(),
        ].join(',');
        storage.values['smart_push_daily_count'] = '$todayKey|1';
        storage.values['smart_push_settings_v2'] = jsonEncode(
          SmartPushSettings(
            enabled: true,
            pushMode: PushMode.smart,
            pushIntensity: PushIntensity.frequent,
            dailyQuotePushEnabled: false,
            lastPushTime: now.subtract(const Duration(hours: 2)),
          ).toJson(),
        );

        var dailyQuoteHttpCalls = 0;
        ApiService.debugIsConnectedOverride = true;
        ApiService.debugHttpGetOverride = (
          url, {
          headers,
          timeoutSeconds,
        }) async {
          dailyQuoteHttpCalls++;
          return HttpResponse(
            jsonEncode({
              'hitokoto': '不应挤掉高分兜底回忆的每日一言。',
              'from_who': '示例作者',
              'from': '示例来源',
              'type': 'i',
            }),
            200,
          );
        };

        final service = SmartPushService(
          databaseService: databaseService,
          locationService: LocationService(),
          mmkvService: storage,
          notificationsPlugin: notificationsPlugin,
          isAndroidOverride: true,
          isIOSOverride: false,
          timeZoneOverride: 'Etc/GMT-8',
          canScheduleExactAlarmsOverride: () async => true,
          nowProvider: () => now,
        );
        addTearDown(service.dispose);

        await service.checkAndPush(
          isBackground: true,
          triggerKind: 'smartPush',
        );

        expect(dailyQuoteHttpCalls, equals(0));
        expect(notificationsPlugin.shownCalls, hasLength(1));
        expect(
          notificationsPlugin.shownCalls.single.body,
          contains('十二天前此刻写下的高价值回忆笔记。'),
        );
        expect(
          notificationsPlugin.shownCalls.single.payload,
          contains('contentType:sameTimeOfDay'),
        );
      },
    );

    test(
      'immediate daily quote push discards stale recently-delivered online cache and falls back to local quote on 429',
      () async {
        final now = localTime(2026, 5, 10, 10, 0);
        currentNow = now;
        const staleOnlineQuote = '两天前已推送过的过期在线缓存。';
        const localFallbackQuote = '限流后应选用的本地回退短句。';

        databaseService.localDailyQuoteResult = {
          'content': localFallbackQuote,
          'type': 'local',
          'local_quote_id': '11111111-1111-1111-1111-111111111111',
          'from_who': '示例作者',
          'from': '示例笔记',
        };
        storage.values['smart_push_prescheduled_entries_v1'] = jsonEncode([
          {
            'id': 100000002,
            'epochMs':
                now.subtract(const Duration(days: 2)).millisecondsSinceEpoch,
            'isDailyQuote': true,
            'contentType': 'dailyQuote',
            'accounted': true,
            'dailyQuoteData': {
              'hitokoto': staleOnlineQuote,
              'from_who': '示例作者',
              'from': '示例来源',
              'type': 'i',
              'provider': 'hitokoto',
            },
          },
        ]);
        storage.values['smart_push_last_daily_quote'] = jsonEncode({
          'hitokoto': staleOnlineQuote,
          'from_who': '示例作者',
          'from': '示例来源',
          'type': 'i',
          'provider': 'hitokoto',
        });
        storage.values['smart_push_last_daily_quote_date'] =
            now.toIso8601String().substring(0, 10);

        ApiService.debugIsConnectedOverride = true;
        ApiService.debugHttpGetOverride = (
          url, {
          headers,
          timeoutSeconds,
        }) async =>
            HttpResponse('Too Many Requests', 429);

        storage.values['smart_push_settings_v2'] = jsonEncode(
          const SmartPushSettings(
            enabled: false,
            dailyQuotePushEnabled: true,
            dailyQuotePushTime: PushTimeSlot(hour: 8, minute: 0),
          ).toJson(),
        );
        final service = SmartPushService(
          databaseService: databaseService,
          locationService: LocationService(),
          mmkvService: storage,
          notificationsPlugin: notificationsPlugin,
          isAndroidOverride: true,
          isIOSOverride: false,
          timeZoneOverride: 'Etc/GMT-8',
          canScheduleExactAlarmsOverride: () async => true,
          nowProvider: () => now,
        );
        addTearDown(service.dispose);
        notificationsPlugin.shownCalls.clear();

        await service.checkAndPush(
          isBackground: true,
          triggerKind: 'dailyQuote',
        );

        expect(notificationsPlugin.shownCalls, hasLength(1));
        expect(
          notificationsPlugin.shownCalls.single.body,
          contains(localFallbackQuote),
        );
        expect(
          notificationsPlugin.shownCalls.single.body,
          isNot(contains(staleOnlineQuote)),
        );
      },
    );

    test(
      'Android 3-day pre-schedule falls back to non-recent local note when online retries only return recently delivered quotes',
      () async {
        const recentOnlineQuote = '最近七天已推过的在线重复句。';
        const recentLocalQuote = '最近七天已推过的本地回退句。';
        const freshLocalNote = '本地历史笔记一：不应覆盖在线一言。';

        databaseService.localDailyQuoteResult = {
          'content': recentLocalQuote,
          'type': 'local',
          'local_quote_id': '11111111-1111-1111-1111-111111111111',
          'from_who': '示例作者',
          'from': '示例笔记',
        };
        storage.values['smart_push_prescheduled_entries_v1'] = jsonEncode([
          {
            'id': 100000010,
            'epochMs': currentNow
                .subtract(const Duration(days: 2))
                .millisecondsSinceEpoch,
            'isDailyQuote': true,
            'contentType': 'dailyQuote',
            'accounted': true,
            'dailyQuoteData': {
              'hitokoto': recentOnlineQuote,
              'type': 'i',
              'provider': 'hitokoto',
            },
          },
          {
            'id': 100000011,
            'epochMs': currentNow
                .subtract(const Duration(days: 1))
                .millisecondsSinceEpoch,
            'isDailyQuote': true,
            'contentType': 'dailyQuote',
            'accounted': true,
            'dailyQuoteData': {
              'hitokoto': recentLocalQuote,
              'type': 'local',
              'local_quote_id': '11111111-1111-1111-1111-111111111111',
            },
          },
        ]);

        var httpCalls = 0;
        ApiService.debugIsConnectedOverride = true;
        ApiService.debugHttpGetOverride = (
          url, {
          headers,
          timeoutSeconds,
        }) async {
          httpCalls++;
          return HttpResponse(
            jsonEncode({
              'hitokoto': recentOnlineQuote,
              'from_who': '示例作者',
              'from': '示例来源',
              'type': 'i',
            }),
            200,
          );
        };

        storage.values['smart_push_settings_v2'] = jsonEncode(
          const SmartPushSettings(
            enabled: true,
            dailyQuotePushEnabled: true,
            dailyQuotePushTime: PushTimeSlot(hour: 8, minute: 0),
          ).toJson(),
        );
        final service = createAndroidService();
        addTearDown(service.dispose);
        await service.initialize();

        expect(httpCalls, greaterThanOrEqualTo(2));
        final dailyCalls = notificationsPlugin.scheduledCalls
            .where((c) => (c.payload ?? '').contains('contentType:dailyQuote'))
            .toList();
        expect(dailyCalls, isNotEmpty);
        final bodies = dailyCalls.map((c) => c.body ?? '').toList();
        expect(bodies.every((b) => !b.contains(recentOnlineQuote)), isTrue);
        expect(bodies.every((b) => !b.contains(recentLocalQuote)), isTrue);
        expect(
          bodies.any((b) => b.contains(freshLocalNote)),
          isTrue,
          reason: 'bodies=$bodies',
        );
      },
    );

    test(
      'iOS standalone daily quote skips excluded cached and repeated online quotes instead of scheduling duplicates',
      () async {
        const recentQuote = 'iOS七天内已推过的重复一言。';
        storage.values['smart_push_settings_v2'] = jsonEncode(
          const SmartPushSettings(
            enabled: false,
            dailyQuotePushEnabled: true,
            dailyQuotePushTime: PushTimeSlot(hour: 8, minute: 0),
          ).toJson(),
        );
        storage.values['smart_push_prescheduled_entries_v1'] = jsonEncode([
          {
            'id': 100000020,
            'epochMs': currentNow
                .subtract(const Duration(days: 3))
                .millisecondsSinceEpoch,
            'isDailyQuote': true,
            'contentType': 'dailyQuote',
            'accounted': true,
            'dailyQuoteData': {
              'hitokoto': recentQuote,
              'type': 'i',
              'provider': 'hitokoto',
            },
          },
        ]);
        storage.values['smart_push_last_daily_quote'] = jsonEncode({
          'hitokoto': recentQuote,
          'type': 'i',
          'provider': 'hitokoto',
        });
        storage.values['smart_push_last_daily_quote_date'] =
            currentNow.toIso8601String().substring(0, 10);

        var httpCalls = 0;
        ApiService.debugIsConnectedOverride = true;
        ApiService.debugHttpGetOverride = (
          url, {
          headers,
          timeoutSeconds,
        }) async {
          httpCalls++;
          return HttpResponse(
            jsonEncode({
              'hitokoto': recentQuote,
              'from_who': '示例作者',
              'from': '示例来源',
              'type': 'i',
            }),
            200,
          );
        };

        final service = SmartPushService(
          databaseService: databaseService,
          locationService: LocationService(),
          mmkvService: storage,
          notificationsPlugin: notificationsPlugin,
          isAndroidOverride: false,
          isIOSOverride: true,
          timeZoneOverride: 'Etc/GMT-8',
          canScheduleExactAlarmsOverride: () async => true,
          registerPreScheduleRenewalOverride: () async {},
          cancelPreScheduleRenewalOverride: () async {},
          nowProvider: () => currentNow,
        );
        addTearDown(service.dispose);
        await service.initialize();

        expect(httpCalls, equals(2));
        expect(notificationsPlugin.scheduledCalls, hasLength(1));
        expect(
          notificationsPlugin.scheduledCalls.single.body ?? '',
          isNot(contains(recentQuote)),
        );
      },
    );

    test(
      'iOS standalone daily quote uses non-excluded local fallback when retry hits 429',
      () async {
        const recentQuote = 'iOS七天内已推过的重复一言。';
        const localFallbackQuote = '二次重试限流后的本地回退短句。';
        storage.values['smart_push_settings_v2'] = jsonEncode(
          const SmartPushSettings(
            enabled: false,
            dailyQuotePushEnabled: true,
            dailyQuotePushTime: PushTimeSlot(hour: 8, minute: 0),
          ).toJson(),
        );
        storage.values['smart_push_prescheduled_entries_v1'] = jsonEncode([
          {
            'id': 100000021,
            'epochMs': currentNow
                .subtract(const Duration(days: 3))
                .millisecondsSinceEpoch,
            'isDailyQuote': true,
            'contentType': 'dailyQuote',
            'accounted': true,
            'dailyQuoteData': {
              'hitokoto': recentQuote,
              'type': 'i',
              'provider': 'hitokoto',
            },
          },
        ]);
        databaseService.localDailyQuoteResult = {
          'content': localFallbackQuote,
          'type': 'local',
          'local_quote_id': '11111111-1111-1111-1111-111111111111',
          'from_who': '示例作者',
          'from': '示例笔记',
        };

        var httpCalls = 0;
        ApiService.debugIsConnectedOverride = true;
        ApiService.debugHttpGetOverride = (
          url, {
          headers,
          timeoutSeconds,
        }) async {
          httpCalls++;
          if (httpCalls == 1) {
            return HttpResponse(
              jsonEncode({
                'hitokoto': recentQuote,
                'from_who': '示例作者',
                'from': '示例来源',
                'type': 'i',
              }),
              200,
            );
          }
          return HttpResponse('Too Many Requests', 429);
        };

        final service = SmartPushService(
          databaseService: databaseService,
          locationService: LocationService(),
          mmkvService: storage,
          notificationsPlugin: notificationsPlugin,
          isAndroidOverride: false,
          isIOSOverride: true,
          timeZoneOverride: 'Etc/GMT-8',
          canScheduleExactAlarmsOverride: () async => true,
          registerPreScheduleRenewalOverride: () async {},
          cancelPreScheduleRenewalOverride: () async {},
          nowProvider: () => currentNow,
        );
        addTearDown(service.dispose);
        await service.initialize();

        expect(httpCalls, equals(2));
        expect(notificationsPlugin.scheduledCalls, hasLength(1));
        expect(
          notificationsPlugin.scheduledCalls.single.body ?? '',
          contains(localFallbackQuote),
        );
        expect(
          notificationsPlugin.scheduledCalls.single.body ?? '',
          isNot(contains(recentQuote)),
        );
      },
    );
  });
}
