import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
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
  _TestDatabaseService({this.fullQuote});

  final Quote? fullQuote;
  int updateQuoteCallCount = 0;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    return fullQuote;
  }

  @override
  Future<QuoteUpdateResult> updateQuote(Quote quote) async {
    updateQuoteCallCount += 1;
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

  @override
  Future<void> resetGuide(String guideId) async {}

  @override
  Future<void> resetAllGuides() async {}
}

String _buildLargeChineseDeltaJson({
  required int minChars,
  required String markerPrefix,
  required String markerSuffix,
}) {
  const paragraph = '这是用于测试富文本编辑器后台解码分流与结构校验的合成中文段落。';
  final ops = <Map<String, dynamic>>[
    {'insert': '$markerPrefix\n'},
  ];
  int currentChars = markerPrefix.length + 24;
  while (currentChars < minChars) {
    ops.add({
      'insert': paragraph,
      'attributes': {'bold': ops.length.isEven},
    });
    ops.add({'insert': '\n'});
    currentChars += paragraph.length + 52;
  }
  ops.add({'insert': '$markerSuffix\n'});
  return jsonEncode(ops);
}

Future<void> _waitUntilCondition(
  WidgetTester tester,
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      break;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
}

Future<void> _drainEditorTimers(WidgetTester tester) async {
  // NoteFullEditorPage.initState 会在首帧后注册 500ms 延迟引导定时器；
  // 推进 FakeAsync 时钟以清空定时任务，避免 postTest 触发 pending timer 断言。
  await tester.pump(const Duration(seconds: 1));
  await tester.pump();
}

Widget _buildTestApp({
  required Quote quote,
  required _TestDatabaseService databaseService,
}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsService>.value(
        value: _TestSettingsService(),
      ),
      ChangeNotifierProvider<DatabaseService>.value(
        value: databaseService,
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
        initialContent: quote.content,
        initialQuote: quote,
        skipDefaultMetadataAutofill: true,
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DraftService draftService;
  late AppPreferencesService prefsService;

  setUpAll(() async {
    await TestHarness.initialize();
    await AppPreferencesService().init();
  });

  setUp(() async {
    NoteFullEditorPage.debugBeforeIsolateParseHook = null;
    draftService = DraftService();
    prefsService = AppPreferencesService();
    await prefsService.clear();
    await draftService.deleteAllDrafts();
  });

  tearDown(() {
    NoteFullEditorPage.debugBeforeIsolateParseHook = null;
  });

  tearDownAll(() async {
    await draftService.resetForTesting();
    await TestHarness.tearDown();
  });

  testWidgets('小型合法 Delta 通过单次解码直解路径正确加载', (tester) async {
    final quote = Quote(
      id: 'small-valid-1',
      content: '小型合法正文',
      deltaContent: jsonEncode([
        {'insert': '小型合法正文'},
        {'insert': '\n'},
      ]),
      date: '2026-03-29T00:00:00.000Z',
    );
    final db = _TestDatabaseService(fullQuote: quote);

    await tester.pumpWidget(_buildTestApp(quote: quote, databaseService: db));
    await _waitUntilCondition(tester, () {
      final controller =
          tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
      return controller.document.toPlainText().contains('小型合法正文');
    });

    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
    expect(controller.document.toPlainText().trim(), '小型合法正文');
    await _drainEditorTimers(tester);
  });

  testWidgets('直解路径遇到畸形 Delta 节点时安全回退纯文本并阻止覆盖保存', (tester) async {
    final quote = Quote(
      id: 'small-malformed-1',
      content: '保留纯文本兜底内容',
      deltaContent: jsonEncode([
        {
          'attributes': {'bold': true},
        },
      ]),
      date: '2026-03-29T00:00:00.000Z',
    );
    final db = _TestDatabaseService(fullQuote: quote);

    await tester.pumpWidget(_buildTestApp(quote: quote, databaseService: db));
    await _waitUntilCondition(tester, () {
      final controller =
          tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
      return controller.document.toPlainText().contains('保留纯文本兜底内容');
    });

    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
    expect(controller.document.toPlainText().trim(), '保留纯文本兜底内容');

    // 触发保存：由于 richTextLoadFailed = true，不应覆盖数据库中的原始 deltaContent
    final saveButton = find.byIcon(Icons.save);
    expect(saveButton, findsOneWidget);
    await tester.tap(saveButton);
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();

    expect(db.updateQuoteCallCount, 0);
    await _drainEditorTimers(tester);
  });

  testWidgets('顶层 Map ops 包装格式触发既有异常捕获与纯文本回退', (tester) async {
    final quote = Quote(
      id: 'wrapped-ops-1',
      content: '顶层Map纯文本兜底',
      deltaContent: jsonEncode({
        'ops': [
          {'insert': '包装内容\n'},
        ],
      }),
      date: '2026-03-29T00:00:00.000Z',
    );
    final db = _TestDatabaseService(fullQuote: quote);

    await tester.pumpWidget(_buildTestApp(quote: quote, databaseService: db));
    await _waitUntilCondition(tester, () {
      final controller =
          tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
      return controller.document.toPlainText().contains('顶层Map纯文本兜底');
    });

    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
    expect(controller.document.toPlainText().trim(), '顶层Map纯文本兜底');
    await _drainEditorTimers(tester);
  });

  testWidgets('超过 256K 字符的中大型 Delta 走后台 Isolate 路径并在窗口期保留早输入', (tester) async {
    final largeDelta = _buildLargeChineseDeltaJson(
      minChars: NoteFullEditorPage.isolateDecodeCharThreshold + 4096,
      markerPrefix: '中大型首段标记',
      markerSuffix: '中大型尾段标记',
    );
    expect(
      largeDelta.length,
      greaterThan(NoteFullEditorPage.isolateDecodeCharThreshold),
    );

    final hookReached = Completer<void>();
    final releaseIsolate = Completer<void>();
    NoteFullEditorPage.debugBeforeIsolateParseHook = () async {
      if (!hookReached.isCompleted) {
        hookReached.complete();
      }
      await releaseIsolate.future;
    };

    final quote = Quote(
      id: 'large-isolate-1',
      content: '中大型首段标记',
      deltaContent: largeDelta,
      date: '2026-03-29T00:00:00.000Z',
    );
    final db = _TestDatabaseService(fullQuote: quote);

    await tester.pumpWidget(_buildTestApp(quote: quote, databaseService: db));
    await _waitUntilCondition(tester, () => hookReached.isCompleted);
    expect(hookReached.isCompleted, isTrue);

    // 模拟后台 Isolate 解码窗口期用户的提前输入
    final placeholderController =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
    placeholderController.replaceText(
      0,
      0,
      '窗口期早输入内容',
      const TextSelection.collapsed(offset: 8),
    );
    await tester.pump();

    // 放行后台 Isolate 解码
    releaseIsolate.complete();
    await _waitUntilCondition(tester, () {
      final controller =
          tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
      return controller.document.toPlainText().contains('中大型尾段标记');
    });

    final finalText = tester
        .widget<QuillEditor>(find.byType(QuillEditor))
        .controller
        .document
        .toPlainText();
    expect(finalText, contains('中大型首段标记'));
    expect(finalText, contains('中大型尾段标记'));
    expect(finalText, contains('窗口期早输入内容'));
    await _drainEditorTimers(tester);
  });

  testWidgets('超过 256K 字符的畸形 Delta 在后台 Isolate 路径同样校验失败并回退纯文本', (
    tester,
  ) async {
    final invalidLargeDelta = jsonEncode([
      {
        'insert':
            '${'甲' * (NoteFullEditorPage.isolateDecodeCharThreshold + 1024)}\n'
      },
      {
        'attributes': {'italic': true},
      },
    ]);
    expect(
      invalidLargeDelta.length,
      greaterThan(NoteFullEditorPage.isolateDecodeCharThreshold),
    );

    final quote = Quote(
      id: 'large-malformed-1',
      content: '大型畸形Delta纯文本回退',
      deltaContent: invalidLargeDelta,
      date: '2026-03-29T00:00:00.000Z',
    );
    final db = _TestDatabaseService(fullQuote: quote);

    await tester.pumpWidget(_buildTestApp(quote: quote, databaseService: db));
    await _waitUntilCondition(tester, () {
      final controller =
          tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
      return controller.document.toPlainText().contains('大型畸形Delta纯文本回退');
    });

    final controller =
        tester.widget<QuillEditor>(find.byType(QuillEditor)).controller;
    expect(controller.document.toPlainText().trim(), '大型畸形Delta纯文本回退');
    await _drainEditorTimers(tester);
  });

  testWidgets('后台 Isolate 解码期间提前退出页面不会触发已销毁状态异常', (tester) async {
    final largeDelta = _buildLargeChineseDeltaJson(
      minChars: NoteFullEditorPage.isolateDecodeCharThreshold + 4096,
      markerPrefix: '提前退出首段',
      markerSuffix: '提前退出尾段',
    );

    final hookReached = Completer<void>();
    final releaseIsolate = Completer<void>();
    NoteFullEditorPage.debugBeforeIsolateParseHook = () async {
      if (!hookReached.isCompleted) {
        hookReached.complete();
      }
      await releaseIsolate.future;
    };

    final quote = Quote(
      id: 'large-dispose-1',
      content: '提前退出首段',
      deltaContent: largeDelta,
      date: '2026-03-29T00:00:00.000Z',
    );
    final db = _TestDatabaseService(fullQuote: quote);

    await tester.pumpWidget(_buildTestApp(quote: quote, databaseService: db));
    await _waitUntilCondition(tester, () => hookReached.isCompleted);

    // 在 Isolate 解码返回前卸载页面
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump();

    // 放行后台任务并等待完成，验证无异常抛出
    releaseIsolate.complete();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    await _drainEditorTimers(tester);
  });
}
