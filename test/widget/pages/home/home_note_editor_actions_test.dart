import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/local_ai_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/pages/home/home_note_editor_actions.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/widgets/add_note_dialog.dart';
import 'package:thoughtecho/widgets/note_list_view.dart';

class _StubSettingsService extends ChangeNotifier implements SettingsService {
  @override
  bool get skipNonFullscreenEditor => false;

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
  bool get enableFirstOpenScrollPerfMonitor => false;

  @override
  LocalAISettings get localAISettings => const LocalAISettings();

  @override
  bool get addNoteDialogDeferAutoMetadata => false;

  @override
  bool get addNoteDialogAutoFocus => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubDatabaseService extends ChangeNotifier implements DatabaseService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubLocationService extends ChangeNotifier implements LocationService {
  @override
  bool get hasLocationPermission => false;

  @override
  bool get isLocationServiceEnabled => false;

  @override
  String? get currentPoiName => null;

  @override
  String getFormattedLocation() => '';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubWeatherService extends ChangeNotifier implements WeatherService {
  @override
  bool get hasData => false;

  @override
  String? get currentWeather => null;

  @override
  String? get temperature => null;

  @override
  String getFormattedWeather(AppLocalizations l10n) => '';

  @override
  IconData getWeatherIconData() => Icons.wb_sunny;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubFeatureGuideService extends ChangeNotifier
    implements FeatureGuideService {
  @override
  bool hasShown(String guideId) => true;

  @override
  bool hasShownAll(List<String> guideIds) => true;

  @override
  bool hasShownAny(List<String> guideIds) => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('add reloads missing tags and reports that none are available', (
    tester,
  ) async {
    var tagLoadCount = 0;
    late String expectedFeedback;
    late ScaffoldMessengerState messenger;

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) {
              expectedFeedback = AppLocalizations.of(context).noTagsAvailable;
              messenger = ScaffoldMessenger.of(context);
              final actions = HomeNoteEditorActions(
                context: context,
                isMounted: () => true,
                readTags: () => const [],
                isLoadingTags: () => false,
                loadTags: () async => tagLoadCount++,
                releaseNoteSearchFocus: () {},
                noteListKey: GlobalKey<NoteListViewState>(),
              );
              return ElevatedButton(
                onPressed: () => unawaited(actions.add()),
                child: const Text('add'),
              );
            },
          ),
        ),
      ),
    );

    await tester.tap(find.text('add'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(tagLoadCount, 2);
    messenger.hideCurrentSnackBar();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text(expectedFeedback), findsOneWidget);
  });

  testWidgets(
      'add opens AddNoteDialog immediately without waiting for loadTags when cached tags exist',
      (tester) async {
    var tagLoadCount = 0;
    final neverCompletingLoad = Completer<void>();
    final cachedTags = [
      NoteTag(id: 'tag-cached', name: '灵感缓存'),
    ];

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(
            value: _StubSettingsService(),
          ),
          ChangeNotifierProvider<DatabaseService>.value(
            value: _StubDatabaseService(),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _StubLocationService(),
          ),
          ChangeNotifierProvider<WeatherService>.value(
            value: _StubWeatherService(),
          ),
          ChangeNotifierProvider<FeatureGuideService>.value(
            value: _StubFeatureGuideService(),
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                final actions = HomeNoteEditorActions(
                  context: context,
                  isMounted: () => true,
                  readTags: () => cachedTags,
                  isLoadingTags: () => false,
                  loadTags: () {
                    tagLoadCount++;
                    return neverCompletingLoad.future;
                  },
                  releaseNoteSearchFocus: () {},
                  noteListKey: GlobalKey<NoteListViewState>(),
                );
                return ElevatedButton(
                  onPressed: () => unawaited(actions.add()),
                  child: const Text('add'),
                );
              },
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('add'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(tagLoadCount, 0);
    expect(find.byType(AddNoteDialog), findsOneWidget);

    await tester.pumpAndSettle(const Duration(seconds: 3));
  });
}
