import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:thoughtecho/config/release_highlights.dart';
import 'package:thoughtecho/controllers/search_controller.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/anniversary_participation.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/local_ai_settings.dart';
import 'package:thoughtecho/models/multi_ai_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/pages/explore_page.dart';
import 'package:thoughtecho/pages/home/daily_prompt_panel.dart';
import 'package:thoughtecho/pages/home_page.dart';
import 'package:thoughtecho/pages/settings_page.dart';
import 'package:thoughtecho/models/ai_task.dart';
import 'package:thoughtecho/services/ai_service.dart';
import 'package:thoughtecho/services/clipboard_service.dart';
import 'package:thoughtecho/services/connectivity_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/excerpt_intent_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/insight_history_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/services/memory_interaction_ledger.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/widgets/add_note_dialog.dart';
import 'package:thoughtecho/widgets/daily_quote_view.dart';
import 'package:thoughtecho/widgets/note_list_view.dart';

import '../../test_harness.dart';

class MockDatabaseService extends ChangeNotifier implements DatabaseService {
  final StreamController<List<NoteTag>> _tagsStreamController =
      StreamController<List<NoteTag>>.broadcast();
  List<NoteTag> _tags = const [];
  int getTagsCallCount = 0;

  void emitTags(List<NoteTag> tags) {
    _tags = List<NoteTag>.unmodifiable(tags);
    _tagsStreamController.add(_tags);
  }

  @override
  Stream<List<NoteTag>> watchTags() => _tagsStreamController.stream;

  @override
  Future<List<NoteTag>> getTags() async {
    getTagsCallCount++;
    return _tags;
  }

  @override
  void dispose() {
    _tagsStreamController.close();
    super.dispose();
  }

  @override
  bool isInitialized = true;
  @override
  bool get hasMoreQuotes => false;
  @override
  Stream<List<Quote>> watchQuotes({
    List<String>? tagIds,
    String? categoryId,
    int limit = 20,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool includeDeleted = false,
  }) =>
      Stream.value([]);
  @override
  Future<List<Quote>> getAllQuotes({
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async =>
      [];
  @override
  Future<List<Quote>> getQuotesForPeriod(
    DateTime start,
    DateTime end, {
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async =>
      [];
  @override
  Future<Map<String, dynamic>?> getLocalDailyQuote({
    String offlineQuoteSource = 'tagOnly',
  }) async =>
      null;
  @override
  Future<List<Quote>> getQuotesForSmartPush({
    int limit = 5000,
    String orderBy = 'date DESC',
    bool includeDeleted = false,
  }) async =>
      const <Quote>[];
  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async =>
      null;
  @override
  Future<bool> isQuoteHidden(String id) async => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockSettingsService extends ChangeNotifier implements SettingsService {
  bool _showFavoriteButton = true;
  @override
  bool get showFavoriteButton => _showFavoriteButton;

  @override
  Future<void> setShowFavoriteButton(bool value) async {
    if (_showFavoriteButton != value) {
      _showFavoriteButton = value;
      notifyListeners();
    }
  }

  void notifyUnrelatedChange() {
    notifyListeners();
  }

  String _exploreSelectedPeriod = 'week';
  @override
  String get exploreSelectedPeriod => _exploreSelectedPeriod;
  @override
  Future<void> setExploreSelectedPeriod(String period) async {
    _exploreSelectedPeriod = period;
    notifyListeners();
  }

  @override
  bool get todayThoughtsUseAI => false;
  @override
  AppSettings get appSettings =>
      AppSettings.defaultSettings().copyWith(useLocalQuotesOnly: true);
  @override
  ThemeMode get themeMode => ThemeMode.system;
  @override
  String get noteInsertAnimationType => 'fade';
  @override
  String? get localeCode => null;
  @override
  bool get excerptIntentEnabled => true;
  @override
  bool get prioritizeBoldContentInCollapse => false;
  @override
  bool get sentryDisclosureShown => true;
  // 已经看过当前版本的更新说明：本用例不测那一页，别让它盖住首页。
  @override
  String get lastSeenReleaseVersion => ReleaseHighlights.latestVersion;
  @override
  Future<void> setLastSeenReleaseVersion(String version) async {}
  @override
  bool get skipNonFullscreenEditor => false;
  @override
  bool get reportInsightsUseAI => false;
  @override
  String get offlineQuoteSource => 'all';
  @override
  String get dailyQuoteProvider => 'hitokoto';
  @override
  List<String> get apiNinjasCategories => const [];
  @override
  String? get defaultAuthor => null;
  @override
  String? get defaultSource => null;
  @override
  List<String> get defaultTagIds => const [];
  @override
  bool get autoAttachLocation => false;
  @override
  bool get autoAttachWeather => false;
  @override
  bool get enableFirstOpenScrollPerfMonitor => false;
  @override
  bool get addNoteDialogDeferAutoMetadata => false;
  @override
  bool get addNoteDialogAutoFocus => false;
  @override
  LocalAISettings get localAISettings => LocalAISettings.defaultSettings();
  // 本用例不配置 AI provider：每日提示面板据此判定"未配置"并走本地提示。
  @override
  MultiAISettings get multiAISettings => const MultiAISettings();
  @override
  int get anniversarySimulatedYear => 0;
  @override
  Future<void> setAnniversarySimulatedYear(int year) async {}
  @override
  Future<void> setAnniversarySimulationEnabled(
    bool enabled, {
    required int year,
  }) async {}
  @override
  bool get anniversaryAnimationEnabled => true;
  @override
  Future<void> setAnniversaryAnimationEnabled(bool enabled) async {}
  // 设置页的庆典横幅要读参与记录来发勋章，没有记录就是一枚都没有。
  @override
  List<AnniversaryParticipation> get anniversaryParticipation => const [];
  bool _homeMemoryCardEnabled = true;
  bool _homeDailyQuoteCardEnabled = true;
  @override
  bool get homeMemoryCardEnabled => _homeMemoryCardEnabled;
  @override
  bool get homeDailyQuoteCardEnabled => _homeDailyQuoteCardEnabled;
  @override
  Future<bool> setHomeMemoryCardEnabled(bool enabled) async {
    if (!enabled && !_homeDailyQuoteCardEnabled) return false;
    _homeMemoryCardEnabled = enabled;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> setHomeDailyQuoteCardEnabled(bool enabled) async {
    if (!enabled && !_homeMemoryCardEnabled) return false;
    _homeDailyQuoteCardEnabled = enabled;
    notifyListeners();
    return true;
  }

  @override
  List<int> get anniversaryShownYears => const [];
  @override
  Future<void> resetAnniversaryParticipation() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockSearchController extends ChangeNotifier
    implements NoteSearchController {
  String _searchQuery = '';
  bool _isSearching = false;
  String? _searchError;

  @override
  String get searchQuery => _searchQuery;
  @override
  bool get isSearching => _isSearching;
  @override
  String? get searchError => _searchError;

  @override
  void setSearchState(bool isSearching) {
    if (_isSearching != isSearching) {
      _isSearching = isSearching;
      notifyListeners();
    }
  }

  @override
  void updateSearch(String query) {
    if (_searchQuery != query) {
      _searchQuery = query;
      notifyListeners();
    }
  }

  @override
  void clearSearch() {
    if (_searchQuery.isNotEmpty || _isSearching || _searchError != null) {
      _searchQuery = '';
      _isSearching = false;
      _searchError = null;
      notifyListeners();
    }
  }

  void notifyUnrelatedChange() {
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockConnectivityService extends ChangeNotifier
    implements ConnectivityService {
  @override
  bool get isConnected => true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockAIService extends ChangeNotifier implements AIService {
  @override
  bool hasValidApiKey({AITask? task}) => false;

  // 探索页在所选周期一条笔记都没有时也要说一句话，没开 AI 就走这条本地模板。
  // 首页把探索页挂在一个标签页里，测试数据里又没有笔记，所以这条必然被走到。
  @override
  String buildLocalEmptyPeriodInsight({
    required String periodLabel,
    int? daysSinceLastNote,
    bool everWroteAnything = true,
    bool isFallback = false,
  }) =>
      '$periodLabel还没有落笔。';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockLocationService extends ChangeNotifier implements LocationService {
  @override
  String? get city => 'Test City';
  @override
  bool get hasLocationPermission => false;
  @override
  String? get currentAddress => 'Test Address';
  @override
  bool get hasCoordinates => false;
  @override
  String getFormattedLocation() => 'Test Address';
  @override
  String getDisplayLocation() => 'Test Address';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockWeatherService extends ChangeNotifier implements WeatherService {
  String? _currentWeather = 'Sunny';
  String? _temperature = '20°C';
  IconData _weatherIconData = Icons.wb_sunny;

  @override
  String? get currentWeather => _currentWeather;
  set currentWeather(String? value) {
    _currentWeather = value;
  }

  @override
  String? get temperature => _temperature;
  set temperature(String? value) {
    _temperature = value;
  }

  @override
  bool get hasData => true;

  @override
  String getFormattedWeather(AppLocalizations l10n) =>
      '$_currentWeather $_temperature';

  @override
  IconData getWeatherIconData() => _weatherIconData;
  set weatherIconData(IconData value) {
    _weatherIconData = value;
  }

  void updateWeather({String? weather, String? temp, IconData? icon}) {
    if (weather != null) _currentWeather = weather;
    if (temp != null) _temperature = temp;
    if (icon != null) _weatherIconData = icon;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockExcerptIntentService implements ExcerptIntentService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockSmartPushService extends ChangeNotifier implements SmartPushService {
  final MemoryInteractionLedger _interactionLedger =
      MemoryInteractionLedger.inMemory();

  @override
  MemoryInteractionLedger get interactionLedger => _interactionLedger;

  @override
  SmartPushSettings get settings => SmartPushSettings.defaultSettings();
  @override
  String? consumePendingTargetNoteId() => null;
  @override
  String? consumePendingHomeMemoryNoteId() => null;
  @override
  bool consumePendingHomeDailyQuoteFocus() => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockFeatureGuideService extends ChangeNotifier
    implements FeatureGuideService {
  @override
  bool hasShown(String guideId) => true;
  @override
  Future<void> markAsShown(String guideId) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockClipboardService extends ChangeNotifier implements ClipboardService {
  @override
  bool get enableClipboardMonitoring => false;
  @override
  Future<Map<String, dynamic>?> checkClipboard() async => null;
  @override
  void showClipboardCapturePrompt(
    BuildContext context,
    Map<String, dynamic> clipboardData, {
    required ClipboardCaptureAccepted onAccept,
  }) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockInsightHistoryService extends ChangeNotifier
    implements InsightHistoryService {
  @override
  PeriodicInsight? getInsightBySignature(String signature) => null;
  @override
  Future<void> addInsight({
    required String insight,
    required String periodType,
    required String periodLabel,
    bool isAiGenerated = true,
    String? dataSignature,
  }) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() async {
    await TestHarness.initialize();
  });

  group('HomePage Widget Tests', () {
    late MockDatabaseService mockDatabaseService;
    late MockSettingsService mockSettingsService;
    late MockSearchController mockSearchController;
    late MockConnectivityService mockConnectivityService;
    late MockAIService mockAIService;
    late MockLocationService mockLocationService;
    late MockWeatherService mockWeatherService;
    late MockExcerptIntentService mockExcerptIntentService;
    late MockSmartPushService mockSmartPushService;
    late MockFeatureGuideService mockFeatureGuideService;
    late MockClipboardService mockClipboardService;
    late MockInsightHistoryService mockInsightHistoryService;

    setUp(() async {
      mockDatabaseService = MockDatabaseService();
      mockSettingsService = MockSettingsService();
      mockSearchController = MockSearchController();
      mockConnectivityService = MockConnectivityService();
      mockAIService = MockAIService();
      mockLocationService = MockLocationService();
      mockWeatherService = MockWeatherService();
      mockExcerptIntentService = MockExcerptIntentService();
      mockSmartPushService = MockSmartPushService();
      mockFeatureGuideService = MockFeatureGuideService();
      mockClipboardService = MockClipboardService();
      mockInsightHistoryService = MockInsightHistoryService();
    });

    Widget createWidgetUnderTest({HomePage home = const HomePage()}) {
      return MultiProvider(
        providers: [
          Provider<bool>.value(value: true),
          ChangeNotifierProvider<SmartPushService>.value(
              value: mockSmartPushService),
          ChangeNotifierProvider<FeatureGuideService>.value(
              value: mockFeatureGuideService),
          ChangeNotifierProvider<ClipboardService>.value(
              value: mockClipboardService),
          ChangeNotifierProvider<InsightHistoryService>.value(
              value: mockInsightHistoryService),
          ChangeNotifierProvider<DatabaseService>.value(
              value: mockDatabaseService),
          ChangeNotifierProvider<SettingsService>.value(
              value: mockSettingsService),
          ChangeNotifierProvider<NoteSearchController>.value(
              value: mockSearchController),
          ChangeNotifierProvider<ConnectivityService>.value(
              value: mockConnectivityService),
          ChangeNotifierProvider<AIService>.value(value: mockAIService),
          ChangeNotifierProvider<LocationService>.value(
              value: mockLocationService),
          ChangeNotifierProvider<WeatherService>.value(
              value: mockWeatherService),
          Provider<ExcerptIntentService>.value(value: mockExcerptIntentService),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: home,
        ),
      );
    }

    Future<void> pumpHomePage(
      WidgetTester tester, {
      HomePage home = const HomePage(),
    }) async {
      await tester.pumpWidget(createWidgetUnderTest(home: home));
      await tester.pumpAndSettle();
      // NoteListView 会在首次数据加载后保留 1.5s 滚动保护期。
      await tester.pump(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();
    }

    testWidgets(
        'should render DailyQuoteView and HomeDailyPromptPanel on initial load',
        (WidgetTester tester) async {
      await pumpHomePage(tester);

      expect(find.byType(DailyQuoteView), findsOneWidget);
      expect(find.byType(HomeDailyPromptPanel), findsOneWidget);

      // Floating action button should be present
      expect(find.byType(FloatingActionButton), findsOneWidget);
    });

    testWidgets(
        'should isolate DailyQuoteView and HomeDailyPromptPanel within independent RepaintBoundary nodes',
        (WidgetTester tester) async {
      await pumpHomePage(tester);

      final dailyQuoteFinder = find.byType(DailyQuoteView);
      final promptPanelFinder = find.byType(HomeDailyPromptPanel);

      expect(dailyQuoteFinder, findsOneWidget);
      expect(promptPanelFinder, findsOneWidget);

      final dailyQuoteRender = tester.renderObject(dailyQuoteFinder);
      expect(dailyQuoteRender.parent, isA<RenderRepaintBoundary>());
      final RenderRepaintBoundary dailyQuoteBoundary =
          dailyQuoteRender.parent! as RenderRepaintBoundary;
      expect(dailyQuoteBoundary.isRepaintBoundary, isTrue);

      final promptPanelRender = tester.renderObject(promptPanelFinder);
      expect(promptPanelRender.parent, isA<RenderRepaintBoundary>());
      final RenderRepaintBoundary promptPanelBoundary =
          promptPanelRender.parent! as RenderRepaintBoundary;
      expect(promptPanelBoundary.isRepaintBoundary, isTrue);

      expect(identical(dailyQuoteBoundary, promptPanelBoundary), isFalse);

      // Verify each RepaintBoundary owns an independent OffsetLayer
      expect(dailyQuoteBoundary.debugLayer, isA<OffsetLayer>());
      expect(promptPanelBoundary.debugLayer, isA<OffsetLayer>());
      expect(
          identical(
              dailyQuoteBoundary.debugLayer, promptPanelBoundary.debugLayer),
          isFalse);

      // Verify guide keys remain functional
      final promptPanelWidget =
          tester.widget<HomeDailyPromptPanel>(promptPanelFinder);
      expect(
          promptPanelWidget.key, isA<GlobalKey<HomeDailyPromptPanelState>>());
      final promptKey =
          promptPanelWidget.key! as GlobalKey<HomeDailyPromptPanelState>;
      expect(promptKey.currentState, isNotNull);

      // Verify repaint boundary isolation: marking dailyQuoteRender as dirty terminates at boundary
      dailyQuoteRender.markNeedsPaint();
      expect(dailyQuoteBoundary.debugNeedsPaint, isTrue);
      expect(dailyQuoteBoundary.parent!.debugNeedsPaint, isFalse);
      expect(promptPanelBoundary.debugNeedsPaint, isFalse);

      await tester.pump();
      expect(dailyQuoteBoundary.debugNeedsPaint, isFalse);

      // Verify repaint boundary isolation: marking promptPanelRender as dirty terminates at boundary
      promptPanelRender.markNeedsPaint();
      expect(promptPanelBoundary.debugNeedsPaint, isTrue);
      expect(promptPanelBoundary.parent!.debugNeedsPaint, isFalse);
      expect(dailyQuoteBoundary.debugNeedsPaint, isFalse);

      await tester.pump();
      expect(promptPanelBoundary.debugNeedsPaint, isFalse);

      // Verify AppBar / weather state changes do not repaint cards
      final beforeQuoteSym = dailyQuoteBoundary.debugSymmetricPaintCount;
      final beforeQuoteAsym = dailyQuoteBoundary.debugAsymmetricPaintCount;
      final beforePromptSym = promptPanelBoundary.debugSymmetricPaintCount;
      final beforePromptAsym = promptPanelBoundary.debugAsymmetricPaintCount;

      mockWeatherService.updateWeather(
        weather: 'Rainy',
        temp: '18°C',
        icon: Icons.grain,
      );

      // Verify dirtiness does not propagate to card repaint boundaries prior to pump
      expect(dailyQuoteBoundary.debugNeedsPaint, isFalse);
      expect(promptPanelBoundary.debugNeedsPaint, isFalse);

      await tester.pump();

      // Weather text update is reflected in the AppBar
      expect(find.textContaining('18°C'), findsOneWidget);

      // Verify neither card repainted across the frame: paint counts remain unchanged
      expect(
          dailyQuoteBoundary.debugSymmetricPaintCount, equals(beforeQuoteSym));
      expect(dailyQuoteBoundary.debugAsymmetricPaintCount,
          equals(beforeQuoteAsym));
      expect(promptPanelBoundary.debugSymmetricPaintCount,
          equals(beforePromptSym));
      expect(promptPanelBoundary.debugAsymmetricPaintCount,
          equals(beforePromptAsym));
      expect(dailyQuoteBoundary.debugNeedsPaint, isFalse);
      expect(promptPanelBoundary.debugNeedsPaint, isFalse);

      // Export screenshots of isolated repaint boundaries for verification
      await tester.runAsync(() async {
        final dailyQuoteImage =
            await dailyQuoteBoundary.toImage(pixelRatio: 2.0);
        final dailyQuoteByteData =
            await dailyQuoteImage.toByteData(format: ui.ImageByteFormat.png);
        dailyQuoteImage.dispose();
        if (dailyQuoteByteData != null) {
          File(p.join(Directory.systemTemp.path,
                  'daily_quote_isolated_boundary.png'))
              .writeAsBytesSync(dailyQuoteByteData.buffer.asUint8List());
        }

        final promptPanelImage =
            await promptPanelBoundary.toImage(pixelRatio: 2.0);
        final promptPanelByteData =
            await promptPanelImage.toByteData(format: ui.ImageByteFormat.png);
        promptPanelImage.dispose();
        if (promptPanelByteData != null) {
          File(p.join(Directory.systemTemp.path,
                  'daily_prompt_panel_isolated_boundary.png'))
              .writeAsBytesSync(promptPanelByteData.buffer.asUint8List());
        }
      });
    });

    testWidgets('should navigate to NoteListView when second tab is tapped',
        (WidgetTester tester) async {
      await pumpHomePage(tester);

      // Tap the second tab (Notes)
      await tester.tap(find.byIcon(Icons.book_outlined));
      await tester.pumpAndSettle();

      expect(find.byType(NoteListView), findsOneWidget);
    });

    testWidgets('should navigate to ExplorePage when third tab is tapped',
        (WidgetTester tester) async {
      await pumpHomePage(tester);

      // Tap the third tab (Insights)
      await tester.tap(find.byIcon(Icons.auto_awesome_outlined));
      await tester.pumpAndSettle();

      expect(find.byType(ExplorePage), findsOneWidget);
      final homeScaffold = tester.widget<Scaffold>(
        find
            .descendant(
              of: find.byType(HomePage),
              matching: find.byType(Scaffold),
            )
            .first,
      );
      expect(homeScaffold.appBar, isNull);
      expect(find.byType(SafeArea), findsWidgets);
    });

    testWidgets('should navigate to SettingsPage when fourth tab is tapped',
        (WidgetTester tester) async {
      await pumpHomePage(tester);

      // Tap the fourth tab (Settings)
      await tester.tap(find.byIcon(Icons.settings_outlined));
      await tester.pumpAndSettle();

      expect(find.byType(SettingsPage), findsOneWidget);
    });

    testWidgets('short location chip keeps its natural visual width',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 400,
                child: HomeLocationWeatherDisplay(
                  key: HomeLocationWeatherDisplay.chipKey,
                  locationText: 'Beijing',
                  weatherText: 'Sunny 18°C',
                  weatherIcon: Icons.wb_sunny,
                ),
              ),
            ),
          ),
        ),
      );

      final chipSize = tester.getSize(
        find.descendant(
          of: find.byKey(HomeLocationWeatherDisplay.chipKey),
          matching: find.byType(FittedBox),
        ),
      );

      expect(chipSize.width, lessThan(360));
      expect(tester.takeException(), isNull);
    });

    testWidgets('long English location chip uses remaining title space',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(320, 200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              title: const Row(
                children: [
                  Text('ThoughtEcho'),
                  SizedBox(width: 8),
                  Expanded(
                    child: HomeLocationWeatherDisplay(
                      key: HomeLocationWeatherDisplay.chipKey,
                      locationText:
                          'Washington, District of Columbia, United States',
                      weatherText: 'Partly cloudy 18°C',
                      weatherIcon: Icons.cloud,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      final titleSize = tester.getSize(find.text('ThoughtEcho'));
      final chipSize = tester.getSize(
        find.descendant(
          of: find.byKey(HomeLocationWeatherDisplay.chipKey),
          matching: find.byType(FittedBox),
        ),
      );

      expect(titleSize.width, greaterThan(80));
      expect(chipSize.width, lessThanOrEqualTo(320 - titleSize.width - 8));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'should only rebuild NoteListView when showFavoriteButton changes, not on unrelated SettingsService notifications',
        (WidgetTester tester) async {
      await pumpHomePage(tester);

      // Tap the second tab (Notes)
      await tester.tap(find.byIcon(Icons.book_outlined));
      await tester.pumpAndSettle();

      expect(find.byType(NoteListView), findsOneWidget);
      final initialNoteListView =
          tester.widget<NoteListView>(find.byType(NoteListView));
      expect(initialNoteListView.onFavorite, isNotNull);
      expect(initialNoteListView.onLongPressFavorite, isNotNull);

      // Trigger unrelated SettingsService notifications (e.g. sync progress, auto backup)
      mockSettingsService.notifyUnrelatedChange();
      await tester.pump();

      // NoteListView widget instance should remain identical because Selector did not re-run builder
      final noteListViewAfterUnrelated =
          tester.widget<NoteListView>(find.byType(NoteListView));
      expect(
        identical(noteListViewAfterUnrelated, initialNoteListView),
        isTrue,
        reason:
            'NoteListView should not rebuild on unrelated SettingsService updates',
      );

      // Toggle showFavoriteButton to false
      mockSettingsService.setShowFavoriteButton(false);
      await tester.pump();

      final noteListViewDisabled =
          tester.widget<NoteListView>(find.byType(NoteListView));
      expect(
        identical(noteListViewDisabled, initialNoteListView),
        isFalse,
        reason:
            'NoteListView should rebuild when showFavoriteButton setting changes',
      );
      expect(noteListViewDisabled.onFavorite, isNull);
      expect(noteListViewDisabled.onLongPressFavorite, isNull);

      // Toggle showFavoriteButton back to true
      mockSettingsService.setShowFavoriteButton(true);
      await tester.pump();

      final noteListViewEnabled =
          tester.widget<NoteListView>(find.byType(NoteListView));
      expect(
        identical(noteListViewEnabled, noteListViewDisabled),
        isFalse,
        reason:
            'NoteListView should rebuild when showFavoriteButton is re-enabled',
      );
      expect(noteListViewEnabled.onFavorite, isNotNull);
      expect(noteListViewEnabled.onLongPressFavorite, isNotNull);
    });

    testWidgets(
        'should only rebuild NoteListView when searchQuery changes, not on unrelated NoteSearchController notifications',
        (WidgetTester tester) async {
      await pumpHomePage(tester);

      // Tap the second tab (Notes)
      await tester.tap(find.byIcon(Icons.book_outlined));
      await tester.pumpAndSettle();

      expect(find.byType(NoteListView), findsOneWidget);
      final initialNoteListView =
          tester.widget<NoteListView>(find.byType(NoteListView));
      expect(initialNoteListView.searchQuery, '');

      // Trigger unrelated NoteSearchController notifications (e.g. setSearchState or notifyUnrelatedChange)
      mockSearchController.setSearchState(true);
      await tester.pump();

      // NoteListView widget instance should remain identical because Selector did not re-run builder
      final noteListViewAfterSearchState =
          tester.widget<NoteListView>(find.byType(NoteListView));
      expect(
        identical(noteListViewAfterSearchState, initialNoteListView),
        isTrue,
        reason:
            'NoteListView should not rebuild on NoteSearchController search state changes',
      );

      mockSearchController.notifyUnrelatedChange();
      await tester.pump();

      final noteListViewAfterUnrelated =
          tester.widget<NoteListView>(find.byType(NoteListView));
      expect(
        identical(noteListViewAfterUnrelated, initialNoteListView),
        isTrue,
        reason:
            'NoteListView should not rebuild on unrelated NoteSearchController notifications',
      );

      // Change searchQuery
      mockSearchController.updateSearch('flutter');
      await tester.pump();

      final noteListViewAfterQuery =
          tester.widget<NoteListView>(find.byType(NoteListView));
      expect(
        identical(noteListViewAfterQuery, initialNoteListView),
        isFalse,
        reason:
            'NoteListView should rebuild when NoteSearchController searchQuery changes',
      );
      expect(noteListViewAfterQuery.searchQuery, 'flutter');

      // Test onSearchChanged callback invokes updateSearch
      noteListViewAfterQuery.onSearchChanged('dart');
      await tester.pump();

      expect(mockSearchController.searchQuery, 'dart');
      final noteListViewAfterCallback =
          tester.widget<NoteListView>(find.byType(NoteListView));
      expect(noteListViewAfterCallback.searchQuery, 'dart');
    });

    testWidgets(
        'lazily mounts offscreen tabs on first frame, activates Notes tab immediately on targetNoteId deep link, and keeps visited tabs alive',
        (WidgetTester tester) async {
      await tester.pumpWidget(createWidgetUnderTest());
      await tester.pump();

      // Default tab 0 mounts only DailyQuoteView on the very first frame
      expect(
        find.byType(DailyQuoteView, skipOffstage: false),
        findsOneWidget,
      );
      expect(find.byType(NoteListView, skipOffstage: false), findsNothing);
      expect(find.byType(ExplorePage, skipOffstage: false), findsNothing);
      expect(find.byType(SettingsPage, skipOffstage: false), findsNothing);

      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();

      // Visiting Notes tab mounts NoteListView(isActive: true) and keeps its State alive after switching to Explore
      await tester.tap(find.byIcon(Icons.book_outlined));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();
      expect(find.byType(NoteListView, skipOffstage: false), findsOneWidget);
      final noteListState = tester.state<NoteListViewState>(
        find.byType(NoteListView, skipOffstage: false),
      );
      expect(
        tester
            .widget<NoteListView>(
              find.byType(NoteListView, skipOffstage: false),
            )
            .isActive,
        isTrue,
      );

      await tester.tap(find.byIcon(Icons.auto_awesome_outlined));
      await tester.pumpAndSettle();
      expect(find.byType(ExplorePage, skipOffstage: false), findsOneWidget);
      expect(find.byType(NoteListView, skipOffstage: false), findsOneWidget);
      expect(
        identical(
          tester.state<NoteListViewState>(
            find.byType(NoteListView, skipOffstage: false),
          ),
          noteListState,
        ),
        isTrue,
      );
      expect(
        tester
            .widget<NoteListView>(
              find.byType(NoteListView, skipOffstage: false),
            )
            .isActive,
        isFalse,
      );
    });

    testWidgets(
        'activates Notes tab immediately on cold start when initialTargetNoteId deep link is present',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        createWidgetUnderTest(
          home: const HomePage(initialTargetNoteId: 'deep-link-note-1'),
        ),
      );
      await tester.pump();

      // Notes tab must already be mounted and active on the very first frame
      expect(find.byType(DailyQuoteView, skipOffstage: false), findsNothing);
      expect(find.byType(NoteListView, skipOffstage: false), findsOneWidget);
      expect(
        tester
            .widget<NoteListView>(
              find.byType(NoteListView, skipOffstage: false),
            )
            .isActive,
        isTrue,
      );

      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();
    });

    testWidgets(
        'loads daily prompt on first Home visit after cold start on Notes tab',
        (WidgetTester tester) async {
      await pumpHomePage(
        tester,
        home: const HomePage(initialPage: 1),
      );
      // Let real-async draft check + HomeRefreshCoordinator 300ms delay settle while still on Notes
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();

      // Home panel has not been mounted yet while startup coordinator completed on Notes
      expect(
        find.byType(HomeDailyPromptPanel, skipOffstage: false),
        findsNothing,
      );

      // Switching to Home tab mounts the panel and triggers the deferred initial prompt load
      await tester.tap(find.byIcon(Icons.home_outlined));
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.byType(HomeDailyPromptPanel), findsOneWidget);
      final homeContext = tester.element(find.byType(HomeDailyPromptPanel));
      final l10n = AppLocalizations.of(homeContext);
      expect(find.text(l10n.noTodayThoughts), findsNothing);
      expect(find.text(l10n.waitingForTodayThoughts), findsNothing);
    });

    testWidgets(
        'isolates all four IndexedStack tabs, bottomNavigationBar, and FAB in distinct RepaintBoundary layers without repainting tabs during NavigationBar transition',
        (WidgetTester tester) async {
      await pumpHomePage(tester);

      Finder navIcon(IconData icon) => find.descendant(
            of: find.byType(NavigationBar),
            matching: find.byIcon(icon),
          );

      // Visit all four tabs so every IndexedStack slot is activated and painted
      await tester.tap(navIcon(Icons.book_outlined));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();

      await tester.tap(navIcon(Icons.auto_awesome_outlined));
      await tester.pumpAndSettle();

      await tester.tap(navIcon(Icons.settings_outlined));
      await tester.pumpAndSettle();

      await tester.tap(navIcon(Icons.home_outlined));
      await tester.pumpAndSettle();

      final indexedStackFinder = find
          .descendant(
            of: find.byType(HomePage),
            matching: find.byType(IndexedStack),
          )
          .first;
      final renderIndexedStack =
          tester.renderObject<RenderIndexedStack>(indexedStackFinder);

      final tabBoundaries = <RenderRepaintBoundary>[];
      renderIndexedStack.visitChildren((child) {
        expect(child, isA<RenderRepaintBoundary>());
        tabBoundaries.add(child as RenderRepaintBoundary);
      });
      expect(tabBoundaries, hasLength(4));

      final navBarFinder = find.descendant(
        of: find.byType(HomePage),
        matching: find.byType(NavigationBar),
      );
      expect(navBarFinder, findsOneWidget);
      final navBarDecoratedBox = find.ancestor(
        of: navBarFinder,
        matching: find.byType(DecoratedBox),
      );
      final navBarBoundaryRender =
          tester.renderObject(navBarDecoratedBox.first).parent;
      expect(navBarBoundaryRender, isA<RenderRepaintBoundary>());
      final navBarBoundary = navBarBoundaryRender! as RenderRepaintBoundary;

      final fabBoundaryFinder = find.ancestor(
        of: find.byType(FloatingActionButton),
        matching: find.byType(RepaintBoundary),
      );
      expect(fabBoundaryFinder, findsWidgets);
      final fabBoundary =
          tester.renderObject<RenderRepaintBoundary>(fabBoundaryFinder.first);

      // Verify all four tab boundaries, bottomNavigationBar, and FAB own distinct boundaries and OffsetLayers
      final allBoundaries = <RenderRepaintBoundary>[
        ...tabBoundaries,
        navBarBoundary,
        fabBoundary,
      ];
      expect(allBoundaries.toSet(), hasLength(6));
      final layers = <Layer?>[];
      for (final boundary in allBoundaries) {
        expect(boundary.isRepaintBoundary, isTrue);
        expect(boundary.debugLayer, isA<OffsetLayer>());
        layers.add(boundary.debugLayer);
      }
      expect(layers.toSet(), hasLength(6));

      // Switch tab (Home -> Settings) and let the switch frame + post-frame
      // activation settle, then advance through the remaining 500ms NavigationBar
      // indicator transition; tab boundaries must not repaint per animation frame.
      await tester.tap(navIcon(Icons.settings_outlined));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));

      final initialSymCounts =
          tabBoundaries.map((b) => b.debugSymmetricPaintCount).toList();
      final initialAsymCounts =
          tabBoundaries.map((b) => b.debugAsymmetricPaintCount).toList();
      final initialNavPaintCount = navBarBoundary.debugSymmetricPaintCount +
          navBarBoundary.debugAsymmetricPaintCount;

      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        // Active tab boundary (index 3, Settings) must not be marked dirty by
        // the NavigationBar animation frames.
        expect(tabBoundaries[3].debugNeedsPaint, isFalse);
      }

      for (var i = 0; i < tabBoundaries.length; i++) {
        expect(
          tabBoundaries[i].debugSymmetricPaintCount,
          equals(initialSymCounts[i]),
        );
        expect(
          tabBoundaries[i].debugAsymmetricPaintCount,
          equals(initialAsymCounts[i]),
        );
      }

      // Confirm NavigationBar actually animated inside its own isolated boundary
      final finalNavPaintCount = navBarBoundary.debugSymmetricPaintCount +
          navBarBoundary.debugAsymmetricPaintCount;
      expect(finalNavPaintCount, greaterThan(initialNavPaintCount));

      await tester.pumpAndSettle();
    });

    testWidgets(
        'enables TickerMode only for the active tab across all four visited tabs',
        (WidgetTester tester) async {
      await pumpHomePage(tester);

      Finder navIcon(IconData icon) => find.descendant(
            of: find.byType(NavigationBar),
            matching: find.byIcon(icon),
          );

      // Activate all four tabs
      await tester.tap(navIcon(Icons.book_outlined));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();

      await tester.tap(navIcon(Icons.auto_awesome_outlined));
      await tester.pumpAndSettle();

      await tester.tap(navIcon(Icons.settings_outlined));
      await tester.pumpAndSettle();

      void expectOnlyTabTickerEnabled(int activeIndex) {
        final tabContexts = [
          tester.element(find.byType(DailyQuoteView, skipOffstage: false)),
          tester.element(find.byType(NoteListView, skipOffstage: false)),
          tester.element(find.byType(ExplorePage, skipOffstage: false)),
          tester.element(find.byType(SettingsPage, skipOffstage: false)),
        ];
        for (var i = 0; i < tabContexts.length; i++) {
          expect(
            TickerMode.of(tabContexts[i]),
            equals(i == activeIndex),
            reason:
                'Tab $i TickerMode should be ${i == activeIndex} when active tab is $activeIndex',
          );
        }
      }

      expectOnlyTabTickerEnabled(3);

      await tester.tap(navIcon(Icons.home_outlined));
      await tester.pumpAndSettle();
      expectOnlyTabTickerEnabled(0);

      await tester.tap(navIcon(Icons.book_outlined));
      await tester.pumpAndSettle();
      expectOnlyTabTickerEnabled(1);

      await tester.tap(navIcon(Icons.auto_awesome_outlined));
      await tester.pumpAndSettle();
      expectOnlyTabTickerEnabled(2);
    });

    testWidgets(
        'syncs tags via watchTags so newly opened AddNoteDialog shows latest tags without blocking getTags',
        (WidgetTester tester) async {
      await pumpHomePage(tester);

      // 初始标签通过 watchTags() 进入 HomePageController 缓存
      mockDatabaseService.emitTags([
        NoteTag(id: 'tag-1', name: '旧标签'),
      ]);
      await tester.pump();

      // 模拟在设置页新增、重命名、删除标签后 watchTags() 推送最新列表
      mockDatabaseService.emitTags([
        NoteTag(id: 'tag-1', name: '重命名标签'),
        NoteTag(id: 'tag-2', name: '新增标签'),
      ]);
      await tester.pump();

      final getTagsCallsBeforeOpen = mockDatabaseService.getTagsCallCount;

      // 直接点击首页新增笔记按钮，应立即使用最新内存缓存开窗且不再阻塞查库
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();

      expect(find.byType(AddNoteDialog), findsOneWidget);
      expect(mockDatabaseService.getTagsCallCount, getTagsCallsBeforeOpen);

      // 展开标签选择器，验证呈现的是最新标签而非陈旧缓存
      await tester.tap(find.byType(ExpansionTile));
      await tester.pumpAndSettle();

      expect(find.text('重命名标签'), findsOneWidget);
      expect(find.text('新增标签'), findsOneWidget);
      expect(find.text('旧标签'), findsNothing);
    });
  });
}
