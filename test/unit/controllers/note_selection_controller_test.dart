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
      controller.isSelectionModeListenable.addListener(() => modeEvents++);

      controller.toggle('n1');
      expect(controller.isSelectionMode, isFalse);
      expect(controller.selectedIds, isEmpty);

      controller.enter();
      expect(modeEvents, 1);

      controller.toggle('n1');
      expect(controller.selectedIds, {'n1'});
      controller.toggle('n2');
      expect(controller.selectedIds, {'n1', 'n2'});
      controller.toggle('n1');
      expect(controller.selectedIds, {'n2'});
      // Toggling items must NOT trigger mode-level listenable
      expect(modeEvents, 1);
    });

    test('selectIds and removeIds return exact delta counts', () {
      controller.enter('n1');
      final added = controller.selectIds(['n1', 'n2', 'n3', '']);
      expect(added, 2);
      expect(controller.selectedIds, {'n1', 'n2', 'n3'});

      final removed = controller.removeIds(['n2', 'n99']);
      expect(removed, 1);
      expect(controller.selectedIds, {'n1', 'n3'});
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
  });
}
