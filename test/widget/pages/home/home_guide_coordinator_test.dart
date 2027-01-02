import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/pages/home/home_guide_coordinator.dart';
import 'package:thoughtecho/pages/settings_page.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/widgets/feature_guide_popover.dart';
import 'package:thoughtecho/widgets/note_list_view.dart';

class _ShownFeatureGuides extends ChangeNotifier
    implements FeatureGuideService {
  _ShownFeatureGuides([Set<String>? shown]) : _shown = shown ?? <String>{};

  final Set<String> _shown;
  bool markAllShown = true;

  @override
  bool hasShown(String guideId) =>
      markAllShown ? true : _shown.contains(guideId);

  @override
  Future<void> markAsShown(String guideId) async {
    _shown.add(guideId);
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeNoteListViewState implements NoteListViewState {
  _FakeNoteListViewState({this.hasQuotes = true});

  @override
  bool get isFilterGuideReady => false;

  @override
  bool get canShowFavoriteGuide => false;

  @override
  bool get canShowExpandGuide => false;

  @override
  final bool hasQuotes;

  @override
  bool get canShowMultiselectGuide => false;

  @override
  bool get isSelectionMode => false;

  @override
  String toString({DiagnosticLevel minLevel = DiagnosticLevel.info}) =>
      '_FakeNoteListViewState';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeNoteListKey extends GlobalKey<NoteListViewState> {
  _FakeNoteListKey(this._state) : super.constructor();

  final NoteListViewState _state;

  @override
  NoteListViewState? get currentState => _state;
}

class _FakeSmartPushService extends ChangeNotifier implements SmartPushService {
  _FakeSmartPushService(this._settings);

  SmartPushSettings _settings;

  @override
  SmartPushSettings get settings => _settings;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDatabaseService extends ChangeNotifier implements DatabaseService {
  _FakeDatabaseService({required this.quotesCount});

  int quotesCount;
  int getQuotesCountCalls = 0;

  @override
  Future<int> getQuotesCount({
    List<String>? tagIds,
    String? categoryId,
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool excludeHiddenNotes = true,
    String? dateStart,
    String? dateEnd,
    bool includeDeleted = false,
  }) async {
    getQuotesCountCalls++;
    return quotesCount;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _pumpUntilPopoverAppears(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    WidgetsBinding.instance.scheduleFrame();
    await tester.pump(const Duration(milliseconds: 20));
    if (find.byType(FeatureGuidePopover).evaluate().isNotEmpty) break;
  }
}

void main() {
  testWidgets('note targets ready resumes note navigation through the seam', (
    tester,
  ) async {
    var consumeCalls = 0;

    await tester.pumpWidget(
      ChangeNotifierProvider<FeatureGuideService>.value(
        value: _ShownFeatureGuides(),
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                final coordinator = HomeGuideCoordinator(
                  context: context,
                  isMounted: () => true,
                  currentPage: () => 1,
                  dailyQuoteKey: GlobalKey(),
                  noteListKey: GlobalKey<NoteListViewState>(),
                  noteFilterKey: GlobalKey(),
                  noteFavoriteKey: GlobalKey(),
                  noteMoreKey: GlobalKey(),
                  noteFoldKey: GlobalKey(),
                  settingsTabKey: GlobalKey(),
                  settingsPageKey: GlobalKey<SettingsPageState>(),
                );
                return ElevatedButton(
                  onPressed: () => coordinator.onNoteTargetsReady(
                    onConsumeTarget: () => consumeCalls++,
                  ),
                  child: const Text('ready'),
                );
              },
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('ready'));

    expect(consumeCalls, 1);
  });

  testWidgets('explore tab triggers explore_map_memory guide once', (
    tester,
  ) async {
    final guides = _ShownFeatureGuides()..markAllShown = false;
    final mapKey = GlobalKey();
    HomeGuideCoordinator? coordinator;

    await tester.pumpWidget(
      ChangeNotifierProvider<FeatureGuideService>.value(
        value: guides,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (context) {
                  coordinator = HomeGuideCoordinator(
                    context: context,
                    isMounted: () => true,
                    currentPage: () => 2,
                    dailyQuoteKey: GlobalKey(),
                    noteListKey: GlobalKey<NoteListViewState>(),
                    noteFilterKey: GlobalKey(),
                    noteFavoriteKey: GlobalKey(),
                    noteMoreKey: GlobalKey(),
                    noteFoldKey: GlobalKey(),
                    exploreMapKey: mapKey,
                    settingsTabKey: GlobalKey(),
                    settingsPageKey: GlobalKey<SettingsPageState>(),
                  );
                  return SizedBox(
                    key: mapKey,
                    width: 120,
                    height: 48,
                    child: const Text('Map Entry'),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );

    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    coordinator!.triggerForCurrentPage();
    for (var i = 0; i < 6; i++) {
      WidgetsBinding.instance.scheduleFrame();
      await tester.pump(const Duration(milliseconds: 16));
      if (find.byType(FeatureGuidePopover).evaluate().isNotEmpty) break;
    }

    expect(find.byType(FeatureGuidePopover), findsOneWidget);
    expect(find.text(l10n.guideExploreMapMemoryTitle), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(guides.hasShown('explore_map_memory'), isTrue);
    expect(find.byType(FeatureGuidePopover), findsNothing);
    coordinator!.dispose();
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('explore map guide waits until map entry enters viewport', (
    tester,
  ) async {
    final guides = _ShownFeatureGuides()..markAllShown = false;
    final mapKey = GlobalKey();
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    HomeGuideCoordinator? coordinator;

    await tester.pumpWidget(
      ChangeNotifierProvider<FeatureGuideService>.value(
        value: guides,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                coordinator = HomeGuideCoordinator(
                  context: context,
                  isMounted: () => true,
                  currentPage: () => 2,
                  dailyQuoteKey: GlobalKey(),
                  noteListKey: GlobalKey<NoteListViewState>(),
                  noteFilterKey: GlobalKey(),
                  noteFavoriteKey: GlobalKey(),
                  noteMoreKey: GlobalKey(),
                  noteFoldKey: GlobalKey(),
                  exploreMapKey: mapKey,
                  settingsTabKey: GlobalKey(),
                  settingsPageKey: GlobalKey<SettingsPageState>(),
                );
                return SingleChildScrollView(
                  controller: scrollController,
                  child: Column(
                    children: [
                      const SizedBox(height: 1200),
                      SizedBox(
                        key: mapKey,
                        width: 120,
                        height: 48,
                        child: const Text('Map Entry'),
                      ),
                      const SizedBox(height: 200),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );

    coordinator!.triggerForCurrentPage();
    for (var i = 0; i < 6; i++) {
      WidgetsBinding.instance.scheduleFrame();
      await tester.pump(const Duration(milliseconds: 16));
    }

    expect(find.byType(FeatureGuidePopover), findsNothing);
    expect(guides.hasShown('explore_map_memory'), isFalse);

    scrollController.jumpTo(1000);
    await tester.pump();
    coordinator!.onExploreTargetsReady();
    await tester.pump(const Duration(milliseconds: 200));
    for (var i = 0; i < 6; i++) {
      WidgetsBinding.instance.scheduleFrame();
      await tester.pump(const Duration(milliseconds: 16));
      if (find.byType(FeatureGuidePopover).evaluate().isNotEmpty) break;
    }

    expect(find.byType(FeatureGuidePopover), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(guides.hasShown('explore_map_memory'), isTrue);
    coordinator!.dispose();
  }, timeout: const Timeout(Duration(seconds: 15)));

  group('笔记页引导短路修复与智能推送发现引导', () {
    const baseFourGuides = <String>{
      'note_page_filter',
      'note_page_favorite',
      'note_page_expand',
      'note_page_multiselect',
    };

    Future<
        ({
          HomeGuideCoordinator coordinator,
          _ShownFeatureGuides guides,
          _FakeDatabaseService db,
        })> pumpNoteCoordinator(
      WidgetTester tester, {
      required Set<String> shownGuides,
      required SmartPushSettings smartPushSettings,
      required int quotesCount,
      bool hasQuotes = true,
    }) async {
      final guides = _ShownFeatureGuides(Set<String>.from(shownGuides))
        ..markAllShown = false;
      final smartPush = _FakeSmartPushService(smartPushSettings);
      final db = _FakeDatabaseService(quotesCount: quotesCount);
      final noteListKey = _FakeNoteListKey(
        _FakeNoteListViewState(hasQuotes: hasQuotes),
      );
      final noteMoreKey = GlobalKey();
      final settingsTabKey = GlobalKey();
      HomeGuideCoordinator? coordinator;

      addTearDown(() {
        coordinator?.dispose();
        guides.dispose();
        smartPush.dispose();
        db.dispose();
      });

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<FeatureGuideService>.value(value: guides),
            ChangeNotifierProvider<SmartPushService>.value(value: smartPush),
            ChangeNotifierProvider<DatabaseService>.value(value: db),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Builder(
                    builder: (context) {
                      coordinator = HomeGuideCoordinator(
                        context: context,
                        isMounted: () => true,
                        currentPage: () => 1,
                        dailyQuoteKey: GlobalKey(),
                        noteListKey: noteListKey,
                        noteFilterKey: GlobalKey(),
                        noteFavoriteKey: GlobalKey(),
                        noteMoreKey: noteMoreKey,
                        noteFoldKey: GlobalKey(),
                        settingsTabKey: settingsTabKey,
                        settingsPageKey: GlobalKey<SettingsPageState>(),
                      );
                      return SizedBox(
                        key: noteMoreKey,
                        width: 48,
                        height: 48,
                        child: const Icon(Icons.more_horiz),
                      );
                    },
                  ),
                  const SizedBox(height: 80),
                  SizedBox(
                    key: settingsTabKey,
                    width: 64,
                    height: 48,
                    child: const Icon(Icons.settings),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      return (coordinator: coordinator!, guides: guides, db: db);
    }

    testWidgets(
      '前 4 项基础引导均已展示且笔记数达到 5 条时，smart_push_entry 正常触发一次且遵守配额',
      (tester) async {
        final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
        final env = await pumpNoteCoordinator(
          tester,
          shownGuides: {...baseFourGuides, 'note_item_more_share'},
          smartPushSettings: SmartPushSettings.defaultSettings(),
          quotesCount: 5,
        );

        env.coordinator.triggerForCurrentPage();
        await _pumpUntilPopoverAppears(tester);

        expect(find.byType(FeatureGuidePopover), findsOneWidget);
        expect(find.text(l10n.guideSmartPushTitle), findsOneWidget);
        expect(env.db.getQuotesCountCalls, equals(1));

        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        expect(env.guides.hasShown('smart_push_entry'), isTrue);
        expect(find.byType(FeatureGuidePopover), findsNothing);

        // 已展示后再次触发不再重复弹出，也不再查库
        env.coordinator.triggerForCurrentPage();
        await _pumpUntilPopoverAppears(tester);
        expect(find.byType(FeatureGuidePopover), findsNothing);
        expect(env.db.getQuotesCountCalls, equals(1));
      },
      timeout: const Timeout(Duration(seconds: 15)),
    );

    testWidgets(
      '已开启智能推送或每日一言推送时快速短路，不触发查库也不弹出 smart_push_entry',
      (tester) async {
        final envEnabled = await pumpNoteCoordinator(
          tester,
          shownGuides: {...baseFourGuides, 'note_item_more_share'},
          smartPushSettings:
              SmartPushSettings.defaultSettings().copyWith(enabled: true),
          quotesCount: 10,
        );

        envEnabled.coordinator.triggerForCurrentPage();
        await _pumpUntilPopoverAppears(tester);

        expect(find.byType(FeatureGuidePopover), findsNothing);
        expect(envEnabled.db.getQuotesCountCalls, equals(0));
        expect(envEnabled.guides.hasShown('smart_push_entry'), isFalse);

        final envDaily = await pumpNoteCoordinator(
          tester,
          shownGuides: {...baseFourGuides, 'note_item_more_share'},
          smartPushSettings: SmartPushSettings.defaultSettings()
              .copyWith(dailyQuotePushEnabled: true),
          quotesCount: 10,
        );

        envDaily.coordinator.triggerForCurrentPage();
        await _pumpUntilPopoverAppears(tester);

        expect(find.byType(FeatureGuidePopover), findsNothing);
        expect(envDaily.db.getQuotesCountCalls, equals(0));
        expect(envDaily.guides.hasShown('smart_push_entry'), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 15)),
    );

    testWidgets(
      '笔记不足 5 条时不触发 smart_push_entry 引导',
      (tester) async {
        final env = await pumpNoteCoordinator(
          tester,
          shownGuides: {...baseFourGuides, 'note_item_more_share'},
          smartPushSettings: SmartPushSettings.defaultSettings(),
          quotesCount: 4,
        );

        env.coordinator.triggerForCurrentPage();
        await _pumpUntilPopoverAppears(tester);

        expect(find.byType(FeatureGuidePopover), findsNothing);
        expect(env.db.getQuotesCountCalls, equals(1));
        expect(env.guides.hasShown('smart_push_entry'), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 15)),
    );

    testWidgets(
      '前 4 项基础引导均已展示但 note_item_more_share 未展示时不被短路，且同次访问遵守单条配额',
      (tester) async {
        final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
        final env = await pumpNoteCoordinator(
          tester,
          shownGuides: baseFourGuides,
          smartPushSettings: SmartPushSettings.defaultSettings(),
          quotesCount: 6,
        );

        env.coordinator.triggerForCurrentPage();
        await _pumpUntilPopoverAppears(tester);

        expect(find.byType(FeatureGuidePopover), findsOneWidget);
        expect(find.text(l10n.guideNoteItemMoreShareTitle), findsOneWidget);

        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        expect(env.guides.hasShown('note_item_more_share'), isTrue);
        expect(env.guides.hasShown('smart_push_entry'), isFalse);

        // 停留在同一笔记页再次触发，受 GuideQuota 本次访问配额约束不再立即连弹
        env.coordinator.triggerForCurrentPage();
        await _pumpUntilPopoverAppears(tester);
        expect(find.byType(FeatureGuidePopover), findsNothing);
        expect(env.guides.hasShown('smart_push_entry'), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 15)),
    );
  });
}
