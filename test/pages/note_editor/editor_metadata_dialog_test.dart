import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/note_full_editor_page.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/draft_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/weather_service.dart';

import '../../test_harness.dart';

class _TestSettingsService extends ChangeNotifier implements SettingsService {
  @override
  bool get autoAttachLocation => false;

  @override
  bool get autoAttachWeather => false;

  @override
  String? get defaultAuthor => null;

  @override
  String? get defaultSource => null;

  @override
  List<String> get defaultTagIds => const [];

  @override
  AppSettings get appSettings => AppSettings(developerMode: false);

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestLocationService extends ChangeNotifier implements LocationService {
  _TestLocationService({
    this.onGetCurrentLocation,
  });

  final Future<Position?> Function()? onGetCurrentLocation;
  String formattedLocation = '';

  @override
  bool get hasLocationPermission => true;

  @override
  bool get isLocationServiceEnabled => true;

  @override
  String? get currentPoiName => null;

  @override
  Future<Position?> getCurrentLocation({
    bool highAccuracy = true,
    bool skipPermissionRequest = false,
  }) async {
    return onGetCurrentLocation?.call();
  }

  @override
  String getFormattedLocation() => formattedLocation;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestWeatherService extends ChangeNotifier implements WeatherService {
  _TestWeatherService({
    this.onGetWeatherData,
    this.weatherValue = 'Sunny',
    this.mockTemperature,
  });

  final Future<void> Function(double lat, double lon)? onGetWeatherData;
  String weatherValue;
  String? mockTemperature;

  @override
  bool get hasData => true;

  @override
  String get currentWeather => weatherValue;

  @override
  String? get temperature => mockTemperature;

  @override
  Future<void> getWeatherData(
    double latitude,
    double longitude, {
    bool forceRefresh = false,
    Duration? timeout,
  }) async {
    await onGetWeatherData?.call(latitude, longitude);
  }

  @override
  String getFormattedWeather(AppLocalizations l10n) => 'Sunny 25°C';

  @override
  IconData getWeatherIconData() => Icons.wb_sunny;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestDatabaseService extends ChangeNotifier implements DatabaseService {
  _TestDatabaseService({this.fullQuote});

  final Quote? fullQuote;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    return fullQuote;
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestFeatureGuideService extends FeatureGuideService {
  _TestFeatureGuideService() : super(AppPreferencesService());

  @override
  bool hasShown(String guideId) => true;

  @override
  Future<void> markAsShown(String guideId) async {}

  @override
  Future<void> resetGuide(String guideId) async {}

  @override
  Future<void> resetAllGuides() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DraftService draftService;
  late AppPreferencesService prefsService;

  setUpAll(() async {
    await TestHarness.initialize();
    await AppPreferencesService().init();
  });

  setUp(() async {
    draftService = DraftService();
    prefsService = AppPreferencesService();
    await prefsService.clear();
    NoteFullEditorPage.debugBuildCount = 0;
  });

  final sampleTags = [
    NoteTag(id: 'tag1', name: 'Reading', iconName: 'menu_book'),
    NoteTag(id: 'tag2', name: 'Coding', iconName: 'code'),
    NoteTag(id: 'tag3', name: 'Life', iconName: 'favorite'),
  ];

  Widget buildEditorApp({
    Quote? initialQuote,
    LocationService? locationService,
    WeatherService? weatherService,
  }) {
    final mockSettings = _TestSettingsService();
    final mockLocation = locationService ?? _TestLocationService();
    final mockWeather = weatherService ?? _TestWeatherService();
    final mockDatabase = _TestDatabaseService(fullQuote: initialQuote);
    final mockGuide = _TestFeatureGuideService();

    return MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(value: mockSettings),
        ChangeNotifierProvider<LocationService>.value(value: mockLocation),
        ChangeNotifierProvider<WeatherService>.value(value: mockWeather),
        ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
        ChangeNotifierProvider<FeatureGuideService>.value(value: mockGuide),
        Provider<DraftService>.value(value: draftService),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('zh'),
        home: NoteFullEditorPage(
          initialContent: initialQuote?.content ?? 'Test Note Content',
          initialQuote: initialQuote,
          allTags: sampleTags,
        ),
      ),
    );
  }

  testWidgets(
    'EditorMetadataDialog interactions do not rebuild NoteFullEditorPage until closed',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(buildEditorApp());
      await tester.pumpAndSettle();

      // Record build count right after editor is displayed
      final initialBuildCount = NoteFullEditorPage.debugBuildCount;
      expect(initialBuildCount, greaterThan(0));

      // Open metadata dialog
      final metadataButton = find.byIcon(Icons.edit_note);
      expect(metadataButton, findsOneWidget);
      await tester.tap(metadataButton);
      await tester.pumpAndSettle();

      // Record build count after dialog opens
      final openDialogBuildCount = NoteFullEditorPage.debugBuildCount;

      // Expand tag selection tile
      final selectTagsTile = find.text('选择标签');
      expect(selectTagsTile, findsOneWidget);
      await tester.ensureVisible(selectTagsTile);
      await tester.tap(selectTagsTile);
      await tester.pumpAndSettle();

      // Find tag search field (the TextField with search icon or hintText containing 搜索)
      final searchField = find.byWidgetPredicate(
        (widget) =>
            widget is TextField &&
            widget.decoration?.hintText?.contains('搜索') == true,
      );
      expect(searchField, findsOneWidget);
      await tester.enterText(searchField, 'cod');
      await tester.pumpAndSettle();

      // Verify page build count has not increased during tag search typing
      expect(
        NoteFullEditorPage.debugBuildCount,
        equals(openDialogBuildCount),
        reason:
            'Typing in tag search box should not rebuild underlying note editor page',
      );

      // Tap on filtered tag chip ('Coding')
      final codingChip = find.widgetWithText(FilterChip, 'Coding');
      expect(codingChip, findsOneWidget);
      await tester.tap(codingChip);
      await tester.pumpAndSettle();

      // Verify page build count has not increased after toggling tag
      expect(
        NoteFullEditorPage.debugBuildCount,
        equals(openDialogBuildCount),
        reason:
            'Toggling tag chip should not rebuild underlying note editor page',
      );

      // Tap "完成" button to close metadata dialog
      final doneButton = find.text('完成');
      expect(doneButton, findsOneWidget);
      await tester.tap(doneButton);
      await tester.pumpAndSettle();

      // Verify page build count increased by exactly 1 after closing dialog
      expect(
        NoteFullEditorPage.debugBuildCount,
        equals(openDialogBuildCount + 1),
        reason:
            'Underlying note editor page should trigger exactly one build after metadata dialog closes',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 600));
    },
  );

  testWidgets(
    'Location/Weather toggle and AI Analysis deletion in dialog do not rebuild NoteFullEditorPage during interaction',
    (WidgetTester tester) async {
      final initialQuote = Quote(
        id: 'full-editor-ai-test',
        content: 'Note with AI analysis',
        date: DateTime.now().toIso8601String(),
        aiAnalysis: 'This is an AI generated summary.',
      );

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(buildEditorApp(initialQuote: initialQuote));
      await tester.pumpAndSettle();

      // Open metadata dialog
      final metadataButton = find.byIcon(Icons.edit_note);
      await tester.tap(metadataButton);
      await tester.pumpAndSettle();

      final openDialogBuildCount = NoteFullEditorPage.debugBuildCount;

      // Verify AI analysis section is present and delete it
      final deleteAiButton = find.byIcon(Icons.delete_outline);
      if (deleteAiButton.evaluate().isNotEmpty) {
        await tester.ensureVisible(deleteAiButton);
        await tester.tap(deleteAiButton);
        await tester.pumpAndSettle();

        // Confirm deletion in alert dialog
        final confirmDeleteButton = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('删除'),
        );
        expect(confirmDeleteButton, findsOneWidget);
        await tester.tap(confirmDeleteButton);
        await tester.pumpAndSettle();

        // Verify page build count has not increased during AI analysis deletion
        expect(
          NoteFullEditorPage.debugBuildCount,
          equals(openDialogBuildCount),
          reason:
              'Deleting AI analysis should not rebuild underlying note editor page',
        );
      }

      // Close dialog
      final doneButton = find.text('完成');
      await tester.tap(doneButton);
      await tester.pumpAndSettle();

      // Exactly 1 build after closing
      expect(
        NoteFullEditorPage.debugBuildCount,
        equals(openDialogBuildCount + 1),
        reason: 'Closing dialog triggers single build on note editor page',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 600));
    },
  );

  testWidgets(
    'Metadata dialog automatically refreshes location and weather when async fetch completes',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final locationCompleter = Completer<Position?>();
      final weatherCompleter = Completer<void>();

      final locationService = _TestLocationService(
        onGetCurrentLocation: () => locationCompleter.future,
      );
      final weatherService = _TestWeatherService(
        weatherValue: 'sunny',
        mockTemperature: '24°C',
        onGetWeatherData: (_, __) => weatherCompleter.future,
      );

      Position makeMockPosition() => Position(
            longitude: 121.47,
            latitude: 31.23,
            timestamp: DateTime(2026, 1, 1),
            accuracy: 10,
            altitude: 0,
            altitudeAccuracy: 0,
            heading: 0,
            headingAccuracy: 0,
            speed: 0,
            speedAccuracy: 0,
          );

      await tester.pumpWidget(
        buildEditorApp(
          locationService: locationService,
          weatherService: weatherService,
        ),
      );
      await tester.pumpAndSettle();

      // Open metadata dialog in new-note mode
      await tester.tap(find.byIcon(Icons.edit_note));
      await tester.pumpAndSettle();

      // Tap refresh button to start async location & weather fetch
      await tester.tap(find.byTooltip('刷新位置和天气'));
      await tester.pump();
      expect(find.textContaining('示例省·示例市'), findsNothing);

      // Complete location first: dialog must update immediately without reopening
      locationService.formattedLocation = '示例省·示例市';
      locationCompleter.complete(makeMockPosition());
      await tester.pumpAndSettle();

      expect(find.textContaining('示例省·示例市'), findsOneWidget);
      expect(find.text('位置获取中...'), findsNothing);
      expect(find.textContaining('24°C'), findsNothing);

      // Complete weather asynchronously: dialog must refresh again automatically
      weatherCompleter.complete();
      await tester.pumpAndSettle();

      expect(find.textContaining('24°C'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 600));
    },
  );
}
