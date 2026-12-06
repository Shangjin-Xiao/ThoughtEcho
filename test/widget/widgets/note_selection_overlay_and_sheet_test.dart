import 'package:flutter/semantics.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/theme/theme_style.dart';
import 'package:thoughtecho/widgets/selection/batch_tag_edit_sheet.dart';
import 'package:thoughtecho/widgets/selection/note_selection_overlay_bar.dart';

Widget _wrapWithLocale(Widget child, {ThemeData? theme}) {
  return MaterialApp(
    locale: const Locale('zh'),
    theme: theme ?? ThemeData.light(useMaterial3: true),
    localizationsDelegates: const [
      AppLocalizations.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: child),
  );
}

void main() {
  testWidgets(
      'NoteSelectionTopBar and NoteSelectionBottomBar render cleanly and fire callbacks',
      (tester) async {
    var cancelTapped = false;
    var toggleAllTapped = false;
    var actionTapped = false;

    await tester.pumpWidget(
      _wrapWithLocale(
        Column(
          children: [
            NoteSelectionTopBar(
              selectedCount: 3,
              isAllLoadedSelected: false,
              canSelectAll: true,
              onCancel: () => cancelTapped = true,
              onToggleSelectAll: () => toggleAllTapped = true,
              quickChips: [
                NoteSelectionQuickChip(
                  icon: Icons.calendar_month_outlined,
                  label: '一键选同月',
                  onPressed: () {},
                ),
              ],
            ),
            const Spacer(),
            NoteSelectionBottomBar(
              actions: [
                NoteSelectionActionItem(
                  key: const ValueKey('action_copy'),
                  icon: Icons.copy_outlined,
                  label: '复制',
                  onPressed: () => actionTapped = true,
                ),
                const NoteSelectionActionItem(
                  key: ValueKey('action_delete'),
                  icon: Icons.delete_outline,
                  label: '删除',
                  isDestructive: true,
                  onPressed: null,
                ),
              ],
            ),
          ],
        ),
        theme: ThemeData.light(useMaterial3: true).copyWith(
          extensions: [
            AppShapeTokens.fromForm(ThemeStyleForm.paper, Brightness.light)
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('已选 3 项'), findsOneWidget);
    await tester
        .tap(find.byKey(const ValueKey('note_selection_cancel_button')));
    await tester
        .tap(find.byKey(const ValueKey('note_selection_toggle_all_button')));
    await tester.tap(find.byKey(const ValueKey('action_copy')));

    expect(cancelTapped, isTrue);
    expect(toggleAllTapped, isTrue);
    expect(actionTapped, isTrue);
  });

  testWidgets(
      'showBatchTagEditSheet filters out hiddenTagId and returns add/remove selections',
      (tester) async {
    BatchTagEditResult? capturedResult;
    final tags = [
      NoteTag(id: DatabaseService.hiddenTagId, name: '隐藏笔记'),
      NoteTag(id: 't1', name: '读书'),
      NoteTag(id: 't2', name: '随想'),
    ];

    await tester.pumpWidget(
      _wrapWithLocale(
        Builder(
          builder: (context) => ElevatedButton(
            onPressed: () async {
              capturedResult = await showBatchTagEditSheet(
                context: context,
                tags: tags,
                selectedNoteCount: 4,
              );
            },
            child: const Text('打开'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    // Hidden tag must NEVER appear in batch tag editor
    expect(
        find.byKey(ValueKey('batch_tag_chip_${DatabaseService.hiddenTagId}')),
        findsNothing);
    expect(find.byKey(const ValueKey('batch_tag_chip_t1')), findsOneWidget);
    expect(find.byKey(const ValueKey('batch_tag_chip_t2')), findsOneWidget);

    // Switch to remove mode and pick t2
    await tester.tap(find.text('移除标签'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch_tag_chip_t2')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch_tag_apply_button')));
    await tester.pumpAndSettle();

    expect(capturedResult, isNotNull);
    expect(capturedResult!.addTagIds, isEmpty);
    expect(capturedResult!.removeTagIds, ['t2']);
  });

  testWidgets(
      'NoteSelectionBottomBar exposes Semantics.onTap for screen readers',
      (tester) async {
    var tapped = false;
    final handle = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        _wrapWithLocale(
          Scaffold(
            body: NoteSelectionBottomBar(
              actions: [
                NoteSelectionActionItem(
                  key: const ValueKey('a11y_copy'),
                  icon: Icons.copy_outlined,
                  label: '复制',
                  onPressed: () => tapped = true,
                ),
              ],
            ),
          ),
        ),
      );

      final semanticsFinder = find.bySemanticsLabel('复制');
      expect(semanticsFinder, findsOneWidget);
      final node = tester.getSemantics(semanticsFinder);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

      tester.semantics.tap(find.semantics.byLabel('复制'));
      await tester.pump();
      expect(tapped, isTrue);
    } finally {
      handle.dispose();
    }
  });

  testWidgets(
      'BatchTagEditSheet keeps Apply button reachable in short landscape with large text',
      (tester) async {
    tester.view.physicalSize = const Size(640, 360);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final tags = List.generate(
      12,
      (i) => NoteTag(id: 't$i', name: '标签名称 $i'),
    );

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(640, 360),
          textScaler: TextScaler.linear(1.8),
        ),
        child: _wrapWithLocale(
          Builder(
            builder: (context) => ElevatedButton(
              onPressed: () {
                showBatchTagEditSheet(
                  context: context,
                  tags: tags,
                  selectedNoteCount: 3,
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final applyFinder = find.byKey(const ValueKey('batch_tag_apply_button'));
    expect(applyFinder, findsOneWidget);
    final rect = tester.getRect(applyFinder);
    expect(rect.bottom, lessThanOrEqualTo(360.0));
  });
}
