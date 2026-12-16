import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/pages/smart_push_settings_page.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/theme/app_theme.dart';
import 'package:thoughtecho/theme/theme_style.dart';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import '../../test_harness.dart';

class _TestSettingsService extends ChangeNotifier implements SettingsService {
  final AppSettings _appSettings = AppSettings();

  @override
  AppSettings get appSettings => _appSettings;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoopNotificationsPlugin implements FlutterLocalNotificationsPlugin {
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
  Future<void> cancelAll() async {}

  @override
  Future<void> cancel(int id, {String? tag}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeDatabaseService extends ChangeNotifier implements DatabaseService {
  @override
  Future<List<NoteTag>> getTags() async => const [];

  @override
  Future<List<Quote>> getAllQuotes({
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async =>
      const [];

  @override
  Future<List<Quote>> getQuotesForSmartPush({
    int limit = 200,
    String orderBy = 'q.date DESC',
    bool includeDeleted = false,
  }) async =>
      const [];

  @override
  Future<Map<String, dynamic>?> getLocalDailyQuote({
    String offlineQuoteSource = 'tagOnly',
  }) async =>
      null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MemoryPreferences implements AppPreferencesService {
  final Map<String, Object> values = {};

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

  setUpAll(() {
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

  setUp(() async {
    await TestHarness.initialize();
  });

  Future<void> pumpSmartPushSettingsPage(
    WidgetTester tester, {
    required SmartPushSettings initialSettings,
  }) async {
    final storage = _MemoryPreferences();
    storage.values['smart_push_settings_v2'] =
        jsonEncode(initialSettings.toJson());
    final db = _FakeDatabaseService();
    final smartPushService = SmartPushService(
      databaseService: db,
      locationService: LocationService(),
      mmkvService: storage,
      notificationsPlugin: _NoopNotificationsPlugin(),
      isAndroidOverride: false,
      isIOSOverride: false,
      canScheduleExactAlarmsOverride: () async => true,
      permissionStatusOverride: () async => const PushPermissionStatus(
        notificationEnabled: true,
        exactAlarmEnabled: true,
        batteryOptimizationExempted: true,
        manufacturer: 'generic',
        sdkVersion: 34,
        needsAutoStartPermission: false,
        autoStartGranted: true,
      ),
    );
    final settingsService = _TestSettingsService();
    addTearDown(settingsService.dispose);
    addTearDown(smartPushService.dispose);
    addTearDown(db.dispose);
    await smartPushService.loadSettingsForBackground();

    final appTheme = AppTheme();
    await appTheme.setThemeStyle(ThemeStyle.defaultStyle);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settingsService),
          ChangeNotifierProvider<DatabaseService>.value(value: db),
          ChangeNotifierProvider<SmartPushService>.value(
            value: smartPushService,
          ),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: appTheme.createLightThemeData(),
          home: const SmartPushSettingsPage(),
        ),
      ),
    );
    // 推进 _loadData 与 500ms 权限检查延迟
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
  }

  group('SmartPushSettingsPage 动画与模式切换测试', () {
    testWidgets('智能模式初始化不创建活跃 Ticker 且不挂载 SizeTransition', (
      tester,
    ) async {
      await pumpSmartPushSettingsPage(
        tester,
        initialSettings: SmartPushSettings.defaultSettings().copyWith(
          enabled: true,
          pushMode: PushMode.smart,
          showAdvancedOptions: true,
        ),
      );

      expect(find.byType(SmartPushSettingsPage), findsOneWidget);
      expect(find.byType(SizeTransition), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('切换至自定义模式后高级选项通过 AnimatedSize 正常展开与折叠', (
      tester,
    ) async {
      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

      await pumpSmartPushSettingsPage(
        tester,
        initialSettings: SmartPushSettings.defaultSettings().copyWith(
          enabled: true,
          pushMode: PushMode.smart,
          showAdvancedOptions: false,
        ),
      );

      // 切换至自定义模式
      final customModeFinder = find.text(l10n.smartPushModeCustom);
      await tester.ensureVisible(customModeFinder);
      await tester.tap(customModeFinder);
      await tester.pumpAndSettle();

      expect(find.byType(SizeTransition), findsNothing);
      expect(find.byType(AnimatedSize), findsOneWidget);
      expect(find.text(l10n.smartPushPastNoteTypes), findsNothing);

      // 展开高级选项
      final advancedHeaderFinder = find.text(l10n.smartPushAdvancedOptions);
      await tester.scrollUntilVisible(
        advancedHeaderFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(advancedHeaderFinder);
      await tester.pumpAndSettle();

      expect(find.text(l10n.smartPushPastNoteTypes), findsOneWidget);
      expect(find.text(l10n.smartPushTagFilter), findsOneWidget);

      // 再次点击折叠高级选项
      await tester.tap(advancedHeaderFinder);
      await tester.pumpAndSettle();

      expect(find.text(l10n.smartPushPastNoteTypes), findsNothing);
    });

    testWidgets('展开高级选项后切回智能模式重置折叠状态且页面销毁无资源泄漏', (
      tester,
    ) async {
      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

      await pumpSmartPushSettingsPage(
        tester,
        initialSettings: SmartPushSettings.defaultSettings().copyWith(
          enabled: true,
          pushMode: PushMode.custom,
          showAdvancedOptions: false,
        ),
      );

      // 展开高级选项
      final advancedHeaderFinder = find.text(l10n.smartPushAdvancedOptions);
      await tester.scrollUntilVisible(
        advancedHeaderFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(advancedHeaderFinder);
      await tester.pumpAndSettle();
      expect(find.text(l10n.smartPushPastNoteTypes), findsOneWidget);

      // 滚回顶部并切回智能模式
      final smartModeFinder = find.descendant(
        of: find.byType(ListView),
        matching: find.text(l10n.smartPushModeSmart),
      );
      await tester.scrollUntilVisible(
        smartModeFinder,
        -200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(smartModeFinder);
      await tester.pumpAndSettle();

      // 再次切回自定义模式时高级选项保持折叠
      final customModeFinder = find.descendant(
        of: find.byType(ListView),
        matching: find.text(l10n.smartPushModeCustom),
      );
      await tester.ensureVisible(customModeFinder);
      await tester.tap(customModeFinder);
      await tester.pumpAndSettle();

      expect(find.text(l10n.smartPushPastNoteTypes), findsNothing);

      // 卸载销毁页面不应抛出未释放 Ticker/AnimationController 异常
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
