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
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/draft_service.dart';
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
  _TestDatabaseService(
    this._fullQuote, {
    this.hydrationCompleter,
    this.onGetQuoteById,
  });

  final Quote _fullQuote;
  final Completer<Quote?>? hydrationCompleter;
  final Future<Quote?> Function(String id)? onGetQuoteById;
  Quote? lastUpdatedQuote;
  int getQuoteByIdCallCount = 0;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    getQuoteByIdCallCount++;
    if (onGetQuoteById != null) {
      return onGetQuoteById!(id);
    }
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

  testWidgets('AddNoteDialog 补全超时后中止整行保存并保留用户输入，补全完成后重试可无损落库',
      (WidgetTester tester) async {
    final projectedQuote = Quote(
      id: 'ext-timeout-dialog-1',
      content: '精简列表原始内容',
      date: '2026-12-01T08:00:00.000Z',
    );
    final hydratedQuote = projectedQuote.copyWith(
      aiAnalysis: '超时恢复后的 AI 分析',
      summary: '超时恢复后的摘要',
      extAttributes: const {
        'reading_progress': 0.77,
        'future_meta': {'pinned_rank': 4},
      },
    );

    final completer = Completer<Quote?>();
    Quote? savedQuote;
    final mockDatabase = _TestDatabaseService(
      hydratedQuote,
      hydrationCompleter: completer,
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(
            value: _TestSettingsService(),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _TestLocationService(),
          ),
          ChangeNotifierProvider<WeatherService>.value(
            value: _TestWeatherService(),
          ),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(
            value: _TestFeatureGuideService(),
          ),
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

    final contentField = find.byType(TextField).first;
    await tester.enterText(contentField, '超时后仍保留的编辑内容');
    await tester.pump();

    // 触发保存并推进超过 3 秒超时阈值
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('保存并退出'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 3, milliseconds: 100));
    await tester.pump();

    // 超时后必须中止保存、不调用 onSave、保持弹窗打开且保留用户输入
    expect(savedQuote, isNull);
    expect(find.byType(AddNoteDialog), findsOneWidget);
    final textFieldWidget = tester.widget<TextField>(contentField);
    expect(textFieldWidget.controller?.text, equals('超时后仍保留的编辑内容'));

    // 后台补全最终完成后再次点击保存，应无损写回用户新正文与原有扩展字段
    completer.complete(hydratedQuote);
    await tester.pumpAndSettle();

    final saveButton = find.byKey(const ValueKey('add_note_save_button'));
    await tester.ensureVisible(saveButton);
    await tester.tap(saveButton);
    await tester.pumpAndSettle();

    expect(savedQuote, isNotNull);
    expect(savedQuote!.content, equals('超时后仍保留的编辑内容'));
    expect(savedQuote!.aiAnalysis, equals('超时恢复后的 AI 分析'));
    expect(savedQuote!.summary, equals('超时恢复后的摘要'));
    expect(
      savedQuote!.extAttributes,
      equals({
        'reading_progress': 0.77,
        'future_meta': {'pinned_rank': 4},
      }),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('AddNoteDialog 补全失败后中止整行保存并保留用户输入，重试补全成功后可无损保存',
      (WidgetTester tester) async {
    final projectedQuote = Quote(
      id: 'ext-error-dialog-1',
      content: '精简列表原始内容',
      date: '2026-12-01T08:00:00.000Z',
    );
    final hydratedQuote = projectedQuote.copyWith(
      aiAnalysis: '重试后的 AI 分析',
      summary: '重试后的摘要',
      extAttributes: const {'reading_progress': 0.52},
    );

    var shouldFail = true;
    Quote? savedQuote;
    final mockDatabase = _TestDatabaseService(
      hydratedQuote,
      onGetQuoteById: (_) async {
        if (shouldFail) {
          throw StateError('db busy');
        }
        return hydratedQuote;
      },
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(
            value: _TestSettingsService(),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _TestLocationService(),
          ),
          ChangeNotifierProvider<WeatherService>.value(
            value: _TestWeatherService(),
          ),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(
            value: _TestFeatureGuideService(),
          ),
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

    await tester.pumpAndSettle();
    expect(mockDatabase.getQuoteByIdCallCount, equals(1));

    final contentField = find.byType(TextField).first;
    await tester.enterText(contentField, '异常后仍保留的正文');
    await tester.pump();

    final saveButton = find.byKey(const ValueKey('add_note_save_button'));
    await tester.ensureVisible(saveButton);
    await tester.tap(saveButton);
    await tester.pumpAndSettle();

    // 首次保存重试 getQuoteById 仍失败，中止保存并保留用户输入
    expect(mockDatabase.getQuoteByIdCallCount, equals(2));
    expect(savedQuote, isNull);
    expect(find.byType(AddNoteDialog), findsOneWidget);
    expect(
      tester.widget<TextField>(contentField).controller?.text,
      equals('异常后仍保留的正文'),
    );

    // 数据库恢复后再次保存，应成功补全并无损写回
    shouldFail = false;
    await tester.tap(saveButton);
    await tester.pumpAndSettle();

    expect(mockDatabase.getQuoteByIdCallCount, equals(3));
    expect(savedQuote, isNotNull);
    expect(savedQuote!.content, equals('异常后仍保留的正文'));
    expect(savedQuote!.aiAnalysis, equals('重试后的 AI 分析'));
    expect(savedQuote!.summary, equals('重试后的摘要'));
    expect(savedQuote!.extAttributes, equals({'reading_progress': 0.52}));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('NoteFullEditorPage 补全超时后中止整行保存并保持编辑态，补全完成后再次 Ctrl+S 可无损落库',
      (WidgetTester tester) async {
    final projectedQuote = Quote(
      id: 'ext-timeout-full-editor-1',
      content: '全屏精简原始内容',
      date: '2026-12-01T08:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: '[{"insert":"全屏精简原始内容\\n"}]',
    );
    final hydratedQuote = projectedQuote.copyWith(
      aiAnalysis: '全屏超时恢复 AI 分析',
      summary: '全屏超时恢复摘要',
      extAttributes: const {
        'reading_progress': 0.81,
        'future_meta': {'pinned_rank': 7},
      },
    );

    final completer = Completer<Quote?>();
    final mockDatabase = _TestDatabaseService(
      hydratedQuote,
      hydrationCompleter: completer,
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(
            value: _TestSettingsService(),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _TestLocationService(),
          ),
          ChangeNotifierProvider<WeatherService>.value(
            value: _TestWeatherService(),
          ),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(
            value: _TestFeatureGuideService(),
          ),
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
          ),
        ),
      ),
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 触发 Ctrl+S 并推进超过 3 秒超时阈值
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.pump(const Duration(seconds: 3, milliseconds: 100));
    await tester.pump();

    // 超时后绝不能用精简对象整行写回，且保持编辑器打开
    expect(mockDatabase.lastUpdatedQuote, isNull);
    expect(find.byType(NoteFullEditorPage), findsOneWidget);

    // 后台补全完成后再次 Ctrl+S，应无损写回完整字段
    completer.complete(hydratedQuote);
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();

    expect(mockDatabase.lastUpdatedQuote, isNotNull);
    expect(mockDatabase.lastUpdatedQuote!.aiAnalysis, equals('全屏超时恢复 AI 分析'));
    expect(mockDatabase.lastUpdatedQuote!.summary, equals('全屏超时恢复摘要'));
    expect(
      mockDatabase.lastUpdatedQuote!.extAttributes,
      equals({
        'reading_progress': 0.81,
        'future_meta': {'pinned_rank': 7},
      }),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('NoteFullEditorPage 补全异常失败后中止整行保存，重试补全成功后可无损保存',
      (WidgetTester tester) async {
    final projectedQuote = Quote(
      id: 'ext-error-full-editor-1',
      content: '全屏精简原始内容',
      date: '2026-12-01T08:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: '[{"insert":"全屏精简原始内容\\n"}]',
    );
    final hydratedQuote = projectedQuote.copyWith(
      aiAnalysis: '全屏重试成功 AI 分析',
      summary: '全屏重试成功摘要',
      extAttributes: const {'reading_progress': 0.63},
    );

    var shouldFail = true;
    final mockDatabase = _TestDatabaseService(
      hydratedQuote,
      onGetQuoteById: (_) async {
        if (shouldFail) {
          throw StateError('db busy');
        }
        return hydratedQuote;
      },
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(
            value: _TestSettingsService(),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _TestLocationService(),
          ),
          ChangeNotifierProvider<WeatherService>.value(
            value: _TestWeatherService(),
          ),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(
            value: _TestFeatureGuideService(),
          ),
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
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();
    expect(mockDatabase.getQuoteByIdCallCount, equals(1));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();

    expect(mockDatabase.getQuoteByIdCallCount, equals(2));
    expect(mockDatabase.lastUpdatedQuote, isNull);
    expect(find.byType(NoteFullEditorPage), findsOneWidget);

    shouldFail = false;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();

    expect(mockDatabase.getQuoteByIdCallCount, equals(3));
    expect(mockDatabase.lastUpdatedQuote, isNotNull);
    expect(mockDatabase.lastUpdatedQuote!.aiAnalysis, equals('全屏重试成功 AI 分析'));
    expect(mockDatabase.lastUpdatedQuote!.summary, equals('全屏重试成功摘要'));
    expect(
      mockDatabase.lastUpdatedQuote!.extAttributes,
      equals({'reading_progress': 0.63}),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('AddNoteDialog 首次补全失败后用户移除位置与天气，重试补全保存不撤销修改且保留 extAttributes',
      (WidgetTester tester) async {
    final projectedQuote = Quote(
      id: 'ext-retry-loc-remove-1',
      content: '带位置和天气的原始内容',
      date: '2026-12-01T08:00:00.000Z',
      location: '示例国,示例省,示例市',
      latitude: 31.2304,
      longitude: 121.4737,
      poiName: 'MockPOI',
      weather: 'cloudy',
      temperature: '22°C',
    );
    final hydratedQuote = projectedQuote.copyWith(
      aiAnalysis: '重试补全 AI 分析',
      summary: '重试补全摘要',
      extAttributes: const {'reading_progress': 0.66},
    );

    var shouldFail = true;
    Quote? savedQuote;
    final mockDatabase = _TestDatabaseService(
      hydratedQuote,
      onGetQuoteById: (_) async {
        if (shouldFail) {
          throw StateError('db busy');
        }
        return hydratedQuote;
      },
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(
            value: _TestSettingsService(),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _TestLocationService(),
          ),
          ChangeNotifierProvider<WeatherService>.value(
            value: _TestWeatherService(),
          ),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(
            value: _TestFeatureGuideService(),
          ),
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

    await tester.pumpAndSettle();
    expect(mockDatabase.getQuoteByIdCallCount, equals(1));

    // 用户移除位置
    final locationChip = find.byType(LocationChipWidget);
    expect(locationChip, findsOneWidget);
    await tester.ensureVisible(locationChip);
    await tester.tap(locationChip);
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(tester.element(find.byType(AlertDialog)));
    await tester.tap(find.text(l10n.remove));
    await tester.pumpAndSettle();

    // 用户移除天气
    final weatherChip = find.byType(WeatherChipWidget);
    expect(weatherChip, findsOneWidget);
    await tester.ensureVisible(weatherChip);
    await tester.tap(weatherChip);
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.remove));
    await tester.pumpAndSettle();

    // 数据库恢复后点击保存触发重试补全
    shouldFail = false;
    final saveButton = find.byKey(const ValueKey('add_note_save_button'));
    await tester.ensureVisible(saveButton);
    await tester.tap(saveButton);
    await tester.pumpAndSettle();

    expect(mockDatabase.getQuoteByIdCallCount, equals(2));
    expect(savedQuote, isNotNull);
    expect(savedQuote!.location, isNull);
    expect(savedQuote!.latitude, isNull);
    expect(savedQuote!.longitude, isNull);
    expect(savedQuote!.poiName, isNull);
    expect(savedQuote!.weather, isNull);
    expect(savedQuote!.temperature, isNull);
    expect(savedQuote!.aiAnalysis, equals('重试补全 AI 分析'));
    expect(savedQuote!.summary, equals('重试补全摘要'));
    expect(savedQuote!.extAttributes, equals({'reading_progress': 0.66}));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('AddNoteDialog 首次补全失败后用户清除地点名，重试补全保存保留清除结果与行政区位置',
      (WidgetTester tester) async {
    final projectedQuote = Quote(
      id: 'ext-retry-poi-clear-1',
      content: '带地点名的原始内容',
      date: '2026-12-01T08:00:00.000Z',
      location: '示例国,示例省,示例市',
      latitude: 31.2304,
      longitude: 121.4737,
      poiName: 'MockPOI',
      weather: 'cloudy',
      temperature: '22°C',
    );
    final hydratedQuote = projectedQuote.copyWith(
      aiAnalysis: '清除地点名后补全 AI 分析',
      summary: '清除地点名后补全摘要',
      extAttributes: const {'reading_progress': 0.74},
    );

    var shouldFail = true;
    Quote? savedQuote;
    final mockDatabase = _TestDatabaseService(
      hydratedQuote,
      onGetQuoteById: (_) async {
        if (shouldFail) {
          throw StateError('db busy');
        }
        return hydratedQuote;
      },
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(
            value: _TestSettingsService(),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _TestLocationService(),
          ),
          ChangeNotifierProvider<WeatherService>.value(
            value: _TestWeatherService(),
          ),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(
            value: _TestFeatureGuideService(),
          ),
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

    await tester.pumpAndSettle();
    expect(mockDatabase.getQuoteByIdCallCount, equals(1));

    // 用户清除地点名（保留行政区与坐标）
    final locationChip = find.byType(LocationChipWidget);
    await tester.ensureVisible(locationChip);
    await tester.tap(locationChip);
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(tester.element(find.byType(AlertDialog)));
    await tester.tap(find.text('${l10n.clear} ${l10n.poiNameLabel}'));
    await tester.pumpAndSettle();

    // 数据库恢复后点击保存触发重试补全
    shouldFail = false;
    final saveButton = find.byKey(const ValueKey('add_note_save_button'));
    await tester.ensureVisible(saveButton);
    await tester.tap(saveButton);
    await tester.pumpAndSettle();

    expect(mockDatabase.getQuoteByIdCallCount, equals(2));
    expect(savedQuote, isNotNull);
    expect(savedQuote!.poiName, isNull);
    expect(savedQuote!.location, equals('示例国,示例省,示例市'));
    expect(savedQuote!.latitude, equals(31.2304));
    expect(savedQuote!.longitude, equals(121.4737));
    expect(savedQuote!.weather, equals('cloudy'));
    expect(savedQuote!.temperature, equals('22°C'));
    expect(savedQuote!.aiAnalysis, equals('清除地点名后补全 AI 分析'));
    expect(savedQuote!.summary, equals('清除地点名后补全摘要'));
    expect(savedQuote!.extAttributes, equals({'reading_progress': 0.74}));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('NoteFullEditorPage 补全失败中止保存后重新调度草稿保存，用户不再输入也能持久化草稿',
      (WidgetTester tester) async {
    await tester.runAsync(() async {
      await AppPreferencesService().init();
      await DraftService().deleteAllDrafts();
    });

    final projectedQuote = Quote(
      id: 'ext-draft-reschedule-1',
      content: '原始内容',
      date: '2026-12-01T08:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent: '[{"insert":"原始内容\\n"}]',
    );
    final mockDatabase = _TestDatabaseService(
      projectedQuote,
      onGetQuoteById: (_) async => throw StateError('db busy'),
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(
            value: _TestSettingsService(),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _TestLocationService(),
          ),
          ChangeNotifierProvider<WeatherService>.value(
            value: _TestWeatherService(),
          ),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(
            value: _TestFeatureGuideService(),
          ),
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
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    // 用户修改正文后立刻按 Ctrl+S（此时防抖草稿尚未写入且会被 _saveContent 入口取消）
    final editor = find.byType(quill.QuillEditor);
    expect(editor, findsOneWidget);
    final controller = tester.widget<quill.QuillEditor>(editor).controller;
    controller.replaceText(
      0,
      controller.document.length - 1,
      '补全失败后需要草稿保护的新内容',
      const TextSelection.collapsed(offset: 14),
    );
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();

    // 保存因补全失败中止
    expect(mockDatabase.lastUpdatedQuote, isNull);

    // 用户不再输入，推进超过 2 秒草稿防抖周期后应自动写入草稿
    await tester.pump(const Duration(seconds: 3));
    await tester.runAsync(() => DraftService().waitForIdleForTesting());
    await tester.pump();
    await tester.runAsync(() => DraftService().waitForIdleForTesting());
    await tester.pump();

    final savedDraft =
        await tester.runAsync(() => DraftService().getLatestDraft());
    expect(savedDraft, isNotNull);
    expect(savedDraft!['plainText'], equals('补全失败后需要草稿保护的新内容'));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
    await tester.runAsync(() => DraftService().deleteAllDrafts());
  });

  testWidgets('AddNoteDialog 首次补全失败后用户删除 AI 分析，重试补全保存保持 aiAnalysis 为 null',
      (WidgetTester tester) async {
    final projectedQuote = Quote(
      id: 'ext-retry-ai-delete-1',
      content: '带 AI 分析的原始内容',
      date: '2026-12-01T08:00:00.000Z',
      aiAnalysis: '待删除的旧 AI 分析内容',
    );
    final hydratedQuote = projectedQuote.copyWith(
      summary: '重试补全保留的摘要',
      extAttributes: const {'reading_progress': 0.85},
    );

    var shouldFail = true;
    Quote? savedQuote;
    final mockDatabase = _TestDatabaseService(
      hydratedQuote,
      onGetQuoteById: (_) async {
        if (shouldFail) {
          throw StateError('db busy');
        }
        return hydratedQuote;
      },
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(
            value: _TestSettingsService(),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _TestLocationService(),
          ),
          ChangeNotifierProvider<WeatherService>.value(
            value: _TestWeatherService(),
          ),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(
            value: _TestFeatureGuideService(),
          ),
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

    await tester.pumpAndSettle();
    expect(mockDatabase.getQuoteByIdCallCount, equals(1));
    expect(find.text('待删除的旧 AI 分析内容'), findsOneWidget);

    // 用户点击 AI 分析卡片关闭按钮删除已有分析
    final closeAiButton = find.byIcon(Icons.close);
    expect(closeAiButton, findsOneWidget);
    await tester.ensureVisible(closeAiButton);
    await tester.tap(closeAiButton);
    await tester.pumpAndSettle();
    expect(find.text('待删除的旧 AI 分析内容'), findsNothing);

    // 数据库恢复后点击保存触发重试补全，保存结果应保持 aiAnalysis 为 null
    shouldFail = false;
    final saveButton = find.byKey(const ValueKey('add_note_save_button'));
    await tester.ensureVisible(saveButton);
    await tester.tap(saveButton);
    await tester.pumpAndSettle();

    expect(mockDatabase.getQuoteByIdCallCount, equals(2));
    expect(savedQuote, isNotNull);
    expect(savedQuote!.aiAnalysis, isNull);
    expect(savedQuote!.summary, equals('重试补全保留的摘要'));
    expect(savedQuote!.extAttributes, equals({'reading_progress': 0.85}));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });
}
