import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/local_ai_settings.dart';
import 'package:thoughtecho/pages/settings_page.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/unified_log_service.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/services/webdav_sync_service.dart';
import 'package:thoughtecho/theme/app_theme.dart';
import 'package:thoughtecho/theme/theme_style.dart';

import '../../test_harness.dart';

class _ControllableSettingsService extends ChangeNotifier
    implements SettingsService {
  AppSettings _appSettings = AppSettings();
  String? _localeCode = 'zh';
  int _trashRetentionDays = 30;
  int _anniversarySimulatedYear = 0;
  final List<int> _anniversaryShownYears = const [];
  bool _noteListDisableCardShadows = false;
  bool _enableFirstOpenScrollPerfMonitor = false;
  bool _addNoteDialogAutoFocus = false;
  bool _addNoteDialogDeferAutoMetadata = false;
  String _noteCardMediaStyle = NoteCardMediaStyle.thumbnail;
  String _noteInsertAnimationType = 'scale';

  @override
  AppSettings get appSettings => _appSettings;

  @override
  LocalAISettings get localAISettings => const LocalAISettings();

  @override
  String? get localeCode => _localeCode;

  @override
  int get trashRetentionDays => _trashRetentionDays;

  @override
  int get anniversarySimulatedYear => _anniversarySimulatedYear;

  @override
  List<int> get anniversaryShownYears => _anniversaryShownYears;

  @override
  bool get noteListDisableCardShadows => _noteListDisableCardShadows;

  @override
  bool get enableFirstOpenScrollPerfMonitor =>
      _enableFirstOpenScrollPerfMonitor;

  @override
  bool get addNoteDialogAutoFocus => _addNoteDialogAutoFocus;

  @override
  bool get addNoteDialogDeferAutoMetadata => _addNoteDialogDeferAutoMetadata;

  @override
  String get noteCardMediaStyle => _noteCardMediaStyle;

  @override
  String get noteInsertAnimationType => _noteInsertAnimationType;

  /// Simulates unrelated SettingsService notifications (e.g. AI config,
  /// Hitokoto type, sync toggle, explore period).
  void notifyUnrelatedChange() {
    notifyListeners();
  }

  void setDefaultStartPageForTest(int value) {
    _appSettings = _appSettings.copyWith(defaultStartPage: value);
    notifyListeners();
  }

  void setDeveloperModeForTest(bool enabled) {
    _appSettings = _appSettings.copyWith(developerMode: enabled);
    notifyListeners();
  }

  void setAnniversarySimulatedYearForTest(int year) {
    _anniversarySimulatedYear = year;
    notifyListeners();
  }

  @override
  Future<void> setLocale(String? code) async {
    _localeCode = code;
    notifyListeners();
  }

  @override
  Future<void> setTrashRetentionDays(int days, {DateTime? modifiedAt}) async {
    _trashRetentionDays = days;
    notifyListeners();
  }

  @override
  Future<void> updateAppSettings(AppSettings settings) async {
    _appSettings = settings;
    notifyListeners();
  }

  @override
  Future<void> setNoteListDisableCardShadows(bool value) async {
    _noteListDisableCardShadows = value;
    notifyListeners();
  }

  @override
  Future<void> setEnableFirstOpenScrollPerfMonitor(bool value) async {
    _enableFirstOpenScrollPerfMonitor = value;
    notifyListeners();
  }

  @override
  Future<void> setAddNoteDialogAutoFocus(bool value) async {
    _addNoteDialogAutoFocus = value;
    notifyListeners();
  }

  @override
  Future<void> setAddNoteDialogDeferAutoMetadata(bool value) async {
    _addNoteDialogDeferAutoMetadata = value;
    notifyListeners();
  }

  @override
  Future<void> setNoteCardMediaStyle(String value) async {
    _noteCardMediaStyle = value;
    notifyListeners();
  }

  @override
  Future<void> setNoteInsertAnimationType(String value) async {
    _noteInsertAnimationType = value;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestLogService extends ChangeNotifier implements UnifiedLogService {
  @override
  bool get isPersistenceEnabled => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestWebDAVSyncService extends ChangeNotifier
    implements WebDAVSyncService {
  @override
  bool get enabled => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await TestHarness.initialize();
  });

  tearDown(() {
    SettingsPageState.debugOnBuild = null;
  });

  Future<
      ({
        _ControllableSettingsService settingsService,
        AppLocalizations l10n,
        Map<String, int> buildCounts,
        ValueNotifier<int> tabIndex,
      })> mountSettingsPage(
    WidgetTester tester, {
    required Size viewportSize,
    bool wrapInIndexedStack = false,
    bool initialDeveloperMode = false,
  }) async {
    tester.view.physicalSize = viewportSize;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final settingsService = _ControllableSettingsService();
    if (initialDeveloperMode) {
      settingsService.setDeveloperModeForTest(true);
    }
    final locationService = LocationService();
    final weatherService = WeatherService();
    final logService = _TestLogService();
    final webdavService = _TestWebDAVSyncService();
    final tabIndex = ValueNotifier<int>(1);

    addTearDown(settingsService.dispose);
    addTearDown(locationService.dispose);
    addTearDown(weatherService.dispose);
    addTearDown(logService.dispose);
    addTearDown(webdavService.dispose);
    addTearDown(tabIndex.dispose);

    final buildCounts = <String, int>{};
    SettingsPageState.debugOnBuild = (target) {
      buildCounts[target] = (buildCounts[target] ?? 0) + 1;
    };

    final appTheme = AppTheme();
    await appTheme.setThemeStyle(ThemeStyle.defaultStyle);
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

    final Widget home = wrapInIndexedStack
        ? ValueListenableBuilder<int>(
            valueListenable: tabIndex,
            builder: (context, index, _) => IndexedStack(
              index: index,
              children: const [
                Scaffold(body: SizedBox.shrink()),
                SettingsPage(),
              ],
            ),
          )
        : const SettingsPage();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settingsService),
          ChangeNotifierProvider<LocationService>.value(value: locationService),
          ChangeNotifierProvider<WeatherService>.value(value: weatherService),
          ChangeNotifierProvider<UnifiedLogService>.value(value: logService),
          ChangeNotifierProvider<WebDAVSyncService>.value(value: webdavService),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: appTheme.createLightThemeData(),
          home: home,
        ),
      ),
    );
    await tester.pumpAndSettle();

    return (
      settingsService: settingsService,
      l10n: l10n,
      buildCounts: buildCounts,
      tabIndex: tabIndex,
    );
  }

  testWidgets(
    '10 次无关 SettingsService 通知下（含 IndexedStack 后台常驻）设置页根与全部子项重建次数均为 0',
    (tester) async {
      final env = await mountSettingsPage(
        tester,
        viewportSize: const Size(800, 2600),
        wrapInIndexedStack: true,
      );

      // Simulate user switching away from Settings tab while IndexedStack keeps
      // SettingsPage mounted in the background.
      env.tabIndex.value = 0;
      await tester.pumpAndSettle();

      env.buildCounts.clear();

      for (var i = 0; i < 10; i++) {
        env.settingsService.notifyUnrelatedChange();
        await tester.pump();
      }

      expect(env.buildCounts['root'] ?? 0, 0);
      expect(env.buildCounts['section_location'] ?? 0, 0);
      expect(env.buildCounts['section_app_settings'] ?? 0, 0);
      expect(env.buildCounts['section_content_management'] ?? 0, 0);
      expect(env.buildCounts['section_about'] ?? 0, 0);
      expect(env.buildCounts['language_item'] ?? 0, 0);
      expect(env.buildCounts['default_start_page_item'] ?? 0, 0);
      expect(env.buildCounts['anniversary_banner'] ?? 0, 0);
      expect(env.buildCounts['trash_subtitle'] ?? 0, 0);
      expect(env.buildCounts['lab_section_outer'] ?? 0, 0);
      expect(env.buildCounts['lab_section_inner'] ?? 0, 0);
    },
  );

  testWidgets(
    '单字段精准更新仅重建对应最小子树，SettingsPageState.build 与兄弟区块重建次数为 0',
    (tester) async {
      final env = await mountSettingsPage(
        tester,
        viewportSize: const Size(800, 2600),
      );

      // 1. Update defaultStartPage: 0 -> 1
      env.buildCounts.clear();
      env.settingsService.setDefaultStartPageForTest(1);
      await tester.pump();

      expect(env.buildCounts['root'] ?? 0, 0);
      expect(env.buildCounts['default_start_page_item'] ?? 0, 1);
      expect(env.buildCounts['language_item'] ?? 0, 0);
      expect(env.buildCounts['trash_subtitle'] ?? 0, 0);
      expect(env.buildCounts['anniversary_banner'] ?? 0, 0);
      expect(env.buildCounts['lab_section_outer'] ?? 0, 0);
      expect(env.buildCounts['section_location'] ?? 0, 0);
      expect(env.buildCounts['section_app_settings'] ?? 0, 0);
      expect(env.buildCounts['section_content_management'] ?? 0, 0);
      expect(env.buildCounts['section_about'] ?? 0, 0);
      expect(find.text(env.l10n.settingsStartPageNotes), findsOneWidget);

      // 2. Update localeCode: 'zh' -> 'en'
      env.buildCounts.clear();
      await env.settingsService.setLocale('en');
      await tester.pump();

      expect(env.buildCounts['root'] ?? 0, 0);
      expect(env.buildCounts['language_item'] ?? 0, 1);
      expect(env.buildCounts['default_start_page_item'] ?? 0, 0);
      expect(env.buildCounts['trash_subtitle'] ?? 0, 0);
      expect(env.buildCounts['section_app_settings'] ?? 0, 0);
      expect(find.text(env.l10n.languageEnglish), findsOneWidget);

      // 3. Update trashRetentionDays: 30 -> 7
      env.buildCounts.clear();
      await env.settingsService.setTrashRetentionDays(7);
      await tester.pump();

      expect(env.buildCounts['root'] ?? 0, 0);
      expect(env.buildCounts['trash_subtitle'] ?? 0, 1);
      expect(env.buildCounts['language_item'] ?? 0, 0);
      expect(env.buildCounts['default_start_page_item'] ?? 0, 0);
      expect(env.buildCounts['section_content_management'] ?? 0, 0);
      expect(find.text(env.l10n.trashRetentionOption7Days), findsOneWidget);

      // 4. Update anniversarySimulatedYear: 0 -> 2
      env.buildCounts.clear();
      env.settingsService.setAnniversarySimulatedYearForTest(2);
      await tester.pump();

      expect(env.buildCounts['root'] ?? 0, 0);
      expect(env.buildCounts['anniversary_banner'] ?? 0, 1);
      expect(env.buildCounts['language_item'] ?? 0, 0);
      expect(env.buildCounts['default_start_page_item'] ?? 0, 0);
      expect(env.buildCounts['section_location'] ?? 0, 0);
      expect(env.buildCounts['section_about'] ?? 0, 0);
    },
  );

  testWidgets(
    '实验室区块双层 Selector 隔离：非开发者模式屏蔽通知，开发者模式仅响应实验室字段变更',
    (tester) async {
      final env = await mountSettingsPage(
        tester,
        viewportSize: const Size(800, 2600),
        initialDeveloperMode: false,
      );

      // Non-developer mode: unrelated notifications do not rebuild lab section.
      env.buildCounts.clear();
      for (var i = 0; i < 10; i++) {
        env.settingsService.notifyUnrelatedChange();
        await tester.pump();
      }
      expect(env.buildCounts['root'] ?? 0, 0);
      expect(env.buildCounts['lab_section_outer'] ?? 0, 0);
      expect(env.buildCounts['lab_section_inner'] ?? 0, 0);

      // Enable developer mode: outer & inner lab selectors build once, siblings 0.
      env.buildCounts.clear();
      env.settingsService.setDeveloperModeForTest(true);
      await tester.pump();

      expect(env.buildCounts['root'] ?? 0, 0);
      expect(env.buildCounts['lab_section_outer'] ?? 0, 1);
      expect(env.buildCounts['lab_section_inner'] ?? 0, 1);
      expect(env.buildCounts['section_location'] ?? 0, 0);
      expect(env.buildCounts['section_about'] ?? 0, 0);

      // Developer mode enabled: 10 unrelated notifications still produce 0 rebuilds.
      env.buildCounts.clear();
      for (var i = 0; i < 10; i++) {
        env.settingsService.notifyUnrelatedChange();
        await tester.pump();
      }
      expect(env.buildCounts['root'] ?? 0, 0);
      expect(env.buildCounts['lab_section_outer'] ?? 0, 0);
      expect(env.buildCounts['lab_section_inner'] ?? 0, 0);

      // Toggle a lab-specific field: only inner selector rebuilds once.
      env.buildCounts.clear();
      await env.settingsService.setNoteListDisableCardShadows(true);
      await tester.pump();

      expect(env.buildCounts['root'] ?? 0, 0);
      expect(env.buildCounts['lab_section_outer'] ?? 0, 0);
      expect(env.buildCounts['lab_section_inner'] ?? 0, 1);
      expect(env.buildCounts['language_item'] ?? 0, 0);
      expect(env.buildCounts['default_start_page_item'] ?? 0, 0);
      expect(env.buildCounts['section_about'] ?? 0, 0);
    },
  );

  testWidgets(
    '首屏按区块懒加载：视口外底部区块延迟构建，且应用设置卡片功能引导锚点首屏可用',
    (tester) async {
      final env = await mountSettingsPage(
        tester,
        viewportSize: const Size(800, 600),
      );

      // Top visible sections are built on initial frame.
      expect(env.buildCounts['root'] ?? 0, 1);
      expect(env.buildCounts['section_location'] ?? 0, 1);
      expect(env.buildCounts['section_app_settings'] ?? 0, 1);

      // Offscreen bottom sections are lazily deferred until scrolled near.
      expect(env.buildCounts['section_about'] ?? 0, 0);
      expect(env.buildCounts['lab_section_outer'] ?? 0, 0);

      // Feature guide anchor entries in App Settings card have laid-out RenderBoxes.
      for (final label in [
        env.l10n.settingsPreferences,
        env.l10n.settingsDefaultStartPage,
        env.l10n.settingsTheme,
      ]) {
        final finder = find.text(label);
        expect(finder, findsOneWidget);
        final renderObject = tester.renderObject(finder);
        expect(renderObject, isA<RenderBox>());
        expect((renderObject as RenderBox).hasSize, isTrue);
      }

      // Scrolling down triggers lazy build of About and Lab sections.
      final checkUpdateFinder = find.text(env.l10n.settingsCheckUpdate);
      await tester.scrollUntilVisible(
        checkUpdateFinder,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(env.buildCounts['section_about'] ?? 0, greaterThanOrEqualTo(1));
      expect(
        env.buildCounts['lab_section_outer'] ?? 0,
        greaterThanOrEqualTo(1),
      );
    },
  );
}
