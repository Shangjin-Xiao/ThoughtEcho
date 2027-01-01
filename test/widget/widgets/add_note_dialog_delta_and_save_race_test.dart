import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/ai_task.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/local_ai_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/note_full_editor_page.dart';
import 'package:thoughtecho/pages/thoughter_page.dart';
import 'package:thoughtecho/services/ai_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/unified_log_service.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/widgets/add_note_ai_menu.dart';
import 'package:thoughtecho/widgets/add_note_dialog.dart';
import 'package:thoughtecho/widgets/app_snackbar.dart';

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
  bool get enableFirstOpenScrollPerfMonitor => false;

  @override
  LocalAISettings get localAISettings => const LocalAISettings();

  @override
  bool get addNoteDialogDeferAutoMetadata => false;

  @override
  bool get addNoteDialogAutoFocus => false;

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
  Position? get currentPosition => null;

  @override
  String? get currentPoiName => null;

  @override
  String getFormattedLocation() => '';

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestWeatherService extends ChangeNotifier implements WeatherService {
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
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestDatabaseService extends ChangeNotifier implements DatabaseService {
  _TestDatabaseService(
    this._quote, {
    this.onGetQuoteById,
  });

  final Quote? _quote;
  final Future<Quote?> Function(String id)? onGetQuoteById;
  final List<Quote> addedQuotes = <Quote>[];
  final List<Quote> updatedQuotes = <Quote>[];

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    if (onGetQuoteById != null) {
      return onGetQuoteById!(id);
    }
    final quote = _quote;
    return quote != null && id == quote.id ? quote : null;
  }

  @override
  Future<void> addQuote(Quote quote) async {
    addedQuotes.add(quote);
  }

  @override
  Future<QuoteUpdateResult> updateQuote(Quote quote) async {
    updatedQuotes.add(quote);
    return QuoteUpdateResult.updated;
  }

  @override
  Future<List<NoteTag>> getTags() async => const [];

  @override
  Stream<List<NoteTag>> watchTags() => const Stream.empty();

  @override
  Future<NoteTag?> getTagById(String id) async => null;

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

class _TestAIService extends ChangeNotifier implements AIService {
  @override
  bool hasValidApiKey({AITask? task}) => true;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingNavigatorObserver extends NavigatorObserver {
  final List<Route<dynamic>> pushedRoutes = [];
  final List<Route<dynamic>> poppedRoutes = [];
  final List<Route<dynamic>> removedRoutes = [];
  int popCount = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushedRoutes.add(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    poppedRoutes.add(route);
    popCount++;
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    removedRoutes.add(route);
  }
}

Widget _buildDialogApp({
  Quote? initialQuote,
  Quote? hydratedQuote,
  DatabaseService? databaseService,
  required FutureOr<void> Function(Quote) onSave,
  Future<bool> Function(Quote)? onSaveWithResult,
  Future<bool> Function(BuildContext context, Quote quote)?
      onSaveWithResultContext,
  required _RecordingNavigatorObserver observer,
}) {
  return MultiProvider(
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
      ChangeNotifierProvider<DatabaseService>.value(
        value: databaseService ??
            _TestDatabaseService(hydratedQuote ?? initialQuote),
      ),
      ChangeNotifierProvider<FeatureGuideService>.value(
        value: _TestFeatureGuideService(),
      ),
      ChangeNotifierProvider<AIService>.value(
        value: _TestAIService(),
      ),
    ],
    child: MaterialApp(
      navigatorObservers: [observer],
      localizationsDelegates: const [
        ...AppLocalizations.localizationsDelegates,
        quill.FlutterQuillLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('zh'),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => AddNoteDialog.show<void>(
              context: context,
              initialQuote: initialQuote,
              tags: const [],
              onSave: onSave,
              onSaveWithResult: onSaveWithResultContext != null
                  ? (quote) => onSaveWithResultContext(context, quote)
                  : onSaveWithResult,
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
}

Quote _richQuote() => Quote(
      id: 'rich-note-1',
      content: '旧富文本正文',
      sourceAuthor: '原作者',
      date: '2026-12-01T08:00:00.000Z',
      editSource: 'fullscreen',
      deltaContent:
          '[{"insert":"旧富文本正文","attributes":{"bold":true}},{"insert":"\\n"}]',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await TestHarness.initialize();
  });

  tearDownAll(() {
    UnifiedLogService.instance.dispose();
  });

  testWidgets('AddNoteDialog 修改正文保存时清空旧 deltaContent',
      (WidgetTester tester) async {
    Quote? saved;
    final observer = _RecordingNavigatorObserver();

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: _richQuote(),
        onSave: (quote) => saved = quote,
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '修改后的正文');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('add_note_save_button')));
    await tester.pumpAndSettle();

    expect(saved, isNotNull);
    expect(saved!.content, '修改后的正文');
    expect(saved!.deltaContent, isNull);
  });

  testWidgets('AddNoteDialog 仅修改作者未改正文时保留原 deltaContent',
      (WidgetTester tester) async {
    Quote? saved;
    final quote = _richQuote();
    final observer = _RecordingNavigatorObserver();

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: quote,
        onSave: (q) => saved = q,
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).at(1), '新作者');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('add_note_save_button')));
    await tester.pumpAndSettle();

    expect(saved, isNotNull);
    expect(saved!.content, quote.content);
    expect(saved!.deltaContent, quote.deltaContent);
  });

  testWidgets('AddNoteDialog 修改正文后跳转全屏编辑器时不再携带旧 deltaContent',
      (WidgetTester tester) async {
    final observer = _RecordingNavigatorObserver();

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: _richQuote(),
        onSave: (_) {},
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '跳全屏前的新正文');
    await tester.pump();

    await tester.tap(find.byTooltip('全屏编辑'));
    await tester.pumpAndSettle();

    final editorFinder = find.byType(NoteFullEditorPage);
    expect(editorFinder, findsOneWidget);
    final editor = tester.widget<NoteFullEditorPage>(editorFinder);
    expect(editor.initialContent, '跳全屏前的新正文');
    expect(editor.initialQuote?.deltaContent, isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('_openAiAssistant 在 onSave 落库完成前不关弹窗也不跳转 ThoughterPage',
      (WidgetTester tester) async {
    final saveCompleter = Completer<void>();
    Quote? saved;
    final observer = _RecordingNavigatorObserver();

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: _richQuote(),
        onSave: (q) {
          saved = q;
          return saveCompleter.future;
        },
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '等待落库后再问AI');
    await tester.pump();

    final aiMenu = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
    unawaited(aiMenu.onOpenAiAssistant('润色一下'));
    await tester.pumpAndSettle();

    // 确认保存并继续
    await tester.tap(find.text('保存并继续'));
    await tester.pump();
    await tester.pump();

    // 落库未完成：弹窗仍打开、尚未 push ThoughterPage
    expect(saved, isNotNull);
    expect(find.byType(AddNoteDialog), findsOneWidget);
    expect(
      observer.pushedRoutes.whereType<MaterialPageRoute<dynamic>>().length,
      1, // 仅有初始 home 路由（bottom sheet 为 ModalBottomSheetRoute）
    );

    // 放行落库：弹窗关闭并 push ThoughterPage 路由
    saveCompleter.complete();
    await tester.pump();
    await tester.pump();

    final pushedMaterialRoutes =
        observer.pushedRoutes.whereType<MaterialPageRoute<dynamic>>().toList();
    expect(pushedMaterialRoutes.length, 2);
    final pushedWidget = pushedMaterialRoutes.last.builder(
      tester.element(find.byType(MaterialApp)),
    );
    expect(pushedWidget, isA<ThoughterPage>());
    expect((pushedWidget as ThoughterPage).quote?.content, '等待落库后再问AI');
    expect(pushedWidget.quote?.deltaContent, isNull);

    // 清理异常（因测试精简容器未挂载 ThoughterPage 所需的会话服务）
    tester.takeException();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('_openAiAssistant 在 onSave 抛错时保留弹窗并阻止跳转',
      (WidgetTester tester) async {
    final observer = _RecordingNavigatorObserver();

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: _richQuote(),
        onSave: (_) async {
          throw StateError('disk full');
        },
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '落库失败的文本');
    await tester.pump();

    final aiMenu = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
    unawaited(aiMenu.onOpenAiAssistant('润色一下'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('保存并继续'));
    await tester.pumpAndSettle();

    expect(find.byType(AddNoteDialog), findsOneWidget);
    expect(find.text('落库失败的文本'), findsOneWidget);
    expect(
      observer.pushedRoutes.whereType<MaterialPageRoute<dynamic>>().length,
      1,
    );
    expect(find.byType(SnackBar), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('_openAiAssistant 在 onSaveWithResult 返回 false 时展示错误提示并保留弹窗内容',
      (WidgetTester tester) async {
    final observer = _RecordingNavigatorObserver();
    var onSaveCalled = false;

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: _richQuote(),
        onSave: (_) => onSaveCalled = true,
        onSaveWithResultContext: (ctx, _) async {
          AppSnackBar.error(ctx, '保存失败：记录不存在');
          return false;
        },
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '结果失败的文本');
    await tester.pump();

    final aiMenu = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
    unawaited(aiMenu.onOpenAiAssistant('润色一下'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('保存并继续'));
    await tester.pumpAndSettle();

    expect(onSaveCalled, isFalse);
    expect(find.byType(AddNoteDialog), findsOneWidget);
    expect(find.text('结果失败的文本'), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('保存失败：记录不存在'), findsOneWidget);
    expect(
      observer.pushedRoutes.whereType<MaterialPageRoute<dynamic>>().length,
      1,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('AddNoteDialog hydration 返回不同正文时不会错配其 deltaContent',
      (WidgetTester tester) async {
    Quote? saved;
    final observer = _RecordingNavigatorObserver();
    final initial = Quote(
      id: 'hydrated-mismatch-1',
      content: '正文A',
      date: '2026-12-01T08:00:00.000Z',
    );
    final hydrated = Quote(
      id: 'hydrated-mismatch-1',
      content: '正文B',
      date: '2026-12-01T08:00:00.000Z',
      deltaContent: '[{insert:正文B,attributes:{bold:true}},{insert:\n}]',
    );

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: initial,
        hydratedQuote: hydrated,
        onSave: (q) => saved = q,
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('全屏编辑'));
    await tester.pumpAndSettle();
    final editor =
        tester.widget<NoteFullEditorPage>(find.byType(NoteFullEditorPage));
    expect(editor.initialContent, '正文A');
    expect(editor.initialQuote?.deltaContent, isNull);

    Navigator.of(tester.element(find.byType(NoteFullEditorPage))).pop(false);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('add_note_save_button')));
    await tester.pumpAndSettle();

    expect(saved, isNotNull);
    expect(saved!.content, '正文A');
    expect(saved!.deltaContent, isNull);
  });

  testWidgets('AddNoteDialog hydration 正文不匹配时仍保留与当前正文一致的初始 deltaContent',
      (WidgetTester tester) async {
    Quote? saved;
    final observer = _RecordingNavigatorObserver();
    const deltaA = '[{insert:正文A,attributes:{italic:true}},{insert:\n}]';
    const deltaB = '[{insert:正文B,attributes:{bold:true}},{insert:\n}]';
    final initial = Quote(
      id: 'hydrated-mismatch-2',
      content: '正文A',
      date: '2026-12-01T08:00:00.000Z',
      deltaContent: deltaA,
    );
    final hydrated = Quote(
      id: 'hydrated-mismatch-2',
      content: '正文B',
      date: '2026-12-01T08:00:00.000Z',
      deltaContent: deltaB,
    );

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: initial,
        hydratedQuote: hydrated,
        onSave: (q) => saved = q,
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('add_note_save_button')));
    await tester.pumpAndSettle();

    expect(saved, isNotNull);
    expect(saved!.content, '正文A');
    expect(saved!.deltaContent, deltaA);
  });

  testWidgets('waitForSave 期间锁定编辑并在失败后恢复，且不误 pop 顶层路由',
      (WidgetTester tester) async {
    final saveCompleter = Completer<bool>();
    var callCount = 0;
    final observer = _RecordingNavigatorObserver();

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: _richQuote(),
        onSave: (_) {},
        onSaveWithResult: (_) {
          callCount++;
          if (callCount == 1) {
            return saveCompleter.future;
          }
          return Future<bool>.value(false);
        },
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '提交快照正文');
    await tester.pump();

    final aiMenu = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
    unawaited(aiMenu.onOpenAiAssistant('润色一下'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('保存并继续'));
    await tester.pump();
    await tester.pump();

    // 等待落库期间：全部输入框只读，取消/系统返回/全屏入口被拦截。
    for (final field in tester.widgetList<TextField>(find.byType(TextField))) {
      expect(field.readOnly, isTrue);
    }
    final popScope = tester.widget<PopScope<dynamic>>(
      find.descendant(
        of: find.byType(AddNoteDialog),
        matching: find.byWidgetPredicate((w) => w is PopScope),
      ),
    );
    popScope.onPopInvokedWithResult?.call(false, null);
    await tester.pump();
    expect(find.text('放弃更改'), findsNothing);

    final fullscreenButton = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.fullscreen),
    );
    fullscreenButton.onPressed?.call();
    await tester.pump();
    expect(find.byType(NoteFullEditorPage), findsNothing);

    saveCompleter.complete(false);
    await tester.pumpAndSettle();

    expect(find.byType(AddNoteDialog), findsOneWidget);
    for (final field in tester.widgetList<TextField>(find.byType(TextField))) {
      expect(field.readOnly, isFalse);
    }

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('waitForSave 成功完成时只移除弹窗自身路由而不误 pop 顶层路由',
      (WidgetTester tester) async {
    final saveCompleter = Completer<bool>();
    final observer = _RecordingNavigatorObserver();

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: _richQuote(),
        onSave: (_) {},
        onSaveWithResult: (_) => saveCompleter.future,
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '顶层路由保护测试');
    await tester.pump();

    final aiMenu = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
    unawaited(aiMenu.onOpenAiAssistant('润色一下'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('保存并继续'));
    await tester.pump();
    await tester.pump();

    final dialogElement = tester.element(find.byType(AddNoteDialog));
    final dialogRoute = ModalRoute.of(dialogElement)!;
    final navigator = Navigator.of(dialogElement);
    final overlayRoute = MaterialPageRoute<void>(
      settings: const RouteSettings(name: 'overlay_route'),
      builder: (_) => const Scaffold(body: Text('overlay_page')),
    );
    unawaited(navigator.push<void>(overlayRoute));
    await tester.pumpAndSettle();
    expect(find.text('overlay_page'), findsOneWidget);
    expect(overlayRoute.isActive, isTrue);
    expect(dialogRoute.isActive, isTrue);

    saveCompleter.complete(true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    // 用 skipOffstage: false 与路由生命周期双重验证：弹窗自身路由已被彻底移除
    // （而非仍留在 overlay 下方处于 offstage），overlay 路由保持栈顶激活，
    // 且不会在 overlay 路由上方强行 push ThoughterPage。
    expect(find.byType(AddNoteDialog, skipOffstage: false), findsNothing);
    expect(dialogRoute.isActive, isFalse);
    expect(observer.removedRoutes, contains(dialogRoute));
    expect(overlayRoute.isActive, isTrue);
    expect(overlayRoute.isCurrent, isTrue);
    expect(observer.poppedRoutes, isNot(contains(overlayRoute)));
    expect(observer.removedRoutes, isNot(contains(overlayRoute)));
    expect(observer.pushedRoutes.last, same(overlayRoute));
    expect(find.byType(ThoughterPage, skipOffstage: false), findsNothing);
    expect(find.text('overlay_page'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('新建笔记 AI 保存失败重试复用同一 UUID 避免重复笔记', (WidgetTester tester) async {
    final submittedIds = <String?>[];
    final observer = _RecordingNavigatorObserver();

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: null,
        onSave: (_) {},
        onSaveWithResult: (quote) async {
          submittedIds.add(quote.id);
          return submittedIds.length >= 2;
        },
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '新建待重试笔记');
    await tester.pump();

    // 第一次尝试失败
    final aiMenu1 = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
    unawaited(aiMenu1.onOpenAiAssistant('润色一下'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存并继续'));
    await tester.pumpAndSettle();

    expect(submittedIds.length, 1);
    expect(submittedIds.first, isNotNull);
    expect(submittedIds.first, isNotEmpty);
    expect(find.byType(AddNoteDialog), findsOneWidget);

    // 修改内容后第二次重试：必须复用第一次分配的同一 UUID。
    await tester.enterText(find.byType(TextField).first, '新建待重试笔记-已修订');
    await tester.pump();

    final aiMenu2 = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
    unawaited(aiMenu2.onOpenAiAssistant('润色一下'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存并继续'));
    await tester.pump();
    await tester.pump();

    expect(submittedIds.length, 2);
    expect(submittedIds[1], submittedIds[0]);

    tester.takeException();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('waitForSave 进行中弹窗被销毁后保存失败不写入已销毁的 ValueNotifier',
      (WidgetTester tester) async {
    final saveCompleter = Completer<bool>();
    final observer = _RecordingNavigatorObserver();

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: _richQuote(),
        onSave: (_) {},
        onSaveWithResult: (_) => saveCompleter.future,
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '销毁前正在保存');
    await tester.pump();

    final aiMenu = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
    unawaited(aiMenu.onOpenAiAssistant('润色一下'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('保存并继续'));
    await tester.pump();
    await tester.pump();

    // 在保存尚未结束时卸载整个树，触发 AddNoteDialog.dispose()。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));

    // 保存回调在销毁后返回失败，不得向已 dispose 的 _isSavingNotifier 写入。
    saveCompleter.complete(false);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('新建笔记 AI 保存失败后切全屏编辑器保存复用同一 _draftNewNoteId 且走 addQuote',
      (WidgetTester tester) async {
    final observer = _RecordingNavigatorObserver();
    final db = _TestDatabaseService(null);
    String? firstSubmittedId;

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: null,
        databaseService: db,
        onSave: (_) {},
        onSaveWithResult: (quote) async {
          firstSubmittedId = quote.id;
          return false; // 模拟慢写超时或失败
        },
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '新建失败后切全屏保存');
    await tester.pump();

    // 1. 先触发 AI 保存并失败，此时已分配 _draftNewNoteId
    final aiMenu = tester.widget<AddNoteAIMenu>(find.byType(AddNoteAIMenu));
    unawaited(aiMenu.onOpenAiAssistant('润色一下'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存并继续'));
    await tester.pumpAndSettle();

    expect(firstSubmittedId, isNotNull);
    expect(firstSubmittedId, isNotEmpty);
    expect(find.byType(AddNoteDialog), findsOneWidget);

    // 2. 切换全屏编辑器：initialQuote.id 保持 null（按新建语义不误走 updateQuote），
    // draftNewNoteId 复用同一预分配 UUID。
    await tester.tap(find.byTooltip('全屏编辑'));
    await tester.pumpAndSettle();

    final editorFinder = find.byType(NoteFullEditorPage);
    expect(editorFinder, findsOneWidget);
    final editor = tester.widget<NoteFullEditorPage>(editorFinder);
    expect(editor.initialQuote?.id, isNull);
    expect(editor.draftNewNoteId, firstSubmittedId);

    // 3. 在全屏编辑器中点击保存：必须走幂等 addQuote 且携带同一 UUID，绝不误走 updateQuote。
    await tester.tap(find.byIcon(Icons.save));
    await tester.pumpAndSettle(const Duration(milliseconds: 500));

    expect(db.updatedQuotes, isEmpty);
    expect(db.addedQuotes, hasLength(1));
    expect(db.addedQuotes.single.id, firstSubmittedId);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('异步水合 _fetchFullQuote 尚未返回前用户编辑正文，水合完成后不覆盖输入并正确清 deltaContent',
      (WidgetTester tester) async {
    final hydrationCompleter = Completer<Quote?>();
    Quote? saved;
    final observer = _RecordingNavigatorObserver();
    final liteInitial = Quote(
      id: 'hydrate-race-1',
      content: '水合前原始正文',
      date: '2026-12-01T08:00:00.000Z',
    );
    final fullHydrated = Quote(
      id: 'hydrate-race-1',
      content: '水合前原始正文',
      date: '2026-12-01T08:00:00.000Z',
      aiAnalysis: '后台水合 AI 分析',
      deltaContent:
          '[{"insert":"水合前原始正文","attributes":{"bold":true}},{"insert":"\n"}]',
      extAttributes: const {'preserved': 'yes'},
    );
    final db = _TestDatabaseService(
      null,
      onGetQuoteById: (_) => hydrationCompleter.future,
    );

    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: liteInitial,
        databaseService: db,
        onSave: (q) => saved = q,
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // 水合尚在途中：保存按钮处于加载禁用态，用户可提前修改正文
    final saveButtonDuringHydration = tester.widget<FilledButton>(
      find.byKey(const ValueKey('add_note_save_button')),
    );
    expect(saveButtonDuringHydration.onPressed, isNull);

    await tester.enterText(
      find.byKey(const ValueKey('add_note_content_field')),
      '水合前用户抢先编辑的正文',
    );
    await tester.pump();

    // 放行后台水合：不得覆盖用户刚输入的正文，且应立即展示富文本清空提示并补全扩展字段
    hydrationCompleter.complete(fullHydrated);
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('add_note_rich_text_clear_warning')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('add_note_save_button')));
    await tester.pumpAndSettle();

    expect(saved, isNotNull);
    expect(saved!.content, '水合前用户抢先编辑的正文');
    expect(saved!.deltaContent, isNull);
    expect(saved!.aiAnalysis, '后台水合 AI 分析');
    expect(saved!.extAttributes, const {'preserved': 'yes'});
  });

  testWidgets(
      '首尾空白或换行改动下 _hasUnsavedChanges、富文本清空提示与 _resolveDeltaContentForSave 口径一致，纯空白不可保存',
      (WidgetTester tester) async {
    final quote = _richQuote();
    final observer = _RecordingNavigatorObserver();
    Quote? saved;

    // 1. 仅增删首尾空白/换行：不展示富文本清空提示，点取消直接关闭不弹未保存确认框
    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: quote,
        onSave: (q) => saved = q,
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('add_note_content_field')),
      '  ${quote.content}\n  ',
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey('add_note_rich_text_clear_warning')),
      findsNothing,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('未保存的内容'), findsNothing);
    expect(find.byType(AddNoteDialog), findsNothing);

    // 2. 仅首尾空白/换行差异 + 修改作者后保存：与 _hasUnsavedChanges 一致保留原 deltaContent
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('add_note_content_field')),
      '  ${quote.content}\n',
    );
    await tester.enterText(find.byType(TextField).at(1), '新作者');
    await tester.pump();
    expect(
      find.byKey(const ValueKey('add_note_rich_text_clear_warning')),
      findsNothing,
    );
    await tester.tap(find.byKey(const ValueKey('add_note_save_button')));
    await tester.pumpAndSettle();
    expect(saved, isNotNull);
    expect(saved!.deltaContent, quote.deltaContent);

    // 3. 真正修改正文时：展示富文本清空轻提示、点取消触发未保存确认、保存清空 deltaContent
    saved = null;
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('add_note_content_field')),
      '实质修改后的正文',
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey('add_note_rich_text_clear_warning')),
      findsOneWidget,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('未保存的内容'), findsOneWidget);
    await tester.tap(find.text('继续编辑'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add_note_save_button')));
    await tester.pumpAndSettle();
    expect(saved, isNotNull);
    expect(saved!.deltaContent, isNull);

    // 4. 新建笔记仅输入纯空白字符时点击保存不会触发 onSave
    var whitespaceSaved = false;
    await tester.pumpWidget(
      _buildDialogApp(
        initialQuote: null,
        onSave: (_) => whitespaceSaved = true,
        observer: observer,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('add_note_content_field')),
      '   \n  ',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('add_note_save_button')));
    await tester.pumpAndSettle();
    expect(whitespaceSaved, isFalse);
    expect(find.byType(AddNoteDialog), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });
}
