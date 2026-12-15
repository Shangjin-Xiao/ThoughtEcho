import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/database_health_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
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

  /// 构造包含遗留 idx_quotes_is_deleted 的旧版 v23 数据库（具备 sentiment 部分索引，无回收站部分索引）
  Future<void> createLegacyV23Database(Database db) async {
    await db.execute(DatabaseSchemaDefinitions.categoriesTableSql);
    final definitions = DatabaseSchemaDefinitions();
    await db.execute(definitions.quotesTableSql('quotes'));
    await definitions.ensureCurrentIndexes(db);
    await definitions.ensureQuoteTagsTable(db);
    await definitions.ensureQuoteTombstonesTable(db);
    await definitions.ensureMediaReferencesTable(db);

    // 还原为 v23 索引状态：移除 v24 部分索引，建回 v20~v23 的低选择性单列布尔索引
    await db.execute('DROP INDEX IF EXISTS idx_quotes_trash_deleted_at');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_quotes_is_deleted ON quotes(is_deleted)',
    );
  }

  /// 构造包含遗留 idx_quotes_is_deleted 且不含 ext_attributes 与 sentiment 部分索引的旧版 v21 数据库
  Future<void> createLegacyV21Database(Database db) async {
    await db.execute(DatabaseSchemaDefinitions.categoriesTableSql);
    await db.execute('''
      CREATE TABLE quotes(
        id TEXT PRIMARY KEY,
        content TEXT NOT NULL,
        date TEXT NOT NULL,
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
        deleted_at TEXT
      )
    ''');
    final definitions = DatabaseSchemaDefinitions();
    await definitions.ensureCurrentIndexes(db);
    await definitions.ensureQuoteTagsTable(db);
    await definitions.ensureQuoteTombstonesTable(db);
    await definitions.ensureMediaReferencesTable(db);

    await db.execute('DROP INDEX IF EXISTS idx_quotes_sentiment_nonempty');
    await db.execute('DROP INDEX IF EXISTS idx_quotes_trash_deleted_at');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_quotes_is_deleted ON quotes(is_deleted)',
    );
  }

  Future<void> seedRealisticDataset(Database db, {int total = 1000}) async {
    await db.insert('categories', {
      'id': 'tag-1',
      'name': 'MockTag1',
      'is_default': 0,
    });
    await db.insert('categories', {
      'id': 'tag-2',
      'name': 'MockTag2',
      'is_default': 0,
    });
    await db.insert('categories', {
      'id': 'system_hidden_tag',
      'name': 'Hidden',
      'is_default': 1,
    });

    final batch = db.batch();
    final trashCount = (total * 0.02).round().clamp(20, total);
    for (var i = 0; i < total; i++) {
      final id = 'q-${i.toString().padLeft(5, '0')}';
      final isDeleted = i < trashCount ? 1 : 0;
      final deletedAt = isDeleted == 1
          ? '2026-12-01T${(i ~/ 60).toString().padLeft(2, '0')}:${(i % 60).toString().padLeft(2, '0')}:00.000Z'
          : null;
      final month = (i % 12) + 1;
      final day = (i % 28) + 1;
      final date =
          '2026-${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}T12:00:00.000Z';
      final hasCoords = i % 3 == 0;
      batch.insert('quotes', {
        'id': id,
        'content': 'Synthetic note content #$i',
        'date': date,
        'category_id': 'tag-1',
        'latitude': hasCoords ? 30.0 + (i % 100) * 0.01 : null,
        'longitude': hasCoords ? 120.0 + (i % 100) * 0.01 : null,
        'last_modified': date,
        'favorite_count': i % 10,
        'is_deleted': isDeleted,
        'deleted_at': deletedAt,
      });
      if (i % 2 == 0) {
        batch.insert('quote_tags', {'quote_id': id, 'tag_id': 'tag-1'});
      }
      if (i % 4 == 0) {
        batch.insert('quote_tags', {'quote_id': id, 'tag_id': 'tag-2'});
      }
      if (i % 100 == 99) {
        batch.insert(
            'quote_tags', {'quote_id': id, 'tag_id': 'system_hidden_tag'});
      }
    }
    await batch.commit(noResult: true);
  }

  Future<List<String>> explainQueryPlan(
    Database db,
    String sql, [
    List<Object?>? args,
  ]) async {
    final rows = await db.rawQuery('EXPLAIN QUERY PLAN $sql', args);
    return rows.map((row) => row['detail'].toString()).toList(growable: false);
  }

  group('Schema v24 迁移：退役 idx_quotes_is_deleted 并建立回收站部分索引', () {
    test('全新建库直接创建回收站部分索引且不创建 idx_quotes_is_deleted', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);
      await manager.validateSchema(db);

      final indexNames = await listNonAutoIndexNames(db);
      expect(indexNames, isNot(contains('idx_quotes_is_deleted')));
      expect(indexNames, contains('idx_quotes_trash_deleted_at'));

      final partialDef = await db.rawQuery(
        "SELECT sql FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_quotes_trash_deleted_at'",
      );
      expect(partialDef, hasLength(1));
      expect(
        partialDef.first['sql'] as String,
        contains('ON quotes(deleted_at DESC) WHERE is_deleted = 1'),
      );
    });

    test('从 v23 升级至 v24 自动删除 idx_quotes_is_deleted、建立部分索引并保留数据', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await createLegacyV23Database(db);
      await db.insert('quotes', {
        'id': 'q-active',
        'content': '活跃笔记',
        'date': '2026-12-01T10:00:00.000Z',
        'is_deleted': 0,
      });
      await db.insert('quotes', {
        'id': 'q-trash',
        'content': '回收站笔记',
        'date': '2026-12-01T09:00:00.000Z',
        'is_deleted': 1,
        'deleted_at': '2026-12-02T09:00:00.000Z',
      });

      final beforeIndexes = await listNonAutoIndexNames(db);
      expect(beforeIndexes, contains('idx_quotes_is_deleted'));
      expect(beforeIndexes, isNot(contains('idx_quotes_trash_deleted_at')));

      final manager = DatabaseSchemaManager();
      await manager.upgradeDatabase(
        db,
        23,
        DatabaseSchemaManager.schemaVersion,
      );
      await manager.validateSchema(db);

      final afterIndexes = await listNonAutoIndexNames(db);
      expect(afterIndexes, isNot(contains('idx_quotes_is_deleted')));
      expect(afterIndexes, contains('idx_quotes_trash_deleted_at'));
      expect(afterIndexes, contains('idx_quotes_sentiment_nonempty'));

      final rows = await db.query('quotes', orderBy: 'id ASC');
      expect(rows, hasLength(2));
      expect(rows[0]['id'], equals('q-active'));
      expect(rows[1]['id'], equals('q-trash'));
    });

    test('跨版本从 v21 升级至 v24 同时完成 ext_attributes 列、sentiment 部分索引与回收站部分索引升级',
        () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await createLegacyV21Database(db);
      await db.insert('quotes', {
        'id': 'q-v21',
        'content': 'v21 遗留笔记',
        'date': '2026-12-01T10:00:00.000Z',
      });

      final manager = DatabaseSchemaManager();
      await manager.upgradeDatabase(
        db,
        21,
        DatabaseSchemaManager.schemaVersion,
      );
      await manager.validateSchema(db);

      final columns =
          await DatabaseSchemaDefinitions().columnNames(db, 'quotes');
      expect(columns, contains('ext_attributes'));

      final afterIndexes = await listNonAutoIndexNames(db);
      expect(afterIndexes, isNot(contains('idx_quotes_is_deleted')));
      expect(afterIndexes, contains('idx_quotes_sentiment_nonempty'));
      expect(afterIndexes, contains('idx_quotes_trash_deleted_at'));
    });

    test('缺少 is_deleted 和 deleted_at 列的异常旧库升级至 v24 时自动补齐列并创建部分索引', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await db.execute(DatabaseSchemaDefinitions.categoriesTableSql);
      await db.execute('''
        CREATE TABLE quotes(
          id TEXT PRIMARY KEY,
          content TEXT NOT NULL,
          date TEXT NOT NULL,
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
          ext_attributes TEXT
        )
      ''');
      await db.insert('quotes', {
        'id': 'q-missing-trash-cols',
        'content': '缺少软删除列的异常旧库笔记',
        'date': '2026-12-01T10:00:00.000Z',
      });

      final manager = DatabaseSchemaManager();
      await manager.upgradeDatabase(
        db,
        23,
        DatabaseSchemaManager.schemaVersion,
      );
      await manager.validateSchema(db);

      final columns =
          await DatabaseSchemaDefinitions().columnNames(db, 'quotes');
      expect(columns, containsAll(<String>['is_deleted', 'deleted_at']));

      final afterIndexes = await listNonAutoIndexNames(db);
      expect(afterIndexes, isNot(contains('idx_quotes_is_deleted')));
      expect(afterIndexes, contains('idx_quotes_trash_deleted_at'));

      final rows = await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-missing-trash-cols'],
      );
      expect(rows, hasLength(1));
      expect(rows.first['content'], equals('缺少软删除列的异常旧库笔记'));
      expect(rows.first['is_deleted'], equals(0));
      expect(rows.first['deleted_at'], isNull);
    });

    test('v24 升级事务内发生异常时完整回滚，不残留半迁移状态', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await createLegacyV23Database(db);
      final definitions = DatabaseSchemaDefinitions();
      final adapters = SchemaVersionAdapters(
        definitions,
        SchemaLegacyTagAdapter(definitions),
      );
      final v24Adapter = adapters.adapters.firstWhere((a) => a.version == 24);

      await expectLater(
        () => db.transaction((txn) async {
          await v24Adapter.apply(txn);
          throw StateError('simulated post-v24 failure');
        }),
        throwsA(isA<StateError>()),
      );

      final afterIndexes = await listNonAutoIndexNames(db);
      expect(afterIndexes, contains('idx_quotes_is_deleted'));
      expect(afterIndexes, isNot(contains('idx_quotes_trash_deleted_at')));
    });

    test('旧备份恢复带入 idx_quotes_is_deleted 时启动修复自动自愈，干净库命中只读快速路径', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await createLegacyV23Database(db);
      final manager = DatabaseSchemaManager();

      // 旧备份包含退役索引：validateSchema 应报错，repair 应自动清除退役索引并建好部分索引
      await expectLater(
        manager.validateSchema(db),
        throwsA(isA<StateError>()),
      );

      await manager.checkAndFixDatabaseStructure(db);
      await manager.validateSchema(db);

      final repairedIndexes = await listNonAutoIndexNames(db);
      expect(repairedIndexes, isNot(contains('idx_quotes_is_deleted')));
      expect(repairedIndexes, contains('idx_quotes_trash_deleted_at'));

      // 已干净的 v24 数据库在 PRAGMA query_only = ON 下必须命中只读快速路径，不触发写事务
      await db.execute('PRAGMA query_only = ON');
      try {
        await manager.checkAndFixDatabaseStructure(db);
      } finally {
        await db.execute('PRAGMA query_only = OFF');
      }
    });
  });

  group('EXPLAIN QUERY PLAN 回归验证（无统计信息与有界 PRAGMA optimize 后）', () {
    for (final runBoundedOptimize in <bool>[false, true]) {
      final stateLabel = runBoundedOptimize
          ? '有界 PRAGMA analysis_limit=400; PRAGMA optimize 后'
          : '无 sqlite_stat1 统计信息时';

      test('全部活跃查询、批量主键操作与回收站查询命中预期索引（$stateLabel）', () async {
        final db = await openIsolatedMemoryDb();
        addTearDown(() async => db.close());

        final manager = DatabaseSchemaManager();
        await manager.createTables(db);
        await seedRealisticDataset(db, total: 1000);

        if (runBoundedOptimize) {
          final healthService = DatabaseHealthService();
          final ran = await healthService.runBoundedQueryPlannerOptimize(db);
          expect(ran, isTrue);
        }

        // 1. 记录页默认分页
        final defaultFeedPlan = await explainQueryPlan(
          db,
          '''
          SELECT q.id, q.content FROM quotes q
          WHERE NOT EXISTS (
            SELECT 1 FROM quote_tags qt_hidden
            WHERE qt_hidden.quote_id = q.id AND qt_hidden.tag_id = ?
          )
            AND (q.is_deleted = 0 OR q.is_deleted IS NULL)
          ORDER BY q.date DESC LIMIT 20 OFFSET 0
          ''',
          ['system_hidden_tag'],
        );
        expect(defaultFeedPlan.join(' | '), contains('idx_quotes_date'));
        expect(
          defaultFeedPlan.join(' | '),
          isNot(contains('idx_quotes_is_deleted')),
        );
        expect(
          defaultFeedPlan.join(' | '),
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        // 2. 单标签筛选
        final singleTagPlan = await explainQueryPlan(
          db,
          '''
          SELECT q.id, q.content FROM quotes q
          WHERE NOT EXISTS (
            SELECT 1 FROM quote_tags qt_hidden
            WHERE qt_hidden.quote_id = q.id AND qt_hidden.tag_id = ?
          )
            AND (q.is_deleted = 0 OR q.is_deleted IS NULL)
            AND EXISTS (
              SELECT 1 FROM quote_tags qt_filter
              WHERE qt_filter.quote_id = q.id AND qt_filter.tag_id = ?
            )
          ORDER BY q.date DESC LIMIT 20 OFFSET 0
          ''',
          ['system_hidden_tag', 'tag-1'],
        );
        expect(singleTagPlan.join(' | '), contains('idx_quotes_date'));
        expect(
          singleTagPlan.join(' | '),
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        // 3. 多标签筛选
        final multiTagPlan = await explainQueryPlan(
          db,
          '''
          SELECT q.id, q.content FROM quotes q
          WHERE NOT EXISTS (
            SELECT 1 FROM quote_tags qt_hidden
            WHERE qt_hidden.quote_id = q.id AND qt_hidden.tag_id = ?
          )
            AND (q.is_deleted = 0 OR q.is_deleted IS NULL)
            AND EXISTS (
              SELECT 1 FROM quote_tags qt_filter
              WHERE qt_filter.quote_id = q.id AND qt_filter.tag_id = ?
            )
            AND EXISTS (
              SELECT 1 FROM quote_tags qt_filter
              WHERE qt_filter.quote_id = q.id AND qt_filter.tag_id = ?
            )
          ORDER BY q.date DESC LIMIT 20 OFFSET 0
          ''',
          ['system_hidden_tag', 'tag-1', 'tag-2'],
        );
        expect(multiTagPlan.join(' | '), contains('idx_quotes_date'));
        expect(
          multiTagPlan.join(' | '),
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        // 4. 喜爱度排序
        final favoriteSortPlan = await explainQueryPlan(
          db,
          '''
          SELECT q.id, q.content FROM quotes q
          WHERE NOT EXISTS (
            SELECT 1 FROM quote_tags qt_hidden
            WHERE qt_hidden.quote_id = q.id AND qt_hidden.tag_id = ?
          )
            AND (q.is_deleted = 0 OR q.is_deleted IS NULL)
          ORDER BY q.favorite_count DESC LIMIT 20 OFFSET 0
          ''',
          ['system_hidden_tag'],
        );
        expect(
          favoriteSortPlan.join(' | '),
          contains('idx_quotes_favorite_count'),
        );
        expect(
          favoriteSortPlan.join(' | '),
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        // 5. 日期区间查询
        final dateRangePlan = await explainQueryPlan(
          db,
          '''
          SELECT q.id, q.content FROM quotes q
          WHERE NOT EXISTS (
            SELECT 1 FROM quote_tags qt_hidden
            WHERE qt_hidden.quote_id = q.id AND qt_hidden.tag_id = ?
          )
            AND (q.is_deleted = 0 OR q.is_deleted IS NULL)
            AND q.date >= ? AND q.date < ?
          ORDER BY q.date DESC LIMIT 20 OFFSET 0
          ''',
          ['system_hidden_tag', '2026-12-01', '2026-12-08'],
        );
        expect(dateRangePlan.join(' | '), contains('idx_quotes_date'));
        expect(
          dateRangePlan.join(' | '),
          isNot(contains('idx_quotes_is_deleted')),
        );

        // 6. 周期统计 getQuotesForPeriod
        final periodPlan = await explainQueryPlan(
          db,
          '''
          SELECT q.id FROM quotes q
          WHERE NOT EXISTS (
            SELECT 1 FROM quote_tags qt_hidden
            WHERE qt_hidden.quote_id = q.id AND qt_hidden.tag_id = ?
          )
            AND (q.is_deleted = 0 OR q.is_deleted IS NULL)
            AND (
              (q.date >= ? AND q.date < ?)
              OR (q.favorite_count > 0 AND q.last_modified >= ? AND q.last_modified < ?)
            )
          ''',
          [
            'system_hidden_tag',
            '2026-12-01T00:00:00.000Z',
            '2026-12-08T00:00:00.000Z',
            '2026-12-01T00:00:00.000Z',
            '2026-12-08T00:00:00.000Z',
          ],
        );
        expect(periodPlan.join(' | '), contains('idx_quotes_date'));
        expect(periodPlan.join(' | '), contains('idx_quotes_last_modified'));
        expect(
          periodPlan.join(' | '),
          isNot(contains('idx_quotes_is_deleted')),
        );

        // 7. 地图视口查询 getQuotesWithCoordinates
        final mapViewportPlan = await explainQueryPlan(
          db,
          '''
          SELECT q.id, q.date, q.latitude, q.longitude FROM quotes q
          WHERE q.latitude IS NOT NULL AND q.longitude IS NOT NULL
            AND q.latitude >= ? AND q.latitude <= ?
            AND q.longitude >= ? AND q.longitude <= ?
            AND (q.is_deleted = 0 OR q.is_deleted IS NULL)
            AND NOT EXISTS (
              SELECT 1 FROM quote_tags qt_hidden
              WHERE qt_hidden.quote_id = q.id AND qt_hidden.tag_id = ?
            )
          ORDER BY q.date DESC
          ''',
          [30.1, 30.2, 120.1, 120.2, 'system_hidden_tag'],
        );
        expect(
          mapViewportPlan.join(' | '),
          contains('idx_quotes_coordinates'),
        );

        // 8. 智能推送 getQuotesForSmartPush
        final smartPushPlan = await explainQueryPlan(
          db,
          '''
          SELECT q.id, q.content FROM quotes q
          WHERE NOT EXISTS (
            SELECT 1 FROM quote_tags qt_hidden
            WHERE qt_hidden.quote_id = q.id AND qt_hidden.tag_id = ?
          )
            AND (q.is_deleted = 0 OR q.is_deleted IS NULL)
          ORDER BY q.date DESC LIMIT 200
          ''',
          ['system_hidden_tag'],
        );
        expect(smartPushPlan.join(' | '), contains('idx_quotes_date'));
        expect(
          smartPushPlan.join(' | '),
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        // 9. 本周最爱 getMostFavoritedQuotesThisWeek
        final mostFavWeekPlan = await explainQueryPlan(
          db,
          '''
          SELECT * FROM quotes
          WHERE date >= ? AND favorite_count > 0
            AND (is_deleted = 0 OR is_deleted IS NULL)
          ORDER BY favorite_count DESC, date DESC LIMIT 5
          ''',
          ['2026-12-07'],
        );
        final mostFavPlanStr = mostFavWeekPlan.join(' | ');
        expect(
          mostFavPlanStr.contains('idx_quotes_favorite_count') ||
              mostFavPlanStr.contains('idx_quotes_date'),
          isTrue,
          reason:
              'Expected business index for weekly favorites, got: $mostFavPlanStr',
        );
        expect(mostFavPlanStr, isNot(contains('idx_quotes_is_deleted')));

        // 10. 多选批量软删除（k = 9 与 k = 200）
        for (final k in <int>[9, 200]) {
          final ids = List<String>.generate(
            k,
            (i) => 'q-${(i + 50).toString().padLeft(5, '0')}',
          );
          final placeholders = List<String>.filled(k, '?').join(',');

          final batchSelectPlan = await explainQueryPlan(
            db,
            'SELECT id FROM quotes '
            'WHERE (is_deleted = 0 OR is_deleted IS NULL) '
            'AND id IN ($placeholders)',
            ids,
          );
          expect(
            batchSelectPlan.join(' | '),
            contains('sqlite_autoindex_quotes_1'),
            reason: 'batch soft-delete SELECT (k=$k) must use primary key',
          );

          final batchUpdatePlan = await explainQueryPlan(
            db,
            'UPDATE quotes SET is_deleted = 1, deleted_at = ?, last_modified = ? '
            'WHERE id IN ($placeholders) AND (is_deleted = 0 OR is_deleted IS NULL)',
            ['2026-12-10T00:00:00.000Z', '2026-12-10T00:00:00.000Z', ...ids],
          );
          expect(
            batchUpdatePlan.join(' | '),
            contains('sqlite_autoindex_quotes_1'),
            reason: 'batch soft-delete UPDATE (k=$k) must use primary key',
          );
        }

        // 11. 回收站列表按删除时间倒序分页（命中部分索引且无临时排序）
        final trashListPlan = await explainQueryPlan(
          db,
          'SELECT * FROM quotes q WHERE q.is_deleted = 1 '
          'ORDER BY q.deleted_at DESC LIMIT 20 OFFSET 0',
        );
        expect(
          trashListPlan.join(' | '),
          contains('idx_quotes_trash_deleted_at'),
        );
        expect(
          trashListPlan.join(' | '),
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        // 12. 回收站计数（命中部分覆盖索引）
        final trashCountPlan = await explainQueryPlan(
          db,
          'SELECT COUNT(*) as count FROM quotes WHERE is_deleted = 1',
        );
        expect(
          trashCountPlan.join(' | '),
          contains('COVERING INDEX idx_quotes_trash_deleted_at'),
        );

        // 13. 回收站批量恢复（k = 20 命中主键索引）
        final restoreIds = List<String>.generate(
          20,
          (i) => 'q-${i.toString().padLeft(5, '0')}',
        );
        final restorePlaceholders = List<String>.filled(20, '?').join(',');
        final batchRestorePlan = await explainQueryPlan(
          db,
          'UPDATE quotes SET is_deleted = 0, deleted_at = NULL, last_modified = ? '
          'WHERE is_deleted = 1 AND id IN ($restorePlaceholders)',
          ['2026-12-10T00:00:00.000Z', ...restoreIds],
        );
        expect(
          batchRestorePlan.join(' | '),
          contains('sqlite_autoindex_quotes_1'),
        );
      });
    }
  });
}
