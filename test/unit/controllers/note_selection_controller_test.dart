import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/controllers/note_selection_controller.dart';

void main() {
  group('NoteSelectionController', () {
    late NoteSelectionController controller;

    setUp(() {
      controller = NoteSelectionController();
    });

    tearDown(() {
      controller.dispose();
    });

    test('initial state is idle and empty', () {
      expect(controller.isSelectionMode, isFalse);
      expect(controller.selectedIds, isEmpty);
      expect(controller.selectedCount, 0);
      expect(controller.isEmpty, isTrue);
      expect(controller.isNotEmpty, isFalse);
      expect(controller.isAllLoadedSelected(const ['a', 'b']), isFalse);
    });

    test('enter sets selection mode and optionally selects initialId', () {
      var modeEvents = 0;
      controller.isSelectionModeListenable.addListener(() => modeEvents++);

      controller.enter('n1');
      expect(controller.isSelectionMode, isTrue);
      expect(controller.selectedIds, {'n1'});
      expect(controller.isSelected('n1'), isTrue);
      expect(modeEvents, 1);

      // Re-entering with clearExisting=true replaces previous selection without firing mode toggle again
      controller.enter('n2');
      expect(controller.selectedIds, {'n2'});
      expect(modeEvents, 1);
    });

    test('toggle ignores calls outside selection mode and toggles when active',
        () {
      var modeEvents = 0;
      var changeEvents = 0;
      controller.isSelectionModeListenable.addListener(() => modeEvents++);
      controller.addListener(() => changeEvents++);

      controller.toggle('n1');
      expect(controller.isSelectionMode, isFalse);
      expect(controller.selectedIds, isEmpty);
      expect(changeEvents, 0);

      controller.enter();
      expect(modeEvents, 1);
      expect(changeEvents, 1);

      controller.toggle('n1');
      expect(controller.selectedIds, {'n1'});
      expect(changeEvents, 2);
      controller.toggle('n2');
      expect(controller.selectedIds, {'n1', 'n2'});
      expect(changeEvents, 3);
      controller.toggle('n1');
      expect(controller.selectedIds, {'n2'});
      expect(changeEvents, 4);
      // Toggling items must NOT trigger mode-level listenable
      expect(modeEvents, 1);
    });

    test(
        'selectIds and removeIds return exact delta counts and notify listeners',
        () {
      var changeEvents = 0;
      controller.addListener(() => changeEvents++);

      controller.enter('n1');
      expect(changeEvents, 1);

      final added = controller.selectIds(['n1', 'n2', 'n3', '']);
      expect(added, 2);
      expect(controller.selectedIds, {'n1', 'n2', 'n3'});
      expect(changeEvents, 2);

      // No-op selectIds must not notify
      expect(controller.selectIds(['n1', 'n2']), 0);
      expect(changeEvents, 2);

      final removed = controller.removeIds(['n2', 'n99']);
      expect(removed, 1);
      expect(controller.selectedIds, {'n1', 'n3'});
      expect(changeEvents, 3);

      // No-op removeIds must not notify
      expect(controller.removeIds(['n99']), 0);
      expect(changeEvents, 3);
    });

    test('toggleSelectAll selects and deselects loaded ids cleanly', () {
      controller.enter('n1');
      final loaded = ['n1', 'n2', 'n3'];

      expect(controller.isAllLoadedSelected(loaded), isFalse);
      controller.toggleSelectAll(loaded);
      expect(controller.isAllLoadedSelected(loaded), isTrue);
      expect(controller.selectedCount, 3);

      controller.toggleSelectAll(loaded);
      expect(controller.isAllLoadedSelected(loaded), isFalse);
      expect(controller.selectedCount, 0);

      expect(controller.isAllLoadedSelected(const []), isFalse);
    });

    test('pruneNotIn removes ghost ids and exits when exitIfEmpty is true', () {
      controller.enter('n1');
      controller.selectIds(['n2', 'n3']);

      controller.pruneNotIn({'n2', 'n4'});
      expect(controller.isSelectionMode, isTrue);
      expect(controller.selectedIds, {'n2'});

      controller.pruneNotIn(const {}, exitIfEmpty: true);
      expect(controller.isSelectionMode, isFalse);
      expect(controller.selectedIds, isEmpty);
    });

    test('exit clears selection and notifies mode listenable', () {
      var modeEvents = 0;
      controller.isSelectionModeListenable.addListener(() => modeEvents++);

      controller.enter('n1');
      controller.exit();
      expect(controller.isSelectionMode, isFalse);
      expect(controller.selectedIds, isEmpty);
      expect(modeEvents, 2);
    });

    test('按条目隔离的选中监听仅通知受影响卡片 ID 并在注销后不再触发', () {
      var n1Events = 0;
      var n2Events = 0;
      var n3Events = 0;
      void onN1() => n1Events++;
      void onN2() => n2Events++;
      void onN3() => n3Events++;

      controller.addItemSelectionListener('n1', onN1);
      controller.addItemSelectionListener('n2', onN2);
      controller.addItemSelectionListener('n3', onN3);

      controller.enter('n1');
      expect(n1Events, 1);
      expect(n2Events, 0);
      expect(n3Events, 0);

      // 切换单卡 n2 时仅唤醒 n2，不唤醒 n1/n3
      controller.toggle('n2');
      expect(n1Events, 1);
      expect(n2Events, 1);
      expect(n3Events, 0);

      controller.toggle('n2');
      expect(n1Events, 1);
      expect(n2Events, 2);
      expect(n3Events, 0);

      // 批量增删仅通知实际变更项
      controller.selectIds(const ['n1', 'n3']);
      expect(n1Events, 1);
      expect(n2Events, 2);
      expect(n3Events, 1);

      controller.removeIds(const ['n3']);
      expect(n1Events, 1);
      expect(n2Events, 2);
      expect(n3Events, 2);

      // 全选与取消全选
      controller.toggleSelectAll(const ['n1', 'n2', 'n3']);
      expect(n1Events, 1);
      expect(n2Events, 3);
      expect(n3Events, 3);

      controller.pruneNotIn(const {'n1', 'n2'});
      expect(n1Events, 1);
      expect(n2Events, 3);
      expect(n3Events, 4);

      controller.removeItemSelectionListener('n2', onN2);
      controller.clearSelection();
      expect(n1Events, 2);
      expect(n2Events, 3);
      expect(n3Events, 4);
    });
  });
}
