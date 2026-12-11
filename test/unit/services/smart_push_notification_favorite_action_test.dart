import 'dart:convert';
import 'dart:io';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/background_push_handler.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../test_harness.dart';

class _InMemoryPrefs implements AppPreferencesService {
  final Map<String, String> _strings = <String, String>{};
  final Map<String, bool> _bools = <String, bool>{};

  @override
  Future<void> init() async {}

  @override
  String? getString(String key) => _strings[key];

  @override
  Future<bool> setString(String key, String value) async {
    _strings[key] = value;
    return true;
  }

  @override
  bool? getBool(String key) => _bools[key];

  @override
  Future<bool> setBool(String key, bool value) async {
    _bools[key] = value;
    return true;
  }

  @override
  Future<void> reload() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<bool> remove(String key) async {
    _strings.remove(key);
    _bools.remove(key);
    return true;
  }
}

class _RecordedNotification {
  final int id;
  final String? title;
  final String? body;
  final NotificationDetails? details;
  final String? payload;
  final bool isScheduled;

  _RecordedNotification({
    required this.id,
    required this.title,
    required this.body,
    required this.details,
    required this.payload,
    required this.isScheduled,
  });
}

class _FakeNotificationsPlugin implements FlutterLocalNotificationsPlugin {
  final List<_RecordedNotification> recorded = <_RecordedNotification>[];
  final List<int> cancelledIds = <int>[];
  DidReceiveNotificationResponseCallback? registeredForegroundCallback;
  DidReceiveBackgroundNotificationResponseCallback?
      registeredBackgroundCallback;

  @override
  Future<bool?> initialize(
    InitializationSettings initializationSettings, {
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
        onDidReceiveBackgroundNotificationResponse,
  }) async {
    registeredForegroundCallback = onDidReceiveNotificationResponse;
    registeredBackgroundCallback = onDidReceiveBackgroundNotificationResponse;
    return true;
  }

  @override
  Future<NotificationAppLaunchDetails?>
      getNotificationAppLaunchDetails() async {
    return const NotificationAppLaunchDetails(false);
  }

  @override
  Future<void> show(
    int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails, {
    String? payload,
  }) async {
    recorded.add(
      _RecordedNotification(
        id: id,
        title: title,
        body: body,
        details: notificationDetails,
        payload: payload,
        isScheduled: false,
      ),
    );
  }

  @override
  Future<void> zonedSchedule(
    int id,
    String? title,
    String? body,
    tz.TZDateTime scheduledDate,
    NotificationDetails notificationDetails, {
    required AndroidScheduleMode androidScheduleMode,
    DateTimeComponents? matchDateTimeComponents,
    String? payload,
  }) async {
    recorded.add(
      _RecordedNotification(
        id: id,
        title: title,
        body: body,
        details: notificationDetails,
        payload: payload,
        isScheduled: true,
      ),
    );
  }

  @override
  Future<void> cancel(int id, {String? tag}) async {
    cancelledIds.add(id);
  }

  @override
  Future<void> cancelAll() async {}

  @override
  T? resolvePlatformSpecificImplementation<
      T extends FlutterLocalNotificationsPlatform>() {
    return null;
  }

  @override
  Future<List<ActiveNotification>> getActiveNotifications() async {
    return const <ActiveNotification>[];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<List<PendingNotificationRequest>> pendingNotificationRequests() async {
    return const <PendingNotificationRequest>[];
  }
}

class _FakeLocationService extends LocationService {
  @override
  bool get hasLocationPermission => false;
}

class _StubDatabaseService extends DatabaseService {
  _StubDatabaseService({this.quotes = const <Quote>[]}) : super.forTesting();

  final List<Quote> quotes;
  final List<String> incrementedIds = <String>[];
  final List<(String, int)> syncedFavorites = <(String, int)>[];

  @override
  Future<List<Quote>> getQuotesForSmartPush({
    int limit = 5000,
    bool includeDeleted = false,
    String orderBy = 'date DESC',
  }) async {
    return quotes;
  }

  @override
  Future<void> incrementFavoriteCount(String quoteId) async {
    incrementedIds.add(quoteId);
  }

  @override
  Future<void> syncExternalFavoriteCount(String quoteId, int newCount) async {
    syncedFavorites.add((quoteId, newCount));
  }
}

Future<Database> _openCurrentSchemaDatabase(String dbPath) async {
  final schemaManager = DatabaseSchemaManager();
  return databaseFactory.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(
      version: DatabaseSchemaManager.schemaVersion,
      onCreate: (db, version) async {
        await schemaManager.createTables(db);
      },
    ),
  );
}

void main() {
  const validNoteId = '12345678-1234-1234-1234-1234567890ab';

  setUpAll(() async {
    await TestHarness.initialize();
  });

  setUp(() {
    resetRecentNotificationFavoriteActionsForTest();
  });

  group('SmartPushService.parseNotificationPayload', () {
    test('parses structured smart push payload accurately', () {
      final parsed = SmartPushService.parseNotificationPayload(
        'contentType:yearAgo|noteId:$validNoteId|routeTarget:noteList|notificationId:300000012|scheduledEpochMs:1765432100000',
        fallbackNotificationId: 99,
      );

      expect(parsed.contentType, 'yearAgo');
      expect(parsed.noteId, validNoteId);
      expect(parsed.routeTarget, 'noteList');
      expect(parsed.notificationId, 300000012);
      expect(parsed.scheduledEpochMs, 1765432100000);
    });

    test('supports legacy raw UUID payload', () {
      final parsed = SmartPushService.parseNotificationPayload(
        validNoteId,
        fallbackNotificationId: 42,
      );

      expect(parsed.noteId, validNoteId);
      expect(parsed.contentType, isNull);
      expect(parsed.notificationId, 42);
    });

    test('returns null noteId for dailyQuote or malformed payloads', () {
      expect(
        SmartPushService.parseNotificationPayload('dailyQuote').noteId,
        isNull,
      );
      expect(
        SmartPushService.parseNotificationPayload(
          'contentType:pastNote|noteId:not-a-uuid',
        ).noteId,
        isNull,
      );
      expect(SmartPushService.parseNotificationPayload(null).noteId, isNull);
      expect(SmartPushService.parseNotificationPayload('').noteId, isNull);
    });
  });

  group('DatabaseService.incrementFavoriteCountInBackground', () {
    late Directory tempDir;
    late String originalDatabasesPath;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('notif_fav_bg_db_');
      originalDatabasesPath = await databaseFactory.getDatabasesPath();
      await databaseFactory.setDatabasesPath(tempDir.path);
    });

    tearDown(() async {
      await databaseFactory.setDatabasesPath(originalDatabasesPath);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'returns null and does not create db when db file does not exist',
      () async {
        final result = await DatabaseService.incrementFavoriteCountInBackground(
          validNoteId,
        );

        expect(result, isNull);
        expect(
          await File(p.join(tempDir.path, 'thoughtecho.db')).exists(),
          isFalse,
        );
      },
    );

    test(
      'atomically increments favorite_count including NULL legacy rows',
      () async {
        final dbPath = p.join(tempDir.path, 'thoughtecho.db');
        final db = await _openCurrentSchemaDatabase(dbPath);
        await db.insert('quotes', <String, Object?>{
          'id': validNoteId,
          'content': 'Test note',
          'date': '2025-12-11T08:00:00Z',
          'favorite_count': null,
          'is_deleted': 0,
        });
        await db.close();

        final first = await DatabaseService.incrementFavoriteCountInBackground(
          validNoteId,
        );
        final second = await DatabaseService.incrementFavoriteCountInBackground(
          validNoteId,
        );

        expect(first, 1);
        expect(second, 2);

        final verifyDb = await databaseFactory.openDatabase(dbPath);
        final rows = await verifyDb.query(
          'quotes',
          columns: <String>['favorite_count', 'last_modified'],
          where: 'id = ?',
          whereArgs: <Object?>[validNoteId],
        );
        await verifyDb.close();

        expect(rows.single['favorite_count'], 2);
        expect(rows.single['last_modified'], isNotNull);
      },
    );

    test('skips missing or soft-deleted notes safely', () async {
      final dbPath = p.join(tempDir.path, 'thoughtecho.db');
      final db = await _openCurrentSchemaDatabase(dbPath);
      await db.insert('quotes', <String, Object?>{
        'id': validNoteId,
        'content': 'Deleted note',
        'date': '2025-12-11T08:00:00Z',
        'favorite_count': 3,
        'is_deleted': 1,
      });
      await db.close();

      expect(
        await DatabaseService.incrementFavoriteCountInBackground(validNoteId),
        isNull,
      );
      expect(
        await DatabaseService.incrementFavoriteCountInBackground(
          'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
        ),
        isNull,
      );

      final verifyDb = await databaseFactory.openDatabase(dbPath);
      final rows = await verifyDb.query(
        'quotes',
        columns: <String>['favorite_count'],
        where: 'id = ?',
        whereArgs: <Object?>[validNoteId],
      );
      await verifyDb.close();

      expect(rows.single['favorite_count'], 3);
    });

    test(
      'upgrades legacy v16 database without favorite_count before incrementing',
      () async {
        final dbPath = p.join(tempDir.path, 'thoughtecho.db');
        final legacyDb = await databaseFactory.openDatabase(
          dbPath,
          options: OpenDatabaseOptions(
            version: 16,
            onCreate: (db, version) async {
              await db.execute('''
              CREATE TABLE quotes (
                id TEXT PRIMARY KEY,
                content TEXT,
                date TEXT,
                source TEXT,
                source_author TEXT,
                source_work TEXT,
                category_id TEXT,
                color_hex TEXT,
                location TEXT,
                latitude REAL,
                longitude REAL,
                weather TEXT,
                temperature TEXT,
                edit_source TEXT,
                delta_content TEXT,
                day_period TEXT,
                last_modified TEXT
              )
            ''');
              await db.execute('''
              CREATE TABLE categories (
                id TEXT PRIMARY KEY,
                name TEXT,
                is_default INTEGER DEFAULT 0,
                icon_name TEXT,
                last_modified TEXT
              )
            ''');
            },
          ),
        );
        await legacyDb.insert('quotes', <String, Object?>{
          'id': validNoteId,
          'content': 'Legacy v16 note',
          'date': '2025-12-11T08:00:00Z',
        });
        await legacyDb.close();

        final updatedCount =
            await DatabaseService.incrementFavoriteCountInBackground(
          validNoteId,
        );
        expect(updatedCount, 1);

        final verifyDb = await databaseFactory.openDatabase(dbPath);
        final versionRows = await verifyDb.rawQuery('PRAGMA user_version');
        expect(
          versionRows.single.values.first,
          DatabaseSchemaManager.schemaVersion,
        );
        final rows = await verifyDb.query(
          'quotes',
          columns: <String>['favorite_count'],
          where: 'id = ?',
          whereArgs: <Object?>[validNoteId],
        );
        await verifyDb.close();

        expect(rows.single['favorite_count'], 1);
      },
    );

    test(
        'syncExternalFavoriteCount reads authoritative SQLite value instead of overwriting with stale snapshot',
        () async {
      final service = DatabaseService.forTesting();
      addTearDown(() async {
        service.dispose();
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      });

      await service.init();
      final quote = Quote(
        id: validNoteId,
        content: 'Foreground race note',
        date: '2025-12-11T08:00:00Z',
        favoriteCount: 0,
      );
      await service.addQuote(quote);

      // Foreground increments twice -> DB & memory both at 2
      await service.incrementFavoriteCount(validNoteId);
      await service.incrementFavoriteCount(validNoteId);
      // Foreground then resets -> DB & memory both at 0
      await service.resetFavoriteCount(validNoteId);

      // Stale background isolate message arrives late claiming count is 1
      await service.syncExternalFavoriteCount(validNoteId, 1);
      final afterResetQuotes = await service.getUserQuotes();
      expect(
        afterResetQuotes.firstWhere((q) => q.id == validNoteId).favoriteCount,
        0,
      );

      // Background increments in SQLite to 1, then foreground increments to 2
      expect(
        await DatabaseService.incrementFavoriteCountInBackground(validNoteId),
        1,
      );
      await service.incrementFavoriteCount(validNoteId);

      // Late background message with stale snapshot 1 must preserve DB truth (2)
      await service.syncExternalFavoriteCount(validNoteId, 1);
      final afterIncQuotes = await service.getUserQuotes();
      expect(
        afterIncQuotes.firstWhere((q) => q.id == validNoteId).favoriteCount,
        2,
      );
    });
  });

  group('handleSmartPushNotificationBackgroundAction', () {
    test('ignores non-favorite actions and invalid payloads', () async {
      var dbCalls = 0;

      final wrongAction = await handleSmartPushNotificationBackgroundAction(
        const NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: 101,
          actionId: 'other_action',
          payload: 'contentType:yearAgo|noteId:$validNoteId|notificationId:101',
        ),
        incrementFavorite: (_) async {
          dbCalls++;
          return 1;
        },
        skipPlatformBootstrap: true,
      );

      final invalidPayload = await handleSmartPushNotificationBackgroundAction(
        const NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: 102,
          actionId: SmartPushService.kFavoriteNotificationActionId,
          payload: 'contentType:dailyQuote|notificationId:102',
        ),
        incrementFavorite: (_) async {
          dbCalls++;
          return 1;
        },
        skipPlatformBootstrap: true,
      );

      expect(wrongAction, isNull);
      expect(invalidPayload, isNull);
      expect(dbCalls, 0);
    });

    test('increments favorite count, notifies main isolate, and deduplicates',
        () async {
      var count = 0;
      final notified = <(String, int)>[];
      var now = DateTime(2026, 12, 11, 10, 0, 0);

      Future<int?> inc(String id) async {
        expect(id, validNoteId);
        count++;
        return count;
      }

      const response = NotificationResponse(
        notificationResponseType:
            NotificationResponseType.selectedNotificationAction,
        id: 300000123,
        actionId: SmartPushService.kFavoriteNotificationActionId,
        payload:
            'contentType:yearAgo|noteId:$validNoteId|routeTarget:noteList|notificationId:300000123',
      );

      final first = await handleSmartPushNotificationBackgroundAction(
        response,
        incrementFavorite: inc,
        notifyMainIsolate: (id, c) => notified.add((id, c)),
        clock: () => now,
        skipPlatformBootstrap: true,
      );
      expect(first, 1);
      expect(notified, <(String, int)>[(validNoteId, 1)]);

      // Duplicate broadcast for the same notificationId within 60s is ignored
      now = now.add(const Duration(seconds: 10));
      final duplicate = await handleSmartPushNotificationBackgroundAction(
        response,
        incrementFavorite: inc,
        notifyMainIsolate: (id, c) => notified.add((id, c)),
        clock: () => now,
        skipPlatformBootstrap: true,
      );
      expect(duplicate, isNull);
      expect(count, 1);

      // A different notificationId for the same note is allowed immediately
      const secondNotifResponse = NotificationResponse(
        notificationResponseType:
            NotificationResponseType.selectedNotificationAction,
        id: 300000124,
        actionId: SmartPushService.kFavoriteNotificationActionId,
        payload:
            'contentType:pastNote|noteId:$validNoteId|routeTarget:noteList|notificationId:300000124',
      );
      final second = await handleSmartPushNotificationBackgroundAction(
        secondNotifResponse,
        incrementFavorite: inc,
        notifyMainIsolate: (id, c) => notified.add((id, c)),
        clock: () => now,
        skipPlatformBootstrap: true,
      );
      expect(second, 2);
      expect(notified, <(String, int)>[(validNoteId, 1), (validNoteId, 2)]);
    });
  });

  group('SmartPushService Android notification action integration', () {
    test(
        'registers background handler, attaches silent favorite action to Android note notifications, and syncs live isolate',
        () async {
      final prefs = _InMemoryPrefs();
      await prefs.setString(
        'app_settings',
        json.encode(<String, Object?>{'localeCode': 'zh'}),
      );
      final db = _StubDatabaseService(
        quotes: <Quote>[
          Quote(
            id: validNoteId,
            content: '一条值得反复回味的笔记内容',
            date: '2025-12-11T09:00:00Z',
          ),
        ],
      );
      final plugin = _FakeNotificationsPlugin();

      final service = SmartPushService(
        databaseService: db,
        locationService: _FakeLocationService(),
        mmkvService: prefs,
        notificationsPlugin: plugin,
        isAndroidOverride: true,
        isIOSOverride: false,
        nowProvider: () => DateTime(2026, 12, 11, 9, 0, 0),
        canScheduleExactAlarmsOverride: () async => true,
        registerPreScheduleRenewalOverride: () async {},
        cancelPreScheduleRenewalOverride: () async {},
      );
      addTearDown(service.dispose);

      await service.saveSettings(
        SmartPushSettings(
          enabled: true,
          dailyQuotePushEnabled: true,
          dailyQuotePushTime: const PushTimeSlot(
            hour: 9,
            minute: 45,
            enabled: true,
          ),
          pushMode: PushMode.custom,
          pushTimeSlots: const <PushTimeSlot>[
            PushTimeSlot(hour: 9, minute: 30, enabled: true),
          ],
        ),
      );

      await service.initialize();

      expect(
        plugin.registeredBackgroundCallback,
        equals(smartPushNotificationActionBackgroundHandler),
      );

      // Verify scheduled Android note notifications include the silent favorite action
      final noteNotifs = plugin.recorded
          .where((n) => (n.payload ?? '').contains('noteId:$validNoteId'))
          .toList();
      expect(noteNotifs, isNotEmpty);

      final actions = noteNotifs.first.details?.android?.actions;
      expect(actions, isNotNull);
      expect(actions, hasLength(1));
      expect(actions!.first.id, SmartPushService.kFavoriteNotificationActionId);
      expect(actions.first.title, '珍藏');
      expect(actions.first.showsUserInterface, isFalse);
      expect(actions.first.cancelNotification, isTrue);

      // Verify daily quote notifications keep Android actions empty
      final dailyQuoteNotifs = plugin.recorded
          .where((n) => (n.payload ?? '').startsWith('contentType:dailyQuote'))
          .toList();
      expect(dailyQuoteNotifs, isNotEmpty);
      expect(
        dailyQuoteNotifs.every(
          (n) => (n.details?.android?.actions ?? const []).isEmpty,
        ),
        isTrue,
      );

      // Verify immediate checkAndPush (show) path attaches Android favorite action
      await service.checkAndPush();
      final immediateNoteNotifs = plugin.recorded
          .where(
            (n) =>
                !n.isScheduled &&
                (n.payload ?? '').contains('noteId:$validNoteId'),
          )
          .toList();
      expect(immediateNoteNotifs, isNotEmpty);
      final immediateActions =
          immediateNoteNotifs.first.details?.android?.actions;
      expect(immediateActions, isNotNull);
      expect(immediateActions, hasLength(1));
      expect(
        immediateActions!.first.id,
        SmartPushService.kFavoriteNotificationActionId,
      );
      expect(immediateActions.first.title, '珍藏');
      expect(immediateActions.first.showsUserInterface, isFalse);
      expect(immediateActions.first.cancelNotification, isTrue);

      // Verify background action syncs live main isolate via IsolateNameServer
      final updated = await handleSmartPushNotificationBackgroundAction(
        const NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: 300000777,
          actionId: SmartPushService.kFavoriteNotificationActionId,
          payload:
              'contentType:pastNote|noteId:$validNoteId|routeTarget:noteList|notificationId:300000777',
        ),
        incrementFavorite: (_) async => 5,
        skipPlatformBootstrap: true,
      );
      expect(updated, 5);

      // Allow ReceivePort microtask/event delivery
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(db.syncedFavorites, <(String, int)>[(validNoteId, 5)]);

      // Verify foreground fallback handler increments favorite count & cancels notification without navigating
      await service.handleNotificationTapForTest(
        const NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          id: 300000888,
          actionId: SmartPushService.kFavoriteNotificationActionId,
          payload:
              'contentType:pastNote|noteId:$validNoteId|routeTarget:noteList|notificationId:300000888',
        ),
      );
      expect(db.incrementedIds, <String>[validNoteId]);
      expect(plugin.cancelledIds, contains(300000888));
    });

    test('uses English label when localeCode is en', () async {
      final prefs = _InMemoryPrefs();
      await prefs.setString(
        'app_settings',
        json.encode(<String, Object?>{'localeCode': 'en'}),
      );
      final db = _StubDatabaseService(
        quotes: <Quote>[
          Quote(
            id: validNoteId,
            content: 'A memorable note worth revisiting',
            date: '2025-12-11T09:00:00Z',
          ),
        ],
      );
      final plugin = _FakeNotificationsPlugin();

      final service = SmartPushService(
        databaseService: db,
        locationService: _FakeLocationService(),
        mmkvService: prefs,
        notificationsPlugin: plugin,
        isAndroidOverride: true,
        isIOSOverride: false,
        nowProvider: () => DateTime(2026, 12, 11, 9, 0, 0),
        canScheduleExactAlarmsOverride: () async => true,
        registerPreScheduleRenewalOverride: () async {},
        cancelPreScheduleRenewalOverride: () async {},
      );
      addTearDown(service.dispose);

      await service.saveSettings(
        SmartPushSettings(
          enabled: true,
          dailyQuotePushEnabled: false,
          pushMode: PushMode.custom,
          pushTimeSlots: const <PushTimeSlot>[
            PushTimeSlot(hour: 9, minute: 30, enabled: true),
          ],
        ),
      );

      await service.initialize();

      final noteNotifs = plugin.recorded
          .where((n) => (n.payload ?? '').contains('noteId:$validNoteId'))
          .toList();
      expect(noteNotifs, isNotEmpty);
      expect(
        noteNotifs.first.details?.android?.actions?.first.title,
        'Favorite',
      );
    });

    test(
      'does not attach Android favorite action on iOS notifications',
      () async {
        final prefs = _InMemoryPrefs();
        final db = _StubDatabaseService(
          quotes: <Quote>[
            Quote(
              id: validNoteId,
              content: 'iOS note test',
              date: '2025-12-11T09:00:00Z',
            ),
          ],
        );
        final plugin = _FakeNotificationsPlugin();

        final service = SmartPushService(
          databaseService: db,
          locationService: _FakeLocationService(),
          mmkvService: prefs,
          notificationsPlugin: plugin,
          isAndroidOverride: false,
          isIOSOverride: true,
          nowProvider: () => DateTime(2026, 12, 11, 9, 0, 0),
          canScheduleExactAlarmsOverride: () async => true,
          registerPreScheduleRenewalOverride: () async {},
          cancelPreScheduleRenewalOverride: () async {},
        );
        addTearDown(service.dispose);

        await service.saveSettings(
          SmartPushSettings(
            enabled: true,
            dailyQuotePushEnabled: false,
            pushMode: PushMode.custom,
            pushTimeSlots: const <PushTimeSlot>[
              PushTimeSlot(hour: 9, minute: 30, enabled: true),
            ],
          ),
        );

        await service.initialize();

        final noteNotifs = plugin.recorded
            .where((n) => (n.payload ?? '').contains('noteId:$validNoteId'))
            .toList();
        expect(noteNotifs, isNotEmpty);
        expect(noteNotifs.first.details?.android?.actions, isNull);
      },
    );
  });
}
