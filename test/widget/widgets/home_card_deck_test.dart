import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/controllers/home_card_deck_controller.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/home_card_slot.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/home/home_refresh_coordinator.dart';
import 'package:thoughtecho/pages/preferences_detail_page.dart';
import 'package:thoughtecho/services/clipboard_service.dart';
import 'package:thoughtecho/services/connectivity_service.dart';
import 'package:thoughtecho/services/home_memory_selector.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/theme/theme_style.dart';
import 'package:thoughtecho/widgets/home/home_card_deck.dart';
import 'package:thoughtecho/widgets/home/home_memory_card.dart';
import 'package:thoughtecho/widgets/note_list/collapsed_media_image.dart';
import 'package:thoughtecho/widgets/note_list/collapsed_rich_text.dart';
import 'package:thoughtecho/widgets/home/home_memory_reader.dart';

class _DeckTestSettingsService extends ChangeNotifier
    implements SettingsService {
  bool _homeMemoryCardEnabled;
  bool _homeDailyQuoteCardEnabled;

  _DeckTestSettingsService({
    bool homeMemoryCardEnabled = true,
    bool homeDailyQuoteCardEnabled = true,
  })  : _homeMemoryCardEnabled = homeMemoryCardEnabled,
        _homeDailyQuoteCardEnabled = homeDailyQuoteCardEnabled;

  @override
  bool get homeMemoryCardEnabled => _homeMemoryCardEnabled;

  @override
  bool get homeDailyQuoteCardEnabled => _homeDailyQuoteCardEnabled;

  @override
  Future<bool> setHomeMemoryCardEnabled(bool enabled) async {
    if (!enabled && !_homeDailyQuoteCardEnabled) {
      return false;
    }
    _homeMemoryCardEnabled = enabled;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> setHomeDailyQuoteCardEnabled(bool enabled) async {
    if (!enabled && !_homeMemoryCardEnabled) {
      return false;
    }
    _homeDailyQuoteCardEnabled = enabled;
    notifyListeners();
    return true;
  }

  @override
  bool get excerptIntentEnabled => false;

  @override
  bool get showFavoriteButton => true;

  @override
  bool get showExactTime => false;

  @override
  bool get showNoteEditTime => false;

  @override
  bool get prioritizeBoldContentInCollapse => false;

  @override
  bool get useLocalQuotesOnly => false;

  @override
  String get offlineQuoteSource => 'tagOnly';

  @override
  String get exportFormat => 'card';

  @override
  bool get autoAttachLocation => false;

  @override
  bool get autoAttachWeather => false;

  @override
  bool get skipNonFullscreenEditor => false;

  @override
  String? get defaultAuthor => null;

  @override
  String? get defaultSource => null;

  @override
  List<String> get defaultTagIds => const <String>[];

  @override
  bool get todayThoughtsUseAI => false;

  @override
  bool get reportInsightsUseAI => false;

  @override
  bool get aiCardGenerationEnabled => false;

  @override
  bool get requireBiometricForHidden => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DeckTestClipboardService extends ChangeNotifier
    implements ClipboardService {
  @override
  bool get enableClipboardMonitoring => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DeckTestConnectivity extends ChangeNotifier
    implements ConnectivityService {
  @override
  bool get isConnected => true;

  @override
  Future<bool> checkConnectionNow() async => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DeckTestLocation extends ChangeNotifier implements LocationService {
  @override
  bool get hasLocationPermission => false;

  @override
  bool get isLocationServiceEnabled => false;

  @override
  Future<void> refreshServiceStatus() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DeckTestWeather extends ChangeNotifier implements WeatherService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Quote _makeQuote({
  required String id,
  required String content,
  required DateTime date,
  int favoriteCount = 0,
  String? location,
  String? poiName,
  String? weather,
  String? sourceAuthor,
  String? sourceWork,
}) {
  return Quote(
    id: id,
    content: content,
    date: date.toIso8601String(),
    dayPeriod: 'morning',
    favoriteCount: favoriteCount,
    location: location,
    poiName: poiName,
    weather: weather,
    sourceAuthor: sourceAuthor,
    sourceWork: sourceWork,
  );
}

Widget _wrapWithApp(Widget child) {
  return MaterialApp(
    locale: const Locale('zh'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: ThemeData.light(useMaterial3: true).copyWith(
      extensions: [
        AppShapeTokens.fromForm(ThemeStyleForm.material, Brightness.light),
      ],
    ),
    home: Scaffold(body: child),
  );
}

HomeCardDeckController _buildController({
  required List<Quote> notes,
  required DateTime now,
  bool memoryEnabled = true,
  bool dailyQuoteEnabled = true,
}) {
  final byId = <String, Quote>{
    for (final q in notes)
      if (q.id != null) q.id!: q,
  };
  final selector = HomeMemorySelector(
    loadQuotes: ({int limit = 5000}) async => notes,
    loadQuoteById: (id) async => byId[id],
    isQuoteHidden: (_) async => false,
    nowProvider: () => now,
    random: Random(42),
  );
  return HomeCardDeckController(
    selector: selector,
    isMemoryCardEnabled: () => memoryEnabled,
    isDailyQuoteCardEnabled: () => dailyQuoteEnabled,
    nowProvider: () => now,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const localAuthChannel = MethodChannel('plugins.flutter.io/local_auth');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(localAuthChannel, (methodCall) async {
      switch (methodCall.method) {
        case 'isDeviceSupported':
        case 'deviceSupportsBiometrics':
        case 'canCheckBiometrics':
          return false;
        case 'getAvailableBiometrics':
          return <String>[];
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(localAuthChannel, null);
  });

  group('HomeCardDeck', () {
    testWidgets('single-card mode renders without peeking edge tap zones', (
      tester,
    ) async {
      final now = DateTime(2026, 8, 20, 10, 0);
      final controller = _buildController(
        notes: const <Quote>[],
        now: now,
        memoryEnabled: true,
        dailyQuoteEnabled: true,
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      expect(controller.visibleSlots.length, 1);
      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);

      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

      await tester.pumpWidget(
        _wrapWithApp(
          SizedBox(
            width: 400,
            height: 420,
            child: HomeCardDeck(
              controller: controller,
              slotBuilder: (context, slot, isActive) => Container(
                alignment: Alignment.center,
                child: Text('slot-${slot.id.name}'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('slot-dailyQuote'), findsOneWidget);
      expect(find.bySemanticsLabel(l10n.homeCardPrevSemantics), findsNothing);
      expect(find.bySemanticsLabel(l10n.homeCardNextSemantics), findsNothing);
    });

    testWidgets('2-card deck cycles circularly when tapping peeking edges', (
      tester,
    ) async {
      final now = DateTime(2026, 8, 20, 10, 0);
      final yearAgoNote = _makeQuote(
        id: 'year-ago-1',
        content: '去年今日在示例市写下的片段',
        date: DateTime(2025, 8, 20, 9, 30),
        location: '中国,示例省,示例市,示例区',
        poiName: 'MockPOI',
      );
      final controller = _buildController(
        notes: <Quote>[yearAgoNote],
        now: now,
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      // 去年今日（priority 100 >= 65）自动晋升至首位。
      expect(controller.visibleSlots.length, 2);
      expect(controller.activeSlotId, HomeCardSlotId.memory);

      final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
      final switchedSlots = <HomeCardSlotId>[];

      await tester.pumpWidget(
        _wrapWithApp(
          SizedBox(
            width: 400,
            height: 420,
            child: HomeCardDeck(
              controller: controller,
              onActiveSlotChanged: switchedSlots.add,
              slotBuilder: (context, slot, isActive) => Container(
                alignment: Alignment.center,
                child: Text('slot-${slot.id.name}'),
              ),
            ),
          ),
        ),
      );
      // 跳过轻推预览延迟计时器。
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();

      final nextEdge = find.bySemanticsLabel(l10n.homeCardNextSemantics);
      final prevEdge = find.bySemanticsLabel(l10n.homeCardPrevSemantics);
      expect(nextEdge, findsOneWidget);
      expect(prevEdge, findsOneWidget);

      // 点击右侧露边：memory -> dailyQuote
      await tester.tap(nextEdge);
      await tester.pumpAndSettle();
      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);

      // 再次点击右侧露边：循环回到 memory（绝不撞墙）
      await tester.tap(nextEdge);
      await tester.pumpAndSettle();
      expect(controller.activeSlotId, HomeCardSlotId.memory);

      // 点击左侧露边：循环切回 dailyQuote
      await tester.tap(prevEdge);
      await tester.pumpAndSettle();
      expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);

      expect(switchedSlots, <HomeCardSlotId>[
        HomeCardSlotId.dailyQuote,
        HomeCardSlotId.memory,
        HomeCardSlotId.dailyQuote,
      ]);
    });

    testWidgets(
      'in-card revisit cue pill appears on dailyQuote, accepts to flip to memory, and dismisses cleanly',
      (tester) async {
        final now = DateTime(2026, 8, 20, 10, 0);
        // 构造 >= 20 条笔记以满足小库保护门槛，且日期避开每月 20 日（不触发往月今日），
        // 其中仅 1 条在罕见区县 示例区。
        final notes = <Quote>[
          for (var i = 0; i < 20; i++)
            _makeQuote(
              id: 'other-$i',
              content: '日常随记编号 $i，记录在常见区县',
              date: DateTime(2026, 4, 1 + (i % 15), 10, 0),
              location: '中国,示例省,示例市,日常区',
            ),
          _makeQuote(
            id: 'rare-place-note',
            content: '很久以前在 MockPOI 写下的珍贵回忆',
            date: DateTime(2026, 6, 5, 10, 0),
            location: '中国,示例省,示例市,示例区',
            poiName: 'MockPOI',
          ),
        ];

        final controller = _buildController(notes: notes, now: now);
        addTearDown(controller.dispose);

        // 冷启动阶段不带定位，仅随机回忆（priority 35 < 65），每日一言在前。
        await controller.initialize();
        expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);

        final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
        var acceptedCallbacks = 0;

        await tester.pumpWidget(
          _wrapWithApp(
            SizedBox(
              width: 400,
              height: 420,
              child: HomeCardDeck(
                controller: controller,
                onAcceptLocationCue: () => acceptedCallbacks++,
                slotBuilder: (context, slot, isActive) => Container(
                  alignment: Alignment.center,
                  child: Text('slot-${slot.id.name}'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 异步定位到达：命中高优故地重游，但绝不抢占当前每日一言，而是浮出细线微胶囊。
        await controller.onEnvironmentUpdated(
          currentLocation: '中国,示例省,示例市,示例区',
        );
        // 避免 pumpAndSettle 卡在无限呼吸脉冲动画上，使用有限帧推进。
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
        expect(controller.pendingLocationCue, isNotNull);
        final cueLabel = l10n.homeMemoryRevisitCue('MockPOI');
        expect(find.text(cueLabel), findsOneWidget);

        // 点击「关闭提示」：胶囊消失且仍留在每日一言。
        await tester.tap(find.bySemanticsLabel(l10n.homeMemoryDismissCue));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(controller.pendingLocationCue, isNull);
        expect(controller.activeSlotId, HomeCardSlotId.dailyQuote);
        expect(find.text(cueLabel), findsNothing);

        // 重新触发定位提示并点击胶囊主体：接受提示并翻到往日回忆槽位。
        await controller.onEnvironmentUpdated(
          currentLocation: '中国,示例省,示例市,示例区',
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text(cueLabel), findsOneWidget);

        await tester.tap(find.text(cueLabel));
        await tester.pumpAndSettle();

        expect(acceptedCallbacks, 1);
        expect(controller.pendingLocationCue, isNull);
        expect(controller.activeSlotId, HomeCardSlotId.memory);
        expect(controller.activeMemory?.quote.id, 'rare-place-note');
      },
    );
  });

  group('HomeMemoryCard & HomeMemoryReader', () {
    testWidgets(
      'renders eyebrow/content/favorite heart, hides heart when disabled, and opens HomeMemoryReader with live updates on 0ms tap',
      (tester) async {
        final quote = _makeQuote(
          id: 'mem-card-1',
          content: '示例市的一段清晨随笔，写下此刻的心境。',
          date: DateTime(2025, 8, 20, 8, 15),
          favoriteCount: 1,
          location: '中国,示例省,示例市,示例区',
          poiName: 'MockPOI',
          weather: 'clear',
          sourceAuthor: '示例作者',
          sourceWork: '示例手记',
        );
        final candidate = HomeMemoryCandidate(
          quote: quote,
          reason: HomeMemoryReason.yearAgoToday,
          basePriority: HomeMemorySelector.yearAgoPriority,
          score: 100,
          yearsAgo: 1,
          locationLabel: 'MockPOI',
        );
        final liveNotifier = ValueNotifier<HomeMemoryCandidate?>(candidate);
        addTearDown(liveNotifier.dispose);

        var favoriteTaps = 0;
        var favoriteLongPresses = 0;
        var readerOpened = 0;
        var editTapped = 0;
        var copyTapped = 0;
        var locateTapped = 0;
        var askThoughterTapped = 0;

        final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

        await tester.pumpWidget(
          _wrapWithApp(
            Builder(
              builder: (context) => SizedBox(
                width: 360,
                height: 360,
                child: HomeMemoryCard(
                  candidate: candidate,
                  showFavoriteButton: true,
                  onTapCard: (sourceRect) {
                    readerOpened++;
                    unawaited(
                      showHomeMemoryReader(
                        context: context,
                        candidate: candidate,
                        sourceRect: sourceRect,
                        liveCandidateListenable: liveNotifier,
                        showFavoriteButton: true,
                        onFavoriteTap: () {
                          favoriteTaps++;
                          final cur = liveNotifier.value!;
                          liveNotifier.value = cur.copyWith(
                            quote: cur.quote.copyWith(
                              favoriteCount: cur.quote.favoriteCount + 1,
                            ),
                          );
                        },
                        onFavoriteLongPress: () => favoriteLongPresses++,
                        onEdit: () => editTapped++,
                        onCopy: () => copyTapped++,
                        onLocateInNotes: () => locateTapped++,
                        onAskThoughter: () => askThoughterTapped++,
                      ),
                    );
                  },
                  onFavoriteTap: () => favoriteTaps++,
                  onFavoriteLongPress: () => favoriteLongPresses++,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 眉题、正文、珍藏心形与计数均正确渲染。
        expect(
          find.textContaining(l10n.homeMemoryEyebrowYearAgo),
          findsOneWidget,
        );
        expect(find.textContaining('MockPOI'), findsOneWidget);
        expect(find.text(quote.content), findsOneWidget);
        expect(find.byType(HomeMemoryFavoriteHeart), findsOneWidget);
        expect(find.text('1'), findsOneWidget);

        // 点击心形：仅触发 onFavoriteTap，不误触打开阅读页。
        await tester.tap(find.byType(HomeMemoryFavoriteHeart));
        await tester.pumpAndSettle();
        expect(favoriteTaps, 1);
        expect(readerOpened, 0);

        // 长按心形：触发 onFavoriteLongPress。
        await tester.longPress(find.byType(HomeMemoryFavoriteHeart));
        await tester.pumpAndSettle();
        expect(favoriteLongPresses, 1);

        // 0ms 单击卡片正文：立即展开 HomeMemoryReader（无需等待双击判定超时）。
        await tester.tap(find.text(quote.content));
        await tester.pump();
        expect(readerOpened, 1);
        await tester.pumpAndSettle();

        expect(find.byType(HomeMemoryReader), findsOneWidget);
        expect(find.text(l10n.homeMemoryActionAskThoughter), findsOneWidget);
        expect(find.text(l10n.homeMemoryActionEdit), findsOneWidget);
        expect(find.text(l10n.homeMemoryActionCopy), findsOneWidget);
        expect(find.text(l10n.homeMemoryActionLocate), findsOneWidget);

        // 阅读页内点击珍藏心形：liveNotifier 驱动心形计数从 1 实时更新为 2。
        final readerHeart = find.descendant(
          of: find.byType(HomeMemoryReader),
          matching: find.byType(HomeMemoryFavoriteHeart),
        );
        await tester.tap(readerHeart);
        await tester.pumpAndSettle();
        expect(favoriteTaps, 2);
        expect(
          find.descendant(
            of: find.byType(HomeMemoryReader),
            matching: find.text('2'),
          ),
          findsOneWidget,
        );

        // 底栏 4 个核心操作回调贯通。
        await tester.tap(find.text(l10n.homeMemoryActionAskThoughter));
        await tester.tap(find.text(l10n.homeMemoryActionEdit));
        await tester.tap(find.text(l10n.homeMemoryActionCopy));
        await tester.tap(find.text(l10n.homeMemoryActionLocate));
        await tester.pump();
        expect(askThoughterTapped, 1);
        expect(editTapped, 1);
        expect(copyTapped, 1);
        expect(locateTapped, 1);

        // 关闭阅读页返回卡片。
        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();
        expect(find.byType(HomeMemoryReader), findsNothing);

        // showFavoriteButton == false 时隐藏心形按钮。
        await tester.pumpWidget(
          _wrapWithApp(
            SizedBox(
              width: 360,
              height: 360,
              child: HomeMemoryCard(
                candidate: candidate,
                showFavoriteButton: false,
                onTapCard: (_) {},
                onFavoriteTap: () {},
                onFavoriteLongPress: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(HomeMemoryFavoriteHeart), findsNothing);
      },
    );

    testWidgets(
      'HomeMemoryReader closes safely when displayed note is invalidated while open or behind an editor route',
      (tester) async {
        final quote = _makeQuote(
          id: 'mem-invalidated',
          content: '待删除的往日回忆内容',
          date: DateTime(2025, 8, 20, 8, 15),
        );
        final candidate = HomeMemoryCandidate(
          quote: quote,
          reason: HomeMemoryReason.yearAgoToday,
          basePriority: HomeMemorySelector.yearAgoPriority,
          score: 100,
        );
        final invalidatedNotifier = ValueNotifier<String?>(null);
        addTearDown(invalidatedNotifier.dispose);

        await tester.pumpWidget(
          _wrapWithApp(
            Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  unawaited(
                    showHomeMemoryReader(
                      context: context,
                      candidate: candidate,
                      invalidatedNoteIdListenable: invalidatedNotifier,
                      showFavoriteButton: true,
                      onFavoriteTap: () {},
                      onFavoriteLongPress: () {},
                      onEdit: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) =>
                                const Scaffold(body: Text('mock-editor-route')),
                          ),
                        );
                      },
                      onCopy: () {},
                      onLocateInNotes: () {},
                      onAskThoughter: () {},
                    ),
                  );
                },
                child: const Text('open-reader'),
              ),
            ),
          ),
        );

        // 1. 阅读页位于栈顶时删除/隐藏 -> 自动关闭返回首页
        await tester.tap(find.text('open-reader'));
        await tester.pumpAndSettle();
        expect(find.byType(HomeMemoryReader), findsOneWidget);

        invalidatedNotifier.value = 'mem-invalidated';
        await tester.pumpAndSettle();
        expect(find.byType(HomeMemoryReader), findsNothing);
        expect(find.text('open-reader'), findsOneWidget);

        // 2. 从阅读页打开编辑页后在编辑页内删除 -> 静默移除底下的阅读页且不误关编辑页
        invalidatedNotifier.value = null;
        await tester.tap(find.text('open-reader'));
        await tester.pumpAndSettle();
        final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
        await tester.tap(find.text(l10n.homeMemoryActionEdit));
        await tester.pumpAndSettle();
        expect(find.text('mock-editor-route'), findsOneWidget);

        invalidatedNotifier.value = 'mem-invalidated';
        await tester.pumpAndSettle();
        expect(find.text('mock-editor-route'), findsOneWidget);

        // 编辑页退出后直接回到首页，不再看到已删笔记的阅读页
        Navigator.of(tester.element(find.text('mock-editor-route'))).pop();
        await tester.pumpAndSettle();
        expect(find.byType(HomeMemoryReader), findsNothing);
        expect(find.text('open-reader'), findsOneWidget);
      },
    );
  });

  group('PreferencesDetailPage Home Cards Section', () {
    testWidgets(
      'displays both Home Cards toggles and blocks disabling the last remaining card with warning snackbar',
      (tester) async {
        final settings = _DeckTestSettingsService();
        final clipboard = _DeckTestClipboardService();
        final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<SettingsService>.value(value: settings),
              ChangeNotifierProvider<ClipboardService>.value(value: clipboard),
            ],
            child: const MaterialApp(
              locale: Locale('zh'),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: PreferencesDetailPage(excerptIntentSupported: false),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text(l10n.homeCardsSectionTitle), findsOneWidget);
        expect(find.text(l10n.homeMemoryCardTitle), findsOneWidget);
        expect(find.text(l10n.homeDailyQuoteCardTitle), findsOneWidget);

        Finder switchFor(String title) => find.descendant(
              of: find.ancestor(
                of: find.text(title),
                matching: find.byType(SwitchListTile),
              ),
              matching: find.byType(Switch),
            );

        expect(
          tester.widget<Switch>(switchFor(l10n.homeMemoryCardTitle)).value,
          isTrue,
        );
        expect(
          tester.widget<Switch>(switchFor(l10n.homeDailyQuoteCardTitle)).value,
          isTrue,
        );

        // 关闭「往日回忆」（允许，因为每日一言仍开启）。
        await tester.tap(switchFor(l10n.homeMemoryCardTitle));
        await tester.pumpAndSettle();
        expect(settings.homeMemoryCardEnabled, isFalse);
        expect(settings.homeDailyQuoteCardEnabled, isTrue);

        // 尝试关闭最后一张卡片「每日一言」：拦截并弹出警告提示。
        await tester.tap(switchFor(l10n.homeDailyQuoteCardTitle));
        await tester.pumpAndSettle();
        expect(settings.homeDailyQuoteCardEnabled, isTrue);
        expect(find.text(l10n.homeCardsAtLeastOneRequired), findsOneWidget);
      },
    );
  });

  group('HomeRefreshCoordinator active-card scoping', () {
    testWidgets(
      'cycles next memory without reloading quote or AI prompt when memory slot is active',
      (tester) async {
        final events = <String>[];
        var memoryActive = true;

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ConnectivityService>.value(
                value: _DeckTestConnectivity(),
              ),
              ChangeNotifierProvider<LocationService>.value(
                value: _DeckTestLocation(),
              ),
              ChangeNotifierProvider<WeatherService>.value(
                value: _DeckTestWeather(),
              ),
            ],
            child: _wrapWithApp(
              Builder(
                builder: (context) {
                  final coordinator = HomeRefreshCoordinator(
                    context: context,
                    isMounted: () => true,
                    refreshQuote: () async => events.add('quote'),
                    refreshPrompt: ({bool initialLoad = false}) async =>
                        events.add('prompt'),
                    isMemorySlotActive: () => memoryActive,
                    cycleNextMemory: () async => events.add('cycle-memory'),
                  );
                  return ElevatedButton(
                    onPressed: () => unawaited(coordinator.refresh()),
                    child: const Text('pull-refresh'),
                  );
                },
              ),
            ),
          ),
        );

        // 回忆槽位激活：仅切下一条回忆，不刷新一言和今日思考。
        await tester.tap(find.text('pull-refresh'));
        await tester.pumpAndSettle();
        expect(events, <String>['cycle-memory']);

        // 切到每日一言槽位：走原有刷新流程。
        events.clear();
        memoryActive = false;
        await tester.tap(find.text('pull-refresh'));
        await tester.pump(const Duration(milliseconds: 300));
        expect(events, containsAll(<String>['quote', 'prompt']));
        expect(events, isNot(contains('cycle-memory')));
      },
    );
  });

  group('HomeMemoryCard adaptive typography & anti-flicker stability', () {
    testWidgets(
      'scales short notes up to DailyQuote-aligned titleLarge editorial tier and steps down cleanly across 4 tiers and tight heights',
      (tester) async {
        const shortText = '风吹过树梢，午后安静得像一页旧书。';
        final longText = List<String>.filled(
          14,
          '这是一段很长的往日回忆正文，用来验证长篇笔记在首页卡片里保持舒适的正文字阶并平滑衔接页脚。',
        ).join();

        final shortCandidate = HomeMemoryCandidate(
          quote: _makeQuote(
            id: 'short-1',
            content: shortText,
            date: DateTime(2026, 5, 15, 10, 0),
          ),
          reason: HomeMemoryReason.monthAgoToday,
          basePriority: 70,
          score: 80,
        );
        final longCandidate = HomeMemoryCandidate(
          quote: _makeQuote(
            id: 'long-1',
            content: longText,
            date: DateTime(2026, 4, 15, 10, 0),
          ),
          reason: HomeMemoryReason.randomMemory,
          basePriority: 35,
          score: 50,
        );

        // 1. 高卡片 + 短笔记：字号显著放大到 headlineSmall（高于 bodyLarge）
        await tester.pumpWidget(
          _wrapWithApp(
            SizedBox(
              width: 340,
              height: 460,
              child: HomeMemoryCard(
                candidate: shortCandidate,
                showFavoriteButton: false,
                onTapCard: (_) {},
                onFavoriteTap: () {},
                onFavoriteLongPress: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final shortTextWidget = tester.widget<Text>(find.text(shortText));
        final theme = Theme.of(tester.element(find.text(shortText)));
        final expectedEditorialSize =
            theme.textTheme.titleLarge!.fontSize! * 1.05;
        expect(
          shortTextWidget.style?.fontSize,
          closeTo(expectedEditorialSize, 0.01),
        );
        expect(
          shortTextWidget.style?.fontWeight?.value,
          greaterThanOrEqualTo(500),
        );
        expect(shortTextWidget.style?.height, closeTo(1.40, 0.01));
        expect(shortTextWidget.style?.letterSpacing, closeTo(0.25, 0.01));
        expect(
          shortTextWidget.style!.fontSize!,
          greaterThan(theme.textTheme.bodyLarge!.fontSize!),
        );

        // 2. 长笔记：回落至 bodyLarge，不报错不溢出
        await tester.pumpWidget(
          _wrapWithApp(
            SizedBox(
              width: 340,
              height: 460,
              child: HomeMemoryCard(
                candidate: longCandidate,
                showFavoriteButton: false,
                onTapCard: (_) {},
                onFavoriteTap: () {},
                onFavoriteLongPress: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final longTextWidget = tester.widget<Text>(find.text(longText));
        expect(
          longTextWidget.style?.fontSize,
          theme.textTheme.bodyLarge?.fontSize,
        );

        // 3. 大号无障碍字阶 + 极矮容器：短笔记自动逐级回落，不截断崩溃
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 640),
              textScaler: TextScaler.linear(1.6),
            ),
            child: _wrapWithApp(
              SizedBox(
                width: 240,
                height: 220,
                child: HomeMemoryCard(
                  candidate: shortCandidate,
                  showFavoriteButton: false,
                  onTapCard: (_) {},
                  onFavoriteTap: () {},
                  onFavoriteLongPress: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final steppedDown = tester.widget<Text>(find.text(shortText));
        expect(steppedDown.style!.fontSize!, lessThan(expectedEditorialSize));
      },
    );

    test(
        'adaptiveBodyStyles produces distinct 4-tier progression and preserves serif titleLarge weight floor',
        () {
      final materialTheme = ThemeData.localize(
        ThemeData.light(useMaterial3: true),
        Typography.material2021().dense,
      ).textTheme;
      final shortTiers = HomeMemoryCard.adaptiveBodyStyles(
        materialTheme,
        color: Colors.black,
        plainText: '风吹过树梢，午后安静得像一页旧书。',
        hasMedia: false,
      );
      expect(shortTiers, hasLength(4));
      final editorial = shortTiers[0];
      final compact = shortTiers[1];
      final medium = shortTiers[2];
      final base = shortTiers[3];

      // 4 个字阶字号严格递减，行高与字距层次分明
      expect(editorial.fontSize!, greaterThan(compact.fontSize!));
      expect(compact.fontSize!, greaterThan(medium.fontSize!));
      expect(medium.fontSize!, greaterThan(base.fontSize!));
      expect(editorial.fontWeight, FontWeight.w500);
      expect(compact.fontWeight, materialTheme.titleLarge?.fontWeight);
      expect(editorial.height, closeTo(1.40, 0.001));
      expect(compact.height, closeTo(1.48, 0.001));
      expect(medium.height!, greaterThanOrEqualTo(1.56));
      expect(base.height, materialTheme.bodyLarge?.height);
      expect(editorial.letterSpacing, closeTo(0.25, 0.001));
      expect(compact.letterSpacing, closeTo(0.15, 0.001));
      expect(medium.letterSpacing, closeTo(0.10, 0.001));

      // 模拟衬线风格（纸与墨 / 素笺）：titleLarge 为 w600、headlineSmall 仍为 w400，
      // 短句必须继承 titleLarge 的 w600，绝不退化到 headlineSmall 的 w400，也不被降回 w500。
      final serifTextTheme = materialTheme.copyWith(
        headlineSmall: materialTheme.headlineSmall?.copyWith(
          fontSize: 24,
          fontWeight: FontWeight.w400,
        ),
        titleLarge: materialTheme.titleLarge?.copyWith(
          fontSize: 22 * 1.0625,
          fontWeight: FontWeight.w600,
        ),
        bodyLarge: materialTheme.bodyLarge?.copyWith(
          fontSize: 16 * 1.0625,
          fontWeight: FontWeight.w600,
          height: 1.75,
        ),
      );
      final serifTiers = HomeMemoryCard.adaptiveBodyStyles(
        serifTextTheme,
        color: Colors.black,
        plainText: '一页旧书。',
        hasMedia: false,
      );
      expect(serifTiers[0].fontWeight, FontWeight.w600);
      expect(serifTiers[1].fontWeight, FontWeight.w600);
      expect(serifTiers[0].fontSize!, greaterThan(serifTiers[1].fontSize!));
      expect(serifTiers[1].fontSize!, greaterThan(serifTiers[2].fontSize!));
      expect(serifTiers[2].fontSize!, greaterThan(serifTiers[3].fontSize!));
      expect(serifTiers[2].height, closeTo(1.75, 0.001));
      expect(serifTiers[3].height, closeTo(1.75, 0.001));
    });

    testWidgets(
      'HomeCardDeck keeps front memory card stable when late location and weather arrive after cold start',
      (tester) async {
        final now = DateTime(2026, 6, 15, 14, 30);
        final monthAgoQuote = Quote(
          id: 'month-front',
          content: '往月今日的首屏回忆卡片',
          date: DateTime(2026, 5, 15, 10, 0).toIso8601String(),
          location: 'State X,City X,District A',
        );
        final revisitQuote = Quote(
          id: 'revisit-late',
          content: '晚到定位命中的远行回忆',
          date: DateTime(2026, 4, 1, 10, 0).toIso8601String(),
          location: 'State X,City X,Harbor District',
          poiName: 'Harbor Park',
        );
        final allNotes = <Quote>[
          monthAgoQuote,
          revisitQuote,
          for (var i = 0; i < 20; i++)
            Quote(
              id: 'filler-$i',
              content: '日常笔记 $i',
              date: DateTime(
                2026,
                3 + (i ~/ 10),
                1 + (i % 10),
                9,
                0,
              ).toIso8601String(),
              location: 'State X,City X,District A',
            ),
        ];
        final byId = {for (final q in allNotes) q.id!: q};

        final controller = HomeCardDeckController(
          selector: HomeMemorySelector(
            loadQuotes: ({int limit = 5000}) async => allNotes,
            loadQuoteById: (id) async => byId[id],
            isQuoteHidden: (_) async => false,
            nowProvider: () => now,
            random: Random(9),
          ),
          isMemoryCardEnabled: () => true,
          isDailyQuoteCardEnabled: () => true,
          nowProvider: () => now,
        );
        addTearDown(controller.dispose);

        await controller.initialize();
        expect(controller.activeSlotId, HomeCardSlotId.memory);
        expect(controller.activeMemory?.quote.id, 'month-front');

        await tester.pumpWidget(
          _wrapWithApp(
            SizedBox(
              width: 360,
              height: 520,
              child: HomeCardDeck(
                controller: controller,
                slotBuilder: (context, slot, isActive) {
                  if (slot.id == HomeCardSlotId.memory &&
                      controller.activeMemory != null) {
                    return HomeMemoryCard(
                      candidate: controller.activeMemory!,
                      isActive: isActive,
                      showFavoriteButton: false,
                      onTapCard: (_) {},
                      onFavoriteTap: () {},
                      onFavoriteLongPress: () {},
                    );
                  }
                  return const Text('Daily Quote');
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('往月今日的首屏回忆卡片'), findsOneWidget);

        // 模拟冷启动后定位与天气分批晚到
        await controller.onEnvironmentUpdated(
          currentLocation: 'State X,City X,Harbor District',
          currentPoiName: 'Harbor Park',
        );
        await controller.onEnvironmentUpdated(
          currentLocation: 'State X,City X,Harbor District',
          currentPoiName: 'Harbor Park',
          currentWeather: 'rain',
        );
        await tester.pumpAndSettle();

        // 首屏前卡保持稳定，不发生跳闪
        expect(find.text('往月今日的首屏回忆卡片'), findsOneWidget);
        expect(find.text('晚到定位命中的远行回忆'), findsNothing);
      },
    );

    testWidgets(
      'HomeMemoryCard steps down typography tier to retain media thumbnail for short rich-text caption',
      (tester) async {
        // 构造带视频嵌入的短富文本：在较大字阶（titleLarge）下会触发媒体空间保护门槛，
        // 但回落到 bodyLarge 时可以同时容纳三行正文空间与媒体缩略图。
        const deltaWithMedia =
            '[{"insert":"夏夜的风\\n"},{"insert":{"video":"media/sample.mp4"}},{"insert":"\\n"}]';
        final mediaCandidate = HomeMemoryCandidate(
          quote: Quote(
            id: 'rich-media-short',
            content: '夏夜的风',
            deltaContent: deltaWithMedia,
            editSource: 'fullscreen',
            date: DateTime(2025, 6, 15, 20, 0).toIso8601String(),
          ),
          reason: HomeMemoryReason.yearAgoToday,
          basePriority: 100,
          score: 100,
          yearsAgo: 1,
        );

        // 卡片高度 ~224px（bodyHeight ≈ 128px，thumbSize ≈ 38.4px）：
        // titleLarge 行高较大无法满足 3 * lineHeight + thumbSize + 12，
        // 应自动回落至更小字阶并保留媒体缩略图，而不是在较大字阶处直接丢弃缩略图。
        await tester.pumpWidget(
          _wrapWithApp(
            SizedBox(
              width: 320,
              height: 230,
              child: HomeMemoryCard(
                candidate: mediaCandidate,
                showFavoriteButton: false,
                onTapCard: (_) {},
                onFavoriteTap: () {},
                onFavoriteLongPress: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final theme = Theme.of(tester.element(find.byType(HomeMemoryCard)));
        final richExcerpt = tester.widget<CollapsedRichText>(
          find.byType(CollapsedRichText),
        );
        expect(find.byType(CollapsedMediaPlaceholder), findsOneWidget);
        expect(
          richExcerpt.baseStyle.fontSize!,
          lessThan(theme.textTheme.titleLarge!.fontSize!),
        );
      },
    );

    testWidgets(
      'HomeCardDeck consumes nudge peek immediately when dragged during 650ms delay window and never reschedules',
      (tester) async {
        final now = DateTime(2026, 6, 15, 10, 0);
        final yearAgoQuote = Quote(
          id: 'year-nudge-1',
          content: '去年今日的轻推测试回忆',
          date: DateTime(2025, 6, 15, 9, 0).toIso8601String(),
          location: '示例省,示例市,示例区',
        );
        final controller = _buildController(
          notes: <Quote>[yearAgoQuote],
          now: now,
          memoryEnabled: true,
          dailyQuoteEnabled: true,
        );
        addTearDown(controller.dispose);

        await controller.initialize();
        expect(controller.shouldPlayNudgePeek, isTrue);
        expect(controller.visibleSlots, hasLength(2));

        await tester.pumpWidget(
          _wrapWithApp(
            SizedBox(
              width: 360,
              height: 480,
              child: HomeCardDeck(
                controller: controller,
                slotBuilder: (context, slot, isActive) {
                  return Center(
                    child: Text(
                      slot.id == HomeCardSlotId.memory
                          ? 'Memory Slot'
                          : 'Daily Quote Slot',
                    ),
                  );
                },
              ),
            ),
          ),
        );
        // 触发 initState 的 postFrameCallback 调度 650ms 轻推定时器
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(controller.shouldPlayNudgePeek, isTrue);

        // 在 650ms 延迟窗口内触发横向拖拽
        final gesture = await tester.startGesture(
          tester.getCenter(find.byType(HomeCardDeck)),
        );
        await gesture.moveBy(const Offset(-24, 0));
        await tester.pump();

        // 控制器与视图层状态立即同步为已消费，不再脱节
        expect(controller.shouldPlayNudgePeek, isFalse);

        await gesture.up();
        await tester.pumpAndSettle();

        // 后续控制器再次通知刷新（如环境更新）也不会重新触发轻推
        await controller.onEnvironmentUpdated(currentWeather: 'sunny');
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pumpAndSettle();
        expect(controller.shouldPlayNudgePeek, isFalse);
      },
    );
  });
}
