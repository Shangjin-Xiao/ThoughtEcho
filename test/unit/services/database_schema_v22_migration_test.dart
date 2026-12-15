import 'dart:convert';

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

  /// 构造一个完整的 v21 数据库（不含 ext_attributes 列）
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
    await definitions.ensureCurrentIndexes(db);
    await definitions.ensureQuoteTagsTable(db);
    await definitions.ensureQuoteTombstonesTable(db);
    await definitions.ensureMediaReferencesTable(db);
  }

  group('SQLite Schema v22 迁移、列修复与 ext_attributes 自动回填', () {
    test('v21 升级至 v22 成功新增 ext_attributes 列并保留既有数据且幂等', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      await createV21Database(db);
      await db.insert('quotes', {
        'id': 'q-v21-1',
        'content': '旧版 v21 笔记',
        'date': '2026-12-01T10:00:00.000Z',
        'poi_name': 'MockPOI',
        'last_modified': '2026-12-01T10:00:00.000Z',
      });

      final manager = DatabaseSchemaManager();
      await manager.upgradeDatabase(
        db,
        21,
        DatabaseSchemaManager.schemaVersion,
      );

      final columns =
          await DatabaseSchemaDefinitions().columnNames(db, 'quotes');
      expect(columns, contains('ext_attributes'));

      final rows =
          await db.query('quotes', where: 'id = ?', whereArgs: ['q-v21-1']);
      expect(rows, hasLength(1));
      expect(rows.first['content'], equals('旧版 v21 笔记'));
      expect(rows.first['poi_name'], equals('MockPOI'));
      expect(rows.first['ext_attributes'], isNull);

      // 再次校验 schema 与幂等重跑 v22 适配器不应报错
      await manager.validateSchema(db);
      final definitions = DatabaseSchemaDefinitions();
      final adapters = SchemaVersionAdapters(
        definitions,
        SchemaLegacyTagAdapter(definitions),
      );
      final v22Adapter = adapters.adapters.firstWhere((a) => a.version == 22);
      await db.transaction((txn) async {
        await v22Adapter.apply(txn);
      });
      await manager.validateSchema(db);
    });

    test('列修复补齐缺失的正式物理列时自动回填 ext_attributes 中的同名字段并清理冗余键', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      // 模拟一个拥有 ext_attributes 但尚未添加 poi_name 与 latitude/longitude 列的旧结构库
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
        'id': 'q-backfill-1',
        'content': '待回填笔记',
        'date': '2026-12-01T10:00:00.000Z',
        'ext_attributes': jsonEncode({
          'poi_name': 'MockPromotedPOI',
          'latitude': 30.25,
          'longitude': 120.16,
          'future_v99_metric': 42,
        }),
      });
      await db.insert('quotes', {
        'id': 'q-backfill-2',
        'content': '仅含晋升字段',
        'date': '2026-12-01T10:00:00.000Z',
        'ext_attributes': jsonEncode({
          'poi_name': 'MockOnlyPromoted',
        }),
      });

      final manager = DatabaseSchemaManager();
      await manager.checkAndFixDatabaseStructure(db);

      final row1 = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-backfill-1'],
      ))
          .first;
      expect(row1['poi_name'], equals('MockPromotedPOI'));
      expect(row1['latitude'], equals(30.25));
      expect(row1['longitude'], equals(120.16));
      // 已晋升的键应从 ext_attributes 中清除，未晋升的未来键完整保留
      expect(
        jsonDecode(row1['ext_attributes'] as String),
        equals({'future_v99_metric': 42}),
      );

      final row2 = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-backfill-2'],
      ))
          .first;
      expect(row2['poi_name'], equals('MockOnlyPromoted'));
      // 所有键均已晋升后 ext_attributes 归零为 NULL
      expect(row2['ext_attributes'], isNull);
    });

    test('backfillPromotedExtAttributes 不会覆盖正式列已有非空值，仅清理冗余键', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);

      await db.insert('quotes', {
        'id': 'q-existing-col',
        'content': '正式列已有值',
        'date': '2026-12-01T10:00:00.000Z',
        'poi_name': 'MockNativePOI',
        'favorite_count': 5,
        'ext_attributes': jsonEncode({
          'poi_name': 'MockStaleArchivedPOI',
          'favorite_count': 99,
          'future_extra': 'keep',
        }),
      });

      final updatedCount = await manager.backfillPromotedExtAttributes(db);
      expect(updatedCount, equals(1));

      final row = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-existing-col'],
      ))
          .first;
      expect(row['poi_name'], equals('MockNativePOI'));
      expect(row['favorite_count'], equals(5));
      expect(
        jsonDecode(row['ext_attributes'] as String),
        equals({'future_extra': 'keep'}),
      );
    });

    test('PRAGMA query_only = ON 只读连接下 repair 与 backfill 不触发写入异常', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);
      await db.insert('quotes', {
        'id': 'q-readonly-1',
        'content': '只读连接测试',
        'date': '2026-12-01T10:00:00.000Z',
        'day_period': 'morning',
        'ext_attributes': jsonEncode({
          'poi_name': 'MockPendingPromotion',
          'future_key': 'v',
        }),
      });

      await db.execute('PRAGMA query_only = ON');
      try {
        await manager.checkAndFixDatabaseStructure(db);
        final count = await manager.backfillPromotedExtAttributes(db);
        expect(count, equals(0));
        await manager.performAllDataMigrations(db);
      } finally {
        await db.execute('PRAGMA query_only = OFF');
      }
    });

    test('performAllDataMigrations 在默认值补全前优先回填 ext_attributes 中的 day_period',
        () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(() async => db.close());

      final manager = DatabaseSchemaManager();
      await manager.createTables(db);

      // date 为 09:30（默认推导为 morning），正式列 day_period 为 NULL，
      // ext_attributes 中保存了真实时间段 evening
      await db.insert('quotes', {
        'id': 'q-day-period-promote',
        'content': '启动迁移时间段回填优先于默认值推导',
        'date': '2026-12-01T09:30:00.000',
        'day_period': null,
        'ext_attributes': jsonEncode({
          'day_period': 'evening',
          'future_flag': true,
        }),
      });

      await manager.performAllDataMigrations(db);

      final row = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-day-period-promote'],
      ))
          .first;
      expect(row['day_period'], equals('evening'));
      expect(
        jsonDecode(row['ext_attributes'] as String),
        equals({'future_flag': true}),
      );
    });
  });
}
