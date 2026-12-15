import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/local_ai_settings.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/note_full_editor_page.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/unified_log_service.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/widgets/add_note_dialog.dart';

import '../test_harness.dart';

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
  bool get enableFirstOpenScrollPerfMonitor => false;

  @override
  LocalAISettings get localAISettings => const LocalAISettings();

  @override
  bool get addNoteDialogDeferAutoMetadata => false;

  @override
  bool get addNoteDialogAutoFocus => true;

  @override
  String? get localeCode => null;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestLocationService extends ChangeNotifier implements LocationService {
  @override
  bool get hasLocationPermission => false;

  @override
  bool get isLocationServiceEnabled => false;

  @override
  String? get currentPoiName => null;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestWeatherService extends ChangeNotifier implements WeatherService {
  @override
  bool get hasData => false;

  @override
  String? get currentWeather => null;

  @override
  String getFormattedWeather(AppLocalizations l10n) => '';

  @override
  IconData getWeatherIconData() => Icons.wb_sunny;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestDatabaseService extends ChangeNotifier implements DatabaseService {
  _TestDatabaseService(this._fullQuote, {this.hydrationCompleter});

  final Quote _fullQuote;
  final Completer<Quote?>? hydrationCompleter;
  Quote? lastUpdatedQuote;
  int getQuoteByIdCallCount = 0;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    getQuoteByIdCallCount++;
    if (hydrationCompleter != null) {
      return hydrationCompleter!.future;
    }
    return id == _fullQuote.id ? _fullQuote : null;
  }

  @override
  Future<QuoteUpdateResult> updateQuote(Quote quote) async {
    lastUpdatedQuote = quote;
    return QuoteUpdateResult.updated;
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestFeatureGuideService extends ChangeNotifier
    implements FeatureGuideService {
  @override
  bool hasShown(String guideId) => true;

  @override
  bool hasShownAll(List<String> guideIds) => true;

  @override
  bool hasShownAny(List<String> guideIds) => true;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await TestHarness.initialize();
  });

  tearDownAll(() {
    UnifiedLogService.instance.dispose();
  });

  testWidgets('AddNoteDialog 编辑保存时保留原笔记的 extAttributes',
      (WidgetTester tester) async {
    final fullQuote = Quote(
      id: 'ext-edit-1',
      content: '原始内容',
      date: '2026-12-01T08:00:00.000Z',
      extAttributes: const {
        'reading_progress': 0.72,
        'future_meta': {'pinned_rank': 3},
      },
    );

    Quote? savedQuote;
    final mockSettings = _TestSettingsService();
    final mockLocation = _TestLocationService();
    final mockWeather = _TestWeatherService();
    final mockDatabase = _TestDatabaseService(fullQuote);
    final mockGuide = _TestFeatureGuideService();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: mockSettings),
          ChangeNotifierProvider<LocationService>.value(value: mockLocation),
          ChangeNotifierProvider<WeatherService>.value(value: mockWeather),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(value: mockGuide),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('zh'),
          home: Scaffold(
            body: AddNoteDialog(
              initialQuote: fullQuote,
              tags: const [],
              onSave: (quote) => savedQuote = quote,
            ),
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 500));

    final contentField = find.byType(TextField).first;
    await tester.enterText(contentField, '编辑后的新正文');
    await tester.pump();

    final saveButton = find.byKey(const ValueKey('add_note_save_button'));
    expect(saveButton, findsOneWidget);
    await tester.ensureVisible(saveButton);
    await tester.tap(saveButton);
    await tester.pumpAndSettle();

    expect(savedQuote, isNotNull);
    expect(savedQuote!.content, equals('编辑后的新正文'));
    expect(
      savedQuote!.extAttributes,
      equals({
        'reading_progress': 0.72,
        'future_meta': {'pinned_rank': 3},
      }),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('NoteFullEditorPage 编辑保存时保留原笔记的 extAttributes',
      (WidgetTester tester) async {
    final fullQuote = Quote(
      id: 'ext-full-editor-1',
      content: '全屏编辑器原始内容',
      date: '2026-12-01T08:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: '[{"insert":"全屏编辑器原始内容\\n"}]',
      extAttributes: const {
        'reading_progress': 0.91,
        'future_meta': {'pinned_rank': 5},
      },
    );

    Quote? callbackSavedQuote;
    final mockSettings = _TestSettingsService();
    final mockLocation = _TestLocationService();
    final mockWeather = _TestWeatherService();
    final mockDatabase = _TestDatabaseService(fullQuote);
    final mockGuide = _TestFeatureGuideService();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: mockSettings),
          ChangeNotifierProvider<LocationService>.value(value: mockLocation),
          ChangeNotifierProvider<WeatherService>.value(value: mockWeather),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(value: mockGuide),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            ...AppLocalizations.localizationsDelegates,
            quill.FlutterQuillLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('zh'),
          home: NoteFullEditorPage(
            initialContent: fullQuote.content,
            initialQuote: fullQuote,
            allTags: const [],
            skipDefaultMetadataAutofill: true,
            onSaved: (quote) => callbackSavedQuote = quote,
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));

    final saveIcon = find.byIcon(Icons.save);
    expect(saveIcon, findsOneWidget);
    await tester.tap(saveIcon);
    await tester.pumpAndSettle();

    final persisted = mockDatabase.lastUpdatedQuote ?? callbackSavedQuote;
    expect(persisted, isNotNull);
    expect(persisted!.id, equals('ext-full-editor-1'));
    expect(
      persisted.extAttributes,
      equals({
        'reading_progress': 0.91,
        'future_meta': {'pinned_rank': 5},
      }),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets(
      'AddNoteDialog 传入精简 initialQuote 且在 getQuoteById 完成前触发保存时等待补全并保留 extAttributes/aiAnalysis/summary',
      (WidgetTester tester) async {
    final projectedQuote = Quote(
      id: 'ext-race-dialog-1',
      content: '精简列表原始内容',
      date: '2026-12-01T08:00:00.000Z',
    );
    final hydratedQuote = projectedQuote.copyWith(
      aiAnalysis: '完整 AI 分析文本',
      summary: '完整摘要文本',
      extAttributes: const {
        'reading_progress': 0.88,
        'future_meta': {'pinned_rank': 9},
      },
    );

    final completer = Completer<Quote?>();
    Quote? savedQuote;
    final mockSettings = _TestSettingsService();
    final mockLocation = _TestLocationService();
    final mockWeather = _TestWeatherService();
    final mockDatabase = _TestDatabaseService(
      hydratedQuote,
      hydrationCompleter: completer,
    );
    final mockGuide = _TestFeatureGuideService();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: mockSettings),
          ChangeNotifierProvider<LocationService>.value(value: mockLocation),
          ChangeNotifierProvider<WeatherService>.value(value: mockWeather),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(value: mockGuide),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('zh'),
          home: Scaffold(
            body: AddNoteDialog(
              initialQuote: projectedQuote,
              tags: const [],
              onSave: (quote) => savedQuote = quote,
            ),
          ),
        ),
      ),
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(mockDatabase.getQuoteByIdCallCount, equals(1));

    // 在 getQuoteById 尚未返回前修改内容并通过「取消 -> 保存并退出」触发 _saveAndExit
    final contentField = find.byType(TextField).first;
    await tester.enterText(contentField, '快速编辑后的新正文');
    await tester.pump();

    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('保存并退出'));
    await tester.pump();

    // 保存流程应等待 getQuoteById 完成，而不是提前回退到精简 initialQuote
    expect(savedQuote, isNull);

    completer.complete(hydratedQuote);
    await tester.pumpAndSettle();

    expect(savedQuote, isNotNull);
    expect(savedQuote!.content, equals('快速编辑后的新正文'));
    expect(savedQuote!.aiAnalysis, equals('完整 AI 分析文本'));
    expect(savedQuote!.summary, equals('完整摘要文本'));
    expect(
      savedQuote!.extAttributes,
      equals({
        'reading_progress': 0.88,
        'future_meta': {'pinned_rank': 9},
      }),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets(
      'NoteFullEditorPage 传入精简 initialQuote 且在 getQuoteById 完成前按 Ctrl+S 快速保存时等待补全并保留 extAttributes/aiAnalysis/summary',
      (WidgetTester tester) async {
    final projectedQuote = Quote(
      id: 'ext-race-full-editor-1',
      content: '全屏精简原始内容',
      date: '2026-12-01T08:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: '[{"insert":"全屏精简原始内容\\n"}]',
    );
    final hydratedQuote = projectedQuote.copyWith(
      aiAnalysis: '全屏完整 AI 分析',
      summary: '全屏完整摘要',
      extAttributes: const {
        'reading_progress': 0.95,
        'future_meta': {'pinned_rank': 12},
      },
    );

    final completer = Completer<Quote?>();
    Quote? callbackSavedQuote;
    final mockSettings = _TestSettingsService();
    final mockLocation = _TestLocationService();
    final mockWeather = _TestWeatherService();
    final mockDatabase = _TestDatabaseService(
      hydratedQuote,
      hydrationCompleter: completer,
    );
    final mockGuide = _TestFeatureGuideService();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: mockSettings),
          ChangeNotifierProvider<LocationService>.value(value: mockLocation),
          ChangeNotifierProvider<WeatherService>.value(value: mockWeather),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(value: mockGuide),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            ...AppLocalizations.localizationsDelegates,
            quill.FlutterQuillLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('zh'),
          home: NoteFullEditorPage(
            initialContent: projectedQuote.content,
            initialQuote: projectedQuote,
            allTags: const [],
            skipDefaultMetadataAutofill: true,
            onSaved: (quote) => callbackSavedQuote = quote,
          ),
        ),
      ),
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(mockDatabase.getQuoteByIdCallCount, equals(1));

    // 在 getQuoteById 尚未完成前通过快捷键 Ctrl+S 触发快速保存
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    // 不应重复发起 getQuoteById，且在补全完成前尚未落库
    expect(mockDatabase.getQuoteByIdCallCount, equals(1));
    expect(mockDatabase.lastUpdatedQuote, isNull);

    completer.complete(hydratedQuote);
    await tester.pumpAndSettle();

    final persisted = mockDatabase.lastUpdatedQuote ?? callbackSavedQuote;
    expect(persisted, isNotNull);
    expect(persisted!.id, equals('ext-race-full-editor-1'));
    expect(persisted.aiAnalysis, equals('全屏完整 AI 分析'));
    expect(persisted.summary, equals('全屏完整摘要'));
    expect(
      persisted.extAttributes,
      equals({
        'reading_progress': 0.95,
        'future_meta': {'pinned_rank': 12},
      }),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });
}
