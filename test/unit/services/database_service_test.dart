/// Basic unit tests for DatabaseService
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';

import '../../test_harness.dart';

void main() {
  setUpAll(() async {
    await TestHarness.initialize();
  });

  group('DatabaseService Tests', () {
    late DatabaseService databaseService;

    setUp(() {
      databaseService = DatabaseService();
    });

    test('should create DatabaseService instance', () {
      expect(databaseService, isNotNull);
    });

    test('should create Quote model correctly', () {
      final quote = Quote(
        content: '测试内容',
        date: DateTime.now().toIso8601String(),
      );

      expect(quote.content, equals('测试内容'));
      expect(quote.date, isNotEmpty);
    });

    test('should create NoteTag model correctly', () {
      final category = NoteTag(id: 'test-id', name: '测试分类');

      expect(category.id, equals('test-id'));
      expect(category.name, equals('测试分类'));
    });

    test(
        'init keeps corrupt empty-name category row non-fatal and advances dataMutationEpoch',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('db_service_tag_fallback_');
      final originalDbPath = await databaseFactory.getDatabasesPath();
      Database? seedDb;
      Database? dirtyDb;
      addTearDown(() async {
        if (seedDb != null && seedDb.isOpen) {
          await seedDb.close();
        }
        if (dirtyDb != null && dirtyDb.isOpen) {
          await dirtyDb.close();
        }
        DatabaseService.clearTestDatabase();
        await databaseFactory.setDatabasesPath(originalDbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await databaseFactory.setDatabasesPath(tempDir.path);
      DatabaseService.clearTestDatabase();

      final dbPath = p.join(tempDir.path, 'thoughtecho.db');
      seedDb = await databaseFactory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: DatabaseSchemaManager.schemaVersion,
          onCreate: (db, version) async {
            await DatabaseSchemaLifecycle.standard().createCurrentSchema(db);
          },
        ),
      );
      await seedDb.close();
      seedDb = null;

      final service = DatabaseService.forTesting();
      final initialEpoch = DatabaseService.tryGetDataMutationEpoch(service);
      try {
        await service.init();
        expect(service.isInitialized, isTrue);
        expect(
          DatabaseService.tryGetDataMutationEpoch(service),
          greaterThan(initialEpoch ?? -1),
        );
      } finally {
        service.dispose();
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }

      // 写入含空名称的脏分类行，验证快速路径 NoteTag.fromMap 抛错时 init 仍可正常完成
      dirtyDb = await databaseFactory.openDatabase(dbPath);
      await dirtyDb.insert('categories', <String, Object?>{
        'id': 'corrupt-empty-name',
        'name': '',
        'is_default': 0,
      });
      await dirtyDb.close();
      dirtyDb = null;

      final secondService = DatabaseService.forTesting();
      try {
        await secondService.init();
        expect(secondService.isInitialized, isTrue);
      } finally {
        secondService.dispose();
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }
    });

    test('refreshAllData publishes latest categories to watchTags subscribers',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('db_service_refresh_tags_');
      final originalDbPath = await databaseFactory.getDatabasesPath();
      addTearDown(() async {
        DatabaseService.clearTestDatabase();
        await databaseFactory.setDatabasesPath(originalDbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await databaseFactory.setDatabasesPath(tempDir.path);
      DatabaseService.clearTestDatabase();

      final service = DatabaseService.forTesting();
      try {
        await service.init();

        final emissions = <List<NoteTag>>[];
        var nextEmission = Completer<List<NoteTag>>();
        final sub = service.watchTags().listen((tags) {
          emissions.add(tags);
          if (!nextEmission.isCompleted) {
            nextEmission.complete(tags);
          }
        });
        addTearDown(sub.cancel);

        // 等待 watchTags() 触发的首次推送落地
        await nextEmission.future.timeout(const Duration(seconds: 3));

        // 模拟绕过 addTag() 的底层同步写库，随后触发 refreshAllData()。
        nextEmission = Completer<List<NoteTag>>();
        await service.database.insert('categories', <String, Object?>{
          'id': 'synced-tag-1',
          'name': '同步标签',
          'is_default': 0,
          'icon_name': '',
          'last_modified': DateTime.now().toUtc().toIso8601String(),
        });
        service.refreshAllData();

        final afterInsert =
            await nextEmission.future.timeout(const Duration(seconds: 3));
        expect(
          afterInsert.any((tag) => tag.id == 'synced-tag-1'),
          isTrue,
        );

        // 验证删除同样会同步推送，避免弹窗保留已删除标签缓存。
        nextEmission = Completer<List<NoteTag>>();
        await service.database.delete(
          'categories',
          where: 'id = ?',
          whereArgs: ['synced-tag-1'],
        );
        service.refreshAllData();

        final afterDelete =
            await nextEmission.future.timeout(const Duration(seconds: 3));
        expect(
          afterDelete.any((tag) => tag.id == 'synced-tag-1'),
          isFalse,
        );
      } finally {
        service.dispose();
        // dispose 后再次调用 refreshAllData 不应抛错。
        expect(() => service.refreshAllData(), returnsNormally);
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }
    });

    test('refreshAllData drops stale out-of-order watchTags snapshots',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('db_service_tags_order_');
      final originalDbPath = await databaseFactory.getDatabasesPath();
      addTearDown(() async {
        DatabaseService.clearTestDatabase();
        await databaseFactory.setDatabasesPath(originalDbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await databaseFactory.setDatabasesPath(tempDir.path);
      DatabaseService.clearTestDatabase();

      final service = _ControllableTagsDatabaseService();
      try {
        await service.init();

        final initialCompleter = Completer<List<NoteTag>>();
        service.enqueueGetTags([initialCompleter.future]);

        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);

        initialCompleter.complete([NoteTag(id: 'init', name: '初始标签')]);
        await pumpEventQueue();
        final initialCount = emissions.length;
        expect(initialCount, 1);

        final staleCompleter = Completer<List<NoteTag>>();
        final freshCompleter = Completer<List<NoteTag>>();
        service.enqueueGetTags([staleCompleter.future, freshCompleter.future]);

        service.refreshAllData();
        service.refreshAllData();

        freshCompleter.complete([NoteTag(id: 'fresh', name: '新标签')]);
        await pumpEventQueue();
        expect(emissions.length, initialCount + 1);
        expect(emissions.last.map((t) => t.id), ['fresh']);

        // 较早发起的旧快照晚归，必须被丢弃而不能覆盖新标签。
        staleCompleter.complete([NoteTag(id: 'stale', name: '旧标签')]);
        await pumpEventQueue();
        expect(emissions.length, initialCount + 1);
        expect(emissions.last.map((t) => t.id), ['fresh']);
      } finally {
        service.dispose();
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }
    });

    test(
        'refreshAllData drops in-flight watchTags snapshot after dispose and reinitialize',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('db_service_tags_dispose_');
      final originalDbPath = await databaseFactory.getDatabasesPath();
      addTearDown(() async {
        DatabaseService.clearTestDatabase();
        await databaseFactory.setDatabasesPath(originalDbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await databaseFactory.setDatabasesPath(tempDir.path);
      DatabaseService.clearTestDatabase();

      final service = _ControllableTagsDatabaseService();
      try {
        await service.init();

        final initialCompleter = Completer<List<NoteTag>>();
        service.enqueueGetTags([initialCompleter.future]);
        final oldEmissions = <List<NoteTag>>[];
        final oldSub = service.watchTags().listen(oldEmissions.add);
        addTearDown(oldSub.cancel);
        initialCompleter.complete([NoteTag(id: 'init', name: '初始')]);
        await pumpEventQueue();
        final countBeforeDispose = oldEmissions.length;

        final inFlightCompleter = Completer<List<NoteTag>>();
        service.enqueueGetTags([inFlightCompleter.future]);
        service.refreshAllData();

        service.dispose();
        service.reinitialize();

        final afterReinitCompleter = Completer<List<NoteTag>>();
        service.enqueueGetTags([afterReinitCompleter.future]);
        final newEmissions = <List<NoteTag>>[];
        final newSub = service.watchTags().listen(newEmissions.add);
        addTearDown(newSub.cancel);
        afterReinitCompleter.complete([NoteTag(id: 'after', name: '重建后')]);
        await pumpEventQueue();

        inFlightCompleter.complete([NoteTag(id: 'ghost', name: '过期快照')]);
        await pumpEventQueue();

        expect(oldEmissions.length, countBeforeDispose);
        expect(
          newEmissions.any((list) => list.any((t) => t.id == 'ghost')),
          isFalse,
        );
      } finally {
        service.dispose();
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }
    });

    test(
        'dispose without reinitialize drops late in-flight getTags without throwing Bad state',
        () async {
      final service = _ControllableTagsDatabaseService();
      final fakeDb = _FakeCategoriesDatabase(
        onQueryCategories: () async => const [],
      );
      DatabaseService.setTestDatabase(fakeDb);
      final uncaughtErrors = <Object>[];

      try {
        await runZonedGuarded(() async {
          final inFlightCompleter = Completer<List<NoteTag>>();
          service.enqueueGetTags([inFlightCompleter.future]);

          final emissions = <List<NoteTag>>[];
          final sub = service.watchTags().listen(emissions.add);
          addTearDown(sub.cancel);

          // 仅调用 dispose()，不调用 reinitialize()
          service.dispose();

          // 在途 getTags() 晚归：既不得向已关闭的 StreamController 写入抛 Bad state，也不得发射事件
          inFlightCompleter.complete([NoteTag(id: 'late', name: '晚归标签')]);
          await pumpEventQueue();

          expect(emissions, isEmpty);

          // dispose 状态下启动快路径应在前置守卫直接返回，不触发任何 db.query
          var startupQueryCalled = false;
          DatabaseService.setTestDatabase(
            _FakeCategoriesDatabase(
              onQueryCategories: () async {
                startupQueryCalled = true;
                return const [];
              },
            ),
          );
          await service.ensureStartupSystemTagsAndPublishStreamForTesting();
          expect(startupQueryCalled, isFalse);
        }, (error, _) {
          uncaughtErrors.add(error);
        });

        expect(uncaughtErrors, isEmpty);
      } finally {
        service.dispose();
        DatabaseService.clearTestDatabase();
      }
    });

    test('refreshAllData keeps valid older snapshot when newer refresh fails',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('db_service_tags_fail_');
      final originalDbPath = await databaseFactory.getDatabasesPath();
      addTearDown(() async {
        DatabaseService.clearTestDatabase();
        await databaseFactory.setDatabasesPath(originalDbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await databaseFactory.setDatabasesPath(tempDir.path);
      DatabaseService.clearTestDatabase();

      final service = _ControllableTagsDatabaseService();
      try {
        await service.init();

        final initialCompleter = Completer<List<NoteTag>>();
        service.enqueueGetTags([initialCompleter.future]);
        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);
        initialCompleter.complete([NoteTag(id: 'init', name: '初始')]);
        await pumpEventQueue();
        final initialCount = emissions.length;

        final olderValid = Completer<List<NoteTag>>();
        final newerFail = Completer<List<NoteTag>>();
        service.enqueueGetTags([olderValid.future, newerFail.future]);

        service.refreshAllData();
        service.refreshAllData();

        newerFail.completeError(StateError('transient read failure'));
        await pumpEventQueue();
        expect(emissions.length, initialCount);

        olderValid.complete([NoteTag(id: 'valid-old', name: '有效标签')]);
        await pumpEventQueue();
        expect(emissions.length, initialCount + 1);
        expect(emissions.last.map((t) => t.id), ['valid-old']);
      } finally {
        service.dispose();
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }
    });

    test('refreshAllData skips empty emission when base getTags query throws',
        () async {
      final service = DatabaseService.forTesting();
      final fakeDb = _FakeCategoriesDatabase(
        onQueryCategories: () async => throw StateError('db locked'),
      );
      DatabaseService.setTestDatabase(fakeDb);
      try {
        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);

        service.refreshAllData();
        await pumpEventQueue();
        expect(emissions, isEmpty);

        // 对外 getTags() 仍保持吞错返回 [] 的兼容性契约。
        expect(await service.getTags(), isEmpty);
      } finally {
        service.dispose();
        DatabaseService.clearTestDatabase();
      }
    });

    test(
        'refreshAllData publishes empty list when getTags legitimately returns empty',
        () async {
      final service = DatabaseService.forTesting();
      final fakeDb = _FakeCategoriesDatabase(
        onQueryCategories: () async => const [],
      );
      DatabaseService.setTestDatabase(fakeDb);
      try {
        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);

        await pumpEventQueue();
        expect(emissions, hasLength(1));
        expect(emissions.single, isEmpty);

        service.refreshAllData();
        await pumpEventQueue();
        expect(emissions, hasLength(2));
        expect(emissions.last, isEmpty);
      } finally {
        service.dispose();
        DatabaseService.clearTestDatabase();
      }
    });

    test(
        'startup fast path does not discard concurrent refreshAllData snapshot',
        () async {
      final compliantRows = _buildCompliantCategoryRows();
      final startupQueryStarted = Completer<void>();
      final startupQueryCompleter = Completer<List<Map<String, dynamic>>>();
      final service = _ControllableTagsDatabaseService();
      final fakeDb = _FakeCategoriesDatabase(
        onQueryCategories: () {
          if (!startupQueryStarted.isCompleted) {
            startupQueryStarted.complete();
          }
          return startupQueryCompleter.future;
        },
      );
      DatabaseService.setTestDatabase(fakeDb);
      try {
        // 先放行 watchTags() 自身触发的首次刷新，避免它复用 startupQueryCompleter。
        service.enqueueGetTags([Future<List<NoteTag>>.value(const [])]);
        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);
        await pumpEventQueue();
        emissions.clear();

        // 启动快速路径先发起 categories 查询。
        final startupFuture =
            service.ensureStartupSystemTagsAndPublishStreamForTesting();
        await startupQueryStarted.future;

        // 并发写入触发的新刷新随后发起（即将返回 [A, B]）。
        final writeRefreshCompleter = Completer<List<NoteTag>>();
        service.enqueueGetTags([writeRefreshCompleter.future]);
        service.refreshAllData();

        // 启动快速路径先返回有效快照：在较新刷新尚未发布前允许先展示，
        // 且代次在查询前分配，绝不会误杀随后完成的较新刷新。
        startupQueryCompleter.complete(compliantRows);
        await startupFuture;
        await pumpEventQueue();
        expect(emissions.length, 1);
        expect(emissions.last.length, compliantRows.length);

        // 写入触发的新刷新随后完成：必须正常覆盖并发布 [A, B]。
        writeRefreshCompleter.complete([
          NoteTag(id: 'tag-a', name: 'A'),
          NoteTag(id: 'tag-b', name: 'B'),
        ]);
        await pumpEventQueue();
        expect(emissions.length, 2);
        expect(emissions.last.map((t) => t.id), ['tag-a', 'tag-b']);
      } finally {
        service.dispose();
        DatabaseService.clearTestDatabase();
      }
    });

    test(
        'startup fast path discards stale snapshot after newer refresh succeeds',
        () async {
      final compliantRows = _buildCompliantCategoryRows();
      final startupQueryStarted = Completer<void>();
      final startupQueryCompleter = Completer<List<Map<String, dynamic>>>();
      final service = _ControllableTagsDatabaseService();
      final fakeDb = _FakeCategoriesDatabase(
        onQueryCategories: () {
          if (!startupQueryStarted.isCompleted) {
            startupQueryStarted.complete();
          }
          return startupQueryCompleter.future;
        },
      );
      DatabaseService.setTestDatabase(fakeDb);
      try {
        service.enqueueGetTags([Future<List<NoteTag>>.value(const [])]);
        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);
        await pumpEventQueue();
        emissions.clear();

        // 启动快速路径先发起查询。
        final startupFuture =
            service.ensureStartupSystemTagsAndPublishStreamForTesting();
        await startupQueryStarted.future;

        // 并发新刷新先完成并成功发布 [A, B]。
        final writeRefreshCompleter = Completer<List<NoteTag>>();
        service.enqueueGetTags([writeRefreshCompleter.future]);
        service.refreshAllData();
        writeRefreshCompleter.complete([
          NoteTag(id: 'tag-a', name: 'A'),
          NoteTag(id: 'tag-b', name: 'B'),
        ]);
        await pumpEventQueue();
        expect(emissions.length, 1);
        expect(emissions.single.map((t) => t.id), ['tag-a', 'tag-b']);

        // 启动快速路径晚归：因为更新的刷新已成功发布，旧启动快照必须被丢弃。
        startupQueryCompleter.complete(compliantRows);
        await startupFuture;
        await pumpEventQueue();
        expect(emissions.length, 1);
        expect(emissions.single.map((t) => t.id), ['tag-a', 'tag-b']);
      } finally {
        service.dispose();
        DatabaseService.clearTestDatabase();
      }
    });

    test('startup fast path keeps valid snapshot when concurrent refresh fails',
        () async {
      final compliantRows = _buildCompliantCategoryRows();
      final startupQueryStarted = Completer<void>();
      final startupQueryCompleter = Completer<List<Map<String, dynamic>>>();
      final service = _ControllableTagsDatabaseService();
      final fakeDb = _FakeCategoriesDatabase(
        onQueryCategories: () {
          if (!startupQueryStarted.isCompleted) {
            startupQueryStarted.complete();
          }
          return startupQueryCompleter.future;
        },
      );
      DatabaseService.setTestDatabase(fakeDb);
      try {
        // 订阅者在启动查询在途时挂上 watchTags()，其触发的并发刷新随后失败。
        final startupFuture =
            service.ensureStartupSystemTagsAndPublishStreamForTesting();
        await startupQueryStarted.future;

        final failingRefreshCompleter = Completer<List<NoteTag>>();
        service.enqueueGetTags([failingRefreshCompleter.future]);
        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);
        await pumpEventQueue();

        failingRefreshCompleter
            .completeError(Exception('transient read error'));
        await pumpEventQueue();
        expect(emissions, isEmpty);

        // 并发刷新失败未发布任何结果，启动查询的有效快照必须正常送达订阅者。
        startupQueryCompleter.complete(compliantRows);
        await startupFuture;
        await pumpEventQueue();
        expect(emissions.length, 1);
        expect(emissions.single.length, compliantRows.length);
        expect(emissions.single.last.id, DatabaseService.hiddenTagId);
      } finally {
        service.dispose();
        DatabaseService.clearTestDatabase();
      }
    });

    test(
        'addTag, updateTag, and deleteTag interleaved with refreshAllData never revert to stale snapshots',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('db_service_tag_crud_race_');
      final originalDbPath = await databaseFactory.getDatabasesPath();
      addTearDown(() async {
        DatabaseService.clearTestDatabase();
        await databaseFactory.setDatabasesPath(originalDbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await databaseFactory.setDatabasesPath(tempDir.path);
      DatabaseService.clearTestDatabase();

      final service = _ControllableTagsDatabaseService();
      try {
        await service.init();

        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);
        await pumpEventQueue();
        emissions.clear();

        // 1. refreshAllData 与 addTag 并发交错：先发起的 refreshAllData 晚归不得覆盖 addTag 后的最新列表
        final staleBeforeAdd = Completer<List<NoteTag>>();
        service.enqueueGetTags([staleBeforeAdd.future]);
        service.refreshAllData();

        await service.addTag('交错新标签', iconName: '✨');
        await pumpEventQueue();
        final addedTag = emissions.last.singleWhere((t) => t.name == '交错新标签');

        staleBeforeAdd.complete([NoteTag(id: 'old-snap', name: '过时快照1')]);
        await pumpEventQueue();
        expect(emissions.last.any((t) => t.id == addedTag.id), isTrue);
        expect(emissions.last.any((t) => t.id == 'old-snap'), isFalse);

        // 2. refreshAllData 与 updateTag 并发交错
        final staleBeforeUpdate = Completer<List<NoteTag>>();
        service.enqueueGetTags([staleBeforeUpdate.future]);
        service.refreshAllData();

        await service.updateTag(addedTag.id, '交错已改名', iconName: '🔥');
        await pumpEventQueue();
        expect(
          emissions.last.any((t) => t.id == addedTag.id && t.name == '交错已改名'),
          isTrue,
        );

        staleBeforeUpdate.complete([addedTag]);
        await pumpEventQueue();
        expect(
          emissions.last.any((t) => t.id == addedTag.id && t.name == '交错已改名'),
          isTrue,
        );

        // 3. refreshAllData 与 deleteTag 并发交错
        final staleBeforeDelete = Completer<List<NoteTag>>();
        service.enqueueGetTags([staleBeforeDelete.future]);
        service.refreshAllData();

        await service.deleteTag(addedTag.id);
        await pumpEventQueue();
        expect(emissions.last.any((t) => t.id == addedTag.id), isFalse);

        staleBeforeDelete.complete([
          NoteTag(id: addedTag.id, name: '交错已改名', iconName: '🔥'),
        ]);
        await pumpEventQueue();
        expect(emissions.last.any((t) => t.id == addedTag.id), isFalse);
      } finally {
        service.dispose();
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }
    });

    test(
        'executeWithLock bounds lock-acquisition wait without releasing hung action lock',
        () async {
      final service = DatabaseService.forTesting()
        ..debugLockTimeout = const Duration(milliseconds: 60);
      addTearDown(service.dispose);

      final firstActionCompleter = Completer<String>();
      var actionCalls = 0;

      // 第一次操作卡住并触发调用方超时，但底层任务尚未结束，锁必须继续保留。
      final firstFuture =
          service.executeWithLockForTesting('addQuote_retry-1', () {
        actionCalls++;
        return firstActionCompleter.future;
      });
      await expectLater(firstFuture, throwsA(isA<TimeoutException>()));
      expect(actionCalls, 1);

      // 复用同一 ID 重试：等待锁必须在超时预算内中止，既不能无限阻塞，
      // 也不能绕过锁启动第二次 action 或提前释放第一次操作的锁。
      var secondActionStarted = false;
      final retryFuture =
          service.executeWithLockForTesting('addQuote_retry-1', () async {
        secondActionStarted = true;
        actionCalls++;
        return 'second';
      });
      await expectLater(
        retryFuture.timeout(const Duration(seconds: 2)),
        throwsA(isA<TimeoutException>()),
      );
      expect(secondActionStarted, isFalse);
      expect(actionCalls, 1);

      // 第一次底层操作真正结束后，锁自动释放，后续同 ID 重试可正常执行。
      firstActionCompleter.complete('first-done');
      await pumpEventQueue();

      final thirdResult = await service.executeWithLockForTesting(
        'addQuote_retry-1',
        () async {
          actionCalls++;
          return 'third-done';
        },
      );
      expect(thirdResult, 'third-done');
      expect(actionCalls, 2);
    });

    test(
        'reinitialize preserves incomplete lock entries so concurrent same-id operations cannot overlap',
        () async {
      final service = DatabaseService.forTesting()
        ..debugLockTimeout = const Duration(milliseconds: 60);
      addTearDown(service.dispose);

      final hungActionCompleter = Completer<String>();
      var actionCalls = 0;

      final firstFuture =
          service.executeWithLockForTesting('addQuote_reinit-1', () {
        actionCalls++;
        return hungActionCompleter.future;
      });
      await expectLater(firstFuture, throwsA(isA<TimeoutException>()));
      expect(actionCalls, 1);

      // 底层任务尚未结束时触发 dispose -> reinitialize，未完成的锁必须保留
      service.dispose();
      service.reinitialize();

      var overlappingActionStarted = false;
      final secondFuture =
          service.executeWithLockForTesting('addQuote_reinit-1', () async {
        overlappingActionStarted = true;
        actionCalls++;
        return 'overlap';
      });
      await expectLater(
        secondFuture.timeout(const Duration(seconds: 2)),
        throwsA(isA<TimeoutException>()),
      );
      expect(overlappingActionStarted, isFalse);
      expect(actionCalls, 1);

      // 原底层任务真正完成后，锁自动释放，新操作可正常进入
      hungActionCompleter.complete('hung-finished');
      await pumpEventQueue();

      final thirdResult = await service.executeWithLockForTesting(
        'addQuote_reinit-1',
        () async {
          actionCalls++;
          return 'recovered';
        },
      );
      expect(thirdResult, 'recovered');
      expect(actionCalls, 2);
    });

    test('addQuote with same ID is idempotent and replaces content and tags',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('db_service_add_idempotent_');
      final originalDbPath = await databaseFactory.getDatabasesPath();
      addTearDown(() async {
        DatabaseService.clearTestDatabase();
        await databaseFactory.setDatabasesPath(originalDbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await databaseFactory.setDatabasesPath(tempDir.path);
      DatabaseService.clearTestDatabase();

      final service = DatabaseService.forTesting();
      try {
        await service.init();
        await service.addTagWithId('tag-1', '标签一');
        await service.addTagWithId('tag-2', '标签二');

        const sharedId = 'draft-note-id-1';
        await service.addQuote(
          Quote(
            id: sharedId,
            content: '第一次内容',
            date: '2026-12-26T00:00:00.000Z',
            tagIds: const ['tag-1'],
          ),
        );
        await service.addQuote(
          Quote(
            id: sharedId,
            content: '重试修订后的内容',
            date: '2026-12-26T00:00:00.000Z',
            tagIds: const ['tag-2'],
          ),
        );

        final allQuotes = await service.getAllQuotes();
        expect(allQuotes.where((q) => q.id == sharedId).length, 1);
        final saved = await service.getQuoteById(sharedId);
        expect(saved, isNotNull);
        expect(saved!.content, '重试修订后的内容');
        expect(saved.tagIds, ['tag-2']);
      } finally {
        service.dispose();
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }
    });
  });
}

List<Map<String, dynamic>> _buildCompliantCategoryRows() => [
      for (final entry in [
        (DatabaseService.defaultTagIdHitokoto, '每日一言', 'format_quote'),
        (DatabaseService.defaultTagIdAnime, '动画', '🎬'),
        (DatabaseService.defaultTagIdComic, '漫画', '📚'),
        (DatabaseService.defaultTagIdGame, '游戏', '🎮'),
        (DatabaseService.defaultTagIdNovel, '文学', '📖'),
        (DatabaseService.defaultTagIdOriginal, '原创', '✨'),
        (DatabaseService.defaultTagIdInternet, '来自网络', '🌐'),
        (DatabaseService.defaultTagIdOther, '其他', '📦'),
        (DatabaseService.defaultTagIdMovie, '影视', '🎞️'),
        (DatabaseService.defaultTagIdPoem, '诗词', '🪶'),
        (DatabaseService.defaultTagIdMusic, '网易云', '🎧'),
        (DatabaseService.defaultTagIdPhilosophy, '哲学', '🤔'),
      ])
        {
          'id': entry.$1,
          'name': entry.$2,
          'is_default': 1,
          'icon_name': entry.$3,
        },
      {
        'id': DatabaseService.hiddenTagId,
        'name': '隐藏',
        'is_default': 1,
        'icon_name': DatabaseService.hiddenTagIconName,
      },
    ];

class _FakeCategoriesDatabase implements Database {
  _FakeCategoriesDatabase({required this.onQueryCategories});

  final Future<List<Map<String, dynamic>>> Function() onQueryCategories;

  @override
  bool get isOpen => true;

  @override
  Future<List<Map<String, dynamic>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) {
    if (table == 'categories') {
      return onQueryCategories();
    }
    return Future.value(const []);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ControllableTagsDatabaseService extends DatabaseService {
  _ControllableTagsDatabaseService() : super.forTesting();

  final List<Future<List<NoteTag>>> _queuedGetTags = <Future<List<NoteTag>>>[];

  void enqueueGetTags(Iterable<Future<List<NoteTag>>> futures) {
    _queuedGetTags.addAll(futures);
  }

  @override
  Future<List<NoteTag>> getTags() {
    if (_queuedGetTags.isNotEmpty) {
      return _queuedGetTags.removeAt(0);
    }
    return super.getTags();
  }
}
