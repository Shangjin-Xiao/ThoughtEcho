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
}
