import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/note_full_editor_page.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/draft_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/settings_service.dart';

import '../../test_harness.dart';

Future<void> _flushDraftIo(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(() => DraftService().waitForIdleForTesting());
  await tester.pump();
  await tester.runAsync(() => DraftService().waitForIdleForTesting());
  await tester.pump();
}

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
  int addQuoteCallCount = 0;
  int updateQuoteCallCount = 0;
  Completer<void>? saveCompleter;
  Completer<void>? secondSaveCompleter;
  Completer<Quote?>? hydrationCompleter;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    if (hydrationCompleter != null) {
      return hydrationCompleter!.future;
    }
    return null;
  }

  @override
  Future<void> addQuote(Quote quote) async {
    addQuoteCallCount += 1;
    if (addQuoteCallCount == 1 && saveCompleter != null) {
      await saveCompleter!.future;
    } else if (addQuoteCallCount >= 2 && secondSaveCompleter != null) {
      await secondSaveCompleter!.future;
    }
  }

  @override
  Future<QuoteUpdateResult> updateQuote(Quote quote) async {
    updateQuoteCallCount += 1;
    if (secondSaveCompleter != null) {
      await secondSaveCompleter!.future;
    }
    return QuoteUpdateResult.updated;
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
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _TestDatabaseService databaseService;

  setUpAll(() async {
    await TestHarness.initialize();
    await AppPreferencesService().init();
  });

  setUp(() async {
    databaseService = _TestDatabaseService();
    await DraftService().deleteAllDrafts();
  });

  tearDownAll(() async {
    await DraftService().resetForTesting();
  });

  testWidgets(
      'save overlay displays progress and wraps editor body with RepaintBoundary',
      (tester) async {
    final saveCompleter = Completer<void>();
    databaseService.saveCompleter = saveCompleter;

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
        home: const NoteFullEditorPage(
          initialContent: 'Save overlay test body',
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // Verify RepaintBoundary elements exist for isolating editor body & overlay
    final repaintBoundaries = find.byType(RepaintBoundary);
    expect(repaintBoundaries, findsAtLeastNWidgets(2));

    // Tap save button to start saving
    final saveButton = find.byIcon(Icons.save);
    await tester.tap(saveButton);
    await tester.pump();

    // Save overlay should now be visible while database write is blocked
    expect(find.text('100%'), findsOneWidget);

    // Complete saving
    saveCompleter.complete();
    await _flushDraftIo(tester);
    await tester.pumpAndSettle();

    // After completion, overlay should disappear
    expect(find.text('100%'), findsNothing);
  });

  testWidgets(
      'save button reacts to hydration completion and failure without full-page rebuild',
      (tester) async {
    Future<void> verifyHydrationOutcome({
      required Quote? hydratedResult,
    }) async {
      final hydrationCompleter = Completer<Quote?>();
      databaseService.hydrationCompleter = hydrationCompleter;
      final existingQuote = Quote(
        id: 'hydrate-btn-${hydratedResult == null ? 'fail' : 'ok'}',
        content: 'Existing content',
        date: '2026-03-29T00:00:00.000Z',
      );

      NoteFullEditorPage.debugBuildCount = 0;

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
          locale: const Locale('en'),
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
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      final appBarFinder = find.byType(AppBar);
      final saveIconButtonFinder = find.descendant(
        of: appBarFinder,
        matching: find.byWidgetPredicate(
          (widget) => widget is IconButton && widget.tooltip == 'Save',
        ),
      );

      // While hydrating, AppBar save button shows spinner and is disabled
      expect(
        find.descendant(
          of: appBarFinder,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.save), findsNothing);
      expect(tester.widget<IconButton>(saveIconButtonFinder).onPressed, isNull);

      final buildsBeforeHydrationDone = NoteFullEditorPage.debugBuildCount;

      // Complete hydration (either with full quote or null failure) -> no page setState needed
      hydrationCompleter.complete(hydratedResult);
      await tester.pump();

      expect(NoteFullEditorPage.debugBuildCount, buildsBeforeHydrationDone);
      expect(
        find.descendant(
          of: appBarFinder,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsNothing,
      );
      expect(find.byIcon(Icons.save), findsOneWidget);
      expect(
        tester.widget<IconButton>(saveIconButtonFinder).onPressed,
        isNotNull,
      );

      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump();
    }

    await verifyHydrationOutcome(
      hydratedResult: Quote(
        id: 'hydrate-btn-ok',
        content: 'Existing content',
        date: '2026-03-29T00:00:00.000Z',
      ),
    );
    await verifyHydrationOutcome(hydratedResult: null);
  });

  testWidgets(
      'rapid Ctrl+S during 320ms completion window cancels old timer and preserves second save state',
      (tester) async {
    final firstSaveCompleter = Completer<void>();
    final secondSaveCompleter = Completer<void>();
    databaseService.saveCompleter = firstSaveCompleter;
    databaseService.secondSaveCompleter = secondSaveCompleter;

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
        locale: const Locale('en'),
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: const NoteFullEditorPage(
          initialContent: 'Rapid shortcut save content',
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // Trigger first Ctrl+S (popOnSuccess: false)
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    expect(databaseService.addQuoteCallCount, 1);

    // Finish first save -> enters 320ms completing stage
    firstSaveCompleter.complete();
    await _flushDraftIo(tester);
    await tester.pump(const Duration(milliseconds: 100));

    // Overlay is still visible in completing window
    expect(find.text('100%'), findsOneWidget);

    // Trigger second Ctrl+S inside the 320ms window
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    expect(databaseService.updateQuoteCallCount, 1);

    // Advance past the first save's 320ms timer: second save must still show overlay!
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('100%'), findsOneWidget);

    // Finish second save and allow its 320ms completion timer to settle
    secondSaveCompleter.complete();
    await _flushDraftIo(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(find.text('100%'), findsNothing);
  });

  testWidgets('unmounting during 320ms completion window does not throw',
      (tester) async {
    final saveCompleter = Completer<void>();
    databaseService.saveCompleter = saveCompleter;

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
        home: const NoteFullEditorPage(
          initialContent: 'Dispose during completing test',
          skipDefaultMetadataAutofill: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    saveCompleter.complete();
    await _flushDraftIo(tester);
    await tester.pump(const Duration(milliseconds: 100));

    // Unmount page before 320ms timer expires
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump(const Duration(milliseconds: 500));

    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'popOnSuccess prevents re-entrant save and double-pop during exit transition',
      (tester) async {
    final saveCompleter = Completer<void>();
    databaseService.saveCompleter = saveCompleter;
    bool? poppedResult;
    var rootRoutePopCount = 0;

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
        locale: const Locale('en'),
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          FlutterQuillLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => PopScope(
            onPopInvokedWithResult: (didPop, result) {
              if (didPop) rootRoutePopCount++;
            },
            child: Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    poppedResult = await Navigator.of(context).push<bool>(
                      MaterialPageRoute(
                        builder: (_) => const NoteFullEditorPage(
                          initialContent: 'Pop guard test content',
                          skipDefaultMetadataAutofill: true,
                        ),
                      ),
                    );
                  },
                  child: const Text('Open Editor'),
                ),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // Open editor route on top of parent route
    await tester.tap(find.text('Open Editor'));
    await tester.pumpAndSettle();
    expect(find.byType(NoteFullEditorPage), findsOneWidget);

    // Tap AppBar save button (popOnSuccess: true)
    final saveButtonFinder = find.descendant(
      of: find.byType(AppBar),
      matching: find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == 'Save',
      ),
    );
    await tester.tap(saveButtonFinder);
    await tester.pump();
    expect(databaseService.addQuoteCallCount, 1);

    // Complete save -> triggers Navigator.pop(true), route begins exit transition
    saveCompleter.complete();
    await _flushDraftIo(tester);
    await tester.pump(const Duration(milliseconds: 50));

    // Editor is still mounted during exit transition; save button must stay
    // disabled and Ctrl+S must not trigger a second save or pop the parent.
    expect(tester.widget<IconButton>(saveButtonFinder).onPressed, isNull);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump(const Duration(milliseconds: 50));

    // Finish exit transition and 320ms completion timer
    await tester.pumpAndSettle();

    expect(poppedResult, isTrue);
    expect(databaseService.addQuoteCallCount, 1);
    expect(databaseService.updateQuoteCallCount, 0);
    expect(rootRoutePopCount, 0);
    expect(find.text('Open Editor'), findsOneWidget);
    expect(find.byType(NoteFullEditorPage), findsNothing);
  });
}
