import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/database/fts5_search_query.dart';
import 'package:thoughtecho/services/database_backup_service.dart';
import 'package:thoughtecho/services/database_health_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  tearDown(() {
    DatabaseService.clearTestDatabase();
  });

  Future<Database> openIsolatedMemoryDb() {
    return databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
  }

  Future<Set<String>> listNonAutoIndexNames(Database db) async {
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index' "
      "AND name NOT LIKE 'sqlite_autoindex_%'",
    );
    return rows.map((row) => row['name'] as String).toSet();
  }

  Future<Set<String>> listTriggerNames(Database db) async {
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'trigger'",
    );
    return rows.map((row) => row['name'] as String).toSet();
  }

  Future<List<String>> explainQueryPlan(
    Database db,
    String sql, [
    List<Object?>? args,
  ]) async {
    final rows = await db.rawQuery('EXPLAIN QUERY PLAN $sql', args);
    return rows.map((row) => row['detail'].toString()).toList(growable: false);
  }

  Future<void> createLegacyV24Database(
    Database db, {
    bool includeLegacyTagIds = false,
  }) async {
    final defs = DatabaseSchemaDefinitions();
    await db.execute(DatabaseSchemaDefinitions.categoriesTableSql);
    await db.execute('''
      CREATE TABLE quotes(
        id TEXT PRIMARY KEY,
        content TEXT NOT NULL,
        date TEXT NOT NULL,
        ${includeLegacyTagIds ? "tag_ids TEXT DEFAULT ''," : ''}
        source TEXT,
        source_author TEXT,
        source_work TEXT,
        ai_analysis TEXT,
        sentiment TEXT,
        keywords TEXT,
        summary TEXT,
        category_id TEXT DEFAULT '',
        color_hex TEXT,
        location TEXT,
        latitude REAL,
        longitude REAL,
        poi_name TEXT,
        weather TEXT,
        temperature TEXT,
        edit_source TEXT,
        delta_content TEXT,
        day_period TEXT,
        last_modified TEXT,
        favorite_count INTEGER DEFAULT 0,
        is_deleted INTEGER DEFAULT 0,
        deleted_at TEXT,
        ext_attributes TEXT
      )
    ''');
    await defs.ensureCurrentIndexes(db);
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_quotes_content_fts ON quotes(content)',
    );
    await defs.ensureQuoteTagsTable(db);
    await defs.ensureQuoteTombstonesTable(db);
    await defs.ensureMediaReferencesTable(db);
  }

  group('Schema v25 迁移与 FTS5 trigram 索引', () {
    test('全新建库包含 quotes_fts 与三类触发器，且不创建 idx_quotes_content_fts', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);
      await manager.validateSchema(db);

      final indexes = await listNonAutoIndexNames(db);
      expect(indexes, isNot(contains('idx_quotes_content_fts')));

      final triggers = await listTriggerNames(db);
      expect(
        triggers,
        containsAll(DatabaseSchemaDefinitions.requiredTriggerNames),
      );

      final ftsCheck = await db.rawQuery(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'quotes_fts'",
      );
      expect(ftsCheck, hasLength(1));
      expect(ftsCheck.first['sql'] as String, contains("tokenize='trigram'"));
    });

    test('从 v24 升级至 v25 移除 idx_quotes_content_fts、构建存量 FTS5 并可立即检索', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await createLegacyV24Database(db);
      await db.insert('quotes', <String, Object?>{
        'id': 'q-legacy-1',
        'content': '晨雾中的海边散步日记',
        'date': '2026-10-01T08:00:00.000Z',
        'source': '随笔集',
        'source_author': '林清',
        'source_work': '微光手记',
      });
      expect(
        await listNonAutoIndexNames(db),
        contains('idx_quotes_content_fts'),
      );

      final manager = DatabaseSchemaManager();
      await manager.upgradeDatabase(
        db,
        24,
        DatabaseSchemaManager.schemaVersion,
      );
      await manager.validateSchema(db);

      expect(
        await listNonAutoIndexNames(db),
        isNot(contains('idx_quotes_content_fts')),
      );
      expect(
        await listTriggerNames(db),
        containsAll(DatabaseSchemaDefinitions.requiredTriggerNames),
      );

      final ftsHits = await db.rawQuery(
        'SELECT rowid FROM quotes_fts WHERE quotes_fts MATCH ?',
        <Object?>['"海边散步"'],
      );
      expect(ftsHits, hasLength(1));

      await db.execute(
        "INSERT INTO quotes_fts(quotes_fts) VALUES('integrity-check')",
      );
    });

    test('含遗留 tag_ids 列的旧库升级并清理重建表后，触发器与 FTS5 索引完整一致', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await createLegacyV24Database(db, includeLegacyTagIds: true);
      await db.insert('categories', <String, Object?>{
        'id': 'tag-1',
        'name': '随想',
        'is_default': 0,
      });
      await db.insert('quotes', <String, Object?>{
        'id': 'q-tag-legacy',
        'content': '遗留列清理前的旧笔记内容',
        'date': '2026-10-02T09:00:00.000Z',
        'tag_ids': 'tag-1',
        'source_work': '旧笔记本',
      });

      final manager = DatabaseSchemaManager();
      await manager.upgradeDatabase(
        db,
        24,
        DatabaseSchemaManager.schemaVersion,
      );
      await manager.cleanupLegacyTagIdsColumn(db);
      await manager.validateSchema(db);

      final columns =
          await DatabaseSchemaDefinitions().columnNames(db, 'quotes');
      expect(columns, isNot(contains('tag_ids')));
      expect(
        await listTriggerNames(db),
        containsAll(DatabaseSchemaDefinitions.requiredTriggerNames),
      );

      final hitsBefore = await db.rawQuery(
        'SELECT rowid FROM quotes_fts WHERE quotes_fts MATCH ?',
        <Object?>['"旧笔记内容"'],
      );
      expect(hitsBefore, hasLength(1));

      // 验证重建后的触发器仍能自动同步新写入
      await db.insert('quotes', <String, Object?>{
        'id': 'q-after-rebuild',
        'content': '重建后的全新记录内容',
        'date': '2026-10-03T09:00:00.000Z',
      });
      final hitsAfter = await db.rawQuery(
        'SELECT rowid FROM quotes_fts WHERE quotes_fts MATCH ?',
        <Object?>['"全新记录"'],
      );
      expect(hitsAfter, hasLength(1));

      await db.execute(
        "INSERT INTO quotes_fts(quotes_fts) VALUES('integrity-check')",
      );
    });

    test('SchemaRepairAdapter 可自动修复缺失的 quotes_fts 或触发器并重建索引', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);
      await db.insert('quotes', <String, Object?>{
        'id': 'q-repair-1',
        'content': '需要自愈重建索引的笔记',
        'date': '2026-10-04T09:00:00.000Z',
      });

      await db.execute('DROP TRIGGER quotes_fts_au');
      await db.execute('DROP TABLE quotes_fts');

      await manager.checkAndFixDatabaseStructure(db);
      await manager.validateSchema(db);

      final hits = await db.rawQuery(
        'SELECT rowid FROM quotes_fts WHERE quotes_fts MATCH ?',
        <Object?>['"自愈重建"'],
      );
      expect(hits, hasLength(1));
    });
  });

  group('检索语义等价性、触发器同步与 EXPLAIN QUERY PLAN', () {
    late Database db;
    late DatabaseService dbService;

    setUp(() async {
      db = await openIsolatedMemoryDb();
      final manager = DatabaseSchemaManager();
      await manager.createTables(db);
      DatabaseService.setTestDatabase(db);
      dbService = DatabaseService();

      await db.insert('categories', <String, Object?>{
        'id': 'system_hidden_tag',
        'name': '隐藏',
        'is_default': 1,
      });

      final seedQuotes = <Map<String, Object?>>[
        <String, Object?>{
          'id': 'q1',
          'content': '今天在湖畔散步，记录 Flutter FTS5 检索优化',
          'date': '2026-11-01T10:00:00.000Z',
          'source': '开发笔记',
          'source_author': '作者甲',
          'source_work': '系统架构手记',
          'favorite_count': 3,
          'is_deleted': 0,
        },
        <String, Object?>{
          'id': 'q2',
          'content':
              '引用测试：他说 "keep_calm 100% ready" 并且包含路径 media/images/photo_2026_01.jpg',
          'date': '2026-11-02T10:00:00.000Z',
          'source': null,
          'source_author': 'Alice',
          'source_work': 'Engineering Diary',
          'favorite_count': 5,
          'is_deleted': 0,
        },
        <String, Object?>{
          'id': 'q3-deleted',
          'content': '回收站里的附件引用 media/images/photo_2026_01.jpg 与湖畔散步',
          'date': '2026-11-03T10:00:00.000Z',
          'favorite_count': 1,
          'is_deleted': 1,
          'deleted_at': '2026-11-04T10:00:00.000Z',
        },
        <String, Object?>{
          'id': 'q4-hidden',
          'content': '私密湖畔散步记录，不应暴露在默认列表中',
          'date': '2026-11-04T10:00:00.000Z',
          'favorite_count': 10,
          'is_deleted': 0,
        },
      ];
      for (final row in seedQuotes) {
        await db.insert('quotes', row);
      }
      await db.insert('quote_tags', <String, Object?>{
        'quote_id': 'q4-hidden',
        'tag_id': 'system_hidden_tag',
      });
    });

    tearDown(() async {
      await db.close();
    });

    test('覆盖 3+ 中英文、1/2 字短词、大小写、双引号/%/_、跨列、隐藏标签、软删除与排序语义等价', () async {
      // 3+ 字中文（排除已删与隐藏）
      final zh3 = await dbService.getUserQuotes(searchQuery: '湖畔散步');
      expect(zh3.map((q) => q.id), equals(<String>['q1']));
      expect(await dbService.getQuotesCount(searchQuery: '湖畔散步'), equals(1));

      // 包含隐藏标签时可见
      final zh3WithHidden = await dbService.getUserQuotes(
        searchQuery: '湖畔散步',
        excludeHiddenNotes: false,
      );
      expect(
          zh3WithHidden.map((q) => q.id), equals(<String>['q4-hidden', 'q1']));

      // 1 字与 2 字中文短词自动回退
      final zh1 = await dbService.getUserQuotes(searchQuery: '湖');
      expect(zh1.map((q) => q.id), equals(<String>['q1']));
      final zh2 = await dbService.getUserQuotes(searchQuery: '散步');
      expect(zh2.map((q) => q.id), equals(<String>['q1']));

      // 大小写混合英文
      final enMixed =
          await dbService.getUserQuotes(searchQuery: 'flutter fts5');
      expect(enMixed.map((q) => q.id), equals(<String>['q1']));

      // 含双引号、% 与 _ 的特殊字符检索
      final quoted =
          await dbService.getUserQuotes(searchQuery: '"keep_calm 100%');
      expect(quoted.map((q) => q.id), equals(<String>['q2']));

      // 跨列匹配：source_work / source_author / source
      final byWork = await dbService.getUserQuotes(searchQuery: '系统架构手记');
      expect(byWork.map((q) => q.id), equals(<String>['q1']));
      final byAuthor = await dbService.getUserQuotes(searchQuery: 'Alice');
      expect(byAuthor.map((q) => q.id), equals(<String>['q2']));

      // 媒体路径安全复核：includeDeleted: false vs true
      final activeMediaIds = await dbService.searchQuoteIdsByContent(
        'media/images/photo_2026_01.jpg',
        includeDeleted: false,
      );
      expect(activeMediaIds, equals(<String>['q2']));
      final allMediaIds = await dbService.searchQuoteIdsByContent(
        'media/images/photo_2026_01.jpg',
        includeDeleted: true,
      );
      expect(allMediaIds, equals(<String>['q3-deleted', 'q2']));

      // 动态排序保持一致
      final byFav = await dbService.getUserQuotes(
        searchQuery: '2026',
        includeDeleted: true,
        orderBy: 'favorite_count DESC',
      );
      expect(byFav.map((q) => q.id), equals(<String>['q2', 'q3-deleted']));
    });

    test('新增、编辑、软删恢复与物理删除实时同步 FTS5 索引', () async {
      await db.insert('quotes', <String, Object?>{
        'id': 'q-live',
        'content': '初始全文检索测试段落',
        'date': '2026-11-05T10:00:00.000Z',
        'is_deleted': 0,
      });
      expect(
        (await dbService.getUserQuotes(searchQuery: '初始全文')).map((q) => q.id),
        equals(<String>['q-live']),
      );

      // 更新正文后旧词消失、新词命中
      await db.update(
        'quotes',
        <String, Object?>{'content': '修改后的星辰大海段落'},
        where: 'id = ?',
        whereArgs: <Object?>['q-live'],
      );
      expect(
        await dbService.getUserQuotes(searchQuery: '初始全文'),
        isEmpty,
      );
      expect(
        (await dbService.getUserQuotes(searchQuery: '星辰大海')).map((q) => q.id),
        equals(<String>['q-live']),
      );

      // 软删除与恢复
      await db.update(
        'quotes',
        <String, Object?>{
          'is_deleted': 1,
          'deleted_at': '2026-11-06T00:00:00.000Z'
        },
        where: 'id = ?',
        whereArgs: <Object?>['q-live'],
      );
      expect(await dbService.getUserQuotes(searchQuery: '星辰大海'), isEmpty);
      expect(
        await dbService.searchQuoteIdsByContent('星辰大海', includeDeleted: true),
        equals(<String>['q-live']),
      );

      await db.update(
        'quotes',
        <String, Object?>{'is_deleted': 0, 'deleted_at': null},
        where: 'id = ?',
        whereArgs: <Object?>['q-live'],
      );
      expect(
        (await dbService.getUserQuotes(searchQuery: '星辰大海')).map((q) => q.id),
        equals(<String>['q-live']),
      );

      // 物理删除后索引同步清除且 integrity-check 通过
      await db
          .delete('quotes', where: 'id = ?', whereArgs: <Object?>['q-live']);
      expect(
        await dbService.searchQuoteIdsByContent('星辰大海', includeDeleted: true),
        isEmpty,
      );
      await db.execute(
        "INSERT INTO quotes_fts(quotes_fts) VALUES('integrity-check')",
      );
    });

    test('EXPLAIN QUERY PLAN 验证 >= 3 字符检索命中 quotes_fts 虚拟表索引', () async {
      final ftsMatch = Fts5SearchQuery.buildMatchExpression('湖畔散步');
      final multiColPlan = await explainQueryPlan(
        db,
        '''
        SELECT q.id FROM quotes q
        WHERE q.rowid IN (SELECT rowid FROM quotes_fts WHERE quotes_fts MATCH ?)
          AND (q.content LIKE ? OR (q.source LIKE ? OR q.source_author LIKE ? OR q.source_work LIKE ?))
          AND (q.is_deleted = 0 OR q.is_deleted IS NULL)
        ORDER BY q.date DESC
        LIMIT 20
        ''',
        <Object?>[ftsMatch, '%湖畔散步%', '%湖畔散步%', '%湖畔散步%', '%湖畔散步%'],
      );
      expect(
        multiColPlan.any(
          (line) =>
              line.contains('quotes_fts') &&
              line.contains('VIRTUAL TABLE INDEX'),
        ),
        isTrue,
        reason: '期望命中 quotes_fts 虚拟表索引，实际计划: $multiColPlan',
      );
      expect(
        multiColPlan.any(
          (line) =>
              line.contains('SEARCH q USING INTEGER PRIMARY KEY (rowid=?)'),
        ),
        isTrue,
        reason: '主表应通过 rowid 主键回表，实际计划: $multiColPlan',
      );
      expect(
        multiColPlan.any((line) => RegExp(r'\bSCAN q\b').hasMatch(line)),
        isFalse,
        reason: '不应再对主表 quotes 执行全表扫描，实际计划: $multiColPlan',
      );

      final mediaFts = Fts5SearchQuery.buildMatchExpression(
        'media/images/photo_2026_01.jpg',
        column: 'content',
      );
      final mediaPlan = await explainQueryPlan(
        db,
        '''
        SELECT id FROM quotes
        WHERE rowid IN (SELECT rowid FROM quotes_fts WHERE quotes_fts MATCH ?)
          AND content LIKE ?
        ORDER BY date DESC, id DESC
        ''',
        <Object?>[mediaFts, '%media/images/photo_2026_01.jpg%'],
      );
      expect(
        mediaPlan.any(
          (line) =>
              line.contains('quotes_fts') &&
              line.contains('VIRTUAL TABLE INDEX'),
        ),
        isTrue,
        reason: '媒体路径复核应命中 quotes_fts 虚拟表索引，实际计划: $mediaPlan',
      );
    });

    test('无 quotes_fts 的最小测试库自动回退 LIKE 不报错', () async {
      final minimalDb = await openIsolatedMemoryDb();
      addTearDown(() async => minimalDb.close());
      await minimalDb
          .execute(DatabaseSchemaDefinitions().quotesTableSql('quotes'));
      await minimalDb.execute(DatabaseSchemaDefinitions.quoteTagsTableSql);
      await minimalDb.insert('quotes', <String, Object?>{
        'id': 'q-min',
        'content': '最小测试库中的长关键词检索',
        'date': '2026-11-01T10:00:00.000Z',
        'is_deleted': 0,
      });

      DatabaseService.setTestDatabase(minimalDb);
      final quotes = await dbService.getUserQuotes(searchQuery: '长关键词');
      expect(quotes.map((Quote q) => q.id), equals(<String>['q-min']));
      final ids = await dbService.searchQuoteIdsByContent('长关键词');
      expect(ids, equals(<String>['q-min']));
    });
  });

  group('VACUUM 维护一致性与只读后台连接并发安全', () {
    test('VACUUM + REINDEX 维护后重建 quotes_fts 保持 rowid 一致且不破坏检索', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('fts5_vacuum_maintenance_');
      addTearDown(() async => tempDir.delete(recursive: true));
      final dbPath = p.join(tempDir.path, 'thoughtecho.db');

      final db = await databaseFactory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: DatabaseSchemaManager.schemaVersion,
          singleInstance: false,
          onCreate: (db, _) async {
            await DatabaseSchemaManager().createTables(db);
          },
        ),
      );
      addTearDown(() async => db.close());

      for (var i = 0; i < 20; i++) {
        await db.insert('quotes', <String, Object?>{
          'id': 'q-vac-$i',
          'content': '维护测试记录编号_${i.toString().padLeft(3, '0')}',
          'date': '2026-11-${(i + 1).toString().padLeft(2, '0')}T10:00:00.000Z',
          'is_deleted': 0,
        });
      }
      // 制造 rowid 空洞以促使 VACUUM 重排隐式 rowid
      await db.delete(
        'quotes',
        where: 'id IN (?, ?, ?, ?, ?)',
        whereArgs: <Object?>[
          'q-vac-0',
          'q-vac-2',
          'q-vac-4',
          'q-vac-6',
          'q-vac-8',
        ],
      );

      final healthService = DatabaseHealthService();
      final result = await healthService.performDatabaseMaintenance(db);
      expect(result['success'], isTrue);

      await db.execute(
        "INSERT INTO quotes_fts(quotes_fts) VALUES('integrity-check')",
      );

      DatabaseService.setTestDatabase(db);
      final found = await DatabaseService().searchQuoteIdsByContent('编号_015');
      expect(found, equals(<String>['q-vac-15']));
      final deletedFound =
          await DatabaseService().searchQuoteIdsByContent('编号_002');
      expect(deletedFound, isEmpty);
    });

    test('只读后台连接可与主读写连接并发执行 FTS5 检索且优化护栏不写库', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('fts5_readonly_bg_');
      addTearDown(() async => tempDir.delete(recursive: true));
      final dbPath = p.join(tempDir.path, 'thoughtecho.db');

      final rwDb = await databaseFactory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: DatabaseSchemaManager.schemaVersion,
          singleInstance: false,
          onCreate: (db, _) async {
            await DatabaseSchemaManager().createTables(db);
          },
          onOpen: (db) async {
            await DatabaseSchemaManager().configureDatabasePragmas(db);
          },
        ),
      );
      addTearDown(() async => rwDb.close());

      await rwDb.insert('quotes', <String, Object?>{
        'id': 'q-bg-1',
        'content': '后台推送只读连接并发检索验证',
        'date': '2026-11-10T10:00:00.000Z',
        'is_deleted': 0,
      });

      final roDb = await databaseFactory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          readOnly: true,
          singleInstance: false,
          onOpen: (db) async {
            await db.rawQuery('PRAGMA foreign_keys = ON');
            await db.rawQuery('PRAGMA busy_timeout = 5000');
            await db.rawQuery('PRAGMA query_only = ON');
          },
        ),
      );
      addTearDown(() async => roDb.close());

      // 只读连接命中 FTS5 正常返回
      final roHits = await roDb.rawQuery(
        '''
        SELECT id FROM quotes
        WHERE rowid IN (SELECT rowid FROM quotes_fts WHERE quotes_fts MATCH ?)
          AND content LIKE ?
        ''',
        <Object?>['"并发检索"', '%并发检索%'],
      );
      expect(roHits.map((r) => r['id']), equals(<Object?>['q-bg-1']));

      // 只读连接护栏：runBoundedQueryPlannerOptimize 必须安全跳过而不抛错
      final healthService = DatabaseHealthService();
      expect(
        await healthService.runBoundedQueryPlannerOptimize(
          roDb,
          isReadOnlyConnection: true,
        ),
        isFalse,
      );
      expect(
        await healthService.runBoundedQueryPlannerOptimize(
          roDb,
          isReadOnlyConnection: false,
        ),
        isFalse,
      );
    });

    test('缺失 FTS5 同步触发器修复时必须重建 quotes_fts 索引，确保缺失期间的更新可被检索', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);
      DatabaseService.setTestDatabase(db);

      await db.insert('quotes', <String, Object?>{
        'id': 'q-stale-trigger',
        'content': '原始触发器测试内容',
        'date': '2026-11-12T10:00:00.000Z',
        'is_deleted': 0,
      });

      // 模拟 quotes_fts_au 缺失期间发生正文更新（此时 quotes_fts 虚拟表仍存在）
      await db.execute('DROP TRIGGER quotes_fts_au');
      await db.update(
        'quotes',
        <String, Object?>{'content': '触发器缺失期间改写后的全新关键词'},
        where: 'id = ?',
        whereArgs: <Object?>['q-stale-trigger'],
      );

      // 修复前：quotes_fts 未同步新内容
      final beforeRepair =
          await DatabaseService().getUserQuotes(searchQuery: '全新关键词');
      expect(beforeRepair, isEmpty);

      // 执行结构修复：应补建缺失触发器并自动 rebuild quotes_fts
      await manager.checkAndFixDatabaseStructure(db);

      final triggers = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name = 'quotes_fts_au'",
      );
      expect(triggers, hasLength(1));

      final afterRepair =
          await DatabaseService().getUserQuotes(searchQuery: '全新关键词');
      expect(afterRepair.map((q) => q.id), equals(<String>['q-stale-trigger']));

      // 旧词条已从 quotes_fts 清除且 integrity-check 通过
      final oldFtsHits = await db.rawQuery(
        'SELECT rowid FROM quotes_fts WHERE quotes_fts MATCH ?',
        <Object?>['"原始触发"'],
      );
      expect(oldFtsHits, isEmpty);
      await db.execute(
        "INSERT INTO quotes_fts(quotes_fts) VALUES('integrity-check')",
      );
    });

    test('addQuote 与增量导入覆盖已有 ID 时不会在 quotes_fts 遗留旧词条且通过 integrity-check',
        () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await DatabaseSchemaManager().createTables(db);
      final dbService = DatabaseService();
      DatabaseService.setTestDatabase(db);

      // 1. addQuote 覆盖已有 ID
      await dbService.addQuote(
        Quote(
          id: 'q-overwrite-1',
          content: '第一版独有词条alpha_old_token',
          date: '2026-11-12T10:00:00.000Z',
        ),
      );
      await dbService.addQuote(
        Quote(
          id: 'q-overwrite-1',
          content: '第二版独有词条beta_new_token',
          date: '2026-11-12T10:05:00.000Z',
        ),
      );

      final oldTokenDirectFts = await db.rawQuery(
        'SELECT rowid FROM quotes_fts WHERE quotes_fts MATCH ?',
        <Object?>['"alpha_old_token"'],
      );
      expect(oldTokenDirectFts, isEmpty);

      final newTokenHits =
          await dbService.getUserQuotes(searchQuery: 'beta_new_token');
      expect(newTokenHits.map((q) => q.id), equals(<String>['q-overwrite-1']));

      await db.execute(
        "INSERT INTO quotes_fts(quotes_fts) VALUES('integrity-check')",
      );

      // 2. importDataFromMap(clearExisting: false) 覆盖已有 ID
      final backupService = DatabaseBackupService();
      await backupService.importDataFromMap(
        db,
        <String, dynamic>{
          'categories': <Map<String, dynamic>>[],
          'quotes': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'q-overwrite-1',
              'content': '第三版增量导入词条gamma_imported_token',
              'date': '2026-11-12T10:10:00.000Z',
            },
          ],
        },
        clearExisting: false,
      );

      final secondTokenDirectFts = await db.rawQuery(
        'SELECT rowid FROM quotes_fts WHERE quotes_fts MATCH ?',
        <Object?>['"beta_new_token"'],
      );
      expect(secondTokenDirectFts, isEmpty);

      final importedHits =
          await dbService.getUserQuotes(searchQuery: 'gamma_imported_token');
      expect(importedHits.map((q) => q.id), equals(<String>['q-overwrite-1']));

      await db.execute(
        "INSERT INTO quotes_fts(quotes_fts) VALUES('integrity-check')",
      );
    });
  });
}
