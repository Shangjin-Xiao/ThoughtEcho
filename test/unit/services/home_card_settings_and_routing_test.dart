library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/utils/app_navigator_key.dart';

import '../../test_harness.dart';

class _InMemoryPrefs extends Fake implements AppPreferencesService {
  final Map<String, Object> _store = <String, Object>{};

  @override
  bool get isInitialized => true;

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
  int? getInt(String key) => _store[key] as int?;

  @override
  Future<bool> setInt(String key, int value) async {
    _store[key] = value;
    return true;
  }

  @override
  Future<bool> remove(String key) async {
    _store.remove(key);
    return true;
  }
}

class _StubDatabaseService extends Fake implements DatabaseService {
  _StubDatabaseService({
    required Map<String, Quote> quotes,
    Set<String> hiddenIds = const <String>{},
  })  : _quotes = quotes,
        _hiddenIds = hiddenIds;

  final Map<String, Quote> _quotes;
  final Set<String> _hiddenIds;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async =>
      _quotes[id];

  @override
  Future<bool> isQuoteHidden(String id) async => _hiddenIds.contains(id);

  @override
  Future<Set<String>> getVisibleQuoteIds(Iterable<String> ids) async => ids
      .where((id) => _quotes.containsKey(id) && !_hiddenIds.contains(id))
      .toSet();

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}

class _FakeLocationService extends ChangeNotifier implements LocationService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeNotificationsPlugin extends Fake
    implements FlutterLocalNotificationsPlugin {
  DidReceiveNotificationResponseCallback? onTap;
  NotificationAppLaunchDetails? launchDetails;

  @override
  Future<bool?> initialize(
    InitializationSettings initializationSettings, {
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
        onDidReceiveBackgroundNotificationResponse,
  }) async {
    onTap = onDidReceiveNotificationResponse;
    return true;
  }

  @override
  Future<NotificationAppLaunchDetails?>
      getNotificationAppLaunchDetails() async => launchDetails;

  @override
  T? resolvePlatformSpecificImplementation<
      T extends FlutterLocalNotificationsPlatform>() {
    return null;
  }

  @override
  Future<void> cancelAll() async {}

  @override
  Future<void> cancel(int id, {String? tag}) async {}
}

void main() {
  const validNoteId = '12345678-1234-1234-1234-1234567890ab';
  const hiddenNoteId = '22345678-1234-1234-1234-1234567890ab';
  const missingNoteId = '32345678-1234-1234-1234-1234567890ab';

  group('AppSettings home cards', () {
    test('defaults both home cards to enabled', () {
      final defaults = AppSettings.defaultSettings();
      expect(defaults.homeMemoryCardEnabled, isTrue);
      expect(defaults.homeDailyQuoteCardEnabled, isTrue);

      final fromEmpty = AppSettings.fromJson(const {});
      expect(fromEmpty.homeMemoryCardEnabled, isTrue);
      expect(fromEmpty.homeDailyQuoteCardEnabled, isTrue);
    });

    test('round-trips single enabled card configurations', () {
      final memoryOnly = AppSettings.defaultSettings().copyWith(
        homeMemoryCardEnabled: true,
        homeDailyQuoteCardEnabled: false,
      );
      final restoredMemoryOnly = AppSettings.fromJson(memoryOnly.toJson());
      expect(restoredMemoryOnly.homeMemoryCardEnabled, isTrue);
      expect(restoredMemoryOnly.homeDailyQuoteCardEnabled, isFalse);
      expect(restoredMemoryOnly, equals(memoryOnly));
      expect(restoredMemoryOnly.hashCode, equals(memoryOnly.hashCode));

      final quoteOnly = AppSettings.defaultSettings().copyWith(
        homeMemoryCardEnabled: false,
        homeDailyQuoteCardEnabled: true,
      );
      final restoredQuoteOnly = AppSettings.fromJson(quoteOnly.toJson());
      expect(restoredQuoteOnly.homeMemoryCardEnabled, isFalse);
      expect(restoredQuoteOnly.homeDailyQuoteCardEnabled, isTrue);
      expect(restoredQuoteOnly, equals(quoteOnly));
      expect(restoredQuoteOnly.hashCode, equals(quoteOnly.hashCode));
    });

    test('guards corrupted JSON with both cards disabled or invalid types', () {
      final bothFalse = AppSettings.fromJson(const {
        'homeMemoryCardEnabled': false,
        'homeDailyQuoteCardEnabled': false,
      });
      expect(bothFalse.homeMemoryCardEnabled, isFalse);
      expect(bothFalse.homeDailyQuoteCardEnabled, isTrue);

      final badTypes = AppSettings.fromJson(const {
        'homeMemoryCardEnabled': 'no',
        'homeDailyQuoteCardEnabled': 0,
      });
      expect(badTypes.homeMemoryCardEnabled, isTrue);
      expect(badTypes.homeDailyQuoteCardEnabled, isTrue);

      final copyBothFalse = AppSettings.defaultSettings().copyWith(
        homeMemoryCardEnabled: false,
        homeDailyQuoteCardEnabled: false,
      );
      expect(copyBothFalse.homeMemoryCardEnabled, isFalse);
      expect(copyBothFalse.homeDailyQuoteCardEnabled, isTrue);
    });

    test('equality and hashCode track home card fields', () {
      final base = AppSettings.defaultSettings();
      final same = base.copyWith();
      final changed = base.copyWith(homeMemoryCardEnabled: false);
      expect(same == base, isTrue);
      expect(same.hashCode, base.hashCode);
      expect(changed == base, isFalse);
    });
  });

  group('SettingsService home card guards and persistence', () {
    late SettingsService settingsService;

    setUp(() async {
      await TestHarness.initialize();
      settingsService = await SettingsService.create();
    });

    tearDown(() async {
      await TestHarness.tearDown();
    });

    test('prevents disabling the last remaining home card', () async {
      var notifications = 0;
      settingsService.addListener(() => notifications++);

      expect(settingsService.homeMemoryCardEnabled, isTrue);
      expect(settingsService.homeDailyQuoteCardEnabled, isTrue);

      expect(await settingsService.setHomeMemoryCardEnabled(false), isTrue);
      expect(settingsService.homeMemoryCardEnabled, isFalse);
      expect(settingsService.homeDailyQuoteCardEnabled, isTrue);
      expect(notifications, 1);

      expect(
          await settingsService.setHomeDailyQuoteCardEnabled(false), isFalse);
      expect(settingsService.homeMemoryCardEnabled, isFalse);
      expect(settingsService.homeDailyQuoteCardEnabled, isTrue);
      expect(notifications, 1);

      expect(await settingsService.setHomeMemoryCardEnabled(true), isTrue);
      expect(await settingsService.setHomeDailyQuoteCardEnabled(false), isTrue);
      expect(settingsService.homeMemoryCardEnabled, isTrue);
      expect(settingsService.homeDailyQuoteCardEnabled, isFalse);

      expect(await settingsService.setHomeMemoryCardEnabled(false), isFalse);
      expect(settingsService.homeMemoryCardEnabled, isTrue);
      expect(settingsService.homeDailyQuoteCardEnabled, isFalse);

      final backup = settingsService.getAllSettingsForBackup();
      final appSettingsJson = backup['app_settings'] as Map<String, dynamic>;
      expect(appSettingsJson['homeMemoryCardEnabled'], isTrue);
      expect(appSettingsJson['homeDailyQuoteCardEnabled'], isFalse);
    });

    test('serializes concurrent disabling of both home cards', () async {
      await settingsService.setHomeMemoryCardEnabled(true);
      await settingsService.setHomeDailyQuoteCardEnabled(true);

      final results = await Future.wait<bool>([
        settingsService.setHomeMemoryCardEnabled(false),
        settingsService.setHomeDailyQuoteCardEnabled(false),
      ]);

      expect(results, [true, false]);
      expect(settingsService.homeMemoryCardEnabled, isFalse);
      expect(settingsService.homeDailyQuoteCardEnabled, isTrue);

      final backup = settingsService.getAllSettingsForBackup();
      final appSettingsJson = backup['app_settings'] as Map<String, dynamic>;
      expect(appSettingsJson['homeMemoryCardEnabled'], isFalse);
      expect(appSettingsJson['homeDailyQuoteCardEnabled'], isTrue);
    });
  });

  group('SmartPushService split routing', () {
    late Directory tempLockDir;

    setUp(() async {
      await TestHarness.initialize();
      tempLockDir = await Directory.systemTemp.createTemp('home_card_routing_');
    });

    tearDown(() async {
      await TestHarness.tearDown();
      if (tempLockDir.existsSync()) {
        await tempLockDir.delete(recursive: true);
      }
    });

    Future<void> pumpRootWithSubpage(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigatorKey,
          home: const Scaffold(body: Text('home-root')),
        ),
      );
      navigatorKey.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('subpage')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('subpage'), findsOneWidget);
      expect(navigatorKey.currentState!.canPop(), isTrue);
    }

    test('keeps pendingTargetNoteId independent from Home Tab 0 channels', () {
      final service = SmartPushService(
        databaseService: _StubDatabaseService(quotes: const {}),
        locationService: _FakeLocationService(),
        mmkvService: _InMemoryPrefs(),
        notificationsPlugin: _FakeNotificationsPlugin(),
        isAndroidOverride: false,
        isIOSOverride: false,
        scheduleLockFilePathOverride: '${tempLockDir.path}/schedule.lock',
      );
      addTearDown(service.dispose);

      service.requestNoteLocation(validNoteId);
      expect(service.pendingTargetNoteId, equals(validNoteId));
      expect(service.pendingHomeMemoryNoteId, isNull);
      expect(service.pendingHomeDailyQuoteFocus, isFalse);

      expect(service.consumePendingTargetNoteId(), equals(validNoteId));
      expect(service.pendingTargetNoteId, isNull);

      service.requestHomeMemoryDisplay(validNoteId);
      expect(service.pendingHomeMemoryNoteId, equals(validNoteId));
      expect(service.pendingTargetNoteId, isNull);
      expect(service.consumePendingHomeMemoryNoteId(), equals(validNoteId));
      expect(service.pendingHomeMemoryNoteId, isNull);
    });

    testWidgets(
      'note Smart Push tap pops subpages and routes to Home memory slot',
      (WidgetTester tester) async {
        await pumpRootWithSubpage(tester);
        final plugin = _FakeNotificationsPlugin();
        final service = await tester.runAsync(() async {
          final instance = SmartPushService(
            databaseService: _StubDatabaseService(
              quotes: <String, Quote>{
                validNoteId: Quote(
                  id: validNoteId,
                  content: '示例笔记：在示例市散步记录灵感',
                  date: '2025-12-25T09:00:00Z',
                  location: '示例省·示例市·MockPOI',
                ),
                hiddenNoteId: Quote(
                  id: hiddenNoteId,
                  content: '隐藏笔记不应被推送路由展示',
                  date: '2025-12-25T09:00:00Z',
                ),
              },
              hiddenIds: const <String>{hiddenNoteId},
            ),
            locationService: _FakeLocationService(),
            mmkvService: _InMemoryPrefs(),
            notificationsPlugin: plugin,
            isAndroidOverride: false,
            isIOSOverride: false,
            timeZoneOverride: 'UTC',
            registerPreScheduleRenewalOverride: () async {},
            cancelPreScheduleRenewalOverride: () async {},
            scheduleLockFilePathOverride: '${tempLockDir.path}/schedule.lock',
          );
          await instance.initialize();
          return instance;
        });
        addTearDown(service!.dispose);
        expect(plugin.onTap, isNotNull);

        await tester.runAsync(() async {
          plugin.onTap!(
            const NotificationResponse(
              notificationResponseType:
                  NotificationResponseType.selectedNotification,
              payload:
                  'contentType:yearAgoToday|noteId:$validNoteId|routeTarget:noteList',
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pumpAndSettle();

        expect(find.text('home-root'), findsOneWidget);
        expect(navigatorKey.currentState!.canPop(), isFalse);
        expect(service.pendingHomeMemoryNoteId, equals(validNoteId));
        expect(service.pendingTargetNoteId, isNull);
        expect(service.consumePendingHomeMemoryNoteId(), equals(validNoteId));

        // Hidden or missing note must be ignored
        await tester.runAsync(() async {
          plugin.onTap!(
            const NotificationResponse(
              notificationResponseType:
                  NotificationResponseType.selectedNotification,
              payload: 'contentType:yearAgoToday|noteId:$hiddenNoteId',
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pumpAndSettle();
        expect(service.pendingHomeMemoryNoteId, isNull);
        expect(service.pendingTargetNoteId, isNull);

        await tester.runAsync(() async {
          plugin.onTap!(
            const NotificationResponse(
              notificationResponseType:
                  NotificationResponseType.selectedNotification,
              payload: 'contentType:yearAgoToday|noteId:$missingNoteId',
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pumpAndSettle();
        expect(service.pendingHomeMemoryNoteId, isNull);
        expect(service.pendingTargetNoteId, isNull);
      },
    );

    testWidgets(
      'dailyQuote Smart Push tap pops subpages and sets pendingHomeDailyQuoteFocus',
      (WidgetTester tester) async {
        await pumpRootWithSubpage(tester);
        final prefs = _InMemoryPrefs();
        final todayKey = DateTime.now().toIso8601String().substring(0, 10);
        await prefs.setString('smart_push_last_daily_quote_date', todayKey);
        await prefs.setString(
          'smart_push_last_daily_quote',
          json.encode(<String, Object?>{
            'hitokoto': '示例语录：保持记录。',
            'from_who': 'SampleAuthor',
            'from': 'SampleWork',
            'provider': 'hitokoto',
          }),
        );
        final plugin = _FakeNotificationsPlugin();
        final service = await tester.runAsync(() async {
          final instance = SmartPushService(
            databaseService: _StubDatabaseService(quotes: const {}),
            locationService: _FakeLocationService(),
            mmkvService: prefs,
            notificationsPlugin: plugin,
            isAndroidOverride: false,
            isIOSOverride: false,
            timeZoneOverride: 'UTC',
            registerPreScheduleRenewalOverride: () async {},
            cancelPreScheduleRenewalOverride: () async {},
            scheduleLockFilePathOverride: '${tempLockDir.path}/schedule.lock',
          );
          await instance.initialize();
          return instance;
        });
        addTearDown(service!.dispose);
        expect(plugin.onTap, isNotNull);

        await tester.runAsync(() async {
          plugin.onTap!(
            const NotificationResponse(
              notificationResponseType:
                  NotificationResponseType.selectedNotification,
              payload: 'contentType:dailyQuote',
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pumpAndSettle();

        expect(find.text('home-root'), findsOneWidget);
        expect(navigatorKey.currentState!.canPop(), isFalse);
        expect(service.pendingHomeDailyQuoteFocus, isTrue);
        expect(service.consumePendingHomeDailyQuoteFocus(), isTrue);
        expect(service.consumePendingHomeDailyQuoteFocus(), isFalse);
      },
    );
  });
}
