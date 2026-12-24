import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_marker_cluster/flutter_map_marker_cluster.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_map_point.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/map_memory_page.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/widgets/app_error_view.dart';
import 'package:thoughtecho/widgets/app_loading_view.dart';

class _TestSettingsService extends ChangeNotifier implements SettingsService {
  @override
  AppSettings get appSettings => AppSettings(developerMode: false);

  @override
  bool get showExactTime => false;

  @override
  bool get showNoteEditTime => false;

  @override
  bool get noteListDisableCardShadows => false;

  @override
  String get noteCardMediaStyle => 'grid';

  @override
  bool get prioritizeBoldContentInCollapse => false;

  @override
  String get exportFormat => 'image';

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestLocationService extends ChangeNotifier implements LocationService {
  @override
  Position? get currentPosition => null;

  @override
  Future<Position?> getCurrentLocation({
    bool highAccuracy = false,
    bool skipPermissionRequest = false,
  }) async =>
      null;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestDatabaseService extends ChangeNotifier implements DatabaseService {
  final List<Quote> quotes = [];
  final List<QuoteMapPoint> mapPoints = [];
  int getQuotesWithCoordinatesCallCount = 0;
  bool throwOnGetCoordinates = false;
  bool sawBoundsArgument = false;
  Completer<void>? nextLoadGate;

  @override
  Future<List<QuoteMapPoint>> getQuotesWithCoordinates({
    double? minLatitude,
    double? maxLatitude,
    double? minLongitude,
    double? maxLongitude,
    int? limit,
    int? offset,
  }) async {
    getQuotesWithCoordinatesCallCount++;
    if (minLatitude != null ||
        maxLatitude != null ||
        minLongitude != null ||
        maxLongitude != null) {
      sawBoundsArgument = true;
    }
    if (nextLoadGate != null) {
      await nextLoadGate!.future;
    }
    if (throwOnGetCoordinates) {
      throw Exception('mock coordinate load failure');
    }
    return List<QuoteMapPoint>.unmodifiable(mapPoints);
  }

  @override
  Future<List<NoteTag>> getTags() async => const [];

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    for (final quote in quotes) {
      if (quote.id == id) return quote;
    }
    return null;
  }

  @override
  Future<void> deleteQuote(String id) async {
    quotes.removeWhere((q) => q.id == id);
    mapPoints.removeWhere((p) => p.id == id);
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _buildMapMemoryApp({
  required _TestDatabaseService databaseService,
  ThemeMode themeMode = ThemeMode.light,
}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsService>.value(
        value: _TestSettingsService(),
      ),
      ChangeNotifierProvider<LocationService>.value(
        value: _TestLocationService(),
      ),
      ChangeNotifierProvider<DatabaseService>.value(value: databaseService),
    ],
    child: MaterialApp(
      locale: const Locale('zh'),
      themeMode: themeMode,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.indigo,
          brightness: Brightness.light,
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.teal,
          brightness: Brightness.dark,
        ),
      ),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const MapMemoryPage(),
    ),
  );
}

void main() {
  late AppLocalizations l10n;

  setUpAll(() async {
    l10n = await AppLocalizations.delegate.load(const Locale('zh'));
  });

  testWidgets(
      'panning and zooming in empty viewport keeps FlutterMap mounted, '
      'preserves global hint/FAB, and never requeries database', (
    tester,
  ) async {
    final databaseService = _TestDatabaseService();
    databaseService.mapPoints.addAll(const [
      QuoteMapPoint(
        id: 'note-1',
        date: '2026-03-29T00:00:00.000Z',
        latitude: 30.0,
        longitude: 120.0,
      ),
      QuoteMapPoint(
        id: 'note-2',
        date: '2026-03-30T00:00:00.000Z',
        latitude: 30.02,
        longitude: 120.02,
      ),
    ]);

    await tester.pumpWidget(
      _buildMapMemoryApp(databaseService: databaseService),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(databaseService.getQuotesWithCoordinatesCallCount, 1);
    expect(databaseService.sawBoundsArgument, isFalse);
    expect(find.byType(AppLoadingView), findsNothing);
    expect(find.text(l10n.mapMemoryPlaceCount(2)), findsOneWidget);
    expect(find.text(l10n.mapMemoryEmptyHint), findsNothing);
    expect(find.byType(FloatingActionButton), findsOneWidget);

    final mapElementBefore = tester.element(find.byType(FlutterMap));
    final mapWidget = tester.widget<FlutterMap>(find.byType(FlutterMap));
    final controller = mapWidget.mapController!;

    // Move to an empty area far away from all points (0, 0).
    controller.move(const LatLng(0.0, 0.0), 12.0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // Perform multiple pan gestures in the empty viewport.
    final mapFinder = find.byType(FlutterMap);
    await tester.drag(mapFinder, const Offset(120, 80));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await tester.drag(mapFinder, const Offset(-90, 60));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // Zoom in the empty viewport.
    controller.move(controller.camera.center, 10.0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    final centerAfterEmptyPan = controller.camera.center;

    // No additional DB queries, no AppLoadingView flash, same FlutterMap mounted.
    expect(databaseService.getQuotesWithCoordinatesCallCount, 1);
    expect(databaseService.sawBoundsArgument, isFalse);
    expect(find.byType(AppLoadingView), findsNothing);
    expect(
      identical(mapElementBefore, tester.element(find.byType(FlutterMap))),
      isTrue,
    );

    // Camera remained near the empty region (did not snap back to 30, 120).
    expect(centerAfterEmptyPan.latitude.abs(), lessThan(5.0));
    expect(centerAfterEmptyPan.longitude.abs(), lessThan(5.0));

    // Global hint and reset-view FAB remain visible and accurate.
    expect(find.text(l10n.mapMemoryPlaceCount(2)), findsOneWidget);
    expect(find.text(l10n.mapMemoryEmptyHint), findsNothing);
    expect(find.byType(FloatingActionButton), findsOneWidget);

    // Tap FAB to fit all points without querying the database.
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(databaseService.getQuotesWithCoordinatesCallCount, 1);
    expect(controller.camera.center.latitude, closeTo(30.01, 0.5));
    expect(controller.camera.center.longitude, closeTo(120.01, 0.5));
  });

  testWidgets(
    'switching theme keeps cached Marker list instance stable while updating pin colors',
    (tester) async {
      final databaseService = _TestDatabaseService();
      databaseService.mapPoints.add(
        const QuoteMapPoint(
          id: 'note-1',
          date: '2026-03-29T00:00:00.000Z',
          latitude: 30.0,
          longitude: 120.0,
        ),
      );

      final themeModeNotifier = ValueNotifier<ThemeMode>(ThemeMode.light);
      addTearDown(themeModeNotifier.dispose);

      await tester.pumpWidget(
        ValueListenableBuilder<ThemeMode>(
          valueListenable: themeModeNotifier,
          builder: (_, mode, __) => _buildMapMemoryApp(
            databaseService: databaseService,
            themeMode: mode,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final clusterBefore = tester.widget<MarkerClusterLayerWidget>(
        find.byType(MarkerClusterLayerWidget),
      );
      final markersBefore = clusterBefore.options.markers;
      expect(markersBefore, hasLength(1));

      final iconContextLight = tester.element(find.byIcon(Icons.edit_note));
      final lightOnPrimary = Theme.of(iconContextLight).colorScheme.onPrimary;
      expect(IconTheme.of(iconContextLight).color, lightOnPrimary);

      // Switch to dark theme.
      themeModeNotifier.value = ThemeMode.dark;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final clusterAfter = tester.widget<MarkerClusterLayerWidget>(
        find.byType(MarkerClusterLayerWidget),
      );
      final markersAfter = clusterAfter.options.markers;

      // Exact same cached List<Marker> reference is reused.
      expect(identical(markersBefore, markersAfter), isTrue);

      // Pin icon dynamically reflects dark theme's onPrimary color.
      final iconContextDark = tester.element(find.byIcon(Icons.edit_note));
      final darkOnPrimary = Theme.of(iconContextDark).colorScheme.onPrimary;
      expect(darkOnPrimary, isNot(equals(lightOnPrimary)));
      expect(IconTheme.of(iconContextDark).color, darkOnPrimary);
    },
  );

  testWidgets(
    'deleting the last note silently refreshes without unmounting FlutterMap',
    (tester) async {
      final databaseService = _TestDatabaseService();
      databaseService.quotes.add(
        Quote(
          id: 'note-1',
          content: 'Sample map note',
          date: '2026-03-29T00:00:00.000Z',
          location: '示例省·示例市',
          latitude: 30.0,
          longitude: 120.0,
        ),
      );
      databaseService.mapPoints.add(
        const QuoteMapPoint(
          id: 'note-1',
          date: '2026-03-29T00:00:00.000Z',
          latitude: 30.0,
          longitude: 120.0,
        ),
      );

      await tester.pumpWidget(
        _buildMapMemoryApp(databaseService: databaseService),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final mapElementBefore = tester.element(find.byType(FlutterMap));
      expect(find.text(l10n.mapMemoryPlaceCount(1)), findsOneWidget);
      expect(find.byType(FloatingActionButton), findsOneWidget);

      // Open note bottom sheet and delete the note.
      await tester.tap(find.byIcon(Icons.edit_note));
      await tester.pumpAndSettle();

      // Gate the reload so we can assert no AppLoadingView appears mid-refresh.
      final reloadGate = Completer<void>();
      databaseService.nextLoadGate = reloadGate;

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.deleteNoteMenu));
      await tester.pump();

      // While silent refresh is in flight, FlutterMap stays mounted with no AppLoadingView.
      expect(find.byType(AppLoadingView), findsNothing);
      expect(
        identical(mapElementBefore, tester.element(find.byType(FlutterMap))),
        isTrue,
      );

      reloadGate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // After deletion completes, FlutterMap is still the same mounted instance,
      // hint switches to empty state, and FAB is hidden.
      expect(
        identical(mapElementBefore, tester.element(find.byType(FlutterMap))),
        isTrue,
      );
      expect(databaseService.getQuotesWithCoordinatesCallCount, 2);
      expect(find.text(l10n.mapMemoryEmptyHint), findsOneWidget);
      expect(find.byType(FloatingActionButton), findsNothing);
    },
  );

  testWidgets(
    'identical points in a viewport smaller than the fit padding keep a finite zoom',
    (tester) async {
      tester.view.physicalSize = const Size(300, 150);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final databaseService = _TestDatabaseService();
      databaseService.mapPoints.addAll(const [
        QuoteMapPoint(
          id: 'note-1',
          date: '2026-03-29T00:00:00.000Z',
          latitude: 30.0,
          longitude: 120.0,
        ),
        QuoteMapPoint(
          id: 'note-2',
          date: '2026-03-30T00:00:00.000Z',
          latitude: 30.0,
          longitude: 120.0,
        ),
      ]);

      await tester.pumpWidget(
        _buildMapMemoryApp(databaseService: databaseService),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final controller =
          tester.widget<FlutterMap>(find.byType(FlutterMap)).mapController!;
      expect(controller.camera.zoom.isFinite, isTrue);

      await tester.tap(find.byType(FloatingActionButton));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(controller.camera.zoom.isFinite, isTrue);
      expect(controller.camera.center.latitude, closeTo(30.0, 0.01));
      expect(controller.camera.center.longitude, closeTo(120.0, 0.01));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('shows empty hint without FAB when there are no located notes', (
    tester,
  ) async {
    final emptyDb = _TestDatabaseService();
    await tester.pumpWidget(_buildMapMemoryApp(databaseService: emptyDb));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(FlutterMap), findsOneWidget);
    expect(find.text(l10n.mapMemoryEmptyHint), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsNothing);
  });

  testWidgets('shows error view with retry on initial failure and recovers', (
    tester,
  ) async {
    final failingDb = _TestDatabaseService()..throwOnGetCoordinates = true;
    await tester.pumpWidget(_buildMapMemoryApp(databaseService: failingDb));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(AppErrorView), findsOneWidget);
    expect(find.text(l10n.mapMemoryLoadFailed), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsNothing);

    // Retry succeeds and mounts FlutterMap.
    failingDb.throwOnGetCoordinates = false;
    await tester.tap(find.text(l10n.retry));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(AppErrorView), findsNothing);
    expect(find.byType(FlutterMap), findsOneWidget);
    expect(failingDb.getQuotesWithCoordinatesCallCount, 2);
  });
}
