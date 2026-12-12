import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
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

  /// 构造一个完整的 v22 数据库（具备 ext_attributes，但尚无 idx_quotes_sentiment_nonempty）
  Future<void> createV22Database(Database db) async {
    final definitions = DatabaseSchemaDefinitions();
    await definitions.createCurrentSchema(db);
    await db.execute('DROP INDEX idx_quotes_sentiment_nonempty');
  }

  /// 构造一个完整的 v21 数据库（无 ext_attributes 列，也无 idx_quotes_sentiment_nonempty）
  Future<void> createV21Database(Database db) async {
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
    for (final statement in DatabaseSchemaDefinitions.quoteIndexStatements) {
      if (statement.contains('idx_quotes_sentiment_nonempty')) {
        continue;
      }
      await db.execute(statement);
    }
    await definitions.ensureCategoryIndexes(db);
    await definitions.ensureQuoteTagsTable(db);
    await definitions.ensureQuoteTombstonesTable(db);
    await definitions.ensureMediaReferencesTable(db);
  }

  Future<List<String>> explainSentimentProbePlan(Database db) async {
    final rows = await db.rawQuery(
      'EXPLAIN QUERY PLAN '
      'SELECT DISTINCT sentiment FROM quotes '
      "WHERE sentiment IS NOT NULL AND sentiment != ''",
    );
    return rows
        .map((row) => (row['detail'] ?? row.values.last).toString())
        .toList();
  }

  group('SQLite Schema v23 非空条件部分索引 idx_quotes_sentiment_nonempty', () {
    test('新建 v23 数据库自动创建部分索引并通过校验', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);
      await manager.validateSchema(db);

      final indexes = await db.rawQuery(
        "SELECT name, sql FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_quotes_sentiment_nonempty'",
      );
      expect(indexes, hasLength(1));
      expect(
        indexes.first['sql'],
        contains("WHERE sentiment IS NOT NULL AND sentiment != ''"),
      );
    });

    test('v22 升级至 v23 自动创建部分索引并保留既有数据', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await createV22Database(db);
      await db.insert('quotes', {
        'id': 'q-v22-1',
        'content': 'v22 既有笔记',
        'date': '2026-12-01T10:00:00.000Z',
        'day_period': 'morning',
      });

      final beforeIndexes = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_quotes_sentiment_nonempty'",
      );
      expect(beforeIndexes, isEmpty);

      final manager = DatabaseSchemaManager();
      await manager.upgradeDatabase(db, 22, 23);
      await manager.validateSchema(db);

      final afterIndexes = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_quotes_sentiment_nonempty'",
      );
      expect(afterIndexes, hasLength(1));

      final rows =
          await db.query('quotes', where: 'id = ?', whereArgs: ['q-v22-1']);
      expect(rows, hasLength(1));
      expect(rows.first['content'], equals('v22 既有笔记'));
    });

    test('v21 跨版本升级至 v23 同时补齐 ext_attributes 列与部分索引', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await createV21Database(db);
      await db.insert('quotes', {
        'id': 'q-v21-cross',
        'content': 'v21 跨版本笔记',
        'date': '2026-12-01T10:00:00.000Z',
        'day_period': 'morning',
      });

      final manager = DatabaseSchemaManager();
      await manager.upgradeDatabase(
          db, 21, DatabaseSchemaManager.schemaVersion);
      await manager.validateSchema(db);

      final columns =
          await DatabaseSchemaDefinitions().columnNames(db, 'quotes');
      expect(columns, contains('ext_attributes'));

      final indexes = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_quotes_sentiment_nonempty'",
      );
      expect(indexes, hasLength(1));

      final rows =
          await db.query('quotes', where: 'id = ?', whereArgs: ['q-v21-cross']);
      expect(rows, hasLength(1));
      expect(rows.first['content'], equals('v21 跨版本笔记'));
    });

    test('缺失部分索引的异常库可通过 SchemaRepairAdapter.repair() 自动补齐', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await createV22Database(db);
      final manager = DatabaseSchemaManager();
      await manager.checkAndFixDatabaseStructure(db);
      await manager.validateSchema(db);

      final indexes = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_quotes_sentiment_nonempty'",
      );
      expect(indexes, hasLength(1));
    });

    test('缺少 sentiment 列的异常旧库升级至 v23 时自动补齐列并创建部分索引', () async {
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
      await db.insert('quotes', {
        'id': 'q-no-sentiment-col',
        'content': '缺少 sentiment 列的旧库笔记',
        'date': '2026-12-01T10:00:00.000Z',
        'day_period': 'morning',
      });

      final manager = DatabaseSchemaManager();
      await manager.upgradeDatabase(
        db,
        22,
        DatabaseSchemaManager.schemaVersion,
      );
      await manager.validateSchema(db);

      final columns =
          await DatabaseSchemaDefinitions().columnNames(db, 'quotes');
      expect(columns, contains('sentiment'));

      final indexes = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_quotes_sentiment_nonempty'",
      );
      expect(indexes, hasLength(1));

      final rows = await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-no-sentiment-col'],
      );
      expect(rows, hasLength(1));
      expect(rows.first['content'], equals('缺少 sentiment 列的旧库笔记'));
      expect(rows.first['sentiment'], isNull);
    });

    test('EXPLAIN QUERY PLAN 命中覆盖部分索引，消除全表扫描与临时 B-Tree', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);

      final batch = db.batch();
      for (var i = 0; i < 200; i++) {
        batch.insert('quotes', {
          'id': 'q-plan-$i',
          'content': '笔记 $i',
          'date': '2026-12-01T10:00:00.000Z',
          'day_period': 'morning',
          'sentiment': null,
        });
      }
      await batch.commit(noResult: true);

      final planDetails = await explainSentimentProbePlan(db);
      final joinedPlan = planDetails.join(' | ');

      expect(
        joinedPlan,
        contains('USING COVERING INDEX idx_quotes_sentiment_nonempty'),
      );
      expect(joinedPlan, isNot(contains('SCAN quotes')));
      expect(joinedPlan, isNot(contains('USE TEMP B-TREE FOR DISTINCT')));
    });

    test('包含越界 sentiment 的历史库仍正确快照修复，健康 v23 库二次冷启动零写事务', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);

      await db.insert('quotes', {
        'id': 'q-dirty-1',
        'content': '历史越界情绪笔记',
        'date': '2026-12-01T10:00:00.000Z',
        'day_period': 'morning',
        'sentiment': 'thoughtful',
      });
      await db.insert('quotes', {
        'id': 'q-valid-1',
        'content': '合法情绪笔记',
        'date': '2026-12-01T10:00:00.000Z',
        'day_period': 'morning',
        'sentiment': 'positive',
      });
      await db.insert('quotes', {
        'id': 'q-null-1',
        'content': '常规无情绪笔记',
        'date': '2026-12-01T10:00:00.000Z',
        'day_period': 'morning',
        'sentiment': null,
      });

      await manager.checkAndFixDatabaseStructure(db);
      await manager.performAllDataMigrations(db);

      final dirtyRow = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-dirty-1'],
      ))
          .first;
      expect(dirtyRow['sentiment'], isNull);
      expect(dirtyRow['sentiment_backup'], equals('thoughtful'));

      final validRow = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-valid-1'],
      ))
          .first;
      expect(validRow['sentiment'], equals('positive'));

      // 二次冷启动（只读连接 PRAGMA query_only = ON）必须走只读快速路径且 0 次写事务
      await db.execute('PRAGMA query_only = ON');
      try {
        await manager.checkAndFixDatabaseStructure(db);
        await manager.performAllDataMigrations(db);
      } finally {
        await db.execute('PRAGMA query_only = OFF');
      }
    });

    test('遗留 tag_ids 表重建后仍保留部分索引与 sentiment_backup 快照', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);
      await db.execute('ALTER TABLE quotes ADD COLUMN tag_ids TEXT');
      await db.insert('quotes', {
        'id': 'q-legacy-tag-sentiment',
        'content': '遗留列与越界情绪共存',
        'date': '2026-12-01T10:00:00.000Z',
        'day_period': 'morning',
        'sentiment': 'thoughtful',
      });

      await manager.performAllDataMigrations(db);
      await manager.validateSchema(db);

      final row = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-legacy-tag-sentiment'],
      ))
          .first;
      expect(row['sentiment'], isNull);
      expect(row['sentiment_backup'], equals('thoughtful'));

      final planDetails = await explainSentimentProbePlan(db);
      expect(
        planDetails.join(' | '),
        contains('USING COVERING INDEX idx_quotes_sentiment_nonempty'),
      );
    });
  });
}
