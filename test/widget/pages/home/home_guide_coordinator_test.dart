import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/pages/home/home_guide_coordinator.dart';
import 'package:thoughtecho/pages/settings_page.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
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
}
