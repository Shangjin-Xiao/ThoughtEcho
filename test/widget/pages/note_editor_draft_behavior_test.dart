import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/note_full_editor_page.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/draft_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/settings_service.dart';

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
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestDatabaseService extends ChangeNotifier implements DatabaseService {
  _TestDatabaseService({required this.fullQuote});

  final Quote fullQuote;
  int getQuoteByIdCallCount = 0;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    getQuoteByIdCallCount += 1;
    return fullQuote;
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SlowSaveDatabaseService extends ChangeNotifier
    implements DatabaseService {
  final _saveCompleter = Completer<void>();
  int addQuoteCallCount = 0;

  void completeSave() {
    if (!_saveCompleter.isCompleted) {
      _saveCompleter.complete();
    }
  }

  @override
  Future<void> addQuote(Quote quote) async {
    addQuoteCallCount += 1;
    await _saveCompleter.future;
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ConfigurableSaveDatabaseService extends ChangeNotifier
    implements DatabaseService {
  _ConfigurableSaveDatabaseService({
    this.fullQuote,
    this.updateResult = QuoteUpdateResult.updated,
  });

  final Quote? fullQuote;
  QuoteUpdateResult updateResult;
  bool throwOnSave = false;
  int addQuoteCallCount = 0;
  int updateQuoteCallCount = 0;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    return fullQuote;
  }

  @override
  Future<void> addQuote(Quote quote) async {
    addQuoteCallCount += 1;
    if (throwOnSave) {
      throw Exception('Simulated DB write error');
    }
  }

  @override
  Future<QuoteUpdateResult> updateQuote(Quote quote) async {
    updateQuoteCallCount += 1;
    if (throwOnSave) {
      throw Exception('Simulated DB update error');
    }
    return updateResult;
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

Future<void> _flushDraftIo(WidgetTester tester) async {
  // sqflite_common_ffi runs on a background isolate; drain FakeAsync microtasks
  // then await the actual DraftService DB queue signal instead of fixed wall time.
  await tester.pump();
  await tester.runAsync(() => DraftService().waitForIdleForTesting());
  await tester.pump();
  await tester.runAsync(() => DraftService().waitForIdleForTesting());
  await tester.pump();
}

Future<T> _runDbAfterFlush<T>(
  WidgetTester tester,
  Future<T> Function() action,
) async {
  await _flushDraftIo(tester);
  final result = await tester.runAsync(action);
  return result as T;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DraftService draftService;
  late _TestDatabaseService databaseService;
  late AppPreferencesService prefsService;

  setUpAll(() async {
    await TestHarness.initialize();
    await AppPreferencesService().init();
  });

  setUp(() async {
    draftService = DraftService();
    databaseService = _TestDatabaseService(
      fullQuote: Quote(
        id: 'quote-1',
        content: 'Body',
        date: '2026-03-29T00:00:00.000Z',
        aiAnalysis: 'Existing AI analysis',
        editSource: 'fullscreen',
      ),
    );
    prefsService = AppPreferencesService();
    await prefsService.clear();
    await draftService.deleteAllDrafts();
  });

  tearDownAll(() async {
    await draftService.resetForTesting();
    await TestHarness.tearDown();
  });

  testWidgets('clearing the editor body removes the recoverable draft', (
    tester,
  ) async {
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: NoteFullEditorPage(
          initialContent: '',
          initialQuote: Quote(
            content: '',
            date: '2026-03-29T00:00:00.000Z',
          ),
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final editor = find.byType(QuillEditor);
    expect(editor, findsOneWidget);
    final controller = tester.widget<QuillEditor>(editor).controller;

    controller.replaceText(
      0,
      0,
      'Draft body',
      const TextSelection.collapsed(offset: 10),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));

    final savedDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(savedDraft, isNotNull);
    expect(savedDraft!['plainText'], 'Draft body');

    controller.clear();
    expect(controller.document.toPlainText().trim(), isEmpty);
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));

    final clearedDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(clearedDraft, isNull);
  });

  testWidgets('new note drafts from separate editor sessions use unique keys', (
    tester,
  ) async {
    Future<void> pumpEditor(String text) async {
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(
            value: _TestSettingsService(),
          ),
          ChangeNotifierProvider<FeatureGuideService>(
            create: (_) => _TestFeatureGuideService(),
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            ...AppLocalizations.localizationsDelegates,
            FlutterQuillLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: const NoteFullEditorPage(
            initialContent: '',
            skipDefaultMetadataAutofill: true,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final editor = find.byType(QuillEditor);
      final controller = tester.widget<QuillEditor>(editor).controller;
      controller.replaceText(
        0,
        0,
        text,
        TextSelection.collapsed(offset: text.length),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await _flushDraftIo(tester);
    }

    await pumpEditor('First independent draft');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();

    await pumpEditor('Second independent draft');

    final draftKeys = await _runDbAfterFlush(tester, () async {
      final ids = await draftService.getAllDraftIds();
      return ids.where((id) => id.startsWith('new_note_')).toList();
    });
    expect(draftKeys, hasLength(2));
  });

  testWidgets('back exits cleanly after full quote hydration without edits', (
    tester,
  ) async {
    final partialQuote = Quote(
      id: 'quote-1',
      content: 'Body',
      date: '2026-03-29T00:00:00.000Z',
      editSource: 'fullscreen',
    );

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DatabaseService>.value(value: databaseService),
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => NoteFullEditorPage(
                      initialContent: partialQuote.content,
                      initialQuote: partialQuote,
                      skipDefaultMetadataAutofill: true,
                    ),
                  ));
                },
                child: const Text('Open editor'),
              ),
            ),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();

    expect(databaseService.getQuoteByIdCallCount, 1);
    expect(find.byType(NoteFullEditorPage), findsOneWidget);

    await tester.binding.handlePopRoute();
    await _flushDraftIo(tester);
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(NoteFullEditorPage), findsNothing);
    expect(find.text('Open editor'), findsOneWidget);
  });

  testWidgets('metadata tag taps update the sheet immediately', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: NoteFullEditorPage(
          initialContent: '',
          allTags: [
            NoteTag(
              id: 'tag-1',
              name: 'Mood',
              iconName: 'label',
            ),
          ],
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Edit Metadata'));
    await tester.pumpAndSettle();
    expect(find.text('Edit Metadata'), findsOneWidget);

    final selectTagsTile = find.text('Select Tags', skipOffstage: false);
    await tester.ensureVisible(selectTagsTile);
    await tester.tap(selectTagsTile);
    await tester.pumpAndSettle();

    expect(find.text('0 tags selected'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilterChip, 'Mood'));
    await tester.pumpAndSettle();

    expect(find.text('1 tags selected'), findsOneWidget);
    expect(find.text('Mood'), findsNWidgets(2));
  });

  testWidgets('save action ignores repeated taps while create is in progress', (
    tester,
  ) async {
    final slowDatabaseService = _SlowSaveDatabaseService();

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DatabaseService>.value(
          value: slowDatabaseService,
        ),
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: const NoteFullEditorPage(
          initialContent: '',
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final editor = find.byType(QuillEditor);
    final controller = tester.widget<QuillEditor>(editor).controller;
    controller.replaceText(
      0,
      0,
      'Full editor duplicate save test',
      const TextSelection.collapsed(offset: 31),
    );
    await tester.pump();

    final saveButton = find.byIcon(Icons.save);
    await tester.tap(saveButton);
    await tester.tap(saveButton);
    await tester.pump();

    expect(slowDatabaseService.addQuoteCallCount, 1);

    slowDatabaseService.completeSave();
    await tester.pumpAndSettle();
  });

  testWidgets(
      'discarding changes immediately after typing leaves no draft in MMKV', (
    tester,
  ) async {
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => const NoteFullEditorPage(
                      initialContent: '',
                      skipDefaultMetadataAutofill: true,
                    ),
                  ));
                },
                child: const Text('Open editor'),
              ),
            ),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();

    final editor = find.byType(QuillEditor);
    final controller = tester.widget<QuillEditor>(editor).controller;
    controller.replaceText(
      0,
      0,
      'Content to discard',
      const TextSelection.collapsed(offset: 18),
    );
    await tester.pump();

    // Trigger back route while timer or save is pending
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);

    // Find and tap Discard button
    final l10n = AppLocalizations.of(tester.element(find.byType(AlertDialog)));
    await tester.tap(find.text(l10n.discardChanges));
    await _flushDraftIo(tester);
    await tester.pumpAndSettle();

    // Ensure 3 seconds elapse for any potential pending timer to fire
    await tester.pump(const Duration(seconds: 3));

    final draft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draft, isNull);
  });

  testWidgets(
      'saving and exiting immediately after typing saves to DB and leaves no draft in storage',
      (
    tester,
  ) async {
    final slowDatabaseService = _SlowSaveDatabaseService();

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DatabaseService>.value(
          value: slowDatabaseService,
        ),
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => const NoteFullEditorPage(
                      initialContent: '',
                      skipDefaultMetadataAutofill: true,
                    ),
                  ));
                },
                child: const Text('Open editor'),
              ),
            ),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();

    final editor = find.byType(QuillEditor);
    final controller = tester.widget<QuillEditor>(editor).controller;
    controller.replaceText(
      0,
      0,
      'Content to save and exit',
      const TextSelection.collapsed(offset: 23),
    );
    await tester.pump();

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);

    final l10n = AppLocalizations.of(tester.element(find.byType(AlertDialog)));
    await tester.tap(find.text(l10n.saveAndExit));
    await tester.pump();

    expect(slowDatabaseService.addQuoteCallCount, 1);
    slowDatabaseService.completeSave();
    await _flushDraftIo(tester);
    await tester.pumpAndSettle();

    // Ensure 3 seconds elapse for any potential pending draft timer to fire
    await tester.pump(const Duration(seconds: 3));

    final draft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draft, isNull);
  });

  testWidgets(
      'in-flight draft save aborted when user discards changes mid-flight', (
    tester,
  ) async {
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => const NoteFullEditorPage(
                      initialContent: '',
                      skipDefaultMetadataAutofill: true,
                    ),
                  ));
                },
                child: const Text('Open editor'),
              ),
            ),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();

    final editor = find.byType(QuillEditor);
    final controller = tester.widget<QuillEditor>(editor).controller;
    controller.replaceText(
      0,
      0,
      'Content typed before mid-flight discard',
      const TextSelection.collapsed(offset: 38),
    );
    await tester.pump();

    // Advance 2 seconds so debounce timer fires and _saveDraft starts
    await tester.pump(const Duration(seconds: 2));

    // Pop route mid-flight / while save draft is in progress
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);

    final l10n = AppLocalizations.of(tester.element(find.byType(AlertDialog)));
    await tester.tap(find.text(l10n.discardChanges));
    await _flushDraftIo(tester);
    await tester.pumpAndSettle();

    // Wait and verify no draft was written or recreated
    await tester.pump(const Duration(seconds: 3));

    final draft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draft, isNull);
  });

  testWidgets(
      'reading and moving selection on an existing non-empty note triggers zero draft writes or deletes',
      (tester) async {
    final existingQuote = Quote(
      id: 'quote-1',
      content: 'Existing rich note paragraph for reading and copying.',
      date: '2026-03-29T00:00:00.000Z',
      editSource: 'fullscreen',
    );
    final db = _TestDatabaseService(fullQuote: existingQuote);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DatabaseService>.value(value: db),
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: NoteFullEditorPage(
          initialContent: existingQuote.content,
          initialQuote: existingQuote,
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    draftService.resetDebugCountersForTesting();
    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;

    // Repeated cursor placements and range selections without modifying content
    controller.updateSelection(
      const TextSelection.collapsed(offset: 5),
      ChangeSource.local,
    );
    controller.updateSelection(
      const TextSelection(baseOffset: 0, extentOffset: 15),
      ChangeSource.local,
    );
    controller.updateSelection(
      const TextSelection.collapsed(offset: 25),
      ChangeSource.local,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await _flushDraftIo(tester);

    expect(draftService.debugSaveDraftCallCount, 0);
    expect(draftService.debugDeleteDraftCallCount, 0);
    final draft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draft, isNull);
  });

  testWidgets(
      'focusing and exiting a new blank note without edits triggers zero draft writes or deletes',
      (tester) async {
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => const NoteFullEditorPage(
                      initialContent: '',
                      skipDefaultMetadataAutofill: true,
                    ),
                  ));
                },
                child: const Text('Open editor'),
              ),
            ),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();

    draftService.resetDebugCountersForTesting();
    final editorWidget = tester.widget<QuillEditor>(find.byType(QuillEditor));
    editorWidget.focusNode.requestFocus();
    editorWidget.controller.updateSelection(
      const TextSelection.collapsed(offset: 0),
      ChangeSource.local,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));

    await tester.binding.handlePopRoute();
    await _flushDraftIo(tester);
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(NoteFullEditorPage), findsNothing);
    expect(draftService.debugSaveDraftCallCount, 0);
    expect(draftService.debugDeleteDraftCallCount, 0);
  });

  testWidgets(
      'moving selection after draft flush does not rewrite draft, while subsequent text or bold edit updates it',
      (tester) async {
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: const NoteFullEditorPage(
          initialContent: '',
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    draftService.resetDebugCountersForTesting();
    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;

    // Initial edit -> 1 draft save after 2s debounce
    controller.replaceText(
      0,
      0,
      'Initial paragraph',
      const TextSelection.collapsed(offset: 17),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await _flushDraftIo(tester);
    expect(draftService.debugSaveDraftCallCount, 1);

    // Repeated cursor and selection movements + multiple >2s waits -> no duplicate writes
    for (final sel in const [
      TextSelection.collapsed(offset: 3),
      TextSelection(baseOffset: 0, extentOffset: 7),
      TextSelection.collapsed(offset: 12),
    ]) {
      controller.updateSelection(sel, ChangeSource.local);
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await _flushDraftIo(tester);
    }
    expect(draftService.debugSaveDraftCallCount, 1);

    // Formatting change (bold) -> triggers a new draft revision write
    controller.formatText(0, 7, Attribute.bold);
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await _flushDraftIo(tester);
    expect(draftService.debugSaveDraftCallCount, 2);

    final updatedDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(updatedDraft, isNotNull);
    expect(updatedDraft!['deltaContent'], contains('"bold":true'));
  });

  testWidgets(
      'undoing edits back to original baseline on an existing note deletes the persisted draft',
      (tester) async {
    final existingQuote = Quote(
      id: 'quote-undo-1',
      content: 'Original baseline',
      date: '2026-03-29T00:00:00.000Z',
      editSource: 'fullscreen',
    );
    final db = _TestDatabaseService(fullQuote: existingQuote);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DatabaseService>.value(value: db),
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: NoteFullEditorPage(
          initialContent: existingQuote.content,
          initialQuote: existingQuote,
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;

    // Edit and wait for draft persistence
    controller.replaceText(
      existingQuote.content.length,
      0,
      ' edited',
      TextSelection.collapsed(offset: existingQuote.content.length + 7),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));

    final savedDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(savedDraft, isNotNull);
    expect(savedDraft!['plainText'], 'Original baseline edited');

    // Revert back to original baseline
    controller.replaceText(
      existingQuote.content.length,
      7,
      '',
      TextSelection.collapsed(offset: existingQuote.content.length),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));

    final clearedDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(clearedDraft, isNull);
  });

  testWidgets(
      'editing metadata on a non-empty note persists recoverable draft without rebuilding page while dialog is open',
      (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final existingQuote = Quote(
      id: 'quote-meta-1',
      content: 'Note body for metadata draft sync',
      date: '2026-03-29T00:00:00.000Z',
      editSource: 'fullscreen',
    );
    final db = _TestDatabaseService(fullQuote: existingQuote);
    NoteFullEditorPage.debugBuildCount = 0;

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DatabaseService>.value(value: db),
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: NoteFullEditorPage(
          initialContent: existingQuote.content,
          initialQuote: existingQuote,
          allTags: [
            NoteTag(id: 'tag-1', name: 'Mood', iconName: 'label'),
          ],
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    draftService.resetDebugCountersForTesting();
    await tester.tap(find.byTooltip('Edit Metadata'));
    await tester.pumpAndSettle();
    final buildCountWhenOpen = NoteFullEditorPage.debugBuildCount;

    final selectTagsTile = find.text('Select Tags', skipOffstage: false);
    await tester.ensureVisible(selectTagsTile);
    await tester.tap(selectTagsTile);
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilterChip, 'Mood'));
    await tester.pumpAndSettle();
    expect(NoteFullEditorPage.debugBuildCount, buildCountWhenOpen);

    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    await tester.pump(const Duration(seconds: 3));
    final savedDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(savedDraft, isNotNull);
    expect(savedDraft!['plainText'], existingQuote.content);
    expect(savedDraft['tagIds'], ['tag-1']);
    expect(savedDraft['hasUserContent'], isTrue);
    expect(draftService.debugSaveDraftCallCount, 1);

    // Re-opening and closing metadata dialog without changes must not rewrite draft
    await tester.tap(find.byTooltip('Edit Metadata'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
    await _flushDraftIo(tester);
    expect(draftService.debugSaveDraftCallCount, 1);
  });

  testWidgets(
      'undoing back to blank baseline while first draft save is in flight does not resurrect draft',
      (tester) async {
    final saveStarted = Completer<void>();
    final releaseSave = Completer<void>();
    draftService.debugBeforeSaveDraftHook = () async {
      draftService.debugBeforeSaveDraftHook = null;
      if (!saveStarted.isCompleted) {
        saveStarted.complete();
      }
      await releaseSave.future;
    };
    addTearDown(() {
      draftService.debugBeforeSaveDraftHook = null;
      if (!releaseSave.isCompleted) {
        releaseSave.complete();
      }
    });

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: const NoteFullEditorPage(
          initialContent: '',
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    draftService.resetDebugCountersForTesting();
    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;

    // Type initial content and trigger the first draft save
    controller.replaceText(
      0,
      0,
      'Temporary draft text',
      const TextSelection.collapsed(offset: 20),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();

    expect(saveStarted.isCompleted, isTrue);

    // Undo back to blank baseline while the first save is still in flight
    controller.replaceText(
      0,
      20,
      '',
      const TextSelection.collapsed(offset: 0),
    );
    await tester.pump();

    // Let the in-flight save complete; post-save cleanup must delete it immediately
    releaseSave.complete();
    await _flushDraftIo(tester);

    final draftRightAfter = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draftRightAfter, isNull);

    // Waiting past another debounce window must keep storage clean
    await tester.pump(const Duration(seconds: 3));
    final draftLater = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draftLater, isNull);
  });

  testWidgets(
      'undoing back to blank baseline during async serialization aborts draft write without leaving stale draft',
      (tester) async {
    final serializeStarted = Completer<void>();
    final releaseSerialize = Completer<void>();
    NoteFullEditorPage.debugOnDraftSerializeHook = () async {
      NoteFullEditorPage.debugOnDraftSerializeHook = null;
      if (!serializeStarted.isCompleted) {
        serializeStarted.complete();
      }
      await releaseSerialize.future;
    };
    addTearDown(() {
      NoteFullEditorPage.debugOnDraftSerializeHook = null;
      if (!releaseSerialize.isCompleted) {
        releaseSerialize.complete();
      }
    });

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: const NoteFullEditorPage(
          initialContent: '',
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    draftService.resetDebugCountersForTesting();
    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;

    controller.replaceText(
      0,
      0,
      'Cancel during serialize',
      const TextSelection.collapsed(offset: 23),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();

    expect(serializeStarted.isCompleted, isTrue);

    // Undo back to blank baseline before serialization completes
    controller.replaceText(
      0,
      23,
      '',
      const TextSelection.collapsed(offset: 0),
    );
    await tester.pump();

    releaseSerialize.complete();
    await _flushDraftIo(tester);

    expect(draftService.debugSaveDraftCallCount, 0);
    final draft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draft, isNull);
  });

  testWidgets(
      'mutating metadata during async draft serialization keeps persisted payload consistent with recorded fingerprint',
      (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final serializeStarted = Completer<void>();
    final releaseSerialize = Completer<void>();
    NoteFullEditorPage.debugOnDraftSerializeHook = () async {
      NoteFullEditorPage.debugOnDraftSerializeHook = null;
      if (!serializeStarted.isCompleted) {
        serializeStarted.complete();
      }
      await releaseSerialize.future;
    };
    addTearDown(() {
      NoteFullEditorPage.debugOnDraftSerializeHook = null;
      if (!releaseSerialize.isCompleted) {
        releaseSerialize.complete();
      }
    });

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: NoteFullEditorPage(
          initialContent: '',
          allTags: [
            NoteTag(id: 'tag-1', name: 'Mood', iconName: 'label'),
          ],
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    draftService.resetDebugCountersForTesting();
    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;

    // Edit body with initial metadata A (no tags) and pause inside serialization
    controller.replaceText(
      0,
      0,
      'Body during metadata race',
      const TextSelection.collapsed(offset: 25),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();

    expect(serializeStarted.isCompleted, isTrue);

    // While serialization is paused, mutate live metadata to B (select tag-1)
    await tester.tap(find.byTooltip('Edit Metadata'));
    await tester.pumpAndSettle();
    final selectTagsTile = find.text('Select Tags', skipOffstage: false);
    await tester.ensureVisible(selectTagsTile);
    await tester.tap(selectTagsTile);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilterChip, 'Mood'));
    await tester.pumpAndSettle();

    // Release in-flight serialization: payload must persist snapshot A ([]),
    // matching the recorded fingerprint A rather than live metadata B.
    releaseSerialize.complete();
    await _flushDraftIo(tester);

    final firstDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(firstDraft, isNotNull);
    expect(firstDraft!['tagIds'], isEmpty);

    // Close dialog with metadata B -> schedules and persists B (['tag-1'])
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));

    final secondDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(secondDraft, isNotNull);
    expect(secondDraft!['tagIds'], ['tag-1']);

    // Revert metadata back to A and close dialog -> persists A ([]), not stuck on B
    await tester.tap(find.byTooltip('Edit Metadata'));
    await tester.pumpAndSettle();
    final selectTagsTileAgain = find.text('Select Tags', skipOffstage: false);
    await tester.ensureVisible(selectTagsTileAgain);
    await tester.tap(selectTagsTileAgain);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilterChip, 'Mood'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));

    final revertedDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(revertedDraft, isNotNull);
    expect(revertedDraft!['tagIds'], isEmpty);
  });

  testWidgets(
      'stale in-flight draft serialization does not overwrite newer persisted draft',
      (tester) async {
    final serializeStarted = Completer<void>();
    final releaseSerialize = Completer<void>();
    NoteFullEditorPage.debugOnDraftSerializeHook = () async {
      NoteFullEditorPage.debugOnDraftSerializeHook = null;
      if (!serializeStarted.isCompleted) {
        serializeStarted.complete();
      }
      await releaseSerialize.future;
    };
    addTearDown(() {
      NoteFullEditorPage.debugOnDraftSerializeHook = null;
      if (!releaseSerialize.isCompleted) {
        releaseSerialize.complete();
      }
    });

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: const NoteFullEditorPage(
          initialContent: '',
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    draftService.resetDebugCountersForTesting();
    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;

    // Trigger Save #1 (v1) and pause it inside serialization
    controller.replaceText(
      0,
      0,
      'Version 1',
      const TextSelection.collapsed(offset: 9),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(serializeStarted.isCompleted, isTrue);

    // Continue typing (v2) and wait out the 2s debounce so Save #2 persists v2 first
    controller.replaceText(
      9,
      0,
      ' -> Version 2',
      const TextSelection.collapsed(offset: 22),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 50));

    final draftAfterV2 = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draftAfterV2, isNotNull);
    expect(draftAfterV2!['plainText'], 'Version 1 -> Version 2');

    // Release stale Save #1: it must abort and keep v2 intact on disk
    releaseSerialize.complete();
    await _flushDraftIo(tester);

    expect(draftService.debugSaveDraftCallCount, 1);
    final finalDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(finalDraft, isNotNull);
    expect(finalDraft!['plainText'], 'Version 1 -> Version 2');
  });

  testWidgets(
      'stale draft write waiting on save hook does not overwrite newer persisted draft',
      (tester) async {
    final saveStarted = Completer<void>();
    final releaseSave = Completer<void>();
    draftService.debugBeforeSaveDraftHook = () async {
      draftService.debugBeforeSaveDraftHook = null;
      if (!saveStarted.isCompleted) {
        saveStarted.complete();
      }
      await releaseSave.future;
    };
    addTearDown(() {
      draftService.debugBeforeSaveDraftHook = null;
      if (!releaseSave.isCompleted) {
        releaseSave.complete();
      }
    });

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: const NoteFullEditorPage(
          initialContent: '',
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    draftService.resetDebugCountersForTesting();
    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;

    // Trigger Save #1 (v1) and pause it right before DraftService's DB lock
    controller.replaceText(
      0,
      0,
      'Draft alpha',
      const TextSelection.collapsed(offset: 11),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(saveStarted.isCompleted, isTrue);

    // Edit to v2 and let Save #2 acquire DB lock and persist v2 first
    controller.replaceText(
      11,
      0,
      ' beta',
      const TextSelection.collapsed(offset: 16),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 50));

    final draftAfterV2 = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draftAfterV2, isNotNull);
    expect(draftAfterV2!['plainText'], 'Draft alpha beta');

    // Release stale Save #1: DB lock guard must skip writing v1 over v2
    releaseSave.complete();
    await _flushDraftIo(tester);

    final finalDraft = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(finalDraft, isNotNull);
    expect(finalDraft!['plainText'], 'Draft alpha beta');
  });

  testWidgets(
      'draft auto-save resumes after updateQuote conflict and DB exception failures',
      (tester) async {
    final existingQuote = Quote(
      id: 'quote-save-fail-1',
      content: 'Initial body',
      date: '2026-03-29T00:00:00.000Z',
      editSource: 'fullscreen',
    );
    final db = _ConfigurableSaveDatabaseService(
      fullQuote: existingQuote,
      updateResult: QuoteUpdateResult.notFound,
    );

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DatabaseService>.value(value: db),
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: NoteFullEditorPage(
          initialContent: existingQuote.content,
          initialQuote: existingQuote,
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
    controller.replaceText(
      existingQuote.content.length,
      0,
      ' edit 1',
      TextSelection.collapsed(offset: existingQuote.content.length + 7),
    );
    await tester.pump();

    // Save fails with QuoteUpdateResult.notFound
    await tester.tap(find.byIcon(Icons.save));
    await tester.pumpAndSettle();
    expect(db.updateQuoteCallCount, 1);

    // Continued editing must still trigger 2s debounced draft persistence
    controller.replaceText(
      controller.document.length - 1,
      0,
      ' after conflict',
      TextSelection.collapsed(offset: controller.document.length + 14),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));

    final draftAfterConflict = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draftAfterConflict, isNotNull);
    expect(
      draftAfterConflict!['plainText'],
      'Initial body edit 1 after conflict',
    );

    // Next save fails with DB exception
    db.throwOnSave = true;
    await tester.tap(find.byIcon(Icons.save));
    await tester.pumpAndSettle();
    expect(db.updateQuoteCallCount, 2);

    controller.replaceText(
      controller.document.length - 1,
      0,
      ' after error',
      TextSelection.collapsed(offset: controller.document.length + 11),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));

    final draftAfterError = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draftAfterError, isNotNull);
    expect(
      draftAfterError!['plainText'],
      'Initial body edit 1 after conflict after error',
    );
  });

  testWidgets(
      'draft auto-save resumes after Ctrl+S (popOnSuccess: false) and persists subsequent edits',
      (tester) async {
    final db = _ConfigurableSaveDatabaseService();

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<DatabaseService>.value(value: db),
        ChangeNotifierProvider<SettingsService>.value(
          value: _TestSettingsService(),
        ),
        ChangeNotifierProvider<FeatureGuideService>(
          create: (_) => _TestFeatureGuideService(),
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: const NoteFullEditorPage(
          initialContent: 'First saved paragraph',
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // Save via Ctrl+S (popOnSuccess: false)
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await _flushDraftIo(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(db.addQuoteCallCount, 1);

    // Continue typing after Ctrl+S: 2s debounce must persist new draft
    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
    controller.replaceText(
      controller.document.length - 1,
      0,
      ' + follow-up edit',
      TextSelection.collapsed(offset: controller.document.length + 16),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));

    final draftAfterCtrlS = await _runDbAfterFlush(
      tester,
      () => draftService.getLatestDraft(),
    );
    expect(draftAfterCtrlS, isNotNull);
    expect(
      draftAfterCtrlS!['plainText'],
      'First saved paragraph + follow-up edit',
    );
  });
}
