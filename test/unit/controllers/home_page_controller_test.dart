import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/controllers/home_page_controller.dart';
import 'package:thoughtecho/models/note_tag.dart';

void main() {
  group('HomePageController', () {
    test('tab and note-list choices change through one observable seam', () {
      final controller = HomePageController(initialPage: 0);
      var notifications = 0;
      controller.addListener(() => notifications++);

      controller
        ..selectPage(1)
        ..setSelectedTagIds(const ['tag-1'])
        ..setSort(type: 'content', ascending: true)
        ..setFilters(
          weathers: const ['sunny'],
          dayPeriods: const ['morning'],
        );

      expect(controller.currentIndex, 1);
      expect(controller.selectedTagIds, const ['tag-1']);
      expect(controller.sortType, 'content');
      expect(controller.sortAscending, isTrue);
      expect(controller.selectedWeathers, const ['sunny']);
      expect(controller.selectedDayPeriods, const ['morning']);
      expect(notifications, 4);
    });

    test('tag loading owns its loading and result lifecycle', () async {
      final controller = HomePageController(initialPage: 0);
      final pending = Completer<List<NoteTag>>();

      final load = controller.loadTags(() => pending.future);

      expect(controller.isLoadingTags, isTrue);
      pending.complete([
        NoteTag(id: 'tag-1', name: 'Tag 1'),
      ]);
      await load;

      expect(controller.isLoadingTags, isFalse);
      expect(controller.tags.map((tag) => tag.id), ['tag-1']);
    });

    test('an older overlapping tag load cannot replace the latest result',
        () async {
      final controller = HomePageController(initialPage: 0);
      final older = Completer<List<NoteTag>>();
      final latest = Completer<List<NoteTag>>();

      final olderLoad = controller.loadTags(() => older.future);
      final latestLoad = controller.loadTags(() => latest.future);
      latest.complete([NoteTag(id: 'latest', name: 'Latest')]);
      await latestLoad;
      older.complete([NoteTag(id: 'older', name: 'Older')]);
      await olderLoad;

      expect(controller.tags.map((tag) => tag.id), ['latest']);
      expect(controller.isLoadingTags, isFalse);
    });

    test('does not notify listeners when state does not change', () {
      final controller = HomePageController(initialPage: 0);

      controller
          .setFilters(weathers: const ['sunny'], dayPeriods: const ['morning']);
      controller.setSelectedTagIds(const ['tag-1']);
      controller.setSort(type: 'time', ascending: false);

      var notifications = 0;
      controller.addListener(() => notifications++);

      controller.selectPage(0);
      controller.setSelectedTagIds(const ['tag-1']);
      controller.setSort(type: 'time', ascending: false);
      controller
          .setFilters(weathers: const ['sunny'], dayPeriods: const ['morning']);

      expect(notifications, 0);
    });

    test('loadTags notifies if not already loading tags', () async {
      final controller = HomePageController(initialPage: 0);

      // Complete initial load to set isLoadingTags to false
      await controller.loadTags(() async => []);
      expect(controller.isLoadingTags, isFalse);

      var notifications = 0;
      controller.addListener(() => notifications++);

      final load = controller.loadTags(() async => []);

      // Should immediately notify that loading started
      expect(controller.isLoadingTags, isTrue);
      expect(notifications, 1);

      await load;

      // Should notify again that loading finished
      expect(controller.isLoadingTags, isFalse);
      expect(notifications, 2);
    });

    test('dispose increments generation and prevents state updates', () async {
      final controller = HomePageController(initialPage: 0);
      final pending = Completer<List<NoteTag>>();

      final load = controller.loadTags(() => pending.future);
      controller.dispose();

      pending.complete([NoteTag(id: 'tag-1', name: 'Tag 1')]);
      await load;

      expect(controller.tags, isEmpty);
      // Because it's disposed, it shouldn't update tags
    });

    test('已有标签后台重拉等价数据时复用原实例与列表引用且不发出空转通知', () async {
      final controller = HomePageController(initialPage: 1);
      final initialTagA = NoteTag(id: 'tag-a', name: '灵感', iconName: 'star');
      final initialTagB = NoteTag(id: 'tag-b', name: '阅读', iconName: 'book');

      await controller.loadTags(() async => [initialTagA, initialTagB]);
      expect(controller.isLoadingTags, isFalse);
      final initialView = controller.tags;

      var notifications = 0;
      controller.addListener(() => notifications++);

      // 模拟数据库每次返回全新分配但展示字段一致的 NoteTag 实例
      await controller.loadTags(
        () async => [
          NoteTag(
            id: 'tag-a',
            name: '灵感',
            iconName: 'star',
            lastModified: '2026-12-11T00:00:00Z',
          ),
          NoteTag(
            id: 'tag-b',
            name: '阅读',
            iconName: 'book',
            lastModified: '2026-12-11T00:00:00Z',
          ),
        ],
      );

      expect(notifications, 0);
      expect(controller.isLoadingTags, isFalse);
      expect(identical(controller.tags, initialView), isTrue);
      expect(identical(controller.tags[0], initialTagA), isTrue);
      expect(identical(controller.tags[1], initialTagB), isTrue);
    });

    test('仅修改单个标签时复用其余未变更标签实例且只通知一次不翻转加载态', () async {
      final controller = HomePageController(initialPage: 1);
      final initialTagA = NoteTag(id: 'tag-a', name: '灵感', iconName: 'star');
      final initialTagB = NoteTag(id: 'tag-b', name: '阅读', iconName: 'book');

      await controller.loadTags(() async => [initialTagA, initialTagB]);
      final loadingStates = <bool>[];
      controller.addListener(() {
        loadingStates.add(controller.isLoadingTags);
      });

      final renamedTagA = NoteTag(id: 'tag-a', name: '随笔', iconName: 'star');
      await controller.loadTags(
        () async => [
          renamedTagA,
          NoteTag(id: 'tag-b', name: '阅读', iconName: 'book'),
        ],
      );

      expect(loadingStates, [false]);
      expect(controller.tags[0].name, '随笔');
      expect(identical(controller.tags[0], renamedTagA), isTrue);
      expect(identical(controller.tags[1], initialTagB), isTrue);
    });

    test('syncTags 同步最新标签、复用等价实例并阻止陈旧 loadTags 覆盖', () async {
      final controller = HomePageController(initialPage: 0);
      final staleLoad = Completer<List<NoteTag>>();
      final initialTag = NoteTag(id: 'tag-1', name: '灵感', iconName: 'star');

      final pendingLoad = controller.loadTags(() => staleLoad.future);
      expect(controller.isLoadingTags, isTrue);

      // 流先推送最新标签
      controller.syncTags([initialTag]);
      expect(controller.isLoadingTags, isFalse);
      expect(controller.tags.map((t) => t.name), ['灵感']);

      // 陈旧的异步查库随后返回，不得覆盖流推送的最新结果
      staleLoad.complete([NoteTag(id: 'tag-old', name: '旧标签')]);
      await pendingLoad;
      expect(controller.tags.map((t) => t.id), ['tag-1']);

      // 再次推送等价标签不应触发空转通知
      var notifications = 0;
      controller.addListener(() => notifications++);
      controller.syncTags([
        NoteTag(id: 'tag-1', name: '灵感', iconName: 'star'),
      ]);
      expect(notifications, 0);

      // 新增/重命名/删除标签时仅通知一次并更新缓存
      controller.syncTags([
        NoteTag(id: 'tag-1', name: '随笔', iconName: 'star'),
        NoteTag(id: 'tag-2', name: '阅读', iconName: 'book'),
      ]);
      expect(notifications, 1);
      expect(controller.tags.map((t) => t.name), ['随笔', '阅读']);
    });
  });
}
