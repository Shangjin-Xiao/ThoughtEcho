import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/controllers/search_controller.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/local_ai_settings.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/pdf_font_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/theme/app_semantic_colors.dart';
import 'package:thoughtecho/theme/theme_style.dart';
import 'package:thoughtecho/widgets/note_list/note_item_motion.dart';
import 'package:thoughtecho/widgets/note_list_view.dart';
import 'package:thoughtecho/widgets/pdf_preview_dialog.dart';
import 'package:thoughtecho/widgets/quote_item_widget.dart';

class _FakeSettingsService extends ChangeNotifier implements SettingsService {
  _FakeSettingsService({this.exportFormatValue = 'image'});

  final String exportFormatValue;

  @override
  AppSettings get appSettings => AppSettings.defaultSettings();

  @override
  LocalAISettings get localAISettings => LocalAISettings.defaultSettings();

  @override
  bool get requireBiometricForHidden => false;

  @override
  String get noteCardMediaStyle => NoteCardMediaStyle.thumbnail;

  @override
  bool get showFavoriteButton => true;

  @override
  bool get enableFirstOpenScrollPerfMonitor => false;

  @override
  bool get noteListDisableCardShadows => false;

  @override
  bool get noteListDisableBackdropBlur => false;

  @override
  bool get showExactTime => false;

  @override
  bool get showNoteEditTime => false;

  @override
  String get exportFormat => exportFormatValue;

  @override
  bool get prioritizeBoldContentInCollapse => false;

  @override
  String get noteInsertAnimationType => 'none';

  @override
  noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('SettingsService.${invocation.memberName}');
}

class _FakeNoteListDb extends DatabaseService {
  _FakeNoteListDb(List<Quote> initialQuotes)
      : _quotes = List<Quote>.from(initialQuotes),
        super.forTesting();

  final List<Quote> _quotes;
  final StreamController<List<Quote>> _controller =
      StreamController<List<Quote>>.broadcast();
  final List<List<String>> softDeletedBatches = [];
  final List<List<String>> restoredBatches = [];
  final List<Map<String, dynamic>> tagUpdateCalls = [];

  @override
  bool get isInitialized => true;

  @override
  bool get hasMoreQuotes => false;

  @override
  void refreshQuotes() {}

  @override
  Stream<List<Quote>> watchQuotes({
    List<String>? tagIds,
    String? categoryId,
    int limit = 20,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool includeDeleted = false,
  }) {
    scheduleMicrotask(() {
      if (!_controller.isClosed) {
        _controller.add(List<Quote>.of(_quotes));
      }
    });
    return _controller.stream;
  }

  @override
  Future<List<NoteTag>> getTags() async => const [];

  @override
  Future<List<String>> batchSoftDeleteQuotes(List<String> ids) async {
    softDeletedBatches.add(List<String>.from(ids));
    _quotes.removeWhere((q) => ids.contains(q.id));
    if (!_controller.isClosed) {
      _controller.add(List<Quote>.of(_quotes));
    }
    return List<String>.from(ids);
  }

  @override
  Future<int> batchRestoreQuotes(List<String> ids) async {
    restoredBatches.add(List<String>.from(ids));
    return ids.length;
  }

  @override
  Future<int> batchUpdateQuoteTags({
    required List<String> quoteIds,
    List<String> addTagIds = const [],
    List<String> removeTagIds = const [],
  }) async {
    tagUpdateCalls.add({
      'quoteIds': List<String>.from(quoteIds),
      'addTagIds': List<String>.from(addTagIds),
      'removeTagIds': List<String>.from(removeTagIds),
    });
    return quoteIds.length;
  }

  Future<void> disposeStream() => _controller.close();
}

Widget _buildTestApp({
  required DatabaseService db,
  required SettingsService settings,
  required List<NoteTag> tags,
  ValueChanged<bool>? onSelectionModeChanged,
}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<DatabaseService>.value(value: db),
      ChangeNotifierProvider<SettingsService>.value(value: settings),
      ChangeNotifierProvider<NoteSearchController>(
        create: (_) => NoteSearchController(),
      ),
    ],
    child: MaterialApp(
      locale: const Locale('zh'),
      theme: ThemeData(
        useMaterial3: true,
        extensions: [
          AppShapeTokens.fromForm(ThemeStyleForm.material, Brightness.light),
          AppSemanticColors.light,
        ],
      ),
      localizationsDelegates: const [
        ...AppLocalizations.localizationsDelegates,
        quill.FlutterQuillLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: NoteListView(
          tags: tags,
          selectedTagIds: const [],
          onTagSelectionChanged: (_) {},
          searchQuery: '',
          sortType: 'time',
          sortAscending: false,
          onSortChanged: (_, __) {},
          onSearchChanged: (_) {},
          onEdit: (_) {},
          onDelete: (_) {},
          onAskAI: (_) {},
          onFilterChanged: (_, __) {},
          onSelectionModeChanged: onSelectionModeChanged,
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  List<Quote> makeSampleQuotes() => [
        Quote(
          id: 'q1',
          content: '第一条多选测试笔记',
          date: '2026-08-10T09:00:00Z',
          tagIds: const ['t1'],
        ),
        Quote(
          id: 'q2',
          content: '第二条多选测试笔记',
          date: '2026-08-15T10:00:00Z',
          tagIds: const ['t1'],
        ),
        Quote(
          id: 'q3',
          content: '第三条不同月笔记',
          date: '2026-07-02T11:00:00Z',
          tagIds: const ['t2'],
        ),
      ];

  final tags = [
    NoteTag(id: 't1', name: '读书'),
    NoteTag(id: 't2', name: '灵感'),
  ];

  testWidgets(
    'long press enters multi-select, toggles selection without rebuilding NoteItemMotion, and supports batch delete + undo',
    (tester) async {
      final db = _FakeNoteListDb(makeSampleQuotes());
      addTearDown(db.disposeStream);
      final settings = _FakeSettingsService(exportFormatValue: 'image');
      final modeEvents = <bool>[];

      await tester.pumpWidget(
        _buildTestApp(
          db: db,
          settings: settings,
          tags: tags,
          onSelectionModeChanged: modeEvents.add,
        ),
      );
      await tester.pumpAndSettle();

      final motionBefore =
          tester.widget<NoteItemMotion>(find.byType(NoteItemMotion).first);

      // Long-press first card to enter multi-select
      await tester.longPress(find.text('第一条多选测试笔记'));
      await tester.pumpAndSettle();

      expect(modeEvents, [true]);
      expect(find.text('已选 1 项'), findsOneWidget);
      // PDF export button hidden when exportFormat != 'pdf'
      expect(
        find.byKey(const ValueKey('note_batch_action_pdf')),
        findsNothing,
      );

      // Tap second card to select it (intentionally intercepted by selection overlay InkWell)
      await tester.tap(find.text('第二条多选测试笔记'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);

      // Performance assertion: toggling selection must NOT rebuild the outer ListView item motion shell
      final motionAfter =
          tester.widget<NoteItemMotion>(find.byType(NoteItemMotion).first);
      expect(identical(motionBefore, motionAfter), isTrue);

      // Tap batch delete -> calls batchSoftDeleteQuotes & shows Undo snackbar
      await tester.tap(find.byKey(const ValueKey('note_batch_action_delete')));
      await tester.pumpAndSettle();

      expect(db.softDeletedBatches, hasLength(1));
      expect(db.softDeletedBatches.single.toSet(), {'q1', 'q2'});
      expect(modeEvents, [true, false]);
      expect(find.text('已将 2 条笔记移至回收站'), findsOneWidget);

      // Tap Undo -> calls batchRestoreQuotes
      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      expect(db.restoredBatches, hasLength(1));
      expect(db.restoredBatches.single.toSet(), {'q1', 'q2'});
    },
  );

  testWidgets(
    'supports select-same-month, batch copy text, and batch tag edit',
    (tester) async {
      String? copiedClipboardText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedClipboardText = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final db = _FakeNoteListDb(makeSampleQuotes());
      addTearDown(db.disposeStream);
      final settings = _FakeSettingsService(exportFormatValue: 'pdf');

      await tester.pumpWidget(
        _buildTestApp(
          db: db,
          settings: settings,
          tags: tags,
        ),
      );
      await tester.pumpAndSettle();

      // Long press q1 (2026-08) -> tap "一键选同月" -> selects q1 & q2 (both 2026-08)
      await tester.longPress(find.text('第一条多选测试笔记'));
      await tester.pumpAndSettle();
      // PDF export button visible when exportFormat == 'pdf'
      expect(
        find.byKey(const ValueKey('note_batch_action_pdf')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('note_selection_same_month')));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);

      // Batch copy text
      await tester.tap(find.byKey(const ValueKey('note_batch_action_copy')));
      await tester.pumpAndSettle();
      expect(copiedClipboardText, contains('第一条多选测试笔记'));
      expect(copiedClipboardText, contains('第二条多选测试笔记'));
      expect(copiedClipboardText, isNot(contains('第三条不同月笔记')));

      // Re-enter multi-select on q3 and batch add tag t1
      await tester.longPress(find.text('第三条不同月笔记'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('note_batch_action_tags')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('batch_tag_chip_t1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('batch_tag_apply_button')));
      await tester.pumpAndSettle();

      expect(db.tagUpdateCalls, hasLength(1));
      expect(db.tagUpdateCalls.single['quoteIds'], ['q3']);
      expect(db.tagUpdateCalls.single['addTagIds'], ['t1']);
      expect(db.tagUpdateCalls.single['removeTagIds'], isEmpty);
    },
  );

  testWidgets(
    'entering and exiting multi-select with 40+ notes preserves QuoteItemWidget, LayoutBuilder, and expanded QuillEditor elements without creating badge AnimatedSwitchers',
    (tester) async {
      final richLongText = List.filled(
        8,
        '这是一段用于验证多选进出保活与富文本编辑器复用的较长段落内容。',
      ).join('\n');
      final manyQuotes = <Quote>[
        Quote(
          id: 'rich-0',
          content: richLongText,
          deltaContent: jsonEncode([
            {'insert': '$richLongText\n'},
          ]),
          editSource: 'fullscreen',
          date: '2026-08-20T09:00:00Z',
          tagIds: const ['t1'],
        ),
        for (int i = 1; i <= 42; i++)
          Quote(
            id: 'short-$i',
            content: '短笔记条目 $i',
            date: DateTime.utc(2026, 8, 19)
                .subtract(Duration(hours: i))
                .toIso8601String(),
            tagIds: const ['t1'],
          ),
      ];

      final db = _FakeNoteListDb(manyQuotes);
      addTearDown(db.disposeStream);
      final settings = _FakeSettingsService(exportFormatValue: 'image');

      await tester.pumpWidget(
        _buildTestApp(
          db: db,
          settings: settings,
          tags: tags,
        ),
      );
      await tester.pumpAndSettle();

      // 展开首条富文本卡片以挂载 QuillEditor
      final firstDoubleTapRegion =
          find.byKey(const ValueKey('quote_item.double_tap_region')).first;
      await tester.tap(firstDoubleTapRegion);
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(firstDoubleTapRegion);
      await tester.pumpAndSettle();

      expect(find.byType(quill.QuillEditor), findsOneWidget);

      final firstQuoteItemFinder = find.byType(QuoteItemWidget).first;
      final secondQuoteItemFinder = find.byType(QuoteItemWidget).at(1);
      final quoteItemBefore = tester.element(firstQuoteItemFinder);
      final layoutBuilderBefore = tester.element(
        find.descendant(
          of: firstQuoteItemFinder,
          matching: find.byType(LayoutBuilder),
        ),
      );
      final quillEditorBefore = tester.element(find.byType(quill.QuillEditor));

      // 长按第二条短卡片进入多选模式
      await tester.longPress(find.text('短笔记条目 1'));
      await tester.pump();

      // 进入多选首帧：未勾选短卡片不创建 AnimatedSwitcher
      final thirdQuoteItemFinder = find.byType(QuoteItemWidget).at(2);
      expect(
        find.descendant(
          of: thirdQuoteItemFinder,
          matching: find.byType(AnimatedSwitcher),
        ),
        findsNothing,
      );

      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 进入多选后：首条已展开富文本卡片的 QuoteItemWidget、LayoutBuilder 与 QuillEditor 均保持 identical
      expect(
        identical(quoteItemBefore, tester.element(firstQuoteItemFinder)),
        isTrue,
      );
      expect(
        identical(
          layoutBuilderBefore,
          tester.element(
            find.descendant(
              of: firstQuoteItemFinder,
              matching: find.byType(LayoutBuilder),
            ),
          ),
        ),
        isTrue,
      );
      expect(
        identical(
          quillEditorBefore,
          tester.element(find.byType(quill.QuillEditor)),
        ),
        isTrue,
      );

      // 多选态内单卡勾选仍保持 PR #967 单行隔离
      final rebuiltRows = <String>[];
      final listState =
          tester.state<NoteListViewState>(find.byType(NoteListView));
      listState.debugOnSelectionRowBuild = rebuiltRows.add;
      addTearDown(() => listState.debugOnSelectionRowBuild = null);

      await tester.tap(find.text('短笔记条目 1'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(rebuiltRows, ['short-1']);

      // 退出多选模式，确认 QuoteItemWidget、LayoutBuilder 与 QuillEditor 仍保持 identical
      listState.exitSelectionMode();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        identical(quoteItemBefore, tester.element(firstQuoteItemFinder)),
        isTrue,
      );
      expect(
        identical(
          layoutBuilderBefore,
          tester.element(
            find.descendant(
              of: firstQuoteItemFinder,
              matching: find.byType(LayoutBuilder),
            ),
          ),
        ),
        isTrue,
      );
      expect(
        identical(
          quillEditorBefore,
          tester.element(find.byType(quill.QuillEditor)),
        ),
        isTrue,
      );
      expect(secondQuoteItemFinder, findsOneWidget);
    },
  );

  testWidgets(
    'normal browsing elides outer Stack and Semantics, and toggling multi-select preserves QuoteItemWidget State identity',
    (tester) async {
      final db = _FakeNoteListDb(makeSampleQuotes());
      addTearDown(db.disposeStream);
      final settings = _FakeSettingsService(exportFormatValue: 'image');

      await tester.pumpWidget(
        _buildTestApp(
          db: db,
          settings: settings,
          tags: tags,
        ),
      );
      await tester.pumpAndSettle();

      List<RenderObject> outerRenderObjectsForRow(String quoteId) {
        final rowElement = tester.element(
          find.byKey(ValueKey<String>('note-list-row-$quoteId')),
        );
        final cardElement = tester.element(
          find.descendant(
            of: find.byKey(ValueKey<String>('note-list-row-$quoteId')),
            matching: find.byType(QuoteItemWidget),
          ),
        );
        final collected = <RenderObject>[];
        void walk(Element element) {
          if (identical(element, cardElement)) {
            return;
          }
          if (element is RenderObjectElement) {
            collected.add(element.renderObject);
          }
          element.visitChildren(walk);
        }

        walk(rowElement);
        return collected;
      }

      // 1. 非多选常态：行外层包装不含 RenderStack、RenderSemanticsAnnotations 与 RenderSemanticsGestureHandler
      final outerBefore = outerRenderObjectsForRow('q1');
      expect(outerBefore.whereType<RenderStack>(), isEmpty);
      expect(outerBefore.whereType<RenderSemanticsAnnotations>(), isEmpty);
      expect(outerBefore.whereType<RenderSemanticsGestureHandler>(), isEmpty);

      final q1CardFinder = find.descendant(
        of: find.byKey(const ValueKey<String>('note-list-row-q1')),
        matching: find.byType(QuoteItemWidget),
      );
      final q1StateBefore = tester.state(q1CardFinder);
      final q1MotionBefore = tester.widget<NoteItemMotion>(
        find.byKey(const ValueKey('note_item_motion_q1')),
      );

      // 2. 长按进入多选：按需挂载外层 Semantics 与 Stack，同时原位复用同一 QuoteItemWidget State
      await tester.longPress(find.text('第一条多选测试笔记'));
      await tester.pumpAndSettle();

      final outerInSelection = outerRenderObjectsForRow('q1');
      expect(outerInSelection.whereType<RenderStack>(), hasLength(1));
      expect(
        outerInSelection.whereType<RenderSemanticsAnnotations>(),
        isNotEmpty,
      );
      expect(identical(tester.state(q1CardFinder), q1StateBefore), isTrue);
      expect(
        identical(
          tester.widget<NoteItemMotion>(
            find.byKey(const ValueKey('note_item_motion_q1')),
          ),
          q1MotionBefore,
        ),
        isTrue,
      );

      // 3. 退出多选：卸载外层 Semantics 与 Stack，同时再次原位复用同一 QuoteItemWidget State
      final listState =
          tester.state<NoteListViewState>(find.byType(NoteListView));
      listState.exitSelectionMode();
      await tester.pumpAndSettle();

      final outerAfterExit = outerRenderObjectsForRow('q1');
      expect(outerAfterExit.whereType<RenderStack>(), isEmpty);
      expect(outerAfterExit.whereType<RenderSemanticsAnnotations>(), isEmpty);
      expect(
          outerAfterExit.whereType<RenderSemanticsGestureHandler>(), isEmpty);
      expect(identical(tester.state(q1CardFinder), q1StateBefore), isTrue);
      expect(
        identical(
          tester.widget<NoteItemMotion>(
            find.byKey(const ValueKey('note_item_motion_q1')),
          ),
          q1MotionBefore,
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'menu export PDF exports the single note directly without entering multi-select mode',
    (tester) async {
      PdfFontService.resetAllCachesForTesting();
      PdfFontService.disableExternalLoadingForTesting = true;
      addTearDown(PdfFontService.resetAllCachesForTesting);

      final db = _FakeNoteListDb(makeSampleQuotes());
      addTearDown(db.disposeStream);
      final settings = _FakeSettingsService(exportFormatValue: 'pdf');
      final modeEvents = <bool>[];

      await tester.pumpWidget(
        _buildTestApp(
          db: db,
          settings: settings,
          tags: tags,
          onSelectionModeChanged: modeEvents.add,
        ),
      );
      await tester.pumpAndSettle();

      // Open overflow menu on the first note card and tap "导出为 PDF"
      await tester.tap(find.byIcon(Icons.more_vert).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('导出为 PDF'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      // Must NOT enter multi-select mode
      expect(modeEvents, isEmpty);
      expect(
        find.byKey(const ValueKey('note_selection_top_overlay')),
        findsNothing,
      );

      // Should directly open PdfPreviewDialog for that single note
      final previewFinder = find.byType(PdfPreviewDialog);
      expect(previewFinder, findsOneWidget);
      final preview = tester.widget<PdfPreviewDialog>(previewFinder);
      expect(preview.fileName, 'thoughtecho_note.pdf');
      expect(preview.pdfBytes, isNotEmpty);
    },
  );
}
