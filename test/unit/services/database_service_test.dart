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
        // 未初始化时调用 refreshAllData 不应抛错或误建连。
        expect(() => service.refreshAllData(), returnsNormally);

        await service.init();
        expect(service.isInitialized, isTrue);

        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);

        // 等待 watchTags() 首次推送。
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(emissions, isNotEmpty);
        final initialCount = emissions.length;

        // 模拟外部同步/恢复直接写入 categories 后仅调用 refreshAllData()。
        await service.database.insert('categories', <String, Object?>{
          'id': 'synced-tag-1',
          'name': '同步标签',
          'is_default': 0,
        });

        service.refreshAllData();

        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (emissions.length <= initialCount &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(emissions.length, greaterThan(initialCount));
        expect(
          emissions.last.any((tag) => tag.id == 'synced-tag-1'),
          isTrue,
        );

        // 验证删除同样会同步推送，避免弹窗保留已删除标签缓存。
        final countBeforeDelete = emissions.length;
        await service.database.delete(
          'categories',
          where: 'id = ?',
          whereArgs: ['synced-tag-1'],
        );
        service.refreshAllData();

        final deleteDeadline = DateTime.now().add(const Duration(seconds: 3));
        while (emissions.length <= countBeforeDelete &&
            DateTime.now().isBefore(deleteDeadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(emissions.length, greaterThan(countBeforeDelete));
        expect(
          emissions.last.any((tag) => tag.id == 'synced-tag-1'),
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

        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);

        // 先放行 watchTags() 自身触发的首次刷新。
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final initialCount = emissions.length;

        final staleCompleter = Completer<List<NoteTag>>();
        final freshCompleter = Completer<List<NoteTag>>();
        service.nextGetTags = [staleCompleter.future, freshCompleter.future];

        service.refreshAllData();
        service.refreshAllData();

        freshCompleter.complete([NoteTag(id: 'fresh', name: '新标签')]);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(emissions.length, initialCount + 1);
        expect(emissions.last.map((t) => t.id), ['fresh']);

        // 较早发起的旧快照晚归，必须被丢弃而不能覆盖新标签。
        staleCompleter.complete([NoteTag(id: 'stale', name: '旧标签')]);
        await Future<void>.delayed(const Duration(milliseconds: 30));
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

        final oldEmissions = <List<NoteTag>>[];
        final oldSub = service.watchTags().listen(oldEmissions.add);
        addTearDown(oldSub.cancel);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final countBeforeDispose = oldEmissions.length;

        final inFlightCompleter = Completer<List<NoteTag>>();
        service.nextGetTags = [inFlightCompleter.future];
        service.refreshAllData();

        service.dispose();
        service.reinitialize();

        final newEmissions = <List<NoteTag>>[];
        final newSub = service.watchTags().listen(newEmissions.add);
        addTearDown(newSub.cancel);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        inFlightCompleter.complete([NoteTag(id: 'ghost', name: '过期快照')]);
        await Future<void>.delayed(const Duration(milliseconds: 30));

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

        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final initialCount = emissions.length;

        final olderValid = Completer<List<NoteTag>>();
        final newerFail = Completer<List<NoteTag>>();
        service.nextGetTags = [olderValid.future, newerFail.future];

        service.refreshAllData();
        service.refreshAllData();

        newerFail.completeError(StateError('transient read failure'));
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(emissions.length, initialCount);

        olderValid.complete([NoteTag(id: 'valid-old', name: '有效标签')]);
        await Future<void>.delayed(const Duration(milliseconds: 30));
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
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(emissions, isEmpty);

        // 对外 getTags() 仍保持吞错返回 [] 的兼容性契约。
        expect(await service.getTags(), isEmpty);
      } finally {
        service.dispose();
        DatabaseService.clearTestDatabase();
      }
    });

    test(
        'startup fast path does not discard concurrent refreshAllData snapshot',
        () async {
      final compliantRows = _buildCompliantCategoryRows();
      final startupQueryCompleter = Completer<List<Map<String, dynamic>>>();
      final service = _ControllableTagsDatabaseService();
      final fakeDb = _FakeCategoriesDatabase(
        onQueryCategories: () => startupQueryCompleter.future,
      );
      DatabaseService.setTestDatabase(fakeDb);
      try {
        // 先放行 watchTags() 自身触发的首次刷新，避免它复用 startupQueryCompleter。
        service.nextGetTags = [Future<List<NoteTag>>.value(const [])];
        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        emissions.clear();

        // 启动快速路径先发起 categories 查询。
        final startupFuture =
            service.ensureStartupSystemTagsAndPublishStreamForTesting();
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // 并发写入触发的新刷新随后发起（即将返回 [A, B]）。
        final writeRefreshCompleter = Completer<List<NoteTag>>();
        service.nextGetTags = [
          Future<List<NoteTag>>.value(const []),
          writeRefreshCompleter.future,
        ];
        service.refreshAllData();

        // 启动快速路径先返回有效快照：在较新刷新尚未发布前允许先展示，
        // 且代次在查询前分配，绝不会误杀随后完成的较新刷新。
        startupQueryCompleter.complete(compliantRows);
        await startupFuture;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(emissions.length, 1);
        expect(emissions.last.length, compliantRows.length);

        // 写入触发的新刷新随后完成：必须正常覆盖并发布 [A, B]。
        writeRefreshCompleter.complete([
          NoteTag(id: 'tag-a', name: 'A'),
          NoteTag(id: 'tag-b', name: 'B'),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 30));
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
      final startupQueryCompleter = Completer<List<Map<String, dynamic>>>();
      final service = _ControllableTagsDatabaseService();
      final fakeDb = _FakeCategoriesDatabase(
        onQueryCategories: () => startupQueryCompleter.future,
      );
      DatabaseService.setTestDatabase(fakeDb);
      try {
        service.nextGetTags = [Future<List<NoteTag>>.value(const [])];
        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        emissions.clear();

        // 启动快速路径先发起查询。
        final startupFuture =
            service.ensureStartupSystemTagsAndPublishStreamForTesting();
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // 并发新刷新先完成并成功发布 [A, B]。
        final writeRefreshCompleter = Completer<List<NoteTag>>();
        service.nextGetTags = [
          Future<List<NoteTag>>.value(const []),
          writeRefreshCompleter.future,
        ];
        service.refreshAllData();
        writeRefreshCompleter.complete([
          NoteTag(id: 'tag-a', name: 'A'),
          NoteTag(id: 'tag-b', name: 'B'),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(emissions.length, 1);
        expect(emissions.single.map((t) => t.id), ['tag-a', 'tag-b']);

        // 启动快速路径晚归：因为更新的刷新已成功发布，旧启动快照必须被丢弃。
        startupQueryCompleter.complete(compliantRows);
        await startupFuture;
        await Future<void>.delayed(const Duration(milliseconds: 20));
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
      final startupQueryCompleter = Completer<List<Map<String, dynamic>>>();
      final service = _ControllableTagsDatabaseService();
      final fakeDb = _FakeCategoriesDatabase(
        onQueryCategories: () => startupQueryCompleter.future,
      );
      DatabaseService.setTestDatabase(fakeDb);
      try {
        // 订阅者在启动查询在途时挂上 watchTags()，其触发的并发刷新随后失败。
        final startupFuture =
            service.ensureStartupSystemTagsAndPublishStreamForTesting();
        await Future<void>.delayed(const Duration(milliseconds: 10));

        final failingRefreshCompleter = Completer<List<NoteTag>>();
        service.nextGetTags = [failingRefreshCompleter.future];
        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        failingRefreshCompleter
            .completeError(Exception('transient read error'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(emissions, isEmpty);

        // 并发刷新失败未发布任何结果，启动查询的有效快照必须正常送达订阅者。
        startupQueryCompleter.complete(compliantRows);
        await startupFuture;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(emissions.length, 1);
        expect(emissions.single.length, compliantRows.length);
        expect(emissions.single.last.id, DatabaseService.hiddenTagId);
      } finally {
        service.dispose();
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
      await Future<void>.delayed(const Duration(milliseconds: 20));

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

  List<Future<List<NoteTag>>> nextGetTags = const [];
  int _index = 0;

  @override
  Future<List<NoteTag>> getTags() {
    if (_index < nextGetTags.length) {
      return nextGetTags[_index++];
    }
    return super.getTags();
  }
}
